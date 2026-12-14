#!/usr/bin/env bash
# scripts/sops-updatekeys.sh
#
# Manage multi-recipient SOPS + Age keys for this repository:
#   - Sync all tracked SOPS-encrypted YAML files to match recipients in .sops.yaml
#     (including non-*-secret.yaml files like infrastructure/bootstrap/cluster-vars.yaml).
#   - Optionally rotate per-file SOPS data keys (--rotate).
#   - Onboard a new workstation (--init-device [label]): generate a classic X25519
#     Age key in the OS default SOPS path (without overwriting an existing key)
#     and register its public key in .sops.yaml.
#
# Usage:
#   ./scripts/sops-updatekeys.sh                        # sync recipients (sops updatekeys -y)
#   ./scripts/sops-updatekeys.sh --rotate               # rotate data keys & sync recipients (sops rotate -i)
#   ./scripts/sops-updatekeys.sh --init-device [label]  # generate local key & add pubkey to .sops.yaml

set -euo pipefail

usage() {
  cat <<EOF >&2
Usage:
  $0                        Sync recipients across all SOPS files (sops updatekeys -y)
  $0 --rotate               Rotate per-file data keys & sync recipients (sops rotate -i)
  $0 --init-device [label]  Generate local Age key (if missing) & add pubkey to .sops.yaml
EOF
}

need() {
  local cmd
  for cmd in "$@"; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
      echo "ERROR: Missing required dependency: ${cmd}" >&2
      exit 1
    fi
  done
}

default_key_file() {
  if [ -n "${SOPS_AGE_KEY_FILE:-}" ]; then
    printf '%s\n' "${SOPS_AGE_KEY_FILE/#\~/${HOME}}"
  elif [ -n "${XDG_CONFIG_HOME:-}" ]; then
    printf '%s\n' "${XDG_CONFIG_HOME}/sops/age/keys.txt"
  elif [ "$(uname -s)" = "Darwin" ]; then
    printf '%s\n' "${HOME}/Library/Application Support/sops/age/keys.txt"
  else
    printf '%s\n' "${HOME}/.config/sops/age/keys.txt"
  fi
}

add_pubkey_to_sops_yaml() {
  local sops_file="$1"
  local pubkey="$2"
  local label="$3"

  if [ ! -f "${sops_file}" ]; then
    echo "ERROR: ${sops_file} not found." >&2
    exit 1
  fi

  if grep -qF "${pubkey}" "${sops_file}"; then
    echo "==> Public key is already present in ${sops_file}; no edit needed."
    return 0
  fi

  local tmp_file
  tmp_file="$(mktemp "${sops_file}.XXXXXX")"
  trap 'rm -f "${tmp_file}"' RETURN

  if ! awk -v pubkey="${pubkey}" -v label="${label}" '
    BEGIN {
      in_age = 0
      last_idx = 0
      indent = "          "
    }
    {
      lines[NR] = $0
      if ($0 ~ /^[[:space:]]*(-[[:space:]]+)?age:[[:space:]]*$/) {
        in_age = 1
      } else if (in_age && $0 ~ /^[[:space:]]*-[[:space:]]+age1/) {
        last_idx = NR
        match($0, /^[[:space:]]*/)
        indent = substr($0, RSTART, RLENGTH)
      } else if (in_age && $0 !~ /^[[:space:]]*#/ && $0 !~ /^[[:space:]]*$/) {
        in_age = 0
      }
    }
    END {
      if (last_idx == 0) {
        exit 2
      }
      for (i = 1; i <= NR; i++) {
        print lines[i]
        if (i == last_idx) {
          printf "%s- %s # %s\n", indent, pubkey, label
        }
      }
    }
  ' "${sops_file}" > "${tmp_file}"; then
    echo "ERROR: Could not locate an 'age:' recipient list in ${sops_file}." >&2
    exit 1
  fi

  mv "${tmp_file}" "${sops_file}"
  trap - RETURN
  echo "==> Added ${pubkey} (# ${label}) to ${sops_file}"

  if command -v yamllint >/dev/null 2>&1; then
    yamllint "${sops_file}"
  fi
}

init_device() {
  local raw_label="${1:-}"
  need git age-keygen awk grep

  if [ -z "${raw_label}" ]; then
    raw_label="$(hostname -s 2>/dev/null || hostname)"
  fi

  local label
  label="$(printf '%s' "${raw_label}" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9._-]/-/g; s/^-*//; s/-*$//')"
  if [ -z "${label}" ]; then
    echo "ERROR: Device label must contain at least one alphanumeric character." >&2
    exit 1
  fi

  local key_file key_dir pubkey
  key_file="$(default_key_file)"
  key_dir="$(dirname "${key_file}")"

  if [ -s "${key_file}" ]; then
    echo "==> Existing Age key found at ${key_file}; reusing it (not overwriting)."
  else
    mkdir -p "${key_dir}"
    chmod 700 "${key_dir}"
    umask 077
    local help_out
    help_out="$(age-keygen --help 2>&1 || true)"
    case "${help_out}" in
      *-pq*) age-keygen -pq=false -o "${key_file}" ;;
      *) age-keygen -o "${key_file}" ;;
    esac
    chmod 600 "${key_file}"
    echo "==> Generated new classic X25519 Age key at ${key_file}"
  fi

  pubkey="$(age-keygen -y "${key_file}" | head -n 1 | tr -d '[:space:]')"
  if ! printf '%s\n' "${pubkey}" | grep -Eq '^age1[0-9a-z]{58}$'; then
    echo "ERROR: Expected a classic 62-char X25519 public key (age1...), got: ${pubkey}" >&2
    echo "Hint: Post-quantum age1pq1... keys fail yamllint (line-length) and bloat secrets; use 'age-keygen -pq=false'." >&2
    exit 1
  fi

  local repo_root
  repo_root="$(git rev-parse --show-toplevel)"
  add_pubkey_to_sops_yaml "${repo_root}/.sops.yaml" "${pubkey}" "${label}"

  cat <<EOF

Next steps:
  1. Review the change:   git diff .sops.yaml
  2. Commit & push .sops.yaml from this device (or send the pubkey above to an authorized machine).
  3. On an already-authorized device (e.g. your PC), run:
       git pull && ./scripts/sops-updatekeys.sh
     then commit & push the re-wrapped secrets.
  4. Back on this device, run 'git pull' and verify:
       sops -d infrastructure/bootstrap/cluster-vars.yaml > /dev/null && echo OK
EOF
}

sync_keys() {
  local mode="$1"
  need git sops grep

  local repo_root
  repo_root="$(git rev-parse --show-toplevel)"
  cd "${repo_root}"

  local count=0 file
  while IFS= read -r file; do
    if grep -q '^sops:' "${file}"; then
      if [ "${mode}" = "rotate" ]; then
        echo "==> Rotating data key & syncing recipients: ${file}"
        sops rotate -i "${file}"
      else
        echo "==> Syncing recipients: ${file}"
        sops updatekeys -y "${file}"
      fi
      count=$((count + 1))
    fi
  done < <(git ls-files '*.yaml' '*.yml')

  echo "==> Updated ${count} SOPS-encrypted files (${mode})."
}

case "${1:-}" in
  "")
    sync_keys "updatekeys"
    ;;
  --rotate)
    if [ $# -gt 1 ]; then
      usage
      exit 1
    fi
    sync_keys "rotate"
    ;;
  --init-device)
    if [ $# -gt 2 ]; then
      usage
      exit 1
    fi
    init_device "${2:-}"
    ;;
  -h|--help)
    usage
    ;;
  *)
    usage
    exit 1
    ;;
esac

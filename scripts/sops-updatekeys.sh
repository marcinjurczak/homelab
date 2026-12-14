#!/usr/bin/env bash
# scripts/sops-updatekeys.sh
#
# Re-wraps every tracked SOPS-encrypted YAML file in this repository to match
# the current recipients declared in .sops.yaml (including non-*-secret.yaml
# files such as infrastructure/bootstrap/cluster-vars.yaml).
#
# Usage:
#   ./scripts/sops-updatekeys.sh           # sync recipients (sops updatekeys -y)
#   ./scripts/sops-updatekeys.sh --rotate  # also rotate per-file data keys (sops rotate -i)

set -euo pipefail

MODE="updatekeys"
if [ "${1:-}" = "--rotate" ]; then
  MODE="rotate"
elif [ -n "${1:-}" ]; then
  echo "Usage: $0 [--rotate]" >&2
  exit 1
fi

for cmd in git sops grep; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "ERROR: Missing required dependency: ${cmd}" >&2
    exit 1
  fi
done

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "${REPO_ROOT}"

count=0
while IFS= read -r file; do
  if grep -q '^sops:' "${file}"; then
    if [ "${MODE}" = "rotate" ]; then
      echo "==> Rotating data key & syncing recipients: ${file}"
      sops rotate -i "${file}"
    else
      echo "==> Syncing recipients: ${file}"
      sops updatekeys -y "${file}"
    fi
    count=$((count + 1))
  fi
done < <(git ls-files '*.yaml' '*.yml')

echo "==> Updated ${count} SOPS-encrypted files (${MODE})."

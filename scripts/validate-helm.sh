#!/usr/bin/env bash
set -euo pipefail

# Render all active Flux HelmReleases with `helm template` and validate the
# rendered Kubernetes manifests with `kubeconform`.
#
# Prerequisites: yq >= 4.50, helm >= 3.14, kubeconform >= 0.7, python3 (PyYAML)

KUBE_VERSION="1.36.5"
SCHEMA_DIR="/tmp/flux-crd-schemas"
FLUX_OPERATOR_SCHEMA_VERSION="v0.63.1"
FLUX_OPERATOR_SCHEMA_SHA256="820b0374494c9165610934076ebf444caf435a1cf3a6bdd8758e5ecebf99b2bb"
FLUX2_SCHEMA_VERSION="v2.10.1"
FLUX2_SCHEMA_SHA256="20db90059f94d434169de279e3ad1cd3a4378c688ee2c2260f2ec3d7cab1cbe5"
EXCLUDE_DIRS=(
  "apps/minecraft/"
  "apps/nextcloud/"
  "apps/stirling-pdf/"
  "apps/media/seerr/"
)

for cmd in yq helm kubeconform python3 curl; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR - $cmd is not installed" >&2
    exit 1
  fi
done

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

if [[ ! -d "${SCHEMA_DIR}/master-standalone-strict" ]]; then
  echo "INFO - Downloading Flux OpenAPI schemas"
  schema_tmp="${TMP_DIR}/master-standalone-strict"
  mkdir -p "${schema_tmp}"
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 \
    "https://github.com/controlplaneio-fluxcd/flux-operator/releases/download/${FLUX_OPERATOR_SCHEMA_VERSION}/crd-schemas.tar.gz" \
    -o "${TMP_DIR}/flux-operator.tar.gz"
  echo "${FLUX_OPERATOR_SCHEMA_SHA256}  ${TMP_DIR}/flux-operator.tar.gz" | sha256sum -c -
  tar zxf "${TMP_DIR}/flux-operator.tar.gz" -C "${schema_tmp}"
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 \
    "https://github.com/fluxcd/flux2/releases/download/${FLUX2_SCHEMA_VERSION}/crd-schemas.tar.gz" \
    -o "${TMP_DIR}/flux2.tar.gz"
  echo "${FLUX2_SCHEMA_SHA256}  ${TMP_DIR}/flux2.tar.gz" | sha256sum -c -
  tar zxf "${TMP_DIR}/flux2.tar.gz" -C "${schema_tmp}"
  mkdir -p "${SCHEMA_DIR}"
  mv "${schema_tmp}" "${SCHEMA_DIR}/master-standalone-strict"
fi

python3 - "${TMP_DIR}" "${EXCLUDE_DIRS[@]}" <<'PY'
import json
import os
import re
import subprocess
import sys
import yaml

tmp_dir = sys.argv[1]
excluded = tuple(sys.argv[2:])

helm_repos = {}
with open("infrastructure/sources/helm-repositories.yaml", "r", encoding="utf-8") as f:
    for doc in yaml.safe_load_all(f):
        if isinstance(doc, dict) and doc.get("kind") == "HelmRepository":
            helm_repos[doc["metadata"]["name"]] = doc["spec"]["url"]

oci_repos = {}
with open("infrastructure/sources/oci-repositories.yaml", "r", encoding="utf-8") as f:
    for doc in yaml.safe_load_all(f):
        if isinstance(doc, dict) and doc.get("kind") == "OCIRepository":
            ref = doc["spec"].get("ref", {})
            oci_repos[doc["metadata"]["name"]] = (
                doc["spec"]["url"],
                str(ref.get("tag", "")),
            )

def subst_vars(obj):
    if isinstance(obj, str):
        # Replace Flux postBuild ${VAR} placeholders while preserving escaped $${VAR}
        obj = re.sub(r"(?<!\$)\$\{CLUSTER_DOMAIN\}", "example.com", obj)
        obj = re.sub(r"(?<!\$)\$\{[A-Z0-9_]+\}", "placeholder", obj)
        return obj
    if isinstance(obj, dict):
        return {k: subst_vars(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [subst_vars(v) for v in obj]
    return obj

releases = []
for root_dir in ("infrastructure", "apps"):
    for dirpath, _, filenames in os.walk(root_dir):
        for fn in sorted(filenames):
            if not fn.endswith((".yaml", ".yml")):
                continue
            path = os.path.join(dirpath, fn)
            if any(path.startswith(ex) for ex in excluded):
                continue
            with open(path, "r", encoding="utf-8") as f:
                for doc in yaml.safe_load_all(f):
                    if not isinstance(doc, dict) or doc.get("kind") != "HelmRelease":
                        continue
                    meta = doc["metadata"]
                    spec = doc["spec"]
                    name = spec.get("releaseName") or meta["name"]
                    ns = meta.get("namespace", "default")
                    values = subst_vars(spec.get("values", {}))
                    values_file = os.path.join(tmp_dir, f"{ns}-{name}-values.yaml")
                    with open(values_file, "w", encoding="utf-8") as vf:
                        yaml.safe_dump(values, vf)

                    if "chartRef" in spec:
                        ref_name = spec["chartRef"]["name"]
                        url, version = oci_repos[ref_name]
                        releases.append({
                            "path": path,
                            "name": name,
                            "namespace": ns,
                            "chart": url,
                            "repo": "",
                            "version": version,
                            "values_file": values_file,
                        })
                    else:
                        cs = spec["chart"]["spec"]
                        repo_name = cs["sourceRef"]["name"]
                        releases.append({
                            "path": path,
                            "name": name,
                            "namespace": ns,
                            "chart": cs["chart"],
                            "repo": helm_repos[repo_name],
                            "version": str(cs.get("version", "")),
                            "values_file": values_file,
                        })

with open(os.path.join(tmp_dir, "releases.json"), "w", encoding="utf-8") as out:
    json.dump(releases, out)
PY

mapfile -t RELEASES < <(python3 -c '
import json, sys
with open(sys.argv[1]) as f:
    for r in json.load(f):
        print("|".join([
            r["path"],
            r["name"],
            r["namespace"],
            r["chart"],
            r["repo"] or "-",
            r["version"] or "-",
            r["values_file"],
        ]))
' "${TMP_DIR}/releases.json")

echo "INFO - Rendering and validating ${#RELEASES[@]} active HelmReleases"
for entry in "${RELEASES[@]}"; do
  IFS='|' read -r path name ns chart repo version values_file <<< "${entry}"
  echo "INFO - Rendering ${ns}/${name} (${path})"
  cmd=(helm template "${name}" "${chart}" --namespace "${ns}" --kube-version "${KUBE_VERSION}" -f "${values_file}")
  if [[ "${repo}" != "-" ]]; then
    cmd+=(--repo "${repo}")
  fi
  if [[ "${version}" != "-" ]]; then
    cmd+=(--version "${version}")
  fi
  rendered_file="${TMP_DIR}/rendered.yaml"
  err_file="${TMP_DIR}/helm.err"
  max_attempts=5
  attempt=1
  while true; do
    if "${cmd[@]}" >"${rendered_file}" 2>"${err_file}"; then
      if [[ -s "${err_file}" ]]; then
        cat "${err_file}" >&2
      fi
      break
    fi
    cat "${err_file}" >&2
    if (( attempt < max_attempts )) && grep -qE 'failed to fetch|618 jwt:expired|connection reset|TLS handshake timeout|EOF|50[0234]' "${err_file}"; then
      sleep_sec=$(( attempt * 2 ))
      echo "WARN - Transient helm fetch failure for ${ns}/${name} (attempt ${attempt}/${max_attempts}), retrying in ${sleep_sec}s..." >&2
      sleep "${sleep_sec}"
      attempt=$(( attempt + 1 ))
      continue
    fi
    exit 1
  done

  kubeconform -skip=Secret -strict -ignore-missing-schemas \
    -schema-location default -schema-location "${SCHEMA_DIR}" \
    < "${rendered_file}"
done

echo "INFO - All HelmRelease renders passed"

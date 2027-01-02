#!/usr/bin/env bash
set -euo pipefail

# Render all active Flux HelmReleases with `helm template`, apply any
# `spec.postRenderers` (kustomize patches), and validate the final Kubernetes
# manifests with `kubeconform`.
#
# Prerequisites: yq >= 4.50, helm >= 3.14, kustomize >= 5.8, kubeconform >= 0.7, python3 (PyYAML)

# renovate: datasource=github-releases depName=kubernetes/kubernetes extractVersion=^v(?<version>[0-9]+\.[0-9]+\.[0-9]+)$
KUBE_VERSION="1.38.0"
# renovate: datasource=github-releases depName=controlplaneio-fluxcd/flux-operator
FLUX_OPERATOR_SCHEMA_VERSION="v0.66.0"
# renovate: datasource=github-releases depName=fluxcd/flux2
FLUX2_SCHEMA_VERSION="v2.10.2"
# Pinned Datree CRDs-catalog commit SHA for third-party CRD OpenAPI validation
CRD_CATALOG_SHA="30883252474b5f2f5eba6a187d7bdc40da0678da"
CRD_CATALOG_SCHEMA="https://raw.githubusercontent.com/datreeio/CRDs-catalog/${CRD_CATALOG_SHA}/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
KUBECONFORM_CACHE_DIR="${XDG_CACHE_HOME:-${HOME}/.cache}/kubeconform"
RENDER_OUT_DIR="${RENDER_OUT_DIR:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --output-dir)
      if [[ -z "${2:-}" ]]; then
        echo "ERROR - --output-dir requires a directory argument" >&2
        exit 1
      fi
      RENDER_OUT_DIR="${2%/}"
      shift 2
      ;;
    *)
      echo "ERROR - Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done
mkdir -p "${KUBECONFORM_CACHE_DIR}"
SCHEMA_DIR="/tmp/flux-crd-schemas/${FLUX_OPERATOR_SCHEMA_VERSION}-${FLUX2_SCHEMA_VERSION}"
EXCLUDE_DIRS=(
  "apps/minecraft/"
  "apps/nextcloud/"
  "apps/stirling-pdf/"
  "apps/media/seerr/"
)

for cmd in yq helm kustomize kubeconform python3 curl; do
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
  op_ver="${FLUX_OPERATOR_SCHEMA_VERSION#v}"
  f2_ver="${FLUX2_SCHEMA_VERSION#v}"

  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 \
    "https://github.com/controlplaneio-fluxcd/flux-operator/releases/download/${FLUX_OPERATOR_SCHEMA_VERSION}/flux-operator_${op_ver}_checksums.txt" \
    -o "${TMP_DIR}/flux-operator.checksums.txt"
  op_sha="$(awk '$2 == "crd-schemas.tar.gz" {print $1}' "${TMP_DIR}/flux-operator.checksums.txt")"
  test -n "${op_sha}"
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 \
    "https://github.com/controlplaneio-fluxcd/flux-operator/releases/download/${FLUX_OPERATOR_SCHEMA_VERSION}/crd-schemas.tar.gz" \
    -o "${TMP_DIR}/flux-operator.tar.gz"
  echo "${op_sha}  ${TMP_DIR}/flux-operator.tar.gz" | sha256sum -c -
  tar zxf "${TMP_DIR}/flux-operator.tar.gz" -C "${schema_tmp}"

  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 \
    "https://github.com/fluxcd/flux2/releases/download/${FLUX2_SCHEMA_VERSION}/flux_${f2_ver}_checksums.txt" \
    -o "${TMP_DIR}/flux2.checksums.txt"
  f2_sha="$(awk '$2 == "crd-schemas.tar.gz" {print $1}' "${TMP_DIR}/flux2.checksums.txt")"
  test -n "${f2_sha}"
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 \
    "https://github.com/fluxcd/flux2/releases/download/${FLUX2_SCHEMA_VERSION}/crd-schemas.tar.gz" \
    -o "${TMP_DIR}/flux2.tar.gz"
  echo "${f2_sha}  ${TMP_DIR}/flux2.tar.gz" | sha256sum -c -
  tar zxf "${TMP_DIR}/flux2.tar.gz" -C "${schema_tmp}"

  mkdir -p "${SCHEMA_DIR}"
  mv "${schema_tmp}" "${SCHEMA_DIR}/master-standalone-strict" 2>/dev/null || true
  if [[ ! -d "${SCHEMA_DIR}/master-standalone-strict" ]]; then
    echo "ERROR - Failed to populate Flux OpenAPI schemas in ${SCHEMA_DIR}" >&2
    exit 1
  fi
fi

python3 - "${TMP_DIR}" "${EXCLUDE_DIRS[@]}" <<'PY'
import json
import os
import re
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

                    post_renderers = subst_vars(spec.get("postRenderers") or [])
                    pr_file = ""
                    if post_renderers:
                        pr_file = os.path.join(tmp_dir, f"{ns}-{name}-postrenderers.json")
                        with open(pr_file, "w", encoding="utf-8") as pf:
                            json.dump(post_renderers, pf)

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
                            "postrenderers_file": pr_file,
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
                            "postrenderers_file": pr_file,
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
            r["postrenderers_file"] or "-",
        ]))
' "${TMP_DIR}/releases.json")

echo "INFO - Rendering and validating ${#RELEASES[@]} active HelmReleases"
for entry in "${RELEASES[@]}"; do
  IFS='|' read -r path name ns chart repo version values_file postrenderers_file <<< "${entry}"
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
  skip_schema=0
  while true; do
    if "${cmd[@]}" >"${rendered_file}" 2>"${err_file}"; then
      if [[ -s "${err_file}" ]]; then
        cat "${err_file}" >&2
      fi
      break
    fi
    cat "${err_file}" >&2
    if (( skip_schema == 0 )) && grep -qE 'external schema .ref resolution is not supported' "${err_file}"; then
      echo "WARN - ${ns}/${name} chart schema uses unsupported external ref under Helm >= 4.3.3; retrying with --skip-schema-validation" >&2
      cmd+=(--skip-schema-validation)
      skip_schema=1
      continue
    fi
    if (( attempt < max_attempts )) && grep -qE 'failed to fetch|618 jwt:expired|connection reset|TLS handshake timeout|EOF|50[0234]' "${err_file}"; then
      sleep_sec=$(( attempt * 2 ))
      echo "WARN - Transient helm fetch failure for ${ns}/${name} (attempt ${attempt}/${max_attempts}), retrying in ${sleep_sec}s..." >&2
      sleep "${sleep_sec}"
      attempt=$(( attempt + 1 ))
      continue
    fi
    exit 1
  done

  validate_file="${rendered_file}"
  if [[ "${postrenderers_file}" != "-" ]]; then
    pr_dir="${TMP_DIR}/pr-${ns}-${name}"
    rm -rf "${pr_dir}"
    mkdir -p "${pr_dir}"
    cp "${rendered_file}" "${pr_dir}/rendered.yaml"
    python3 - "${postrenderers_file}" "${pr_dir}" <<'PY'
import json, os, sys, yaml

pr_path, pr_dir = sys.argv[1], sys.argv[2]
with open(pr_path, "r", encoding="utf-8") as f:
    post_renderers = json.load(f)

patches = []
for pr in post_renderers:
    kust = pr.get("kustomize") or {}
    for p in kust.get("patches") or []:
        patches.append(p)

kust_doc = {
    "apiVersion": "kustomize.config.k8s.io/v1beta1",
    "kind": "Kustomization",
    "resources": ["rendered.yaml"],
    "patches": patches,
}
with open(os.path.join(pr_dir, "kustomization.yaml"), "w", encoding="utf-8") as f:
    yaml.safe_dump(kust_doc, f, sort_keys=False)
PY
    postrendered_file="${TMP_DIR}/postrendered.yaml"
    echo "INFO - Applying postRenderers for ${ns}/${name}"
    kustomize build "${pr_dir}" > "${postrendered_file}"
    validate_file="${postrendered_file}"
  fi

  if [[ -n "${RENDER_OUT_DIR}" ]]; then
    mkdir -p "${RENDER_OUT_DIR}"
    cp "${validate_file}" "${RENDER_OUT_DIR}/${ns}-${name}.yaml"
  fi

  kubeconform -skip=Secret -strict -ignore-missing-schemas \
    -cache "${KUBECONFORM_CACHE_DIR}" \
    -schema-location default \
    -schema-location "${SCHEMA_DIR}" \
    -schema-location "${CRD_CATALOG_SCHEMA}" \
    < "${validate_file}"
done

echo "INFO - All HelmRelease renders passed"

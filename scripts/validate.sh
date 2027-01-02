#!/usr/bin/env bash

# Copyright 2023-2026 The Flux authors. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

# This script downloads the Flux OpenAPI schemas, then it validates the
# Flux custom resources and the kustomize overlays using kubeconform.
# This script is meant to be run locally and in CI before the changes
# are merged on the main branch that's synced by Flux.

# Prerequisites
# - yq >= 4.50
# - kustomize >= 5.8
# - kubeconform >= 0.7

set -o errexit
set -o pipefail

# mirror kustomize-controller build options
kustomize_flags=("--load-restrictor=LoadRestrictionsNone")
kustomize_config="kustomization.yaml"

# skip Kubernetes Secrets due to SOPS fields failing validation
SCHEMA_DIR="$(mktemp -d)"
trap 'rm -rf "${SCHEMA_DIR}"' EXIT
# renovate: datasource=github-releases depName=controlplaneio-fluxcd/flux-operator
FLUX_OPERATOR_SCHEMA_VERSION="v0.66.0"
# renovate: datasource=github-releases depName=fluxcd/flux2
FLUX2_SCHEMA_VERSION="v2.10.2"
# Pinned Datree CRDs-catalog commit SHA for third-party CRD OpenAPI validation
CRD_CATALOG_SHA="30883252474b5f2f5eba6a187d7bdc40da0678da"
CRD_CATALOG_SCHEMA="https://raw.githubusercontent.com/datreeio/CRDs-catalog/${CRD_CATALOG_SHA}/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
KUBECONFORM_CACHE_DIR="${XDG_CACHE_HOME:-${HOME}/.cache}/kubeconform"
mkdir -p "${KUBECONFORM_CACHE_DIR}"

kubeconform_flags=("-skip=Secret")
kubeconform_config=(
  "-strict"
  "-ignore-missing-schemas"
  "-cache" "${KUBECONFORM_CACHE_DIR}"
  "-schema-location" "default"
  "-schema-location" "${SCHEMA_DIR}"
  "-schema-location" "${CRD_CATALOG_SCHEMA}"
  "-verbose"
)

# root directory to validate
root_dir="."

# directories to exclude from validation
exclude_dirs=("ansible")

# directories auto-detected as non-Kubernetes (terraform, helm charts)
declare -a auto_skip_dirs=()

# directories that are kustomize overlays
declare -a kustomize_dirs=()

usage() {
  echo "Usage: $0 [-d <dir>] [-e <dir>]... [-h]"
  echo ""
  echo "Validate Flux custom resources and kustomize overlays using kubeconform."
  echo ""
  echo "Options:"
  echo "  -d, --dir <dir>      Root directory to validate (default: current directory)"
  echo "  -e, --exclude <dir>  Directory to exclude from validation (can be repeated)"
  echo "  -h, --help           Show this help message"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -d|--dir)
        if [[ -z "${2:-}" ]]; then
          echo "ERROR - --dir requires a directory argument" >&2
          exit 1
        fi
        root_dir="${2%/}"
        shift 2
        ;;
      -e|--exclude)
        if [[ -z "${2:-}" ]]; then
          echo "ERROR - --exclude requires a directory argument" >&2
          exit 1
        fi
        exclude_dirs+=("./${2#./}")
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        echo "ERROR - Unknown argument: $1" >&2
        usage >&2
        exit 1
        ;;
    esac
  done
}

check_prerequisites() {
  local missing=0
  for cmd in yq kustomize kubeconform curl; do
    if ! command -v "$cmd" &> /dev/null; then
      echo "ERROR - $cmd is not installed" >&2
      missing=1
    fi
  done
  if [[ $missing -ne 0 ]]; then
    exit 1
  fi
}

download_schemas() {
  echo "INFO - Downloading Flux OpenAPI schemas"
  mkdir -p "${SCHEMA_DIR}/master-standalone-strict"
  local op_ver="${FLUX_OPERATOR_SCHEMA_VERSION#v}"
  local f2_ver="${FLUX2_SCHEMA_VERSION#v}"
  local op_sha f2_sha

  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 \
    "https://github.com/controlplaneio-fluxcd/flux-operator/releases/download/${FLUX_OPERATOR_SCHEMA_VERSION}/flux-operator_${op_ver}_checksums.txt" \
    -o "${SCHEMA_DIR}/flux-operator.checksums.txt"
  op_sha="$(awk '$2 == "crd-schemas.tar.gz" {print $1}' "${SCHEMA_DIR}/flux-operator.checksums.txt")"
  test -n "${op_sha}"
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 \
    "https://github.com/controlplaneio-fluxcd/flux-operator/releases/download/${FLUX_OPERATOR_SCHEMA_VERSION}/crd-schemas.tar.gz" \
    -o "${SCHEMA_DIR}/flux-operator.tar.gz"
  echo "${op_sha}  ${SCHEMA_DIR}/flux-operator.tar.gz" | sha256sum -c -
  tar zxf "${SCHEMA_DIR}/flux-operator.tar.gz" -C "${SCHEMA_DIR}/master-standalone-strict"

  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 \
    "https://github.com/fluxcd/flux2/releases/download/${FLUX2_SCHEMA_VERSION}/flux_${f2_ver}_checksums.txt" \
    -o "${SCHEMA_DIR}/flux2.checksums.txt"
  f2_sha="$(awk '$2 == "crd-schemas.tar.gz" {print $1}' "${SCHEMA_DIR}/flux2.checksums.txt")"
  test -n "${f2_sha}"
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 \
    "https://github.com/fluxcd/flux2/releases/download/${FLUX2_SCHEMA_VERSION}/crd-schemas.tar.gz" \
    -o "${SCHEMA_DIR}/flux2.tar.gz"
  echo "${f2_sha}  ${SCHEMA_DIR}/flux2.tar.gz" | sha256sum -c -
  tar zxf "${SCHEMA_DIR}/flux2.tar.gz" -C "${SCHEMA_DIR}/master-standalone-strict"
}

# Normalize a path by stripping leading "./" for consistent comparisons
normalize_path() {
  local p="${1#./}"
  echo "${p%/}"
}

# Check if a path is under a user-excluded, auto-skipped, or kustomize directory
is_excluded_dir() {
  local path
  path="$(normalize_path "$1")"
  for dir in "${exclude_dirs[@]}"; do
    local d
    d="$(normalize_path "$dir")"
    if [[ "$path" == "$d"/* || "$path" == "$d" ]]; then
      return 0
    fi
  done
  for dir in "${auto_skip_dirs[@]}"; do
    local d
    d="$(normalize_path "$dir")"
    if [[ "$path" == "$d"/* || "$path" == "$d" ]]; then
      return 0
    fi
  done
  for dir in "${kustomize_dirs[@]}"; do
    local d
    d="$(normalize_path "$dir")"
    if [[ "$path" == "$d"/* || "$path" == "$d" ]]; then
      return 0
    fi
  done
  return 1
}

# Check if a path is under a user-excluded or auto-skipped directory (but not kustomize dirs)
is_non_kustomize_excluded_dir() {
  local path
  path="$(normalize_path "$1")"
  for dir in "${exclude_dirs[@]}" "${auto_skip_dirs[@]}"; do
    local d
    d="$(normalize_path "$dir")"
    if [[ "$path" == "$d"/* || "$path" == "$d" ]]; then
      return 0
    fi
  done
  return 1
}

# Detect directories containing Terraform files, Helm charts, or kustomize overlays
detect_excluded_dirs() {
  while IFS= read -r -d $'\0' file; do
    auto_skip_dirs+=("$(dirname "$file")")
  done < <(find "$root_dir" -path '*/.*' -prune -o -type f \( -name '*.tf' -o -name 'Chart.yaml' \) -print0)

  while IFS= read -r -d $'\0' file; do
    kustomize_dirs+=("$(dirname "$file")")
  done < <(find "$root_dir" -path '*/.*' -prune -o -type f -name "$kustomize_config" -print0)
}

validate_yaml_syntax() {
  echo "INFO - Validating YAML syntax"
  while IFS= read -r -d $'\0' file; do
    dir="$(dirname "$file")"
    if is_excluded_dir "$dir"; then
      continue
    fi
    yq e 'true' "$file" > /dev/null
  done < <(find "$root_dir" -path '*/.*' -prune -o -type f -name '*.yaml' -print0)
}

validate_kubernetes_manifests() {
  echo "INFO - Validating Kubernetes manifests"
  while IFS= read -r -d $'\0' file; do
    dir="$(dirname "$file")"
    if is_excluded_dir "$dir"; then
      continue
    fi
    kubeconform "${kubeconform_flags[@]}" "${kubeconform_config[@]}" "${file}"
  done < <(find "$root_dir" -path '*/.*' -prune -o -type f -name '*.yaml' -print0)
}

validate_kustomize_overlays() {
  while IFS= read -r -d $'\0' file; do
    dir="$(dirname "$file")"
    if is_non_kustomize_excluded_dir "$dir"; then
      continue
    fi
    echo "INFO - Validating kustomize overlay ${file/%$kustomize_config}"
    kustomize build "${file/%$kustomize_config}" "${kustomize_flags[@]}" | \
      kubeconform "${kubeconform_flags[@]}" "${kubeconform_config[@]}"
    if [[ ${PIPESTATUS[0]} != 0 || ${PIPESTATUS[1]} != 0 ]]; then
      exit 1
    fi
  done < <(find "$root_dir" -path '*/.*' -prune -o -type f -name "$kustomize_config" -print0)
}

validate_foundation_waves() {
  echo "INFO - Checking foundation waves for forbidden CustomResources"
  local dir bad
  for dir in infrastructure/sources infrastructure/network infrastructure/storage infrastructure/controllers; do
    [[ -d "${root_dir}/${dir}" ]] || continue
    bad="$(kustomize build "${root_dir}/${dir}" "${kustomize_flags[@]}" \
      | yq -N 'select(.apiVersion != "v1" and .apiVersion != "apps/v1" and .apiVersion != "batch/v1" and .apiVersion != "policy/v1" and .apiVersion != "rbac.authorization.k8s.io/v1" and .apiVersion != "networking.k8s.io/v1" and .apiVersion != "storage.k8s.io/v1" and (.apiVersion | test("^.*\\.fluxcd\\.io/") | not)) | .apiVersion + "/" + .kind + "/" + .metadata.name')"
    if [[ -n "${bad}" ]]; then
      echo "ERROR - Forbidden CustomResource(s) in foundation wave ${dir} (move to gateway, observability, platform, or configs):" >&2
      echo "${bad}" >&2
      exit 1
    fi
  done

  echo "INFO - Checking no wave mixes plugin-barman-cloud HelmRelease with ObjectStore CRs"
  for dir in infrastructure/storage infrastructure/gateway infrastructure/observability infrastructure/platform infrastructure/configs; do
    [[ -d "${root_dir}/${dir}" ]] || continue
    local rendered has_plugin has_store
    rendered="$(kustomize build "${root_dir}/${dir}" "${kustomize_flags[@]}")"
    has_plugin="$(printf '%s\n' "${rendered}" | yq -N 'select(.kind == "HelmRelease" and .metadata.name == "plugin-barman-cloud") | .metadata.name')"
    has_store="$(printf '%s\n' "${rendered}" | yq -N 'select(.apiVersion == "barmancloud.cnpg.io/v1" and .kind == "ObjectStore") | .metadata.name')"
    if [[ -n "${has_plugin}" && -n "${has_store}" ]]; then
      echo "ERROR - Wave ${dir} mixes HelmRelease/plugin-barman-cloud with ObjectStore CR(s) (cold-bootstrap CRD deadlock):" >&2
      echo "${has_store}" >&2
      exit 1
    fi
  done
}

validate_configs_no_releases() {
  echo "INFO - Checking infrastructure/configs for forbidden workload/release resources"
  [[ -d "${root_dir}/infrastructure/configs" ]] || return 0
  local bad
  bad="$(kustomize build "${root_dir}/infrastructure/configs" "${kustomize_flags[@]}" \
    | yq -N 'select(.kind == "HelmRelease" or .kind == "Deployment" or .kind == "StatefulSet" or .kind == "DaemonSet" or (.apiVersion == "postgresql.cnpg.io/v1" and .kind == "Cluster")) | .apiVersion + "/" + .kind + "/" + .metadata.name')"
  if [[ -n "${bad}" ]]; then
    echo "ERROR - Forbidden release/workload resource(s) in infrastructure/configs (infra-configs must hold configurations only):" >&2
    echo "${bad}" >&2
    exit 1
  fi
}

validate_runbook_urls() {
  echo "INFO - Checking PrometheusRule runbook_url references, alert parity, and runbook hygiene"
  local alert_dir="${root_dir}/infrastructure/configs/kube-prometheus-stack"
  local runbooks_dir="${root_dir}/runbooks"
  local url_prefix="https://github.com/marcinjurczak/homelab/blob/main/"
  local failed=0

  if [[ -d "${alert_dir}" ]]; then
    local alert_name url rel_path
    while IFS='|' read -r alert_name url; do
      [[ -n "${alert_name}" ]] || continue
      if [[ -z "${url}" ]]; then
        echo "ERROR - Alert ${alert_name} is missing annotations.runbook_url" >&2
        failed=1
        continue
      fi
      if [[ "${url}" != "${url_prefix}runbooks/"* ]]; then
        echo "ERROR - Alert ${alert_name} has unexpected runbook_url (must point under ${url_prefix}runbooks/): ${url}" >&2
        failed=1
        continue
      fi
      rel_path="${url#"${url_prefix}"}"
      if [[ ! -f "${root_dir}/${rel_path}" ]]; then
        echo "ERROR - Missing runbook file referenced by alert ${alert_name}: ${rel_path}" >&2
        failed=1
        continue
      fi
      if ! grep -Fq "${alert_name}" "${root_dir}/${rel_path}"; then
        echo "ERROR - Alert ${alert_name} is not documented in its target runbook ${rel_path}" >&2
        failed=1
      fi
    done < <(yq -N 'select(.kind == "PrometheusRule") | .spec.groups[].rules[] | select(.alert != null) | .alert + "|" + (.annotations.runbook_url // "")' "${alert_dir}"/*.yaml)
  fi

  if [[ -d "${runbooks_dir}" ]]; then
    local readme="${runbooks_dir}/README.md"
    if [[ ! -f "${readme}" ]]; then
      echo "ERROR - Missing runbooks index: runbooks/README.md" >&2
      failed=1
    fi
    local file base
    for file in "${runbooks_dir}"/*.md; do
      [[ -f "${file}" ]] || continue
      base="$(basename "${file}")"
      [[ "${base}" == "README.md" ]] && continue
      if [[ -f "${readme}" ]] && ! grep -Fq "${base}" "${readme}"; then
        echo "ERROR - Runbook runbooks/${base} is not linked in runbooks/README.md" >&2
        failed=1
      fi
      if ! grep -Eq '^\*\*Last verified\*\*: [0-9]{4}-[0-9]{2}-[0-9]{2}' "${file}"; then
        echo "ERROR - Runbook runbooks/${base} is missing '**Last verified**: YYYY-MM-DD' header" >&2
        failed=1
      fi
    done
  fi

  if [[ ${failed} -ne 0 ]]; then
    exit 1
  fi
}

validate_grafana_dashboards() {
  echo "INFO - Checking Grafana dashboard ConfigMaps, Flux annotations, and embedded JSON"
  local dash_dir="${root_dir}/infrastructure/configs/kube-prometheus-stack/dashboards"
  [[ -d "${dash_dir}" ]] || return 0

  local kustomization="${dash_dir}/kustomization.yaml"
  local failed=0
  local seen_cm_names="|"
  local seen_uids="|"
  local seen_titles="|"
  local file base cm_name ns lbl_dash lbl_watch ann_sub key raw_json
  local api_ver uid title schema_ver ds_vars bad_ds bad_refs orphan_els

  for file in "${dash_dir}"/*-dashboard.yaml; do
    [[ -f "${file}" ]] || continue
    base="$(basename "${file}")"

    if [[ -f "${kustomization}" ]] && ! yq -e ".resources[] | select(. == \"${base}\")" "${kustomization}" > /dev/null 2>&1; then
      echo "ERROR - Dashboard ${base} is not referenced in dashboards/kustomization.yaml" >&2
      failed=1
    fi

    cm_name="$(yq -r '.metadata.name // ""' "${file}")"
    ns="$(yq -r '.metadata.namespace // ""' "${file}")"
    lbl_dash="$(yq -r '.metadata.labels.grafana_dashboard // ""' "${file}")"
    lbl_watch="$(yq -r '.metadata.labels["reconcile.fluxcd.io/watch"] // ""' "${file}")"
    ann_sub="$(yq -r '.metadata.annotations["kustomize.toolkit.fluxcd.io/substitute"] // ""' "${file}")"

    if [[ -z "${cm_name}" ]]; then
      echo "ERROR - Dashboard ${base} is missing metadata.name" >&2
      failed=1
    elif [[ "${seen_cm_names}" == *"|${cm_name}|"* ]]; then
      echo "ERROR - Duplicate dashboard ConfigMap metadata.name: ${cm_name} (${base})" >&2
      failed=1
    else
      seen_cm_names="${seen_cm_names}${cm_name}|"
    fi

    if [[ "${ns}" != "monitoring" ]]; then
      echo "ERROR - Dashboard ${base} must be in namespace monitoring (got '${ns}')" >&2
      failed=1
    fi
    if [[ "${lbl_dash}" != "1" ]]; then
      echo "ERROR - Dashboard ${base} is missing label grafana_dashboard: \"1\"" >&2
      failed=1
    fi
    if [[ "${lbl_watch}" != "Enabled" ]]; then
      echo "ERROR - Dashboard ${base} is missing label reconcile.fluxcd.io/watch: Enabled" >&2
      failed=1
    fi
    if [[ "${ann_sub}" != "disabled" ]]; then
      echo "ERROR - Dashboard ${base} is missing annotation kustomize.toolkit.fluxcd.io/substitute: disabled" >&2
      failed=1
    fi

    local key_count=0
    while IFS= read -r key; do
      [[ -n "${key}" ]] || continue
      key_count=$((key_count + 1))
      raw_json="$(yq -r ".data[\"${key}\"] // \"\"" "${file}")"
      if ! printf '%s' "${raw_json}" | yq -p=json -e 'type == "!!map"' > /dev/null 2>&1; then
        echo "ERROR - Dashboard ${base} data[${key}] is not valid JSON" >&2
        failed=1
        continue
      fi

      api_ver="$(printf '%s' "${raw_json}" | yq -p=json -r '.apiVersion // ""')"
      if [[ "${api_ver}" == "dashboard.grafana.app/v2" ]]; then
        uid="$(printf '%s' "${raw_json}" | yq -p=json -r '.metadata.name // ""')"
        title="$(printf '%s' "${raw_json}" | yq -p=json -r '.spec.title // ""')"

        # Check every layout ElementReference exists in spec.elements
        # shellcheck disable=SC2016
        bad_refs="$(printf '%s' "${raw_json}" | yq -p=json -r '
          (.spec.elements | keys) as $els |
          [.. | select(tag == "!!map" and .kind == "ElementReference") | .name] |
          .[] | select(. as $n | ($els | any_c(. == $n)) | not)
        ')"
        if [[ -n "${bad_refs}" ]]; then
          echo "ERROR - Dashboard ${base} layout references missing element(s): ${bad_refs}" >&2
          failed=1
        fi

        # Check every element in spec.elements is placed in spec.layout
        # shellcheck disable=SC2016
        orphan_els="$(printf '%s' "${raw_json}" | yq -p=json -r '
          [.. | select(tag == "!!map" and .kind == "ElementReference") | .name] as $refs |
          (.spec.elements | keys)[] | select(. as $e | ($refs | any_c(. == $e)) | not)
        ')"
        if [[ -n "${orphan_els}" ]]; then
          echo "ERROR - Dashboard ${base} has unreferenced element(s) not in layout: ${orphan_els}" >&2
          failed=1
        fi

        # Check datasource variable consistency: if a prometheus DatasourceVariable exists,
        # panel queries and query variables must not hardcode datasource.name == "prometheus".
        ds_vars="$(printf '%s' "${raw_json}" | yq -p=json -r '
          [.spec.variables[]? | select(.kind == "DatasourceVariable" and .spec.pluginId == "prometheus") | .spec.name] | length
        ')"
        if [[ "${ds_vars}" -gt 0 ]]; then
          bad_ds="$(printf '%s' "${raw_json}" | yq -p=json -r '
            [.. | select(tag == "!!map" and .group == "prometheus" and .datasource.name == "prometheus")] | length
          ')"
          if [[ "${bad_ds}" -gt 0 ]]; then
            echo "ERROR - Dashboard ${base} defines a Prometheus DatasourceVariable but ${bad_ds} query/variable(s) hardcode datasource.name=\"prometheus\"" >&2
            failed=1
          fi
        fi
      else
        schema_ver="$(printf '%s' "${raw_json}" | yq -p=json -r '.schemaVersion // ""')"
        uid="$(printf '%s' "${raw_json}" | yq -p=json -r '.uid // ""')"
        title="$(printf '%s' "${raw_json}" | yq -p=json -r '.title // ""')"
        if [[ ! "${schema_ver}" =~ ^[0-9]+$ ]]; then
          echo "ERROR - Dashboard ${base} data[${key}] has unsupported schema (missing apiVersion dashboard.grafana.app/v2 or numeric schemaVersion)" >&2
          failed=1
        fi
      fi

      if [[ -z "${uid}" ]]; then
        echo "ERROR - Dashboard ${base} data[${key}] is missing dashboard UID (metadata.name / uid)" >&2
        failed=1
      elif [[ "${seen_uids}" == *"|${uid}|"* ]]; then
        echo "ERROR - Duplicate dashboard UID '${uid}' found in ${base}" >&2
        failed=1
      else
        seen_uids="${seen_uids}${uid}|"
      fi

      if [[ -z "${title}" ]]; then
        echo "ERROR - Dashboard ${base} data[${key}] is missing dashboard title" >&2
        failed=1
      elif [[ "${seen_titles}" == *"|${title}|"* ]]; then
        echo "ERROR - Duplicate dashboard title '${title}' found in ${base}" >&2
        failed=1
      else
        seen_titles="${seen_titles}${title}|"
      fi
    done < <(yq -r '.data | keys | .[]' "${file}")

    if [[ "${key_count}" -eq 0 ]]; then
      echo "ERROR - Dashboard ${base} has no entries in data" >&2
      failed=1
    fi
  done

  if [[ ${failed} -ne 0 ]]; then
    exit 1
  fi
}

check_flux_schema_parity() {
  local oci_ver inst_ver
  oci_ver="$(yq -r 'select(.metadata.name == "flux-operator") | .spec.ref.tag' "${root_dir}/infrastructure/sources/oci-repositories.yaml")"
  inst_ver="$(yq -r '.spec.distribution.version' "${root_dir}/clusters/homelab/flux-system/flux-instance.yaml")"
  if [[ -n "${oci_ver}" && "${FLUX_OPERATOR_SCHEMA_VERSION#v}" != "${oci_ver#v}" ]]; then
    echo "WARN - FLUX_OPERATOR_SCHEMA_VERSION (${FLUX_OPERATOR_SCHEMA_VERSION}) != oci-repositories.yaml (${oci_ver})" >&2
  fi
  if [[ -n "${inst_ver}" && "${FLUX2_SCHEMA_VERSION#v}" != "${inst_ver#v}" ]]; then
    echo "WARN - FLUX2_SCHEMA_VERSION (${FLUX2_SCHEMA_VERSION}) != flux-instance.yaml (${inst_ver})" >&2
  fi
}

# Main
parse_args "$@"
check_prerequisites
check_flux_schema_parity
download_schemas
detect_excluded_dirs
validate_yaml_syntax
validate_kubernetes_manifests
validate_kustomize_overlays
validate_foundation_waves
validate_configs_no_releases
validate_runbook_urls
validate_grafana_dashboards
echo "INFO - All validations passed"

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
FLUX_OPERATOR_SCHEMA_VERSION="v0.65.0"
# renovate: datasource=github-releases depName=fluxcd/flux2
FLUX2_SCHEMA_VERSION="v2.10.2"

kubeconform_flags=("-skip=Secret")
kubeconform_config=("-strict" "-ignore-missing-schemas" "-schema-location" "default" "-schema-location" "${SCHEMA_DIR}" "-verbose")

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
      | yq -N 'select(.apiVersion != "v1" and .apiVersion != "apps/v1" and .apiVersion != "batch/v1" and .apiVersion != "policy/v1" and .apiVersion != "rbac.authorization.k8s.io/v1" and .apiVersion != "networking.k8s.io/v1" and (.apiVersion | test("^.*\\.fluxcd\\.io/") | not)) | .apiVersion + "/" + .kind + "/" + .metadata.name')"
    if [[ -n "${bad}" ]]; then
      echo "ERROR - Forbidden CustomResource(s) in foundation wave ${dir} (move to gateway, observability, platform, or configs):" >&2
      echo "${bad}" >&2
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

# Main
parse_args "$@"
check_prerequisites
download_schemas
detect_excluded_dirs
validate_yaml_syntax
validate_kubernetes_manifests
validate_kustomize_overlays
validate_foundation_waves
validate_configs_no_releases
validate_runbook_urls
echo "INFO - All validations passed"

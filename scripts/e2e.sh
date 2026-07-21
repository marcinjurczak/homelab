#!/usr/bin/env bash
# local-e2e.sh
#
# Reproduces .github/workflows/e2e.yaml locally so you can debug FluxCD
# reconciliation without waiting on CI. Run subcommands individually while
# iterating; `full` runs the whole thing once.
#
# Usage:
#   ./local-e2e.sh full            # do everything from scratch
#   ./local-e2e.sh resync          # re-copy+patch repo, recommit, reconcile
#   ./local-e2e.sh watch           # tail flux status
#   ./local-e2e.sh debug           # dump logs like the CI "Debug failure" step
#   ./local-e2e.sh clean           # tear down kind cluster + scratch dir

set -euo pipefail

if [ -f .env ]; then
  set -a
  # shellcheck disable=SC1091
  source .env
  set +a
fi

### ---- Config: adjust these for your setup -------------------------------
CLUSTER_NAME="flux"
REPO_SRC="$(pwd)"                       # path to your actual gitops repo checkout
WORKDIR="/tmp/flux-e2e"                 # scratch copy that gets sed-patched
KIND_CONFIG="${REPO_SRC}/.github/kind/e2e.yaml"
NODE_IMAGE="kindest/node:v1.33.4"
BRANCH="local-e2e"
SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"
FLUX_KUSTOMIZATION_PATH="./clusters/homelab"
# Needs repo scope (classic) or Contents:read/write (fine-grained). Not stored anywhere.
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
### -------------------------------------------------------------------------

need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing dependency: $1"; exit 1; }; }

check_deps() {
  need kind
  need flux
  need kubectl
  need git
  need rsync
  need yq
  if [ -z "${GITHUB_TOKEN}" ]; then
    echo "GITHUB_TOKEN is not set. Export a token with repo/contents write access before running."
    exit 1
  fi
}

origin_html_url() {
  # Derive https://github.com/owner/repo from whatever remote URL format is set
  git -C "${REPO_SRC}" remote get-url origin \
    | sed -E 's#git@github.com:#https://github.com/#; s#\.git$##'
}

github_actor() {
  git -C "${REPO_SRC}" config user.name 2>/dev/null || echo "local-e2e"
}

sync_and_patch_repo() {
  echo "==> Syncing ${REPO_SRC} -> ${WORKDIR}"
  mkdir -p "${WORKDIR}"
  rsync -a --delete --exclude='.git' "${REPO_SRC}/" "${WORKDIR}/"

  cd "${WORKDIR}"
  if [ ! -d .git ]; then
    git init -q
    git config user.email "local-e2e@local"
    git config user.name "local-e2e"
  fi
  git checkout -q -B "${BRANCH}"

  echo "==> Applying same patches as CI"
  # Global Storage Fix
  find . -type f -name "*.yaml" -exec sed -i 's/storageClassName: nfs-client/storageClassName: standard/g' {} +
  find . -type f -name "*.yaml" -exec sed -i 's/storageClassName: longhorn/storageClassName: standard/g' {} +

  # Homelab IP & LoadBalancer bypass
  find . -type f -name "*.yaml" -exec sed -i 's/type: LoadBalancer/type: ClusterIP/g' {} +
  find . -type f -name "*.yaml" -exec sed -i '/loadBalancerIP:/d' {} +

  # Remove components not tested in e2e
  find . -name "kustomization.yaml" -exec sed -i '/arc-systems/d' {} +
  find . -name "kustomization.yaml" -exec sed -i '/authentik/d' {} +
  find . -name "kustomization.yaml" -exec sed -i '/cert-manager/d' {} +
  find . -name "kustomization.yaml" -exec sed -i '/longhorn/d' {} +
  find . -name "kustomization.yaml" -exec sed -i '/nfs-subdir-external-provisioner/d' {} +
  find . -name "kustomization.yaml" -exec sed -i '/notifications/d' {} +
  find . -name "kustomization.yaml" -exec sed -i '/tailscale/d' {} +

  # Remove apps from artifacts.yaml so Flux doesn't try to reconcile them
  rm -rf "${WORKDIR}/clusters/homelab/apps.yaml"
  find . -name "artifacts.yaml" -exec yq -i 'del(.spec.artifacts[] | select(.name == "apps"))' {} +

  git add -A
  git commit -q -m "local-e2e sync $(date -u +%FT%TZ)" --allow-empty
  echo "==> Patched working tree committed on branch ${BRANCH}"

  echo "==> Pushing ${BRANCH} to origin (scratch branch, force-pushed each sync)"
  git remote remove origin 2>/dev/null || true
  git remote add origin "$(origin_html_url).git"
  local push_url
  push_url="$(origin_html_url | sed -E "s#https://#https://oauth2:${GITHUB_TOKEN}@#").git"
  git -c credential.helper= push --force "${push_url}" "${BRANCH}:${BRANCH}"
}

create_cluster() {
  echo "==> Creating kind cluster '${CLUSTER_NAME}'"
  if kind get clusters | grep -qx "${CLUSTER_NAME}"; then
    echo "    cluster already exists, skipping create"
    return
  fi
  if [ -f "${KIND_CONFIG}" ]; then
    kind create cluster --name "${CLUSTER_NAME}" --config "${KIND_CONFIG}" --image "${NODE_IMAGE}"
  else
    echo "    WARNING: ${KIND_CONFIG} not found, creating a plain single-node cluster instead."
    kind create cluster --name "${CLUSTER_NAME}" --image "${NODE_IMAGE}"
  fi
}

install_flux() {
  echo "==> Installing Flux (with source-watcher)"
  flux install --components-extra source-watcher
}

create_sops_secret() {
  if [ ! -f "${SOPS_AGE_KEY_FILE}" ]; then
    echo "==> No age key at ${SOPS_AGE_KEY_FILE}, skipping sops-age secret (set SOPS_AGE_KEY_FILE env if needed)"
    return
  fi
  echo "==> Creating sops-age secret from ${SOPS_AGE_KEY_FILE}"
  kubectl -n flux-system create secret generic sops-age \
    --from-file=age.agekey="${SOPS_AGE_KEY_FILE}" \
    --dry-run=client -o yaml | kubectl apply -f -
}

create_flux_sources() {
  local html_url
  html_url="$(origin_html_url)"

  echo "==> Creating flux-system GitRepository -> ${html_url} (branch ${BRANCH})"
  flux create source git flux-system \
    --url="${html_url}" \
    --branch="${BRANCH}" \
    --username="$(github_actor)" \
    --password="${GITHUB_TOKEN}" \
    --ignore-paths="clusters/**/flux-system/"

  echo "==> Creating flux-system Kustomization -> ${FLUX_KUSTOMIZATION_PATH}"
  flux create kustomization flux-system \
    --source=flux-system \
    --path="${FLUX_KUSTOMIZATION_PATH}"
}

wait_for_ready() {
  for ks in infra-controllers infra-configs; do
    echo "==> Waiting on kustomization/${ks}"
    kubectl -n flux-system wait "kustomization/${ks}" \
      --for=condition=ready --timeout=10m || true
  done
  flux tree ks flux-system || true
}

resync() {
  sync_and_patch_repo
  echo "==> Telling Flux to reconcile from the new commit"
  flux reconcile source git flux-system --with-source
  flux get all -A
}

watch_status() {
  watch -n 2 'flux get all -A'
}

debug_dump() {
  kubectl -n flux-system get all
  kubectl -n flux-system logs deploy/source-controller --tail=200 || true
  kubectl -n flux-system logs deploy/kustomize-controller --tail=200 || true
  kubectl -n flux-system logs deploy/helm-controller --tail=200 || true
  flux get all --all-namespaces
}

clean() {
  kind delete cluster --name "${CLUSTER_NAME}" || true
  rm -rf "${WORKDIR}"
}

case "${1:-}" in
  full)
    check_deps
    sync_and_patch_repo
    create_cluster
    install_flux
    create_sops_secret
    create_flux_sources
    wait_for_ready
    ;;
  resync) resync ;;
  watch) watch_status ;;
  debug) debug_dump ;;
  clean) clean ;;
  *)
    echo "Usage: $0 {full|resync|watch|debug|clean}"
    exit 1
    ;;
esac

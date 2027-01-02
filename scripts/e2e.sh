#!/usr/bin/env bash
# scripts/e2e.sh
#
# Reproduces .github/workflows/e2e.yaml locally using Kind + a local OCI
# registry so you can debug FluxCD reconciliation without pushing branches or
# waiting on CI. Run subcommands individually while iterating; `full` runs the
# whole thing once.
#
# Usage:
#   ./scripts/e2e.sh full            # do everything from scratch
#   ./scripts/e2e.sh resync          # re-copy+patch repo, push OCI, reconcile
#   ./scripts/e2e.sh smoke           # run in-cluster smoke tests
#   ./scripts/e2e.sh watch           # tail flux status
#   ./scripts/e2e.sh debug           # dump logs like the CI "Debug failure" step
#   ./scripts/e2e.sh clean           # tear down kind cluster, registry + scratch dir

set -euo pipefail

if [ -z "${SOPS_AGE_KEY_FILE:-}" ] && [ -f .env ]; then
  env_age_key="$(grep -E '^[[:space:]]*SOPS_AGE_KEY_FILE=' .env | tail -n 1 | cut -d= -f2- | tr -d "\"' \r")"
  if [ -n "${env_age_key}" ]; then
    SOPS_AGE_KEY_FILE="${env_age_key/#\~/${HOME}}"
  fi
fi

### ---- Config: adjust these for your setup -------------------------------
CLUSTER_NAME="flux"
KUBE_CONTEXT="kind-${CLUSTER_NAME}"
kctl() { kubectl --context "${KUBE_CONTEXT}" "$@"; }
flx() { flux --context "${KUBE_CONTEXT}" "$@"; }
hlm() { helm --kube-context "${KUBE_CONTEXT}" "$@"; }

assert_kind_context() {
  if ! kubectl config get-contexts -o name | grep -qx "${KUBE_CONTEXT}"; then
    echo "ERROR: Kind context '${KUBE_CONTEXT}' not found. Run '$0 full' first." >&2
    exit 1
  fi
}
REGISTRY_NAME="kind-registry"
# renovate: datasource=docker depName=registry
REGISTRY_IMAGE="registry:3.1.5@sha256:b16f50434f3fc0f545c4b340b166b0d80f229c027859729bff1407396d006586"
REGISTRY_PORT="5000"
REPO_SRC="$(pwd)"
WORKDIR="/tmp/flux-e2e"
KIND_CONFIG="${REPO_SRC}/.github/kind/e2e.yaml"
# renovate: datasource=docker depName=kindest/node
NODE_IMAGE="kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5"
# renovate: datasource=docker depName=busybox
SMOKE_IMAGE="busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5"
# Default to ephemeral SOPS Age key + synthetic dummy secrets matching CI.
# Set E2E_USE_REAL_SOPS=1 only if you explicitly want to test with your local SOPS key.
E2E_USE_REAL_SOPS="${E2E_USE_REAL_SOPS:-0}"
E2E_AGE_PUBKEY_FILE="${WORKDIR}/.e2e-age.pub"
if [ -z "${SOPS_AGE_KEY_FILE:-}" ]; then
  if [ -n "${XDG_CONFIG_HOME:-}" ] && [ -f "${XDG_CONFIG_HOME}/sops/age/keys.txt" ]; then
    SOPS_AGE_KEY_FILE="${XDG_CONFIG_HOME}/sops/age/keys.txt"
  elif [ -f "${HOME}/.config/sops/age/keys.txt" ]; then
    SOPS_AGE_KEY_FILE="${HOME}/.config/sops/age/keys.txt"
  elif [ -f "${HOME}/Library/Application Support/sops/age/keys.txt" ]; then
    SOPS_AGE_KEY_FILE="${HOME}/Library/Application Support/sops/age/keys.txt"
  else
    SOPS_AGE_KEY_FILE="${HOME}/.config/sops/age/keys.txt"
  fi
fi
FLUX_KUSTOMIZATION_PATH="./clusters/homelab"
### -------------------------------------------------------------------------

need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing dependency: $1"; exit 1; }; }

sed_inplace() {
  if sed --version >/dev/null 2>&1; then
    sed -i "$@"
  else
    sed -i '' "$@"
  fi
}

check_deps() {
  need kind
  need flux
  need kubectl
  need helm
  need docker
  need git
  need rsync
  need yq
  need curl
  if [ "${E2E_USE_REAL_SOPS}" != "1" ]; then
    need age-keygen
    need sops
  fi
}

origin_html_url() {
  git -C "${REPO_SRC}" remote get-url origin \
    | sed -E 's#git@github.com:#https://github.com/#; s#\.git$##'
}

registry_ip() {
  docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' "${REGISTRY_NAME}"
}

sync_and_patch_repo() {
  echo "==> Syncing ${REPO_SRC} -> ${WORKDIR}"
  umask 077
  mkdir -p "${WORKDIR}"
  chmod 700 "${WORKDIR}"
  rm -rf "${WORKDIR:?}"/*
  local dir
  for dir in clusters infrastructure apps; do
    if [ -d "${REPO_SRC}/${dir}" ]; then
      rsync -a --delete --exclude='*.key' --exclude='*.agekey' --exclude='*.env' \
        "${REPO_SRC}/${dir}/" "${WORKDIR}/${dir}/"
    fi
  done
  cp "${REPO_SRC}/.sourceignore" "${WORKDIR}/.sourceignore"

  cd "${WORKDIR}" || return 1

  echo "==> Applying same patches as CI"
  yq -i 'del(.resources[] | select(. == "apps.yaml"))' clusters/homelab/kustomization.yaml
  rm -f clusters/homelab/apps.yaml || true
  yq -i '
    del(.spec.artifacts[] | select(.name == "apps")) |
    (.spec.sources[] | select(.name == "flux-system") | .kind) = "OCIRepository"
  ' clusters/homelab/artifacts.yaml

  local f
  while IFS= read -r -d '' f; do
    sed_inplace 's/storageClassName: .*/storageClassName: standard/g' "${f}"
    sed_inplace 's/type: LoadBalancer/type: ClusterIP/g' "${f}"
    sed_inplace '/loadBalancerIP:/d' "${f}"
  done < <(find infrastructure -type f -name "*.yaml" -print0)

  yq -i '.spec.values.storageclass.name = "standard"' \
    infrastructure/observability/logging/rustfs/release.yaml

  yq -i '
    .spec.values.alertmanager.config.route.receiver = "null" |
    del(.spec.values.alertmanager.config.route.routes[] | select(.receiver == "discord-receiver")) |
    del(.spec.values.alertmanager.config.receivers[] | select(.name == "discord-receiver")) |
    del(.spec.values.alertmanager.alertmanagerSpec.secrets[] | select(. == "alertmanager-discord-webhook-secret"))
  ' infrastructure/observability/kube-prometheus-stack/release.yaml
  yq -i 'del(.resources[] | select(. == "alertmanager-secret.yaml"))' \
    infrastructure/observability/kube-prometheus-stack/kustomization.yaml
  rm -f infrastructure/observability/kube-prometheus-stack/alertmanager-secret.yaml
  # Keep ObjectStore CR to prove infra-storage-plugins CRD ordering in Kind E2E;
  # strip only ScheduledBackup (immediate: true) so dummy S3 creds never run real backups.
  yq -i 'select(.kind != "ScheduledBackup")' \
    infrastructure/observability/kube-prometheus-stack/postgres-backup.yaml
  yq -i 'del(.spec.plugins)' infrastructure/observability/kube-prometheus-stack/postgres.yaml

  yq -i '.resources = ["issuers/letsencrypt-staging.yaml", "certificates/staging/homelab-tls.yaml"]' \
    infrastructure/gateway/cert-manager/kustomization.yaml
  rm -f infrastructure/gateway/cert-manager/issuers/cf-token-secret.yaml
  yq -i '.spec = {"selfSigned": {}}' \
    infrastructure/gateway/cert-manager/issuers/letsencrypt-staging.yaml

  yq -i 'del(.spec.sync)' clusters/homelab/flux-system/flux-instance.yaml

  local components=(
    arc-runners
    arc-systems
    authentik
    cloudflared
    coredns
    kube-vip
    github-webhook
    longhorn
    nfs-subdir-external-provisioner
    notifications
    pgadmin
    tailscale
  )
  local comp
  for comp in "${components[@]}"; do
    while IFS= read -r -d '' f; do
      sed_inplace -E "/^[[:space:]]*- ${comp}[[:space:]]*$/d" "${f}"
    done < <(find . -name "kustomization.yaml" -print0)
  done

  if [ "${E2E_USE_REAL_SOPS}" != "1" ]; then
    if [ ! -f "${E2E_AGE_PUBKEY_FILE}" ]; then
      echo "ERROR: Ephemeral Age public key '${E2E_AGE_PUBKEY_FILE}' not found. Run '$0 full' first." >&2
      return 1
    fi
    local age_pubkey
    age_pubkey="$(cat "${E2E_AGE_PUBKEY_FILE}")"
    echo "==> Replacing retained secrets with synthetic values encrypted for ephemeral E2E Age key"
    yq -i '
      del(.sops, .data) |
      .stringData = {
        "LETSENCRYPT_EMAIL": "e2e@example.com",
        "CLOUDFLARE_EMAIL": "e2e@example.com",
        "CLUSTER_DOMAIN": "e2e.local",
        "BACKUP_S3_BUCKET": "e2e-homelab-backups"
      }
    ' infrastructure/bootstrap/cluster-vars.yaml
    yq -i '
      del(.sops, .data) |
      .stringData = {
        "admin-user": "e2e-admin",
        "admin-password": "e2e-dummy-password"
      }
    ' infrastructure/observability/kube-prometheus-stack/grafana-secret.yaml
    yq -i '
      del(.sops, .data) |
      .stringData = {
        "GRAFANA_AUTHENTIK_CLIENT_ID": "e2e-dummy-client-id",
        "GRAFANA_AUTHENTIK_CLIENT_SECRET": "e2e-dummy-client-secret",
        "GRAFANA_AUTHENTIK_BASE_URL": "https://auth.e2e.local"
      }
    ' infrastructure/observability/kube-prometheus-stack/grafana-authentik-secret.yaml
    yq -i '
      del(.sops, .data) |
      .stringData = {
        "RUSTFS_ACCESS_KEY": "e2e-dummy-access",
        "RUSTFS_SECRET_KEY": "e2e-dummy-secret"
      }
    ' infrastructure/observability/logging/rustfs/rustfs-secret.yaml
    yq -i '
      del(.sops, .data) |
      .stringData = {
        "GRAFANA_TOKEN": "e2e-dummy-grafana-token",
        "MCP_GRAFANA_SERVER_TOKEN": "e2e-dummy-mcp-token"
      }
    ' infrastructure/observability/grafana-mcp/grafana-mcp-secret.yaml
    yq -i '
      del(.sops, .data) |
      .stringData = {
        "token": "e2e-dummy-watchdog-token"
      }
    ' infrastructure/observability/kube-prometheus-stack/watchdog-secret.yaml
    yq -i '
      del(.sops, .data) |
      .stringData = {
        "token": "e2e-dummy-n8n-token"
      }
    ' infrastructure/observability/kube-prometheus-stack/alertmanager-n8n-secret.yaml
    # shellcheck disable=SC2016
    yq -i '
      del(.sops, .data) |
      .stringData = {
        "htpasswd": "admin:$2y$05$vmiurPmJvHylk78HHFWuruFFVePlit9rZWGA/FbZfTEmNRneGJtha",
        "oidc-credentials.json": "{\"clientid\":\"e2e-dummy-client-id\",\"clientsecret\":\"e2e-dummy-client-secret\"}"
      }
    ' infrastructure/platform/zot/zot-htpasswd-secret.yaml
    yq -i '
      del(.sops, .data) |
      .stringData = {
        "AWS_ACCESS_KEY_ID": "e2e-dummy-access",
        "AWS_SECRET_ACCESS_KEY": "e2e-dummy-secret",
        "AWS_DEFAULT_REGION": "eu-north-1"
      }
    ' infrastructure/storage-plugins/cnpg-barman-cloud/cnpg-s3-backup-secret.yaml

    local secret_file
    for secret_file in \
      infrastructure/bootstrap/cluster-vars.yaml \
      infrastructure/observability/kube-prometheus-stack/grafana-secret.yaml \
      infrastructure/observability/kube-prometheus-stack/grafana-authentik-secret.yaml \
      infrastructure/observability/kube-prometheus-stack/watchdog-secret.yaml \
      infrastructure/observability/kube-prometheus-stack/alertmanager-n8n-secret.yaml \
      infrastructure/observability/logging/rustfs/rustfs-secret.yaml \
      infrastructure/observability/grafana-mcp/grafana-mcp-secret.yaml \
      infrastructure/storage-plugins/cnpg-barman-cloud/cnpg-s3-backup-secret.yaml \
      infrastructure/platform/zot/zot-htpasswd-secret.yaml; do
      sops --encrypt --age "${age_pubkey}" --encrypted-regex '^(data|stringData)$' --in-place "${secret_file}"
    done
  fi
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

ensure_registry() {
  echo "==> Ensuring local OCI registry '${REGISTRY_NAME}'"
  if [ "$(docker inspect -f '{{.State.Running}}' "${REGISTRY_NAME}" 2>/dev/null || true)" != "true" ]; then
    docker rm -f "${REGISTRY_NAME}" >/dev/null 2>&1 || true
    docker run -d \
      --name "${REGISTRY_NAME}" \
      --network kind \
      -p "127.0.0.1:${REGISTRY_PORT}:5000" \
      "${REGISTRY_IMAGE}" >/dev/null
  else
    docker network connect kind "${REGISTRY_NAME}" >/dev/null 2>&1 || true
  fi

  local i
  for ((i = 0; i < 30; i++)); do
    if curl -fsS "http://127.0.0.1:${REGISTRY_PORT}/v2/" >/dev/null; then
      return
    fi
    sleep 1
  done
  curl -fsS "http://127.0.0.1:${REGISTRY_PORT}/v2/" >/dev/null
}

push_artifact() {
  local source_url rev_branch rev_sha
  source_url="$(origin_html_url)"
  rev_branch="$(git -C "${REPO_SRC}" rev-parse --abbrev-ref HEAD)"
  rev_sha="$(git -C "${REPO_SRC}" rev-parse HEAD)"

  if find "${WORKDIR}" \( -name '*.key' -o -name '*.agekey' -o -name '.env' -o -name 'inventory.ini' -o -path '*/ansible/inventory/hosts.yaml' -o -path '*/ansible/inventory/hosts.ini' \) | grep -q .; then
    echo "ERROR: Sensitive file detected in ${WORKDIR}; refusing to push OCI artifact." >&2
    return 1
  fi

  echo "==> Pushing patched manifests to local OCI registry"
  (
    cd "${WORKDIR}" || return 1
    flux push artifact "oci://127.0.0.1:${REGISTRY_PORT}/homelab/manifests:e2e" \
      --path=. \
      --source="${source_url}" \
      --revision="${rev_branch}@sha1:${rev_sha}" \
      --insecure-registry
  )
}

install_flux_operator() {
  assert_kind_context
  local version
  version="$(yq 'select(.metadata.name == "flux-operator") | .spec.ref.tag' \
    "${REPO_SRC}/infrastructure/sources/oci-repositories.yaml")"
  test -n "${version}"

  echo "==> Installing flux-operator ${version}"
  local attempt
  for attempt in 1 2 3; do
    if hlm upgrade --install flux-operator oci://ghcr.io/controlplaneio-fluxcd/charts/flux-operator \
      --version "${version}" \
      --namespace flux-system \
      --create-namespace \
      --wait; then
      return 0
    fi
    if [ "${attempt}" -eq 3 ]; then
      return 1
    fi
    echo "WARN: flux-operator install failed (attempt ${attempt}/3), retrying in $((attempt * 5))s..." >&2
    sleep "$((attempt * 5))"
  done
}

create_sops_secret() {
  assert_kind_context
  if [ "${E2E_USE_REAL_SOPS}" = "1" ]; then
    if [ ! -f "${SOPS_AGE_KEY_FILE}" ]; then
      echo "==> No age key at ${SOPS_AGE_KEY_FILE}, skipping sops-age secret (set SOPS_AGE_KEY_FILE env if needed)"
      return
    fi
    echo "==> WARNING: Creating sops-age secret from real key ${SOPS_AGE_KEY_FILE} (E2E_USE_REAL_SOPS=1)"
    kctl -n flux-system create secret generic sops-age \
      --from-file=age.agekey="${SOPS_AGE_KEY_FILE}" \
      --dry-run=client -o yaml | kctl apply -f -
    return
  fi

  echo "==> Creating ephemeral SOPS age secret for Kind cluster"
  umask 077
  mkdir -p "${WORKDIR}"
  chmod 700 "${WORKDIR}"
  local tmp_key
  tmp_key="$(mktemp "${WORKDIR}/.e2e-age.XXXXXX")"
  age-keygen -o "${tmp_key}" >/dev/null 2>&1
  age-keygen -y "${tmp_key}" > "${E2E_AGE_PUBKEY_FILE}"
  kctl -n flux-system create secret generic sops-age \
    --from-file=age.agekey="${tmp_key}" \
    --dry-run=client -o yaml | kctl apply -f -
  rm -f "${tmp_key}"
}

apply_flux_instance_and_sync() {
  assert_kind_context
  local reg_ip
  reg_ip="$(registry_ip)"
  test -n "${reg_ip}"

  echo "==> Applying FluxInstance"
  kctl apply -f "${WORKDIR}/clusters/homelab/flux-system/flux-instance.yaml"
  kctl -n flux-system wait fluxinstance/flux --for=condition=ready --timeout=5m

  echo "==> Creating flux-system OCIRepository -> oci://${reg_ip}:5000/homelab/manifests (tag e2e)"
  flx create source oci flux-system \
    --url="oci://${reg_ip}:5000/homelab/manifests" \
    --tag=e2e \
    --insecure \
    --interval=1m

  echo "==> Creating flux-system Kustomization -> ${FLUX_KUSTOMIZATION_PATH}"
  flx create kustomization flux-system \
    --source=OCIRepository/flux-system \
    --path="${FLUX_KUSTOMIZATION_PATH}" \
    --prune=true \
    --interval=1m
}

wait_for_ready() {
  assert_kind_context
  kctl -n flux-system wait kustomization/flux-system --for=condition=ready --timeout=3m
  kctl -n flux-system wait artifactgenerator/flux-system --for=condition=ready --timeout=3m
  kctl -n flux-system wait kustomization/bootstrap --for=condition=ready --timeout=3m
  kctl -n flux-system wait kustomization/infra-sources --for=condition=ready --timeout=3m
  kctl -n flux-system wait kustomization/infra-network --for=condition=ready --timeout=5m

  # Ensure MetalLB controller and validating webhook have ready endpoints
  # before infra-gateway reconciles IPAddressPool/homelab.
  kctl -n metallb-system wait deployment/metallb-controller \
    --for=condition=Available \
    --timeout=3m
  local _
  for _ in $(seq 1 30); do
    if kctl -n metallb-system get endpointslices \
      -l kubernetes.io/service-name=metallb-webhook-service \
      -o jsonpath='{.items[*].endpoints[?(@.conditions.ready==true)].addresses[*]}' \
      | grep -q .; then
      break
    fi
    sleep 2
  done

  kctl -n flux-system wait kustomization/infra-storage --for=condition=ready --timeout=5m
  kctl -n flux-system wait kustomization/infra-controllers --for=condition=ready --timeout=5m
  kctl -n flux-system wait kustomization/infra-storage-plugins --for=condition=ready --timeout=5m

  # Nudge infra-gateway in case its first attempt raced MetalLB webhook startup
  flx reconcile kustomization infra-gateway --timeout=5m || true
  kctl -n flux-system wait kustomization/infra-gateway --for=condition=ready --timeout=5m
  kctl -n flux-system wait kustomization/infra-observability --for=condition=ready --timeout=10m
  kctl -n flux-system wait kustomization/infra-platform --for=condition=ready --timeout=5m
  kctl -n flux-system wait kustomization/infra-configs --for=condition=ready --timeout=5m

  kctl -n monitoring wait pod/prometheus-prometheus-prometheus-0 --for=create --timeout=2m
  kctl -n monitoring wait pod/prometheus-prometheus-prometheus-0 --for=condition=ready --timeout=5m
  kctl -n monitoring wait pod/alertmanager-prometheus-alertmanager-0 --for=create --timeout=2m
  kctl -n monitoring wait pod/alertmanager-prometheus-alertmanager-0 --for=condition=ready --timeout=5m

  kctl -n default wait certificate/homelab-certificate --for=create --timeout=2m
  kctl -n default wait certificate/homelab-certificate --for=condition=ready --timeout=2m
  kctl -n traefik wait secret/homelab-tls --for=create --timeout=2m

  flx tree ks flux-system || true
}

run_smoke_tests() {
  assert_kind_context
  echo "==> Running in-cluster smoke tests"
  # shellcheck disable=SC2016
  kctl run e2e-smoke \
    --rm -i \
    --restart=Never \
    --pod-running-timeout=2m \
    --image="${SMOKE_IMAGE}" \
    -- sh -eu -c '
      retry() {
        attempts=0
        until "$@"; do
          attempts=$((attempts + 1))
          if [ "${attempts}" -ge 5 ]; then
            return 1
          fi
          sleep 3
        done
      }

      check_loki() {
        wget -qO- -T 10 http://loki.logging.svc.cluster.local:3100/ready | grep -q ready
      }

      check_blocky_dns() {
        nslookup nas.local blocky-dns-primary.blocky.svc.cluster.local | grep -q 192.168.0.200
      }

      check_traefik() {
        printf "GET / HTTP/1.1\r\nHost: traefik\r\nConnection: close\r\n\r\n" \
          | nc -w 5 traefik.traefik.svc.cluster.local 80 \
          | grep -qE "^HTTP/1\.[01] 30[18]"
      }

      echo "Checking Prometheus readiness..."
      retry wget -qO- -T 10 http://prometheus-operated.monitoring.svc.cluster.local:9090/-/ready

      echo "Checking Grafana health..."
      retry wget -qO- -T 10 http://grafana.monitoring.svc.cluster.local/api/health

      echo "Checking Loki readiness..."
      retry check_loki

      echo "Checking Blocky HTTP API..."
      retry wget -qO- -T 10 http://blocky-http.blocky.svc.cluster.local:4000/api/blocking/status

      echo "Checking Blocky custom DNS resolution..."
      retry check_blocky_dns

      echo "Checking Traefik HTTP->HTTPS redirect..."
      retry check_traefik

      echo "Checking Zot OCI registry..."
      retry wget -qO- -T 10 http://zot.zot.svc.cluster.local:5000/v2/
    '
}

resync() {
  check_deps
  assert_kind_context
  ensure_registry
  sync_and_patch_repo
  push_artifact
  echo "==> Telling Flux to reconcile from the new OCI artifact"
  flx reconcile source oci flux-system
  flx get all -A
}

watch_status() {
  assert_kind_context
  watch -n 2 "flux --context \"${KUBE_CONTEXT}\" get all -A"
}

debug_dump() {
  assert_kind_context
  echo "=== Flux resources ==="
  flx get all --all-namespaces || true
  kctl -n flux-system get fluxinstance,fluxreport || true

  echo "=== Non-ready Kustomizations & HelmReleases ==="
  local kind ns name
  kctl get kustomizations,helmreleases -A \
    -o jsonpath='{range .items[*]}{.kind}/{.metadata.namespace}/{.metadata.name}={.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' \
    | grep -v '=True$' \
    | cut -d= -f1 \
    | while IFS=/ read -r kind ns name; do
        [ -n "${name}" ] || continue
        echo "--- ${kind}/${ns}/${name} ---"
        kctl -n "${ns}" describe "${kind}" "${name}" || true
      done || true

  echo "=== Pods ==="
  kctl get pods -A -o wide || true
  kctl get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded -o wide || true

  echo "=== Unready & Pending pod details ==="
  local pod
  kctl get pods -A --field-selector=status.phase=Pending \
    -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' \
    | while IFS=' ' read -r ns pod; do
        [ -n "${pod}" ] || continue
        echo "--- pending pod/${ns}/${pod} ---"
        kctl -n "${ns}" describe pod "${pod}" | tail -n 40 || true
      done || true

  kctl get pods -A \
    -o jsonpath='{range .items[*]}{range .status.containerStatuses[*]}{.ready}{" "}{end}{"\t"}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' \
    | grep 'false' \
    | awk '{print $(NF-1), $NF}' \
    | while IFS=' ' read -r ns pod; do
        echo "--- unready pod/${ns}/${pod} ---"
        kctl -n "${ns}" describe pod "${pod}" | tail -n 40 || true
        kctl -n "${ns}" logs "${pod}" --all-containers --tail=50 || true
      done || true

  echo "=== Recent Warning events ==="
  kctl get events -A --field-selector type=Warning --sort-by=.lastTimestamp | tail -n 50 || true

  echo "=== Flux controller logs ==="
  local deploy
  for deploy in flux-operator source-controller source-watcher kustomize-controller helm-controller; do
    echo "--- deploy/${deploy} ---"
    kctl -n flux-system logs "deploy/${deploy}" --tail=100 || true
  done
}

clean() {
  kind delete cluster --name "${CLUSTER_NAME}" || true
  docker rm -f "${REGISTRY_NAME}" >/dev/null 2>&1 || true
  rm -rf "${WORKDIR}"
}

case "${1:-}" in
  full)
    check_deps
    create_cluster
    ensure_registry
    install_flux_operator
    create_sops_secret
    sync_and_patch_repo
    push_artifact
    apply_flux_instance_and_sync
    wait_for_ready
    run_smoke_tests
    ;;
  resync) resync ;;
  smoke) run_smoke_tests ;;
  watch) watch_status ;;
  debug) debug_dump ;;
  clean) clean ;;
  *)
    echo "Usage: $0 {full|resync|smoke|watch|debug|clean}"
    exit 1
    ;;
esac

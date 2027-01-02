<!-- markdownlint-disable MD033 MD041 -->
<div align="center">

<img src="https://github.com/user-attachments/assets/27b6d87a-ee78-4c28-9f24-178ad0d2b8ec" align="center" width="250px" height="250px" alt="🐸"/>

### 🏠 Homelab GitOps Cluster

_... managed with Flux, Renovate, and GitHub Actions_ 🤖

</div>

<div align="center">

[![Kubernetes](https://kromgo.jurczak.site/badges/kubernetes_version?v=1)](https://kubernetes.io)&nbsp;&nbsp;
[![Flux](https://kromgo.jurczak.site/badges/flux_version?v=1)](https://fluxcd.io)&nbsp;&nbsp;
[![License](https://img.shields.io/badge/License-MIT-green)](LICENSE)

</div>

<div align="center">

[![Age](https://kromgo.jurczak.site/badges/cluster_birth_age?v=1)](https://github.com/home-operations/kromgo)&nbsp;&nbsp;
[![Uptime](https://kromgo.jurczak.site/badges/cluster_uptime_age?v=1)](https://github.com/home-operations/kromgo)&nbsp;&nbsp;
[![Nodes](https://kromgo.jurczak.site/badges/cluster_node_count?v=1)](https://github.com/home-operations/kromgo)&nbsp;&nbsp;
[![Pods](https://kromgo.jurczak.site/badges/cluster_pod_count?v=1)](https://github.com/home-operations/kromgo)&nbsp;&nbsp;
[![CPU](https://kromgo.jurczak.site/badges/cluster_cpu_usage?v=1)](https://github.com/home-operations/kromgo)&nbsp;&nbsp;
[![Memory](https://kromgo.jurczak.site/badges/cluster_memory_usage?v=1)](https://github.com/home-operations/kromgo)

</div>
<!-- markdownlint-enable MD033 MD041 -->

---

## 🚀 Quick Overview

This repository contains complete infrastructure and application definitions
for a self-hosted Kubernetes cluster. All changes are made through Git,
with FluxCD automatically applying them to the cluster.

### Core Components

| Component        | Component                                                                                                                                                | Purpose                                     |
| ---------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------- |
| **GitOps**       | [FluxCD](https://fluxcd.io/)                                                                                                                             | Continuous reconciliation & deployment      |
| **Ingress**      | [Traefik](https://traefik.io/)                                                                                                                           | Reverse proxy & load balancing              |
| **Networking**   | [Tailscale](https://tailscale.com/)                                                                                                                      | Secure VPN mesh                             |
| **Certificates** | [cert-manager](https://cert-manager.io/)                                                                                                                 | TLS automation (Let's Encrypt + Cloudflare) |
| **Storage**      | [Longhorn](https://longhorn.io/)                                                                                                                         | Distributed block storage                   |
| **Secrets**      | [SOPS](https://github.com/getsops/sops) + [Age](https://github.com/FiloSottile/age)                                                                      | Encrypted secrets in Git                    |
| **Monitoring**   | [Prometheus](https://prometheus.io/) + [Grafana](https://grafana.com/) + [Loki](https://grafana.com/oss/loki/) + [Alloy](https://grafana.com/oss/alloy/) | Metrics, logs & dashboards                  |
| **Health**       | [Gatus](https://github.com/TwiN/gatus)                                                                                                                   | Uptime monitoring                           |
| **Updates**      | [Renovate](https://github.com/renovatebot/renovate)                                                                                                      | Automated dependency updates                |

---

## 📂 Repository Structure

```text
homelab/
├── ansible/                       # Bare-metal node setup
├── apps/                          # End-user workloads
├── clusters/                      # Flux entry point
├── infrastructure/
│   ├── bootstrap/                 # Global environment variables
│   ├── sources/                   # HelmRepository & OCIRepository sources
│   ├── network/                   # Core network, DNS, TLS & VPN operators
│   ├── storage/                   # Storage provisioners, CNPG operator, Barman plugin & StorageClasses
│   ├── controllers/               # Cluster & workload add-on operators
│   ├── gateway/                   # MetalLB pools, wildcard TLS, Traefik, Blocky, Cloudflared
│   ├── observability/             # Prometheus, Grafana (+ Postgres, MCP), Kromgo, RustFS, Loki, Alloy
│   ├── platform/                  # Shared platform services (Authentik, Zot, pgAdmin, ARC runners)
│   └── configs/                   # Release-free declarative configs (IngressRoutes, Monitors, Alerts, k6)
├── runbooks/                      # Operational incident runbooks
├── scripts/                       # Maintenance scripts
└── terraform/                     # AWS S3 DR backup infrastructure (Standard + Glacier Deep Archive)
```

### Reconciliation Order

FluxCD applies changes in a parallel dependency DAG so operators and CRDs are always ready before downstream consumers:

```mermaid
flowchart LR
    B[bootstrap] --> S[infra-sources]
    S --> NET[infra-network]
    S --> STO[infra-storage]
    S --> CTL[infra-controllers]

    NET --> GW[infra-gateway]
    STO --> OBS[infra-observability]
    STO & CTL --> PLAT[infra-platform]

    GW & OBS & PLAT --> CFG[infra-configs]
    CFG --> APPS[apps]
```

### GitHub Webhook Receiver

To enable near-instant reconciliation upon pushing changes to GitHub, a webhook receiver is configured:

- **Flow**: GitHub $\rightarrow$ Cloudflare Tunnel $\rightarrow$ Flux Notification Controller
- **Config**: Managed in `infrastructure/configs/github-webhook/`
- **Maintenance**: To add new resources to the webhook's trigger list, update `receiver.yaml`.
- **Secrets**: The webhook secret is stored encrypted in `webhook-secret.yaml`.

---

## 📦 Releases

### Infrastructure Releases

| Area         | Releases                                              | Purpose                                   |
| ------------ | ----------------------------------------------------- | ----------------------------------------- |
| Ingress      | Traefik, Cloudflared                                  | External routing, reverse proxy & tunnels |
| Certificates | cert-manager                                          | Let's Encrypt certificates via Cloudflare |
| Databases    | CloudNativePG, Barman Cloud Plugin                    | PostgreSQL operator, admission webhook & CNPG-I S3 backup plugin |
| Storage      | Longhorn, snapshot-controller, NFS subdir provisioner | Block storage (`longhorn` / `longhorn-2rep` / `longhorn-1rep` tiers), daily CSI snapshots (`longhorn-snapshot`), and NFS claims |
| DNS          | CoreDNS, Blocky                                       | Cluster DNS (split-horizon) & ad blocking |
| Networking   | Tailscale operator, MetalLB                           | Private mesh access and LoadBalancer IPs  |
| Monitoring   | kube-prometheus-stack, Kromgo, Grafana MCP            | Prometheus, Alertmanager, Grafana, badges, MCP |
| Logging      | Loki, Alloy, RustFS                                   | Logs and S3-compatible log storage             |
| Registry     | Zot                                                   | OCI container registry & pull-through cache    |
| GitOps       | Flux Operator                                         | Flux CD distribution management & web UI       |
| Automation   | ARC controller & runners, kured, reflector, k6        | Runners, reboots, secret sync, load tests                       |
| Hardware     | intel-gpu-plugin                                      | Intel Quick Sync GPU device plugin (`minipc` nodes)             |
| Identity     | Authentik, pgAdmin                                    | SSO, invite-only enrollment, per-app RBAC, LDAP outpost & DB UI |

### Application Releases

| App              | Purpose                                                                                             |
| ---------------- | --------------------------------------------------------------------------------------------------- |
| Gatus            | Health checks and uptime dashboard                                                                  |
| Gotify           | Notification server                                                                                 |
| Immich           | Photo and video management                                                                          |
| Mealie           | Recipe management                                                                                   |
| Home Assistant   | Home automation and control                                                                         |
| n8n              | Workflow automation                                                                                 |
| Vaultwarden      | Self-hosted Bitwarden-compatible password manager                                                   |
| Media stack      | Jellyfin, Sonarr, Radarr, Lidarr, Bazarr, Prowlarr, Navidrome, qBittorrent, qui, slskd, Soularr, and weekly `kasety` Glacier Deep Archive `CronJob` |

Staged/optional apps present in the repository but commented out in their Kustomizations: `Seerr`, `Minecraft`, `Nextcloud`, and `Stirling PDF`.

---

## 🚀 Adding a New Application

### Step-by-Step Guide

1. **Create application directory**

   ```bash
   mkdir apps/my-app
   ```

2. **Add manifests** (at minimum):
   - `namespace.yaml` - Dedicated namespace (with Pod Security Admission labels)
   - `release.yaml` - Helm release definition (use `release.yaml` so Renovate's `helm-values` manager tracks image tags)
   - `ingressroute.yaml` - Traefik ingress configuration
   - `networkpolicy.yaml` - Namespace ingress/egress isolation policy

3. **Handle secrets** (if needed):

   ```bash
   sops apps/my-app/my-app-secret.yaml
   ```

4. **Create kustomization.yaml**:

   ```yaml
   apiVersion: kustomize.config.k8s.io/v1beta1
   kind: Kustomization
   resources:
     - namespace.yaml
     - release.yaml
     - ingressroute.yaml
     - networkpolicy.yaml
     - my-app-secret.yaml # if applicable
   ```

5. **Add to apps kustomization**:
   Edit `apps/kustomization.yaml` and add your app:

   ```yaml
   resources:
     - gatus
     - media
     - my-app # Add this line
   ```

6. **Commit and push**:

   ```bash
   git add apps/
   git commit -m "Add my-app"
   git push
   ```

Flux will automatically detect the change and deploy your application.

---

## 🧭 Where Manifests Go

Infrastructure is split into Flux waves (`clusters/homelab/infrastructure/waves.yaml`) so operators and CRDs are ready before anything that consumes them.
`scripts/validate.sh` enforces these boundaries automatically.

| Directory | What belongs here |
| --- | --- |
| `infrastructure/bootstrap/` | Global substitution secret (`cluster-vars`). |
| `infrastructure/sources/` | `HelmRepository` and `OCIRepository` sources only. |
| `infrastructure/network/` | Stateless network/TLS/VPN operators (`coredns`, `metallb`, `cert-manager`, `reflector`, `tailscale`); no custom resources. |
| `infrastructure/storage/` | Storage and database operators plus pre-workload plugins/classes (`cnpg`, `cnpg-barman-cloud`, `longhorn`, `longhorn-1rep`/`longhorn-2rep` `StorageClass`es, `snapshot-controller`, NFS provisioner); no custom resources or `ServiceMonitor`s. |
| `infrastructure/controllers/` | Stateless add-on operators (`flux-system`, `arc-systems`, `intel-gpu-plugin`, `k6-operator`, `kured`); no custom resources. |
| `infrastructure/gateway/` | Edge routing and prerequisite IP/cert configs (`metallb` pools, wildcard `Certificate`, `blocky`, `traefik`, `cloudflared`). |
| `infrastructure/observability/` | Metrics, logging, and MCP stacks (`kube-prometheus-stack`, `grafana-postgres`, `kromgo`, `grafana-mcp`, `logging/*`) plus their `NetworkPolicy`s. |
| `infrastructure/platform/` | Shared platform services (`authentik`, `zot`, `arc-runners`, `pgadmin`) plus their `NetworkPolicy`s; no `IngressRoute`s or `ServiceMonitor`s. |
| `infrastructure/configs/` | Pure config only (**no `HelmRelease`s or workloads**), grouped per component (`configs/<component>/`) for `IngressRoute`s, `Middleware`s, `ServiceMonitor`s, Tailscale configs, Flux alerts/webhooks, and `kube-prometheus-stack` `PrometheusRule`s/dashboards. |
| `apps/<app>/` | End-user workloads with all of their own manifests (`release.yaml`, `postgres.yaml`, `networkpolicy.yaml`, `ingressroute.yaml`, `servicemonitor.yaml`), since all CRDs are already installed when `apps` runs. |

---

## 🔒 Secrets Management

All sensitive information (API tokens, passwords) is encrypted using **SOPS**
and **Age**. Encrypted secrets are safely committed to this repository.
Flux decrypts them on the fly inside the cluster using an `age` key
stored in the `flux-system` namespace.

### Global Configuration & Variable Substitution

To avoid hardcoding PII and environment-specific data, this cluster uses **Flux Variable Substitution**.

- **Source**: A global encrypted secret `cluster-vars` in the `flux-system` namespace.
- **Mechanism**: Flux's `postBuild` substitution replaces placeholders (e.g., `${CLUSTER_DOMAIN}`) in manifests with values from this secret before application.
- **Escaping**: Variables intended for other tools (e.g., Grafana) are escaped as `$${VARIABLE}` to prevent Flux from attempting substitution.

### Editing Secrets

**Edit an existing secret:**

```bash
sops apps/<app>/<secret>.yaml
```

**Encrypt a new secret:**

```bash
sops -e --in-place new-secret.yaml
```

The `.sops.yaml` configuration automatically targets the correct `data` and `stringData` fields for Kubernetes secrets and encrypts to all listed recipients
(Flux cluster key + per-device workstation keys).

### Multi-Device Key Management

Each workstation keeps its own local `age` private key in the OS default SOPS path (`~/.config/sops/age/keys.txt` on Linux,
`~/Library/Application Support/sops/age/keys.txt` on macOS) — private keys are never copied between machines.

**Add a new device:**

```bash
# 1. On the new device — generates a classic X25519 key in the OS default path and adds its pubkey to .sops.yaml:
./scripts/sops-updatekeys.sh --init-device macbook-air

# 2. Commit & push .sops.yaml, then on an already-authorized device run:
git pull && ./scripts/sops-updatekeys.sh
```

Commit and push the re-wrapped secrets, then `git pull` on the new device — `sops` will decrypt automatically with no extra environment variables.

**Revoke a device:** remove its `age1...` entry from `.sops.yaml` and run `./scripts/sops-updatekeys.sh --rotate` (if a device was lost or stolen, also rotate
the underlying credentials/tokens since Git history retains older ciphertexts).

---

## 🖥️ Hardware

### Cluster Nodes

| Device              | Resources                                   | Role                        |
| ------------------- | ------------------------------------------- | --------------------------- |
| 3x GMKtec NucBox G5 | 4 cores, x86_64, 12 GB RAM, 256 GB SSD SATA | Control plane (HA) + Worker |
| 3x Raspberry Pi 5   | 4 cores, aarch64, 8 GB RAM, 256 GB NVMe     | Worker                      |
| 1x Raspberry Pi 4   | 4 cores, aarch64, 4 GB RAM, 32 GB SD card   | Worker                      |

### Network Infrastructure

| Device              | Purpose                                 |
| ------------------- | --------------------------------------- |
| TP-Link Archer AX53 | Router                                  |
| Netgear GS308EP     | PoE switch - powers all Raspberry Pis   |
| Netgear GS308E      | Traffic redistribution to other devices |
| Netgear GS105       | Connects wall sockets to fiber modem    |

### Storage

| Device             | Configuration                      | Purpose                 |
| ------------------ | ---------------------------------- | ----------------------- |
| Terramaster F4‑424 | 4×4 TB WD Red (WD40EFRX) in RAID‑5 | NAS storage for cluster |

---

## 🔧 Cluster Prerequisites

If setting up from scratch, the following must be manually configured on the cluster before installing Flux:

| Requirement         | Details                                              |
| ------------------- | ---------------------------------------------------- |
| **Node Labels**     | `is-minipc=true`, `is-rpi=true`                      |
| **MetalLB IPs**     | `192.168.0.211` (Traefik), `192.168.0.212` (Blocky Primary), `192.168.0.213` (Blocky Secondary) |
| **k3s Addons**      | Skip `coredns.yaml`, `metallb-crds.yaml`, `rke2-snapshots.yaml`, and `local-storage.yaml` (enforced by `ansible/playbooks/site.yaml --tags k3s_addons`; prevents dual-default `local-path` StorageClass) |
| **Age Key**         | Secret named `sops-age` in `flux-system` namespace   |
| **Git Credentials** | Read-only GitHub deploy key Secret `flux-system-ssh` in `flux-system` (keys: `identity`, `identity.pub`, `known_hosts`) |
| **k3s Upgrades**    | `system-upgrade-controller` (`system-upgrade` namespace) manages k3s upgrades via `server-plan` and `agent-plan` (`concurrency: 1`, `disableEviction: false` to respect PDBs; installed out-of-band) |

---

## 📊 Monitoring & Observability

The cluster includes comprehensive monitoring:

| Stack       | Components           |
| ----------- | -------------------- |
| **Metrics** | Prometheus + Grafana |
| **Logs**    | Loki + Alloy         |
| **Health**  | Gatus                |
| **Alerts**  | Discord webhooks     |

Access dashboards through Grafana (`infrastructure/configs/kube-prometheus-stack/dashboards/`, validated by `scripts/validate.sh`), and health status via Gatus:

- **DR & Storage Health** — Longhorn volume robustness/NVMe SMART wear/backups, CloudNativePG health & WAL archiving, and `etcd` fsync/DB quota
- **GitOps & CI Control Plane** — Flux reconciliation status & latency, ARC runner pools (`arm64`/`x64`), Zot registry traffic, `cert-manager` TLS expiry, and `kured`
- **Homelab Monitoring**, **Homelab Rack**, **Homelab Logs**, and **Blocky DNS** — cluster overview, per-node hardware, Loki log explorer, and DNS blocking metrics

---

## 💾 Backups & Disaster Recovery

Off-node backups target AWS S3 (`eu-north-1`, provisioned via `terraform/aws-backups/`) with isolated per-workload IAM credentials.
`homelab-cluster-backups` uses S3 Versioning (35d noncurrent) + `Deny DeleteObjectVersion` (`enable_cluster_object_lock = false` for k3s/Longhorn multipart
compatibility); `homelab-kasety-archive` enforces S3 Object Lock (`GOVERNANCE`, 180d):

| Layer | Mechanism | Schedule & Retention | S3 Destination |
| ----- | --------- | -------------------- | -------------- |
| **PostgreSQL (all 8 CNPG clusters)** | `plugin-barman-cloud` (`ObjectStore` + `ScheduledBackup`, `zstd`, Reflector-mirrored Secret) | Continuous WAL + staggered nightly base backups (`00:05`–`00:40 UTC`), `30d` | `s3://${BACKUP_S3_BUCKET}/cnpg/<cluster>/` (S3 Standard, versioned 35d + `Deny DeleteObjectVersion`) |
| **Longhorn PVCs (Tier 0–2)** | Declarative `BackupTarget` + opt-in `RecurringJob`s (`daily-backup-tier0-1`, `weekly-backup-tier2`) | Daily `02:00 UTC` (retain 30) / weekly Sun `03:00 UTC` (retain 4); CNPG & Tier-3 caches excluded | `s3://${BACKUP_S3_BUCKET}@eu-north-1/longhorn` (S3 Standard, versioned 35d + `Deny DeleteObjectVersion`) |
| **k3s `etcd` control plane** | Rolling Ansible drop-in (`ansible/playbooks/etcd_s3_snapshots.yaml`) | Every 12h (`0 */12 * * *`), compressed, 84 global S3 snapshots (14d across 3 servers) | `s3://${BACKUP_S3_BUCKET}/etcd/` (S3 Standard, versioned 35d + `Deny DeleteObjectVersion`) |
| **`media/kasety` tapes** | Append-only `rclone copy` `CronJob` (`apps/media/kasety-backup/`) | Weekly Sun `02:00 Europe/Warsaw`, write-only IAM (`DEEP_ARCHIVE`) | `s3://<kasety-bucket>/kasety/` (Glacier Deep Archive, 180d lock) |

---

## 🔔 Notifications

Flux `notification-controller` sends events via two active `Provider`/`Alert` pairs in `infrastructure/configs/notifications/`:

- **Discord (`on-call-errors`)**: Reconciliation errors only (excludes transient GitHub lookup failures; the `on-call-webapp` info alert is currently disabled)
- **Grafana (`grafana-deploy-annotations`)**: Reconciliation and Helm install/upgrade/failure deployment annotations

### Configuration

Secrets are managed with SOPS in `infrastructure/configs/notifications/`:

- `discord-webhook-secret.yaml` (`Secret/discord-webhook`): `stringData.address` set to the Discord webhook URL (`https://discord.com/api/webhooks/<id>/<token>`)
- `grafana-token-secret.yaml` (`Secret/grafana-annotation-token`): `stringData.token` set to a Grafana service account token with annotation write permissions

---

## 🔄 Automated Updates

[Renovate](https://github.com/renovatebot/renovate) automatically creates pull requests for:

- Helm chart versions (via Flux `HelmRelease` and `OCIRepository`) and `FluxInstance` distribution versions
- Container image tags and SHA256 digests (`helm-values`, `kubernetes`, and custom regex managers for CNPG `imageName`, `# renovate:` annotations, and
  in-cluster Zot `zot.${CLUSTER_DOMAIN}` images)
- GitHub Actions, Ansible collections, and pinned CI / validation script tool versions

### Configuration

Located in `renovate.json`:

- Enforces a 3-day `minimumReleaseAge` globally (with `0 days` for custom `homelab/*` Zot images)
- Groups non-major updates together, with a dedicated `cloudnative-pg-images` group (automated major PostgreSQL upgrades are disabled)
- Auto-merge is disabled (`automerge: false`); all PRs require manual review
- Runs daily at 4:00 AM UTC on `self-hosted` (`arc-runner-set-x64`, allowing direct queries to in-cluster Zot registry)

---

## 🧪 Testing & Validation

Before committing changes, you can run several local checks to ensure the manifests are correct:

- **Linting**: Run `./scripts/lint.sh` to check formatting, shell, YAML, markdown, and policy coverage (`scripts/check-policy-coverage.py`).
- **Validation**: Run `./scripts/validate.sh` to validate Flux CRDs and Kustomize overlays, and `./scripts/validate-helm.sh` to render all active `HelmRelease`s.
- **Policy Coverage**: Run `python3 scripts/check-policy-coverage.py` to enforce namespace `NetworkPolicy` coverage and `kured`-safe PDBs
  (`unhealthyPodEvictionPolicy: AlwaysAllow`).
- **End-to-End (E2E)**: Use `./scripts/e2e.sh` to reproduce the CI flow locally with Kind and a local OCI registry:
  - `./scripts/e2e.sh full` - Create the Kind cluster, push patched manifests to the local OCI registry, reconcile Flux, and run smoke tests.
  - `./scripts/e2e.sh resync` - Re-patch local changes, push a new OCI artifact, and force-reconcile.
  - `./scripts/e2e.sh smoke|debug|clean` - Re-run smoke tests, dump diagnostics, or tear down the cluster and registry.

These local scripts mirror the checks performed in the GitHub Actions CI pipelines.

---

## ⚙️ GitHub Actions Workflows

Workflows live in `.github/workflows/` and use path filtering, concurrency groups, pinned tool versions, and least-privilege `contents: read` permissions.

| Workflow | Triggers | Runners | Purpose |
| -------- | -------- | ------- | ------- |
| [`lint.yaml`](.github/workflows/lint.yaml) | `push` (`main`), `pull_request`, `workflow_dispatch` | ARC `self-hosted` + `ubuntu-latest`¹ | Path-filtered linting (`actionlint`, `ansible-lint`, `kube-linter`, `markdownlint`, `shellcheck`, `yamllint`), `codespell`, and `gitleaks`, aggregated into a `lint` gate job |
| [`test.yaml`](.github/workflows/test.yaml) | `push` (`main`), `pull_request`, `workflow_dispatch` (`apps/`, `clusters/`, `infrastructure/`, `runbooks/`, `scripts/`) | ARC `self-hosted` + `ubuntu-latest`¹ | Validates Kubernetes manifests, Kustomize overlays, runbook/alert parity (`scripts/validate.sh`), NetworkPolicy & `kured`-safe PDB coverage (`scripts/check-policy-coverage.py`), and renders all active `HelmRelease`s (`scripts/validate-helm.sh`) |
| [`e2e.yaml`](.github/workflows/e2e.yaml) | `push` (`main`), `workflow_dispatch` (`clusters/`, `infrastructure/`, `.github/kind/`) | `ubuntu-latest` | Installs Flux Operator + `FluxInstance` in a 3-node Kind cluster via a local OCI registry, waits for core workloads + `cert-manager`/`reflector`, and runs in-cluster smoke tests |
| [`trivy.yaml`](.github/workflows/trivy.yaml) | `pull_request`, weekly schedule, `workflow_dispatch` (`apps/`, `infrastructure/`, `terraform/`) | `ubuntu-latest` | Runs Trivy IaC misconfiguration scan (Kubernetes & Terraform) on PRs and container image vulnerability scans on weekly schedule/dispatch |
| [`terraform.yaml`](.github/workflows/terraform.yaml) | `push` (`main`), `pull_request`, `workflow_dispatch` (`terraform/**`) | `ubuntu-latest` | Validates Terraform formatting (`terraform fmt -check`), syntax (`terraform validate`), and security checks (`trivy config`) |
| [`renovate.yaml`](.github/workflows/renovate.yaml) | Daily `04:00 UTC` schedule, `workflow_dispatch` | ARC `self-hosted` (`x64`) | Runs Renovate to open update PRs for Helm charts, container images (including in-cluster Zot), GitHub Actions, Ansible collections, and pinned CI tools |

> ¹ ARC `self-hosted` jobs triggered by `pull_request` automatically fall back to `ubuntu-latest` on fork PRs so untrusted code never runs in the cluster.

---

## 🛠️ Node Management

Cluster nodes are managed via a role-based Ansible layout (see [ansible/README.md](ansible/README.md)):

```bash
cd ansible
ansible-galaxy collection install -r requirements.yaml
cp inventory/hosts.yaml.example inventory/hosts.yaml

# Converge baseline node configuration
ansible-playbook playbooks/site.yaml

# Update all nodes (rolling dist-upgrade + reboot check + k3s addon skips)
ansible-playbook playbooks/update_nodes.yaml
```

- **Inventory & Config**: `ansible/inventory/hosts.yaml` (`ansible/inventory/hosts.yaml.example`), `ansible/inventory/group_vars/`, `ansible/ansible.cfg`, `ansible/requirements.yaml`
- **Playbooks**:
  - `playbooks/site.yaml` — master convergence with domain tags (`networking`, `sysctl`, `ssh`, `packages`, `k3s_addons`, `registries`)
  - `playbooks/update_nodes.yaml` — rolling OS package updates, reboot check & k3s addon exclusions (`updates`, `k3s_addons`)
  - `playbooks/etcd_s3_snapshots.yaml` — rolling (`serial: 1`) k3s off-node `etcd` S3 snapshot configuration (`k3s_servers`)
- **Roles**: `networking`, `sysctl`, `ssh_hardening`, `os_packages`, `k3s_addons`, `k3s_registries`, `k3s_etcd_snapshots`
- **Node Groups**: `k3s_nodes` (`k3s_servers` → `minipc`, `k3s_agents` → `rpi`)
- **k3s Upgrades**: Handled in-cluster by `system-upgrade-controller` (`system-upgrade` namespace, `server-plan` and `agent-plan`, `concurrency: 1`)

---

## 📖 Documentation

- **[ARCHITECTURE.md](ARCHITECTURE.md)** - Detailed architecture diagrams and component relationships
- **[DISASTER_RECOVERY.md](DISASTER_RECOVERY.md)** - Recovery tiers (RPO/RTO), storage guardrails, SOPS key escrow, and cold-bootstrap procedures
- **[runbooks/README.md](runbooks/README.md)** - Operational incident runbooks for alerts and recovery
- **[terraform/aws-backups/README.md](terraform/aws-backups/README.md)** - AWS S3 DR backup buckets, IAM, and cost breakdown (~$0.60–$1.50/mo)
- **[FluxCD Documentation](https://fluxcd.io/docs/)** - GitOps operator documentation
- **[Kubernetes Documentation](https://kubernetes.io/docs/)** - Cluster orchestration

---

## 📄 License

MIT License - feel free to use this as a reference for your own homelab setup.

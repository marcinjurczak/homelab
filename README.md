# 🏠 Homelab GitOps Cluster

## Overview

Production-grade Kubernetes cluster managed entirely via GitOps.

[![FluxCD](https://img.shields.io/badge/FluxCD-GitOps-blue)](https://fluxcd.io/)
[![Kubernetes](https://img.shields.io/badge/Kubernetes-Cluster-326ce5)](https://kubernetes.io/)
[![License](https://img.shields.io/badge/License-MIT-green)](LICENSE)
[![Renovate](https://img.shields.io/github/actions/workflow/status/marcinjurczak/homelab/renovate.yaml?branch=main&label=Renovate&color=blue)](https://github.com/marcinjurczak/homelab/actions/workflows/renovate.yaml)

[![Age](https://kromgo.turbo.ac/badges/cluster_birth_age)](https://github.com/home-operations/kromgo)&nbsp;&nbsp;
[![Uptime](https://kromgo.turbo.ac/badges/cluster_uptime_age)](https://github.com/home-operations/kromgo)&nbsp;&nbsp;
[![Nodes](https://kromgo.turbo.ac/badges/cluster_node_count)](https://github.com/home-operations/kromgo)&nbsp;&nbsp;
[![Pods](https://kromgo.turbo.ac/badges/cluster_pod_count)](https://github.com/home-operations/kromgo)&nbsp;&nbsp;
[![CPU](https://kromgo.turbo.ac/badges/cluster_cpu_usage)](https://github.com/home-operations/kromgo)&nbsp;&nbsp;
[![Memory](https://kromgo.turbo.ac/badges/cluster_memory_usage)](https://github.com/home-operations/kromgo)&nbsp;&nbsp;
[![Power](https://kromgo.turbo.ac/badges/cluster_power_usage)](https://github.com/home-operations/kromgo)

A single source of truth for my Kubernetes homelab, continuously reconciled by **FluxCD** to match the declarations in this repository.

---

## 🚀 Quick Overview

This repository contains complete infrastructure and application definitions
for a self-hosted Kubernetes cluster. All changes are made through Git,
with FluxCD automatically applying them to the cluster.

### Core Technologies

| Component        | Technology                                                                                                                                               | Purpose                                     |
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
├── clusters/homelab/              # Flux entry point
│   ├── infrastructure.yaml        # Infrastructure Kustomizations
│   ├── apps.yaml                  # Applications Kustomization
│   ├── artifacts.yaml             # External artifacts
│   └── flux-system/               # Flux bootstrap manifests
├── infrastructure/
│   ├── controllers/               # Helm charts & operators
│   │   ├── sources/               # Flux source controllers
│   │   ├── cert-manager/          # Certificate management
│   │   ├── traefik/               # Ingress controller
│   │   ├── cnpg/                  # PostgreSQL operator
│   │   ├── reflector/             # Secret reflection
│   │   ├── pihole/                # DNS server
│   │   ├── nfs-subdir-external-provisioner/  # NFS storage
│   │   ├── longhorn/              # Block storage
│   │   ├── kube-prometheus-stack/ # Monitoring stack
│   │   ├── logging/               # Loki + Alloy
│   │   ├── tailscale/             # VPN operator
│   │   ├── arc-systems/           # CI/CD runners
│   │   ├── kured/                 # Reboot daemon
│   │   ├── k6-operator/           # k6 load test operator
│   │   └── authentik/             # Identity provider
│   └── configs/                   # Configuration manifests
│       ├── coredns/               # Cluster DNS
│       ├── cert-manager/          # Certificate resources
│       ├── traefik/               # Ingress configuration
│       ├── longhorn/              # Storage settings
│       ├── notifications/         # Discord alerts
│       ├── kube-prometheus-stack/ # Monitoring config
│       ├── logging/               # Log aggregation
│       └── authentik/             # SSO app wiring
├── apps/                          # User applications
│   ├── gatus/                     # Health monitoring
│   ├── media/                     # Media stack
│   ├── immich/                    # Photo management
│   ├── mealie/                    # Recipe manager
│   ├── pgadmin/                   # PostgreSQL administration
│   ├── gotify/                    # Notification server
│   ├── arc-runners/               # Self-hosted runners
│   ├── k6/                        # Load test scripts
│   ├── minecraft/                 # Game server
│   ├── nextcloud/                 # File sync
│   └── stirling-pdf/              # PDF tools
├── ansible/                       # Node management
├── .sops.yaml                     # SOPS encryption config
├── renovate.json                  # Renovate configuration
└── ARCHITECTURE.md                # Detailed architecture docs
```

### Reconciliation Order

FluxCD applies changes in a specific order to ensure dependencies are met:

```text
namespaces → infrastructure/controllers → infrastructure/configs → apps
```

---

## 🔒 Secrets Management

All sensitive information (API tokens, passwords) is encrypted using **SOPS**
and **Age**. Encrypted secrets are safely committed to this repository.
Flux decrypts them on the fly inside the cluster using an `age` key
stored in the `flux-system` namespace.

### Editing Secrets

**Edit an existing secret:**

```bash
sops apps/<app>/<secret>.yaml
```

**Encrypt a new secret:**

```bash
sops -e --in-place new-secret.yaml
```

The `.sops.yaml` configuration automatically targets the correct `data` and `stringData` fields for Kubernetes secrets.

---

## 🚀 Adding a New Application

### Step-by-Step Guide

1. **Create application directory**

   ```bash
   mkdir apps/my-app
   ```

2. **Add manifests** (at minimum):
   - `helmrelease.yaml` - Helm release definition
   - `ingressroute.yaml` - Traefik ingress configuration

3. **Handle secrets** (if needed):

   ```bash
   sops apps/my-app/my-app-secret.yaml
   ```

4. **Create kustomization.yaml**:

   ```yaml
   apiVersion: kustomize.config.k8s.io/v1beta1
   kind: Kustomization
   resources:
     - helmrelease.yaml
     - ingressroute.yaml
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

## 📦 Releases

### Active Infrastructure Releases

| Area         | Releases                                                       | Purpose                                   |
| ------------ | -------------------------------------------------------------- | ----------------------------------------- |
| Ingress      | Traefik                                                        | External routing and reverse proxy        |
| Certificates | cert-manager                                                   | Let's Encrypt certificates via Cloudflare |
| Databases    | CloudNativePG                                                  | PostgreSQL operator and admission webhook |
| Storage      | Longhorn, snapshot-controller, NFS subdir provisioner          | Block storage, snapshots, and NFS claims  |
| DNS          | Pi-hole                                                        | LAN DNS and ad blocking                   |
| Networking   | Tailscale operator                                             | Private mesh access                       |
| Monitoring   | kube-prometheus-stack                                          | Prometheus, Alertmanager, and Grafana     |
| Logging      | Loki, Alloy, RustFS                                            | Logs and S3-compatible log storage        |
| Automation   | ARC controller, ARC runner sets, kured, reflector, k6-operator | Runners, reboots, secret sync, load tests |

### Active Application Releases

| App         | Purpose                                                        |
| ----------- | -------------------------------------------------------------- |
| Gatus       | Health checks and uptime dashboard                             |
| Gotify      | Notification server                                            |
| Immich      | Photo and video management                                     |
| Mealie      | Recipe management                                              |
| pgAdmin     | PostgreSQL administration for app databases                    |
| ARC runners | Self-hosted GitHub Actions runner sets for x64 and ARM64       |
| Media stack | Jellyfin, Seerr, Sonarr, Radarr, Bazarr, Prowlarr, qBittorrent |

### Optional or Staged Releases

These manifests exist in the repo but are commented out in the root Kustomizations:

| Release      | Location                                |
| ------------ | --------------------------------------- |
| Authentik    | `infrastructure/controllers/authentik/` |
| k6 tests     | `apps/k6/`                              |
| Minecraft    | `apps/minecraft/`                       |
| Nextcloud    | `apps/nextcloud/`                       |
| Stirling PDF | `apps/stirling-pdf/`                    |

---

## 🔧 Cluster Prerequisites

If setting up from scratch, the following must be manually configured on the cluster before installing Flux:

| Requirement         | Details                                              |
| ------------------- | ---------------------------------------------------- |
| **Node Labels**     | `node-type=minipc`, `node-type=rpi`                  |
| **MetalLB IPs**     | `192.168.1.100` (Traefik), `192.168.1.101` (Pi-hole) |
| **Age Key**         | Secret named `sops-age` in `flux-system` namespace   |
| **Git Credentials** | Flux needs access to read this repository            |

---

## 🔔 Notifications

Flux sends reconciliation events to Discord:

- **Info Channel**: All reconciliation events (success + warnings)
- **Error Channel**: Only errors (excludes transient GitHub lookup failures)

### Configuration

Set these environment variables before encrypting `discord-webhook-secret.yaml`:

- `DISCORD_WEBHOOK_ID` - Discord webhook ID
- `DISCORD_WEBHOOK_TOKEN` - Discord webhook token

---

## 🔄 Automated Updates

[Renovate](https://github.com/renovatebot/renovate) automatically creates pull requests for:

- Helm chart versions (via Flux HelmReleases)
- Container image tags (custom regex on `repository:` + `tag:` patterns)
- GitHub Actions versions

### Configuration

Located in `renovate.json`:

- Groups all non-major updates together
- Auto-merges minor, patch, pin, and digest updates
- Runs daily at 4:00 AM on self-hosted arc-runners

---

---

## 🧪 Testing & Validation

Before committing changes, you can run several local checks to ensure the manifests are correct:

- **Linting**: Run `./scripts/lint.sh` to check for formatting, shell, YAML, and markdown errors.
- **Validation**: Run `./scripts/validate.sh` to validate Flux CRDs and Kustomize overlays.
- **End-to-End (E2E)**: Use `./scripts/e2e.sh` to reproduce the deployment flow on a local `kind` cluster.
  - `./scripts/e2e.sh full` - Create cluster and sync repo.
  - `./scripts/e2e.sh resync` - Push local changes and force-reconcile.

These local scripts mirror the checks performed in the GitHub Actions CI pipelines.

---

## ⚙️ GitHub Actions Workflows

This repository uses GitHub Actions for CI and automation.

- **`.github/workflows/lint.yaml`**
  - Runs lint checks for Ansible, Markdown, shell scripts, YAML, and Kubernetes manifests.
  - Uses path filtering so only relevant jobs run for the files changed.
  - Always runs in full for `workflow_dispatch` and when the lint workflow itself is changed.

- **`.github/workflows/test.yaml`**
  - Validates Kubernetes manifests using `scripts/validate.sh`.
  - Triggers on `apps/`, `clusters/`, `infrastructure/` changes and its own workflow file.

- **`.github/workflows/e2e.yaml`**
  - Runs a full end-to-end Flux/CD install in Kind.
  - Triggers only for cluster/app infrastructure changes and its own workflow file.

- **`.github/workflows/renovate.yaml`**
  - Runs Renovate on a schedule and on manual dispatch.

This keeps CI targeted and avoids unnecessary heavy runs when unrelated files change.

---

## 🛠️ Node Management

Cluster nodes are managed via Ansible:

```bash
# Update all nodes
ansible-playbook ansible/update_nodes.yml
```

- **Inventory**: `ansible/inventory.ini`
- **Playbook**: `ansible/update_nodes.yml`
- **Node Types**: `minipc`, `rpi`

---

## 📊 Monitoring & Observability

The cluster includes comprehensive monitoring:

| Stack       | Components           |
| ----------- | -------------------- |
| **Metrics** | Prometheus + Grafana |
| **Logs**    | Loki + Alloy         |
| **Health**  | Gatus                |
| **Alerts**  | Discord webhooks     |

Access dashboards through Grafana, and health status via Gatus.

---

## 📖 Documentation

- **[ARCHITECTURE.md](ARCHITECTURE.md)** - Detailed architecture diagrams and component relationships
- **[FluxCD Documentation](https://fluxcd.io/docs/)** - GitOps operator documentation
- **[Kubernetes Documentation](https://kubernetes.io/docs/)** - Cluster orchestration

---

## 🤝 Contributing

This is a personal homelab repository, but suggestions and improvements are welcome through issues and pull requests.

---

## 📄 License

MIT License - feel free to use this as a reference for your own homelab setup.

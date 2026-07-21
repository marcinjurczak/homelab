# 🏠 Homelab GitOps Cluster

## Overview

Production-grade Kubernetes cluster managed entirely via GitOps.

[![FluxCD](https://img.shields.io/badge/FluxCD-GitOps-blue)](https://fluxcd.io/)
[![Kubernetes](https://img.shields.io/badge/Kubernetes-Cluster-326ce5)](https://kubernetes.io/)
[![License](https://img.shields.io/badge/License-MIT-green)](LICENSE)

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
│   │   └── kured/                 # Reboot daemon
│   └── configs/                   # Configuration manifests
│       ├── coredns/               # Cluster DNS
│       ├── cert-manager/          # Certificate resources
│       ├── traefik/               # Ingress configuration
│       ├── longhorn/              # Storage settings
│       ├── notifications/         # Discord alerts
│       ├── kube-prometheus-stack/ # Monitoring config
│       └── logging/               # Log aggregation
├── apps/                          # User applications
│   ├── gatus/                     # Health monitoring
│   ├── media/                     # Media stack
│   ├── immich/                    # Photo management
│   ├── mealie/                    # Recipe manager
│   ├── gotify/                    # Notification server
│   ├── arc-runners/               # Self-hosted runners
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
sops apps/pihole/pihole-secret.yaml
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

## 🔧 Cluster Prerequisites

If setting up from scratch, the following must be manually configured on the cluster before installing Flux:

| Requirement         | Details                                              |
| ------------------- | ---------------------------------------------------- |
| **Node Labels**     | `node-type=minipc`, `node-type=rpi`                  |
| **MetalLB IPs**     | `192.168.0.211` (Traefik), `192.168.0.212` (Pi-hole) |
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

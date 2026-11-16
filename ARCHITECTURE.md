# Homelab Architecture Diagram

## GitOps Reconciliation Flow

```mermaid
graph TD
    A[Git Repository] -->|FluxCD watches| B[Flux System]
    A -->|Webhook Trigger| B
    B -->|Reconciles| C[infrastructure/controllers]
    C -->|Installs Operators| D[infrastructure/configs]
    D -->|Configures Services| E[apps]

    C --> C1[sources]
    C --> C2[cert-manager]
    C --> C3[traefik]
    C --> C4[cnpg]
    C --> C5[reflector]
    C --> C6[blocky]
    C --> C7[nfs-subdir-external-provisioner]
    C --> C8[longhorn]
    C --> C9[kube-prometheus-stack]
    C --> C10[logging]
    C --> C11[tailscale]
    C --> C12[arc-systems]
    C --> C13[kured]
    C --> C14[k6-operator]
    C --> C15[authentik]

    D --> D1[coredns]
    D --> D2[cert-manager-config]
    D --> D3[traefik-config]
    D --> D4[longhorn-config]
    D --> D5[notifications]
    D --> D6[kube-prometheus-stack-config]
    D --> D7[logging-config]
    D --> D8[authentik-config]

    E --> E1[gatus]
    E --> E2[media]
    E --> E3[immich]
    E --> E4[mealie]
    E --> E5[pgadmin]
    E --> E6[gotify]
    E --> E7[arc-runners]
    E --> E8[minecraft]
    E --> E9[nextcloud]
    E --> E10[stirling-pdf]
    E --> E11[k6]
    E --> E12[home-assistant]

    style A fill:#e1f5ff
    style B fill:#ffe1e1
    style C fill:#e1ffe1
    style D fill:#fff4e1
    style E fill:#f4e1ff
```

## Component Overview

### FluxCD GitOps Controller

- **Entry Point**: `clusters/homelab/`
- **Reconciliation Interval**: Every 10 minutes
- **Dependency Chain**: `infra-controllers` $\rightarrow$ `infra-configs` $\rightarrow$ `apps`
- **Secret Decryption**: SOPS + Age (key stored in `flux-system` namespace)

### Infrastructure Controllers

Helm charts and operators that provide core cluster capabilities:

- **sources**: Flux source controllers
- **cert-manager**: TLS certificate management with Let's Encrypt & Cloudflare DNS-01
- **traefik**: Ingress controller and reverse proxy
- **cnpg**: CloudNativePG PostgreSQL operator
- **reflector**: Kubernetes secret reflection
- **blocky**: Fast, stateless DNS proxy and ad blocker
- **nfs-subdir-external-provisioner**: NFS storage provisioning
- **longhorn**: Distributed block storage
- **kube-prometheus-stack**: Prometheus monitoring and Grafana dashboards
- **logging**: Loki log aggregation and Alloy
- **tailscale**: Secure VPN mesh via operator
- **arc-systems**: GitHub Actions self-hosted runners
- **kured**: Kubernetes reboot daemon
- **k6-operator**: Kubernetes operator for running k6 load tests
- **authentik**: Identity provider and SSO platform
- **snapshot-controller**: VolumeSnapshot support installed under Longhorn

### Infrastructure Configs

Configuration manifests for the controllers:

- **coredns**: Cluster DNS configuration
- **cert-manager**: ClusterIssuer and certificate resources
- **traefik**: IngressRoute, Middleware, and TLS config
- **longhorn**: StorageClass and volume settings
- **notifications**: Discord webhook for Flux alerts
- **github-webhook**: GitHub webhook receiver for instant reconciliation
- **kube-prometheus-stack**: Prometheus rules, Grafana dashboards
- **logging**: Loki and Alloy configuration
- **tailscale**: Tailscale Connectors and API server ProxyGroup
- **authentik**: SSO application secrets and ingress wiring

### Applications

User-facing services deployed via Helm releases:

- **gatus**: Health monitoring and uptime dashboard
- **media**: Media stack with Jellyfin, Seerr, Sonarr, Radarr, Bazarr, Prowlarr, and qBittorrent
- **immich**: Photo and video management
- **mealie**: Recipe management
- **pgadmin**: PostgreSQL administration for app databases
- **gotify**: Notification server
- **arc-runners**: Self-hosted CI/CD runners
- **k6**: Load test scripts and optional test runs (present but not enabled in the root Kustomization)
- **minecraft**: Minecraft server
- **nextcloud**: File synchronization and sharing
- **stirling-pdf**: PDF manipulation tools
- **home-assistant**: Home automation and control

## Release Inventory

### Active Infrastructure Releases

| Area         | Helm releases                                                                                       | Notes                                       |
| ------------ | --------------------------------------------------------------------------------------------------- | ------------------------------------------- |
| Ingress      | `traefik`                                                                                           | External routing via Traefik CRDs           |
| Certificates | `cert-manager`                                                                                      | Let's Encrypt and Cloudflare DNS-01         |
| Databases    | `cnpg`                                                                                              | CloudNativePG operator and webhook          |
| Storage      | `longhorn`, `snapshot-controller`, `nfs-subdir-external-provisioner`                                | Block storage, snapshots, and NFS PVCs      |
| DNS          | `blocky`                                                                                            | DNS and ad blocking                         |
| Networking   | `tailscale-operator`, `metallb`, `cloudflared`                                                        | Tailscale mesh, LoadBalancer IPs, tunnels   |
| Monitoring   | `kube-prometheus-stack`, `kromgo`                                                                   | Prometheus, Alertmanager, Grafana, metrics  |
| Logging      | `loki`, `alloy`, `rustfs`                                                                           | Logs and S3-compatible object storage       |
| GitOps       | `flux-operator`                                                                                     | Flux CD operator and web UI                 |
| Identity     | `authentik`                                                                                         | Identity provider and SSO platform          |
| Automation   | `arc-controller`, `arc-runner-set-x64`, `arc-runner-set-arm64`, `kured`, `reflector`, `k6-operator` | CI, reboot, secret sync, test orchestration |

### Active Application Releases

| Release          | Location               | Purpose                     |
| ---------------- | ---------------------- | --------------------------- |
| `gatus`          | `apps/gatus/`          | Uptime and health dashboard |
| `gotify`         | `apps/gotify/`         | Notification server         |
| `immich`         | `apps/immich/`         | Photo and video management  |
| `mealie`         | `apps/mealie/`         | Recipe management           |
| `pgadmin`        | `apps/pgadmin/`        | PostgreSQL administration   |
| `jellyfin`       | `apps/media/jellyfin/` | Media server                |
| `seerr`          | `apps/media/seerr/`    | Media request management    |
| `home-assistant` | `apps/home-assistant/` | Home automation and control |
| `grafana-mcp`    | `apps/grafana-mcp/`    | Grafana MCP server          |

The media stack also includes manifest-based deployments for Sonarr, Radarr, Bazarr, Prowlarr, and qBittorrent.

### Optional or Staged Releases

These releases have manifests in the repository but are currently commented out from the root Kustomizations:

| Release        | Location                |
| -------------- | ----------------------- |
| `k6` tests     | `apps/k6/`              |
| `minecraft`    | `apps/minecraft/`       |
| `nextcloud`    | `apps/nextcloud/`       |
| `stirling-pdf` | `apps/stirling-pdf/`    |

## Secrets Management

```mermaid
graph LR
    A[Developer] -->|sops edit| B[Encrypted Secret.yaml]
    B -->|Git commit| A
    B -->|Flux pulls| C[Cluster]
    C -->|SOPS decrypts| D[sops-age Secret]
    D -->|Age key| E[Decrypted Secret]

    style B fill:#ffe1e1
    style D fill:#e1ffe1
    style E fill:#fff4e1
```

- **Tool**: SOPS (Mozilla sops)
- **Encryption**: Age (age1rpj7y96m787940zmw9h5xyvmzus596crh7qj2wv50kfgknhspehs659hq4)
- **Target Fields**: `data` and `stringData` in Kubernetes secrets
- **Cluster Key**: Stored as `sops-age` secret in `flux-system` namespace

## Automated Updates

```mermaid
graph TD
    A[Renovate Bot] -->|Daily 4:00 AM| B[Scans Repository]
    B --> C[Helm Chart Versions]
    B --> D[Container Image Tags]
    B --> E[GitHub Actions]
    C --> F[Creates PR]
    D --> F
    E --> F
    F -->|Manual review| G[Minor/Patch/Digest]
    F -->|Manual review| H[Major Updates]

    style A fill:#e1f5ff
    style F fill:#ffe1e1
    style G fill:#e1ffe1
```

- **Scheduler**: Daily at 4:00 AM
- **Runner**: Self-hosted arc-runners
- **Auto-merge**: Disabled (`automerge: false`); all PRs require manual review
- **Manual Review**: All updates (minor, patch, pin, digest, and major)
- **Config**: `renovate.json`

## Node Management

```mermaid
graph LR
    A[Ansible Playbook] -->|SSH| B[Cluster Nodes]
    B --> B1[minipc]
    B --> B2[rpi]
    A -->|update_nodes.yml| C[System Updates]

    style A fill:#e1f5ff
    style B fill:#e1ffe1
```

- **Tool**: Ansible
- **Playbook**: `ansible/update_nodes.yml`
- **Inventory**: `ansible/inventory.ini`
- **Node Labels**: `node-type=minipc`, `node-type=rpi`

## Network Architecture

```mermaid
graph TD
    A[External Traffic] -->|MetalLB| B[192.168.0.211]
    B --> C[Traefik LoadBalancer]
    C -->|IngressRoute| D[Applications]

    GH[GitHub] -->|Webhook| CF[Cloudflare Tunnel]
    CF -->|HTTP:80| FS[webhook-receiver.flux-system.svc]
    FS -->|Route| NC[notification-controller]
    NC -->|Trigger| B

    E[DNS Queries] -->|192.168.0.212| F[Blocky Primary LoadBalancer]
    E -->|192.168.0.213| F2[Blocky Secondary LoadBalancer]
    F --> G[Blocky HA Pods]
    F2 --> G
    G -->|DoT / DoH Upstream| H[Cloudflare/Quad9]
    I[VPN Mesh] -->|Tailscale Operator| J[Cluster Nodes]
    J -->|Private IPs| K[Applications]

    style B fill:#ffe1e1
    style F fill:#ffe1e1
    style F2 fill:#ffe1e1
    style I fill:#e1f5ff
```

- **LoadBalancer IPs**: MetalLB reserved
  - Traefik: `192.168.0.211`
  - Blocky Primary: `192.168.0.212`
  - Blocky Secondary: `192.168.0.213`
- **Ingress**: Traefik with TLS via cert-manager
- **DNS**: Blocky with Cloudflare DNS-01 for certificates
- **VPN**: Tailscale operator for secure mesh networking
- **API Access**: Kubernetes API server reachable over the tailnet via the Tailscale API server proxy (`ProxyGroup: homelab`, `https://homelab.<tailnet>.ts.net`)

## Monitoring & Observability

```mermaid
graph TD
    A[Applications] -->|Metrics| B[Prometheus]
    A -->|Logs| C[Loki]
    B -->|Dashboards| D[Grafana]
    C --> D
    E[Alloy] -->|Collects| B
    E -->|Collects| C
    F[Gatus] -->|Health Checks| A
    F -->|Uptime| D

    style B fill:#ffe1e1
    style C fill:#e1ffe1
    style D fill:#fff4e1
    style F fill:#f4e1ff
```

- **Metrics**: Prometheus + Grafana (kube-prometheus-stack)
- **Logs**: Loki + Alloy (logging stack)
- **Health**: Gatus for uptime monitoring
- **Alerts**: Discord webhooks for Flux reconciliation events

## File Structure

```text
homelab/
├── clusters/homelab/          # Flux entry point
│   ├── infrastructure.yaml    # Infrastructure Kustomizations
│   ├── apps.yaml              # Apps Kustomization
│   ├── artifacts.yaml         # External artifacts
│   └── flux-system/           # Flux bootstrap manifests
├── infrastructure/
│   ├── controllers/           # Helm charts/operators
│   │   ├── sources/
│   │   ├── cert-manager/
│   │   ├── traefik/
│   │   ├── cnpg/
│   │   ├── reflector/
│   │   ├── blocky/
│   │   ├── nfs-subdir-external-provisioner/
│   │   ├── longhorn/
│   │   ├── kube-prometheus-stack/
│   │   ├── logging/
│   │   ├── tailscale/
│   │   ├── arc-systems/
│   │   ├── kured/
│   │   ├── k6-operator/
│   │   └── authentik/
│   └── configs/               # Configuration manifests
│       ├── coredns/
│       ├── cert-manager/
│       ├── traefik/
│       ├── longhorn/
│       ├── notifications/
│       ├── kube-prometheus-stack/
│       ├── logging/
│       ├── tailscale/
│       └── authentik/
├── apps/                      # User applications
│   ├── gatus/
│   ├── media/
│   ├── immich/
│   ├── mealie/
│   ├── pgadmin/
│   ├── gotify/
│   ├── arc-runners/
│   ├── k6/
│   ├── minecraft/
│   ├── nextcloud/
│   └── stirling-pdf/
├── ansible/                   # Node management
│   ├── inventory.ini
│   └── update_nodes.yml
├── .sops.yaml                 # SOPS encryption config
├── renovate.json              # Renovate bot config
└── README.md                  # Documentation
```

## Key Design Patterns

1. **GitOps Single Source of Truth**: All cluster state declared in Git
2. **Dependency Management**: Ordered reconciliation (controllers → configs → apps)
3. **Secrets as Code**: Encrypted secrets committed to repository
4. **Helm Release Defaults**: Patches apply consistent upgrade/rollback strategies
5. **Drift Detection**: Enabled on all Helm releases for configuration consistency
6. **Automated Remediation**: Failed upgrades automatically retry with remediation

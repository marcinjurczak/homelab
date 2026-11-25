# Homelab Architecture Diagram

## GitOps Reconciliation Flow

```mermaid
graph TD
    A[Git Repository] -->|FluxCD watches| B[Flux System]
    A -->|Webhook Trigger| B
    B -->|Reconciles| B0[infrastructure/bootstrap]
    B0 -->|Provides cluster-vars| C[infrastructure/controllers]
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
    C --> C16[cloudflared]
    C --> C17[metallb]
    C --> C18[zot]
    C --> C19[flux-system]
    C --> C20[coredns]

    D --> D2[cert-manager-config]
    D --> D3[traefik-config]
    D --> D4[longhorn-config]
    D --> D5[notifications]
    D --> D6[kube-prometheus-stack-config]
    D --> D7[logging-config]
    D --> D8[authentik-config]
    D --> D9[metallb-config]
    D --> D10[github-webhook]
    D --> D11[flux-system-config]
    D --> D12[blocky-config]
    D --> D13[tailscale-config]

    E --> E1[gatus]
    E --> E2[media]
    E --> E3[immich]
    E --> E4[mealie]
    E --> E5[pgadmin]
    E --> E6[gotify]
    E --> E7[arc-runners]
    E --> E8[home-assistant]
    E --> E9[k6]
    E --> E10[grafana-mcp]
    E --> E11[n8n]

    style A fill:#e1f5ff
    style B fill:#ffe1e1
    style B0 fill:#eef5ff
    style C fill:#e1ffe1
    style D fill:#fff4e1
    style E fill:#f4e1ff
```

## Component Overview

### FluxCD GitOps Controller

- **Entry Point**: `clusters/homelab/`
- **Git Sync**: Read-only SSH deploy key (`flux-system-ssh`), instant push via GitHub webhook + `30m` fallback poll
- **Reconciliation Interval**: Every 10 minutes (`20m` Kustomization timeout)
- **Dependency Chain**: `bootstrap` $\rightarrow$ `infra-controllers` $\rightarrow$ `infra-configs` $\rightarrow$ `apps`
- **Placement & Priority**: Flux controllers pinned to `minipc` nodes with `system-cluster-critical` priority
- **Supply Chain**: Keyless Cosign verification on `OCIRepository/flux-operator`
- **Secret Decryption**: SOPS + Age (key stored in `flux-system` namespace)

### Infrastructure Controllers

Helm charts and operators that provide core cluster capabilities:

- **sources**: Flux source repositories (`HelmRepository` and `OCIRepository`)
- **coredns**: Cluster DNS with split-horizon rewrite (replaces k3s built-in addon)
- **cert-manager**: TLS certificate management with Let's Encrypt & Cloudflare DNS-01
- **traefik**: Ingress controller and reverse proxy
- **cnpg**: CloudNativePG PostgreSQL operator
- **reflector**: Kubernetes secret reflection
- **blocky**: Fast, stateless DNS proxy and ad blocker
- **nfs-subdir-external-provisioner**: NFS storage provisioning
- **cloudflared**: Cloudflare Tunnel connector for GitHub webhook delivery
- **longhorn**: Distributed block storage
- **kube-prometheus-stack**: Prometheus monitoring, Alertmanager, Grafana, and Kromgo
- **logging**: Loki log aggregation and RustFS S3-compatible object storage
- **tailscale**: Secure VPN mesh via operator
- **metallb**: Bare-metal LoadBalancer IP management
- **arc-systems**: GitHub Actions self-hosted runner controller
- **kured**: Kubernetes reboot daemon
- **k6-operator**: Kubernetes operator for running k6 load tests
- **zot**: OCI container registry and pull-through cache
- **flux-system**: Flux Operator and web UI
- **snapshot-controller**: VolumeSnapshot support installed under Longhorn

### Infrastructure Configs

Configuration manifests for the controllers:

- **cert-manager**: ClusterIssuer and certificate resources
- **traefik**: IngressRoute, Middleware, and TLS config
- **metallb**: LoadBalancer IPAddressPool and L2Advertisement
- **longhorn**: IngressRoute and middleware configuration
- **notifications**: Discord webhook for Flux alerts
- **github-webhook**: GitHub webhook receiver for instant reconciliation
- **flux-system**: Flux Operator web UI ingress, `ServiceMonitor` (flux-operator), and `PodMonitor` (Flux toolkit controllers)
- **kube-prometheus-stack**: Prometheus rules (including `flux-alerts` for Flux control-plane health), Grafana dashboards, and ingresses
- **logging**: Alloy log collector HelmRelease and ConfigMap, plus RustFS ingress
- **blocky**: Prometheus ServiceMonitor for Blocky metrics
- **tailscale**: Tailscale Connectors, API server ProxyGroup, and RBAC
- **authentik**: Authentik HelmRelease, its CloudNativePG `Cluster`, blueprints, and IngressRoute (reconciles after the CNPG operator is installed)

### Applications

User-facing services deployed via Flux:

- **gatus**: Health monitoring and uptime dashboard
- **media**: Media stack with Jellyfin, Sonarr, Radarr, Lidarr, Bazarr, Prowlarr, Navidrome, qBittorrent, qui, slskd, and Soularr (`seerr` is staged/commented out)
- **immich**: Photo and video management
- **mealie**: Recipe management
- **pgadmin**: PostgreSQL administration for app databases
- **gotify**: Notification server
- **home-assistant**: Home automation and control
- **arc-runners**: Self-hosted CI/CD runners (`x64` and `arm64`)
- **k6**: Load testing namespace (enabled in `apps/kustomization.yaml`; individual test runs under `apps/k6/tests/` are commented out for manual execution)
- **grafana-mcp**: Grafana MCP server
- **n8n**: Workflow automation

## Release Inventory

### Active Infrastructure Releases

| Area         | Helm releases                                                                                       | Notes                                       |
| ------------ | --------------------------------------------------------------------------------------------------- | ------------------------------------------- |
| Ingress      | `traefik`                                                                                           | External routing via Traefik CRDs           |
| Certificates | `cert-manager`                                                                                      | Let's Encrypt and Cloudflare DNS-01         |
| Databases    | `cnpg`                                                                                              | CloudNativePG operator and webhook          |
| Storage      | `longhorn`, `snapshot-controller`, `nfs-subdir-external-provisioner`                                | Block storage, snapshots, and NFS PVCs      |
| DNS          | `coredns`, `blocky`                                                                                 | Cluster DNS and network ad blocking         |
| Networking   | `tailscale-operator`, `metallb`, `cloudflared`                                                        | Tailscale mesh, LoadBalancer IPs, tunnels   |
| Monitoring   | `kube-prometheus-stack`, `kromgo`                                                                   | Prometheus, Alertmanager, Grafana, metrics  |
| Logging      | `loki`, `alloy`, `rustfs`                                                                           | Logs and S3-compatible object storage       |
| Registry     | `zot`                                                                                               | OCI container registry & pull-through cache |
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
| `home-assistant` | `apps/home-assistant/` | Home automation and control |
| `grafana-mcp`    | `apps/grafana-mcp/`    | Grafana MCP server          |
| `n8n`            | `apps/n8n/`            | Workflow automation         |

The media stack also includes manifest-based deployments for Sonarr, Radarr, Lidarr, Bazarr, Prowlarr, Navidrome, qBittorrent, qui, slskd, and Soularr.

### Optional or Staged Releases

These releases have manifests in the repository but are currently commented out in their Kustomizations:

| Release        | Location             | Notes                                                     |
| -------------- | -------------------- | --------------------------------------------------------- |
| `k6` tests     | `apps/k6/tests/`     | Namespace enabled in `apps/`; tests commented out in `k6` |
| `seerr`        | `apps/media/seerr/`  | Commented out in `apps/media/kustomization.yaml`          |
| `minecraft`    | `apps/minecraft/`    | Commented out in `apps/kustomization.yaml`                |
| `nextcloud`    | `apps/nextcloud/`    | Commented out in `apps/kustomization.yaml`                |
| `stirling-pdf` | `apps/stirling-pdf/` | Commented out in `apps/kustomization.yaml`               |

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
    A -->|update_nodes.yml| C[OS Package Updates]
    S[system-upgrade-controller] -->|k3s Plans| B

    style A fill:#e1f5ff
    style B fill:#e1ffe1
    style S fill:#fff4e1
```

- **OS updates**: Ansible
  - **Playbook**: `ansible/update_nodes.yml`
  - **Inventory**: `ansible/inventory.ini`
- **k3s upgrades**: [system-upgrade-controller](https://github.com/rancher/system-upgrade-controller) in `system-upgrade` (`server-plan`/`agent-plan`, out-of-band)
- **Node Labels**: `is-minipc=true`, `is-rpi=true`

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
- **Alerts**:
  - Prometheus rules → Alertmanager → Discord (includes `flux-alerts` for reconciliation failures, stuck/suspended resources, controller errors, and availability)
  - Flux `notification-controller` → Discord for Flux reconciliation events

## File Structure

```text
homelab/
├── clusters/homelab/          # Flux entry point
│   ├── bootstrap.yaml         # Bootstrap Kustomization (cluster-vars)
│   ├── infrastructure.yaml    # Infrastructure Kustomizations
│   ├── apps.yaml              # Apps Kustomization
│   ├── artifacts.yaml         # External artifacts (ArtifactGenerator)
│   └── flux-system/           # FluxInstance manifests
├── infrastructure/
│   ├── bootstrap/             # Global postBuild substitution variables
│   ├── controllers/           # Helm charts/operators
│   │   ├── sources/
│   │   ├── coredns/
│   │   ├── cert-manager/
│   │   ├── traefik/
│   │   ├── cnpg/
│   │   ├── reflector/
│   │   ├── blocky/
│   │   ├── nfs-subdir-external-provisioner/
│   │   ├── cloudflared/
│   │   ├── longhorn/
│   │   ├── kube-prometheus-stack/
│   │   ├── logging/
│   │   ├── tailscale/
│   │   ├── metallb/
│   │   ├── arc-systems/
│   │   ├── kured/
│   │   ├── k6-operator/
│   │   ├── zot/
│   │   └── flux-system/
│   └── configs/               # Configuration manifests
│       ├── cert-manager/
│       ├── traefik/
│       ├── metallb/
│       ├── longhorn/
│       ├── notifications/
│       ├── github-webhook/
│       ├── flux-system/
│       ├── authentik/
│       ├── kube-prometheus-stack/
│       ├── logging/
│       ├── blocky/
│       └── tailscale/
├── apps/                      # User applications
│   ├── gatus/
│   ├── media/
│   ├── immich/
│   ├── mealie/
│   ├── pgadmin/
│   ├── gotify/
│   ├── home-assistant/
│   ├── arc-runners/
│   ├── k6/
│   ├── grafana-mcp/
│   ├── n8n/
│   ├── minecraft/             # Staged (commented out)
│   ├── nextcloud/             # Staged (commented out)
│   └── stirling-pdf/          # Staged (commented out)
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
4. **Helm Release Defaults**: Global patches enforce `15m` timeouts, `CreateReplace` CRDs, and `RetryOnFailure` (`retryInterval: 10m`)
5. **Drift Detection**: Enabled on all Helm releases for configuration consistency
6. **No Automatic Rollback**: Failed upgrades retry in place without auto-rollback (protecting forward-only DB/storage migrations) and alert via Prometheus/Discord

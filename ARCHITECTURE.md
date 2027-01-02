# Homelab Architecture Diagram

## GitOps Reconciliation Flow

```mermaid
graph TD
    A[Git Repository] -->|FluxCD watches| B[Flux System]
    A -->|Webhook Trigger| B
    B -->|Reconciles| B0[infrastructure/bootstrap]
    B0 -->|Provides cluster-vars| S[infrastructure/sources]
    S --> NET[infrastructure/network]
    S --> STO[infrastructure/storage]
    S --> CTL[infrastructure/controllers]

    NET --> GW[infrastructure/gateway]
    NET --> STOP[infrastructure/storage-plugins]
    STO --> STOP
    STOP --> OBS[infrastructure/observability]
    STOP --> PLAT[infrastructure/platform]
    CTL --> PLAT

    GW --> CFG[infrastructure/configs]
    OBS --> CFG
    PLAT --> CFG
    CFG -->|Configures Services| E[apps]

    NET --> N1[coredns]
    NET --> N2[metallb]
    NET --> N3[cert-manager]
    NET --> N4[reflector]
    NET --> N5[tailscale]

    STO --> ST1[cnpg]
    STO --> ST2[longhorn + snapshot-controller]
    STO --> ST3[nfs-subdir-external-provisioner]

    STOP --> SP1[cnpg-barman-cloud]
    STOP --> SP2[longhorn-storageclasses]

    CTL --> C1[flux-system]
    CTL --> C2[arc-systems]
    CTL --> C3[intel-gpu-plugin]
    CTL --> C4[k6-operator]
    CTL --> C5[kured]

    GW --> G1[metallb pools]
    GW --> G2[cert-manager issuers & TLS]
    GW --> G3[blocky]
    GW --> G4[traefik]
    GW --> G5[cloudflared]

    OBS --> O1[kube-prometheus-stack + grafana-postgres + kromgo + grafana-mcp]
    OBS --> O2[logging: rustfs + loki + alloy]

    PLAT --> P1[authentik + authentik-postgres + ldap outpost]
    PLAT --> P2[zot]
    PLAT --> P3[arc-runners]
    PLAT --> P4[pgadmin]

    CFG --> D1[IngressRoutes & Middlewares]
    CFG --> D2[ServiceMonitors & PodMonitors]
    CFG --> D3[PrometheusRules & Dashboards]
    CFG --> D4[Tailscale Connectors & ProxyGroup]
    CFG --> D5[Notifications, GitHub Webhook & k6]

    E --> E1[gatus]
    E --> E2[media]
    E --> E3[immich]
    E --> E4[mealie]
    E --> E5[gotify]
    E --> E6[home-assistant]
    E --> E7[n8n]
    E --> E8[vaultwarden]

    style A fill:#e1f5ff
    style B fill:#ffe1e1
    style B0 fill:#eef5ff
    style S fill:#eef5ff
    style NET fill:#e1ffe1
    style STO fill:#e1ffe1
    style STOP fill:#e1ffe1
    style CTL fill:#e1ffe1
    style GW fill:#e8f4ff
    style OBS fill:#e8f4ff
    style PLAT fill:#e8f4ff
    style CFG fill:#fff4e1
    style E fill:#f4e1ff
```

## Component Overview

### FluxCD GitOps Controller

- **Entry Point**: `clusters/homelab/`
- **Git Sync**: Read-only SSH deploy key (`flux-system-ssh`), instant push via GitHub webhook + `30m` fallback poll
- **Reconciliation Interval**: Every 10 minutes (`20m` Kustomization timeout)
- **Dependency Chain**: `bootstrap` $\rightarrow$ `infra-sources` $\rightarrow$ `{infra-network, infra-storage, infra-controllers}` $\rightarrow$
  `{infra-gateway (← network), infra-storage-plugins (← network, storage)}` $\rightarrow$
  `{infra-observability (← storage-plugins), infra-platform (← storage-plugins, controllers)}` $\rightarrow$ `infra-configs` $\rightarrow$ `apps`
- **Placement & Priority**: Flux controllers pinned to `minipc` nodes with `system-cluster-critical` priority
- **Supply Chain**: Keyless Cosign verification on `OCIRepository/flux-operator`
- **Secret Decryption**: SOPS + Age (key stored in `flux-system` namespace)

### Infrastructure Domains

Each top-level folder under `infrastructure/` maps 1:1 to a Flux `Kustomization`:

- **sources** (`infra-sources`): Upstream `HelmRepository` and `OCIRepository` sources
- **network** (`infra-network`): Stateless networking, DNS, TLS, and VPN operators (`coredns`, `metallb`, `cert-manager`, `reflector`, `tailscale`)
- **storage** (`infra-storage`): Storage provisioners and database operator (`cnpg`, `longhorn` + `snapshot-controller`, `nfs-subdir-external-provisioner`)
- **storage-plugins** (`infra-storage-plugins`): CNPG Barman Cloud plugin (`ObjectStore` CRD + S3 credentials) and pre-workload Longhorn `StorageClass`es
  (`longhorn-1rep`, `longhorn-2rep`)
- **controllers** (`infra-controllers`): Stateless node and workload operators (`flux-system`, `arc-systems`, `intel-gpu-plugin`, `k6-operator`, `kured`)
- **gateway** (`infra-gateway`): MetalLB IP pools, cert-manager issuers & wildcard TLS, `blocky`, `traefik`, and `cloudflared`
- **observability** (`infra-observability`): `kube-prometheus-stack` (+ `grafana-postgres` + `kromgo`), `grafana-mcp`, and `logging` (`rustfs`, `loki`, `alloy`)
- **platform** (`infra-platform`): Shared stateful platform & ops services (`authentik` + `authentik-postgres` with declarative ForwardAuth/OIDC blueprints,
  invite-only enrollment, per-app group RBAC, and the `ak-outpost-ldap` Jellyfin LDAP outpost; `zot`, `arc-runners`, `pgadmin`)
- **configs** (`infra-configs`, **zero `HelmRelease`s**): Declarative configurations only — `IngressRoute`s, `Middleware`s, `ServiceMonitor`s,
  `PodMonitor`s, `PrometheusRule`s, Grafana `Dashboard`s, Tailscale `Connector`s/`ProxyGroup`s, Flux `Alert`s, `github-webhook`, and `k6` test suites

### Applications

User-facing services deployed via Flux:

- **gatus**: Health monitoring and uptime dashboard
- **media**: Media stack with Jellyfin, Sonarr, Radarr, Lidarr, Bazarr, Prowlarr, Navidrome, qBittorrent, qui, slskd, and Soularr (`seerr` is staged/commented out)
- **immich**: Photo and video management
- **mealie**: Recipe management
- **gotify**: Notification server
- **home-assistant**: Home automation and control
- **n8n**: Workflow automation
- **vaultwarden**: Self-hosted Bitwarden-compatible password manager

## Release Inventory

### Active Infrastructure Releases

| Area         | Helm releases                                                                                       | Notes                                       |
| ------------ | --------------------------------------------------------------------------------------------------- | ------------------------------------------- |
| Ingress      | `traefik`                                                                                           | External routing via Traefik CRDs           |
| Certificates | `cert-manager`                                                                                      | Let's Encrypt and Cloudflare DNS-01         |
| Databases    | `cnpg`, `pgadmin`                                                                                   | CloudNativePG operator and DB admin UI      |
| Storage      | `longhorn`, `snapshot-controller`, `nfs-subdir-external-provisioner`                                | Block storage, snapshots, and NFS PVCs      |
| DNS          | `coredns`                                                                                           | Cluster DNS (split-horizon via Blocky)                                     |
| Networking   | `tailscale-operator`, `metallb`, `cloudflare-tunnel`                                                | Tailscale mesh, LoadBalancer IPs, tunnels                                  |
| Monitoring   | `kube-prometheus-stack`, `kromgo`, `grafana-mcp`                                                    | Prometheus, Alertmanager, Grafana, MCP                                     |
| Logging      | `loki`, `alloy`, `rustfs`                                                                           | Logs and S3-compatible object storage                                      |
| Registry     | `zot`                                                                                               | OCI container registry & pull-through cache                                |
| GitOps       | `flux-operator`                                                                                     | Flux CD operator and web UI                                                |
| Identity     | `authentik`                                                                                         | SSO, ForwardAuth, invite-only enrollment, per-app RBAC & Jellyfin LDAP outpost |
| Automation   | `arc-controller`, `arc-runner-set-x64`, `arc-runner-set-arm64`, `kured`, `reflector`, `k6-operator` | CI, reboot, secret sync, test orchestration                                |

Infrastructure also includes manifest-based workloads for Blocky (`infrastructure/gateway/blocky/`) and the Intel GPU device plugin
(`infrastructure/controllers/intel-gpu-plugin/`).

### Active Application Releases

| Release          | Location               | Purpose                     |
| ---------------- | ---------------------- | --------------------------- |
| `gatus`          | `apps/gatus/`          | Uptime and health dashboard |
| `gotify`         | `apps/gotify/`         | Notification server         |
| `immich`         | `apps/immich/`         | Photo and video management  |
| `mealie`         | `apps/mealie/`         | Recipe management           |
| `jellyfin`       | `apps/media/jellyfin/` | Media server                |
| `home-assistant`   | `apps/home-assistant/`   | Home automation and control         |
| `n8n`              | `apps/n8n/`              | Workflow automation                 |
| `vaultwarden`      | `apps/vaultwarden/`      | Password manager                    |

The media stack also includes manifest-based deployments for Sonarr, Radarr, Lidarr, Bazarr, Prowlarr, Navidrome, qBittorrent, qui, slskd, and Soularr.

### Optional or Staged Releases

These releases have manifests in the repository but are currently commented out in their Kustomizations:

| Release        | Location                       | Notes                                                                 |
| -------------- | ------------------------------ | --------------------------------------------------------------------- |
| `k6` tests     | `infrastructure/configs/k6/`   | Namespace enabled in `infra-configs`; tests commented out in `k6`     |
| `seerr`        | `apps/media/seerr/`            | Commented out in `apps/media/kustomization.yaml`                      |
| `minecraft`    | `apps/minecraft/`              | Commented out in `apps/kustomization.yaml`                            |
| `nextcloud`    | `apps/nextcloud/`              | Commented out in `apps/kustomization.yaml`                            |
| `stirling-pdf` | `apps/stirling-pdf/`           | Commented out in `apps/kustomization.yaml`                            |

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
- **Encryption**: Multi-recipient Age (`key_groups` in `.sops.yaml`: Flux cluster key + per-device operator keys)
- **Target Fields**: `data` and `stringData` in Kubernetes secrets
- **Cluster Key**: Stored as `sops-age` secret in `flux-system` namespace (dedicated cluster key, separate from workstation keys)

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
- **Runner**: `self-hosted` (`arc-runner-set-x64`, allowing direct queries to in-cluster Zot registry)
- **Public-Repo ARC Trust Boundary**: Self-hosted ARC runners (`arc-runner-set-x64`/`arm64`, `maxRunners: 4`) run under PSA `restricted` with
  `automountServiceAccountToken: false` and `arc-runners-egress-isolation` (blocking RFC1918/Tailscale/metadata/cluster pods except DNS and Zot). Because
  fork PRs control workflow YAML on `pull_request`, security relies on GitHub's **"Require approval for all outside collaborators"** fork-PR setting
  (never approve external fork PRs without inspecting `.github/workflows/**` and `scripts/**`), while in-workflow `runs-on:` checks route honest fork PRs
  to `ubuntu-latest`.
- **Auto-merge**: Disabled (`automerge: false`); all PRs require manual review
- **Manual Review**: All updates (minor, patch, pin, digest, and major)
- **Config**: `renovate.json`

## Node Management

```mermaid
graph LR
    A[Ansible Playbook] -->|SSH| B[Cluster Nodes]
    B --> B1[minipc]
    B --> B2[rpi]
    A -->|playbooks/update_nodes.yaml| C[OS Package Updates]
    S[system-upgrade-controller] -->|k3s Plans| B

    style A fill:#e1f5ff
    style B fill:#e1ffe1
    style S fill:#fff4e1
```

- **OS & node management**: Ansible (role-based layout under `ansible/`; see [ansible/README.md](ansible/README.md))
  - **Playbooks**: `playbooks/site.yaml` (tagged: `networking`, `sysctl`, `ssh`, `packages`, `k3s_addons`, `registries`), `playbooks/update_nodes.yaml`,
    `playbooks/etcd_s3_snapshots.yaml`
  - **Inventory & Config**: `ansible/inventory/hosts.yaml` (`ansible/inventory/hosts.yaml.example`), `ansible/inventory/group_vars/`, `ansible/ansible.cfg`, `ansible/requirements.yaml`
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
    NC -->|Trigger| SC["source-controller / GitRepository"]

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
    A[Workloads & Exporters] -->|Metrics| B[Prometheus]
    B -->|Dashboards| D[Grafana]
    B -->|Alerts| AM[Alertmanager]
    AM -->|Notifications| DC[Discord]
    AM -->|Watchdog Heartbeat| F[Gatus]
    N[Nodes & Pods] -->|Logs| E[Alloy]
    E -->|Push| C[Loki]
    C -->|Chunks & Index| R[RustFS S3]
    C -->|Log Queries| D
    F -->|Health Checks| A
    F -->|Alerts| DC
    F -->|Deadman & Alerts| GT[Gotify]
    FX[Flux] -->|Errors| DC
    FX -->|Deploy Annotations| D

    style B fill:#ffe1e1
    style C fill:#e1ffe1
    style D fill:#fff4e1
    style F fill:#f4e1ff
```

- **Metrics**: Prometheus + Grafana (`kube-prometheus-stack`)
- **Logs**: Alloy (host `/var/log` + journald + `/var/log/pods` CRI tailing) → Loki → RustFS (S3) → Grafana
- **Health**: Gatus for internal service & external HTTPS/TLS uptime monitoring → Discord & Gotify
- **Alerts**:
  - Prometheus rules → Alertmanager → Discord (includes `flux-alerts` and `observability-alerts`) + Gatus Watchdog deadman switch
  - Flux `notification-controller` → Discord (reconciliation errors) & Grafana (deploy annotations)
  - Optional automated alert-triage workflow templates live in `apps/n8n/workflows/` (currently disabled/unpublished; Alertmanager route muted)

## File Structure

```text
homelab/
├── clusters/homelab/          # Flux entry point (top-down kustomization.yaml + shared flux-defaults-patch.yaml)
│   ├── bootstrap.yaml         # Bootstrap Kustomization (cluster-vars)
│   ├── infrastructure/        # Infrastructure domain Kustomization waves
│   ├── apps.yaml              # Apps Kustomization
│   ├── artifacts.yaml         # External artifacts (ArtifactGenerator)
│   └── flux-system/           # FluxInstance manifests
├── infrastructure/
│   ├── bootstrap/             # Global postBuild substitution variables
│   ├── sources/               # HelmRepository & OCIRepository sources
│   ├── network/               # coredns, metallb, cert-manager, reflector, tailscale
│   ├── storage/               # cnpg, longhorn (+ snapshot-controller), nfs-subdir-external-provisioner
│   ├── storage-plugins/       # cnpg-barman-cloud, longhorn-storageclasses
│   ├── controllers/           # flux-system, arc-systems, intel-gpu-plugin, k6-operator, kured
│   ├── gateway/               # metallb pools, cert-manager issuers/TLS, blocky, traefik, cloudflared
│   ├── observability/         # kube-prometheus-stack (+ grafana-postgres, kromgo), grafana-mcp, logging (rustfs, loki, alloy)
│   ├── platform/              # authentik (+ authentik-postgres), zot, arc-runners, pgadmin
│   └── configs/               # Release-free configs (IngressRoutes, Monitors, Alerts, Dashboards, Tailscale, k6)
├── apps/                      # User applications
│   ├── gatus/
│   ├── media/
│   ├── immich/
│   ├── mealie/
│   ├── gotify/
│   ├── home-assistant/
│   ├── n8n/
│   ├── vaultwarden/
│   ├── minecraft/             # Staged (commented out)
│   ├── nextcloud/             # Staged (commented out)
│   └── stirling-pdf/          # Staged (commented out)
├── .github/                   # CI/CD workflows & Kind E2E config
│   ├── kind/
│   └── workflows/             # lint.yaml, test.yaml, e2e.yaml, trivy.yaml, terraform.yaml, renovate.yaml
├── ansible/                   # Node management (role-based)
│   ├── README.md
│   ├── ansible.cfg
│   ├── requirements.yaml
│   ├── inventory/
│   │   ├── hosts.yaml.example
│   │   └── group_vars/        # k3s_nodes.yaml, k3s_servers.yaml
│   ├── playbooks/             # site.yaml, update_nodes.yaml, etcd_s3_snapshots.yaml
│   └── roles/                 # networking, sysctl, ssh_hardening, os_packages, k3s_addons, k3s_registries, k3s_etcd_snapshots
├── terraform/                 # Out-of-band cloud IaC (excluded from Flux)
│   └── aws-backups/           # AWS S3 DR backup buckets (Standard + Glacier Deep Archive) & IAM
├── runbooks/                  # Operational incident runbooks
├── scripts/                   # Local lint, validate, and E2E scripts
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

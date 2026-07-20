# Homelab Architecture Diagram

## GitOps Reconciliation Flow

```mermaid
graph TD
    A[Git Repository] -->|FluxCD watches| B[Flux System]
    B -->|Reconciles| C[infrastructure/controllers]
    C -->|Installs Operators| D[infrastructure/configs]
    D -->|Configures Services| E[apps]
    
    C --> C1[sources]
    C --> C2[cert-manager]
    C --> C3[traefik]
    C --> C4[cnpg]
    C --> C5[reflector]
    C --> C6[pihole]
    C --> C7[nfs-subdir-external-provisioner]
    C --> C8[longhorn]
    C --> C9[kube-prometheus-stack]
    C --> C10[logging]
    C --> C11[tailscale]
    C --> C12[arc-systems]
    C --> C13[kured]
    
    D --> D1[coredns]
    D --> D2[cert-manager-config]
    D --> D3[traefik-config]
    D --> D4[longhorn-config]
    D --> D5[notifications]
    D --> D6[kube-prometheus-stack-config]
    D --> D7[logging-config]
    
    E --> E1[gatus]
    E --> E2[media]
    E --> E3[immich]
    E --> E4[mealie]
    E --> E5[gotify]
    E --> E6[arc-runners]
    E --> E7[minecraft]
    E --> E8[nextcloud]
    E --> E9[stirling-pdf]
    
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
- **Dependency Chain**: `infra-controllers` → `infra-configs` → `apps`
- **Secret Decryption**: SOPS + Age (key stored in `flux-system` namespace)

### Infrastructure Controllers

Helm charts and operators that provide core cluster capabilities:

- **sources**: Flux source controllers
- **cert-manager**: TLS certificate management with Let's Encrypt & Cloudflare DNS-01
- **traefik**: Ingress controller and reverse proxy
- **cnpg**: CloudNativePG PostgreSQL operator
- **reflector**: Kubernetes secret reflection
- **pihole**: DNS server and ad blocker
- **nfs-subdir-external-provisioner**: NFS storage provisioning
- **longhorn**: Distributed block storage
- **kube-prometheus-stack**: Prometheus monitoring and Grafana dashboards
- **logging**: Loki log aggregation and Alloy
- **tailscale**: Secure VPN mesh via operator
- **arc-systems**: GitHub Actions self-hosted runners
- **kured**: Kubernetes reboot daemon

### Infrastructure Configs

Configuration manifests for the controllers:

- **coredns**: Cluster DNS configuration
- **cert-manager**: ClusterIssuer and certificate resources
- **traefik**: IngressRoute, Middleware, and TLS config
- **longhorn**: StorageClass and volume settings
- **notifications**: Discord webhook for Flux alerts
- **kube-prometheus-stack**: Prometheus rules, Grafana dashboards
- **logging**: Loki and Alloy configuration

### Applications

User-facing services deployed via Helm releases:

- **gatus**: Health monitoring and uptime dashboard
- **media**: Media stack (Plex, Jellyfin, etc.)
- **immich**: Photo and video management
- **mealie**: Recipe management
- **gotify**: Notification server
- **arc-runners**: Self-hosted CI/CD runners
- **minecraft**: Minecraft server
- **nextcloud**: File synchronization and sharing
- **stirling-pdf**: PDF manipulation tools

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
    F -->|Auto-merge| G[Minor/Patch/Digest]
    F -->|Manual review| H[Major Updates]
    
    style A fill:#e1f5ff
    style F fill:#ffe1e1
    style G fill:#e1ffe1
```

- **Scheduler**: Daily at 4:00 AM
- **Runner**: Self-hosted arc-runners
- **Auto-merge**: Minor, patch, pin, and digest updates
- **Manual Review**: Major version updates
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
    A[External Traffic] -->|MetalLB| B[192.168.1.100]
    B --> C[Traefik LoadBalancer]
    C -->|IngressRoute| D[Applications]
    
    E[DNS Queries] -->|192.168.1.101| F[Pi-hole LoadBalancer]
    F --> G[Pi-hole]
    G -->|Upstream| H[Cloudflare/Internet]
    
    I[VPN Mesh] -->|Tailscale Operator| J[Cluster Nodes]
    J -->|Private IPs| K[Applications]
    
    style B fill:#ffe1e1
    style F fill:#ffe1e1
    style I fill:#e1f5ff
```

- **LoadBalancer IPs**: MetalLB reserved
  - Traefik: `192.168.1.100`
  - Pi-hole: `192.168.1.101`
- **Ingress**: Traefik with TLS via cert-manager
- **DNS**: Pi-hole with Cloudflare DNS-01 for certificates
- **VPN**: Tailscale operator for secure mesh networking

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
│   │   ├── pihole/
│   │   ├── nfs-subdir-external-provisioner/
│   │   ├── longhorn/
│   │   ├── kube-prometheus-stack/
│   │   ├── logging/
│   │   ├── tailscale/
│   │   ├── arc-systems/
│   │   └── kured/
│   └── configs/               # Configuration manifests
│       ├── coredns/
│       ├── cert-manager/
│       ├── traefik/
│       ├── longhorn/
│       ├── notifications/
│       ├── kube-prometheus-stack/
│       └── logging/
├── apps/                      # User applications
│   ├── gatus/
│   ├── media/
│   ├── immich/
│   ├── mealie/
│   ├── gotify/
│   ├── arc-runners/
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

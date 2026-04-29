# Homelab GitOps Cluster

Welcome to my homelab! This repository is the GitOps single source of truth for my Kubernetes cluster. It is entirely managed by **FluxCD**, which continuously reconciles the cluster state to match the declarations in this repository.

## 🏗️ Architecture & Core Components

- **GitOps**: [FluxCD](https://fluxcd.io/)
- **Ingress & Networking**: [Traefik](https://traefik.io/), [Tailscale](https://tailscale.com/) (Operator)
- **Certificate Management**: [cert-manager](https://cert-manager.io/) (with Let's Encrypt & Cloudflare DNS-01 challenges)
- **Storage**: [Longhorn](https://longhorn.io/) (block storage) & NFS Subdir External Provisioner
- **Secret Management**: [SOPS](https://github.com/getsops/sops) + [Age](https://github.com/FiloSottile/age)
- **Monitoring & Observability**: Prometheus, Grafana, Loki, Alloy, and Gatus
- **Notifications**: Discord alerts for Flux reconciliation events
- **Dependency Updates**: Renovate (Helm charts + container images)

## 📂 Repository Structure

The repository relies on Flux's Kustomize controller. Reconciliation is ordered to ensure dependencies are met: `namespaces -> infrastructure -> apps`.

```text
clusters/homelab/                   # Flux entrypoint
flux-system/                        # Flux bootstrap and controller manifests
namespaces/                         # Shared namespace declarations
infrastructure/                     # Core cluster services (Ingress, Storage, Monitoring, Certs)
apps/                               # User-facing applications (Nextcloud, Pi-hole, Media stack, etc.)
```

## 🔒 Secrets Management (SOPS)

All sensitive information (API tokens, passwords) is encrypted using **SOPS** and **Age**. The encrypted secrets are safely committed to this repository. Flux decrypts them on the fly inside the cluster using an `age` key stored in the `flux-system` namespace.

**To edit an existing secret:**
Ensure you have the `age.key` configured locally, then run:
```bash
sops apps/pihole/pihole-secret.yaml
```
This will open your default editor. When you save and close, SOPS will automatically re-encrypt the file.

**To encrypt a new secret:**
```bash
sops -e --in-place new-secret.yaml
```
*Note: The `.sops.yaml` configuration at the root of the repo automatically handles targeting the correct `data` and `stringData` fields.*

## 🚀 Adding a New Application

1. Create a new directory under `apps/` (e.g., `apps/my-app/`).
2. Add your manifests, including a `helmrelease.yaml` and any `ingressroute.yaml`.
3. If you have secrets, create a `my-app-secret.yaml` and encrypt it using SOPS.
4. Create a `kustomization.yaml` inside your directory, listing all your files:
   ```yaml
   apiVersion: kustomize.config.k8s.io/v1beta1
   kind: Kustomization
   resources:
     - helmrelease.yaml
     - my-app-secret.yaml
   ```
5. Add your new directory to the main apps kustomization at `apps/kustomization.yaml`.
6. Commit and push. Flux will handle the rest!

## 🔧 Prerequisites / Cluster Assumptions

If setting up from scratch, the following must be manually configured on the cluster before installing Flux:

- Nodes labeled appropriately (`node-type=minipc`, `node-type=rpi`).
- MetalLB (or similar) load balancer IPs reserved (`192.168.1.100` for Traefik, `192.168.1.101` for Pi-hole).
- The `age.key` injected into the cluster as a secret named `sops-age` in the `flux-system` namespace.
- Git credentials for Flux to read this repository.

## 🔔 Notifications

Flux sends reconciliation events to Discord:
- **Info channel**: All reconciliation events (success + warnings)
- **Error channel**: Only errors (excludes transient GitHub lookup failures)

To configure, set the following environment variables before encrypting `discord-webhook-secret.yaml`:
- `DISCORD_WEBHOOK_ID` - Discord webhook ID
- `DISCORD_WEBHOOK_TOKEN` - Discord webhook token

## 🔄 Automated Updates (Renovate)

Renovate automatically creates PRs for:
- Helm chart versions (via Flux HelmReleases)
- Container image tags (via custom regex on `repository:` + `tag:` patterns)
- GitHub Actions versions

**Configuration:** `renovate.json`
- Groups all non-major updates together
- Auto-merges minor, patch, pin, and digest updates
- Runs daily at 4:00 AM on self-hosted arc-runners

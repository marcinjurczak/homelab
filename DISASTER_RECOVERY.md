# Disaster Recovery Policy & Bootstrap Guide

**Owner**: Homelab platform operator
**Last updated**: 2026-12-30

This document defines recovery tiers, target RPO/RTO objectives, storage deletion guardrails, SOPS recovery-key escrow, out-of-band bootstrap dependencies,
and cluster recovery procedures for `marcinjurczak/homelab`.

> **Honest baseline note:** Replicas (`authentik-postgres` `instances: 2`, Longhorn 3× replication, and Terramaster RAID-5) provide **high availability**
> against hardware faults, **not** backups against `DROP TABLE`, bad migrations, accidental PVC deletion, or ransomware. Current posture below distinguishes
> between unverified config artifacts and restore-proven recovery.

---

## 1. Recovery Tiers & RPO/RTO Objectives

| Tier | Scope & Meaning | Target RPO | Target RTO | Backup Strategy (Target) |
| --- | --- | --- | --- | --- |
| **Tier 0** | Irreplaceable household & recovery-root data (passwords, family photos, SOPS keys) | `≤ 1h` (DB WAL) / `≤ 24h` (files) | `≤ 2h` | Automated CNPG WAL + base backups, Longhorn off-node backups, encrypted off-site 3-2-1 copy with Object Lock/WORM, offline Age recovery key |
| **Tier 1** | Core identity, cluster control plane, and home/workflow automation | `≤ 1h` (DB) / `≤ 12h` (`etcd`) / `≤ 24h` (Longhorn/SQLite) | `≤ 4h` | Automated CNPG WAL + base backups, off-node k3s `etcd` S3 snapshots, crash-consistent Longhorn snapshots verified via quarterly `PRAGMA integrity_check` drills + off-site copy |
| **Tier 2** | Recoverable convenience & media-management application state | `≤ 24h` (local snapshot / CNPG) / `≤ 7d` (off-site S3 Longhorn) | `≤ 24h` | Daily CNPG S3 backups; daily local Longhorn snapshots + weekly Sun `03:00 UTC` off-site S3 backups (`weekly-backup-tier2`) |
| **Tier 3** | Rebuildable bulk media, pull-through caches, and short-term telemetry | `N/A` (not backed up) | Best-effort | Rebuilt from GitOps manifests or re-downloaded from upstream sources |

### Asset Inventory & Current Recovery Posture

| Asset | Tier | Storage | Target RPO / RTO | Current Posture | Last Proven Restore |
| --- | --- | --- | --- | --- | --- |
| `vaultwarden-postgres` + `vaultwarden-data` | Tier 0 | Longhorn `4Gi` + `2Gi` | `≤ 1h` / `≤ 2h` | **PROVEN** (CNPG continuous WAL + daily `00:05 UTC` S3 backup; Longhorn daily `02:00 UTC` Tier 0–1 S3 backup) | `2026-12-30` (DB `95s`, PVC `38s`) |
| `immich-media` (family photos/videos) | Tier 0 | NAS NFS `200Gi` (`Retain`) | `≤ 24h` / `≤ 4h` | **EXTERNAL** (backed up in Google Photos; excluded from AWS S3 by design) | External |
| `media/kasety` (homemade family tapes) | Tier 0 | NAS NFS (`79 GiB`) | `≤ 7d` / `≤ 48h` | **ACTIVE** (weekly Sun `02:00` append-only `rclone copy` → AWS S3 Glacier Deep Archive with `180d` Governance Object Lock) | Integrity verified on upload (`2026-12-30`) |
| `immich-postgres` (albums/embeddings) | Tier 0 | Longhorn `4Gi` | `≤ 1h` / `≤ 2h` | **ACTIVE** (CNPG continuous WAL + daily `00:15 UTC` S3 backup + built-in `.sql.gz` NFS dumps) | Pending next quarterly drill |
| SOPS Age keys, k3s token & AWS IAM keys | Tier 0 | `.sops.yaml`, `flux-system`, Proton Pass | `0` / `≤ 1h` | **ESCROWED** (3 Age recipients + `flux-cluster` Age key, k3s server token, and 4 IAM keys escrowed off-cluster in Proton Pass) | Cold-bootstrap drill pending |
| `authentik-postgres` (users/MFA/RBAC) | Tier 1 | Longhorn `2×4Gi` (`instances: 2`) | `≤ 1h` / `≤ 4h` | **ACTIVE** (CNPG continuous WAL + daily `00:10 UTC` S3 backup; 2nd instance HA) | Pending next quarterly drill |
| k3s embedded `etcd` (`minipc-1..3`) | Tier 1 | Local SSD (`minipc-1..3`) | `≤ 12h` / `≤ 2h` | **PROVEN** (12h automated S3 snapshots → `etcd/`, 84 retained + 5 local per server; token in Proton Pass) | `2026-12-30` (`etcdutl v3.6.0` verified) |
| `home-assistant` (SQLite DB & configs) | Tier 1 | Longhorn `5Gi` | `≤ 24h` / `≤ 4h` | **ACTIVE** (Longhorn daily `02:00 UTC` Tier 0–1 S3 backup + daily local snapshot) | Pending next quarterly drill |
| `n8n-postgres` + `n8n-data` | Tier 1 | Longhorn `4Gi` + `5Gi` | `≤ 24h` / `≤ 4h` | **ACTIVE** (CNPG continuous WAL + daily S3 backup; Longhorn daily `02:00 UTC` Tier 0–1 S3 backup) | Pending next quarterly drill |
| `mealie-postgres` + `mealie-data` | Tier 2 | Longhorn `4Gi` + `2Gi` | `≤ 24h` (DB) / `≤ 7d` off-site PVC / `≤ 24h` RTO | **ACTIVE** (CNPG continuous WAL + daily S3 backup; Longhorn weekly Sun `03:00 UTC` Tier 2 S3 backup) | Pending next quarterly drill |
| `grafana-postgres` | Tier 2 | Longhorn `2Gi` | `≤ 24h` / `≤ 24h` | **ACTIVE** (CNPG continuous WAL + daily S3 backup; core dashboards in Git) | Pending next quarterly drill |
| `gotify-data` (SQLite tokens/history) | Tier 2 | Longhorn `2G` | `≤ 24h` local / `≤ 7d` off-site S3 / `≤ 24h` RTO | **ACTIVE** (Longhorn weekly Sun `03:00 UTC` Tier 2 S3 backup + daily local snapshot) | Pending next quarterly drill |
| `gatus-postgres` & `qui-postgres` | Tier 2 | Longhorn `1Gi` + `2Gi` | `≤ 24h` / `≤ 24h` | **ACTIVE** (CNPG continuous WAL + daily S3 backups) | Pending next quarterly drill |
| Media app configs (11 Longhorn PVCs incl. `jellyfin-config`) | Tier 2 | Longhorn (`~5 GiB` actual) | `≤ 24h` local / `≤ 7d` off-site S3 / `≤ 24h` RTO | **ACTIVE** (Longhorn weekly Sun `03:00 UTC` Tier 2 S3 backups + daily local snapshots) | Pending next quarterly drill |
| Bulk media (`media/media` outside `kasety/`) | Tier 3 | NAS NFS `4Ti` (`Retain`) | `N/A` | **EXCLUDED** (re-downloadable via `*arr` if Tier 2 configs survive) | N/A |
| Caches & short-term telemetry | Tier 3 | Longhorn (`prometheus`, `loki`, `rustfs`, `zot`, `immich-ml`, `immich-valkey`, `pgadmin`) | `N/A` | **EXCLUDED** (alerts/dashboards in Git; pull-through mirror caches rebuild from upstream, while pushed `homelab/**` images rebuild from source CI) | N/A |

### Explicitly Excluded Architectures

- **Active-active multi-site cluster failover**: Excluded for a single-household LAN homelab due to residential uplink constraints and split-brain risk.
- **Velero full-cluster YAML backup**: Excluded because Kubernetes manifests are declaratively managed by FluxCD in Git; combining GitOps + CNPG WAL backups +
  Longhorn/NAS off-site backups + k3s `etcd` snapshots protects all state without Velero maintenance overhead.
- **Off-site backups of Tier 3 caches and 14-day telemetry**: Excluded to keep off-site storage lean and predictable.

---

## 2. Accidental-Deletion & Storage Guardrails

### Declarative Controls in Git

- **Flux prune protection**: `clusters/homelab/flux-defaults-patch.yaml` (applied top-down by `clusters/homelab/kustomization.yaml`) globally injects
  `kustomize.toolkit.fluxcd.io/prune: disabled` onto every `Namespace`, `PersistentVolumeClaim`, and CloudNativePG `Cluster`, while `Certificate`,
  `IPAddressPool`, and `L2Advertisement` manifests carry the annotation directly.
- **Longhorn default reclaim policy**: `infrastructure/storage/longhorn/release.yaml` sets `persistence.reclaimPolicy: Retain` so all newly provisioned
  Longhorn PVs survive accidental PVC deletion.
- **Helm PVC retention**:
  - Deployment-backed Helm PVCs carry `helm.sh/resource-policy: keep` (or `keepPvc: true` on `vaultwarden`).
  - StatefulSet-backed Helm releases (`home-assistant`, `zot`) explicitly set
    `spec.persistentVolumeClaimRetentionPolicy: { whenDeleted: Retain, whenScaled: Retain }`.
- **Prevent dual-default `local-path` StorageClass**: `ansible/playbooks/site.yaml` (`--tags k3s_addons`, `roles/k3s_addons`) skips k3s's built-in
  `local-storage.yaml` manifest (`local-storage.yaml.skip`) so k3s upgrades never revert `StorageClass/local-path` back to `(default)`.

### Live Cluster Verification & One-Time Storage Remediation

Run these idempotent checks from an operator workstation connected to the cluster after deploying the declarative guardrails:

```bash
# 1. Confirm only `longhorn` is marked (default) and has reclaimPolicy=Retain
kubectl get sc

# If `local-path` is still marked (default) (run `cd ansible && ansible-playbook playbooks/update_nodes.yaml` first so k3s won't revert it):
kubectl patch storageclass local-path \
  -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"false"}}}'

# If `StorageClass/longhorn` still shows Delete after Flux reconciles `infra-storage`,
# recreating the StorageClass is safe and does not affect existing PVs or PVCs:
kubectl delete sc longhorn && kubectl -n longhorn-system rollout restart ds/longhorn-manager
kubectl get sc longhorn -o custom-columns=NAME:.metadata.name,RECLAIM:.reclaimPolicy,DEFAULT:.metadata.annotations

# 2. Patch existing bound Longhorn PVs from Delete -> Retain
kubectl get pv -o jsonpath='{range .items[?(@.spec.storageClassName=="longhorn")]}{.metadata.name}{"\t"}{.spec.persistentVolumeReclaimPolicy}{"\t"}{.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}{end}'

# Apply Retain to every Longhorn PV currently set to Delete:
for pv in $(kubectl get pv -o jsonpath='{range .items[?(@.spec.storageClassName=="longhorn")]}{.metadata.name}{" "}{.spec.persistentVolumeReclaimPolicy}{"\n"}{end}' | awk '$2 == "Delete" {print $1}'); do
  kubectl patch pv "$pv" -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
done
```

---

## 3. SOPS Age Key Escrow & Out-of-Band Bootstrap Inventory

### SOPS Age Recipients & Offline Recovery Key Escrow

All tracked Kubernetes `Secret` manifests (including `infrastructure/bootstrap/cluster-vars.yaml`) are encrypted with multi-recipient SOPS + Age configured in
[`.sops.yaml`](.sops.yaml).

- **Current recipients**: `flux-cluster` (stored in `flux-system/sops-age` and escrowed off-cluster in Proton Pass), `pc`, and `macbook-air`.
- **Optional dedicated offline recovery key (`recovery-escrow`)**: Having `flux-cluster` escrowed in Proton Pass plus two independent workstations eliminates
  single-device lockout. If you want recovery decoupled from rotating `flux-cluster`, generate a dedicated classic X25519 offline key, store the private key
  **off-site** (e.g., printed paper copy in a safe), never commit it to Git, and register its public key in `.sops.yaml`:

```bash
# 1. Generate a classic X25519 recovery key (never use post-quantum age1pq1... keys with .sops.yaml):
umask 077
age-keygen -pq=false -o /tmp/homelab-recovery-escrow.agekey

# 2. Record the printed private key (AGE-SECRET-KEY-1...) in offline paper/vault escrow,
#    then copy ONLY the public key (age1...):
age-keygen -y /tmp/homelab-recovery-escrow.agekey

# 3. Add `- <age1...> # recovery-escrow` to .sops.yaml, then on an authorized workstation (pc or macbook-air) run:
./scripts/sops-updatekeys.sh

# 4. Verify decryption using ONLY the recovery key before shredding the temp file:
SOPS_AGE_KEY_FILE=/tmp/homelab-recovery-escrow.agekey \
  sops -d infrastructure/bootstrap/cluster-vars.yaml > /dev/null && echo "RECOVERY KEY VERIFIED"

# 5. Shred/delete the temporary local copy once safely escrowed offline:
rm -P /tmp/homelab-recovery-escrow.agekey 2>/dev/null || shred -u /tmp/homelab-recovery-escrow.agekey
```

### Out-of-Band Dependencies Required for a Cold Rebuild

Everything below lives **outside Git** and must be preserved in offline escrow or reconstructed during a bare-metal rebuild:

| Component | Location / Owner | What Lives Outside Git | Recovery Action |
| --- | --- | --- | --- |
| **`sops-age` Secret** | `flux-system` namespace | Cluster `flux-cluster` Age private key | Recreate from offline escrow (or re-wrap secrets with a fresh cluster key using `recovery-escrow`) |
| **`flux-system-ssh` Secret** | `flux-system` namespace | Read-only GitHub deploy key (`identity`, `identity.pub`, `known_hosts`) | Generate fresh SSH keypair, register as read-only Deploy Key on `marcinjurczak/homelab`, create Secret |
| **`flux-operator-entitlement`** | `flux-system` namespace | Optional Flux Operator license/entitlement secret (if used) | Recreate if needed |
| **k3s cluster install** | `minipc-1..3`, `rpi5-1..3`, `rpi4-1` | k3s server/agent install flags, node join token, `/etc/rancher/k3s/config.yaml` | Install k3s HA (`--cluster-init` on `minipc-1`, join `minipc-2..3` + workers), then run `ansible/` playbooks |
| **Node labels** | Cluster `Node` objects | `is-minipc=true` (`minipc-1..3`), `is-rpi=true` (`rpi5-1..3` **only** — intentionally omitted on `rpi4-1`) | Re-apply via `kubectl label node ...` before Flux reconciles workloads |
| **`kube-vip-ds` (initial bootstrap)** | `kube-system` namespace | Initial bootstrap apply of `infrastructure/network/kube-vip/` before Flux is running | Apply `infrastructure/network/kube-vip/` on `minipc-1` during HA bootstrap; Flux subsequently manages it with `prune: disabled` |
| **`system-upgrade-controller`** | `system-upgrade` namespace | Controller + `server-plan` & `agent-plan` (`concurrency: 1`, `disableEviction: false`) | Re-apply upstream controller + Plans |
| **Cloudflare Zero Trust** | Cloudflare dashboard | Remote Tunnel ingress routes (`kromgo`, `flux-webhook-receiver`), DNS records, API token | Verify Tunnel routes match `infrastructure/gateway/cloudflared/` |
| **Tailscale Admin Console** | Tailscale dashboard | ACLs/Grants, Split DNS (`*.jurczak.site → 192.168.0.211`), subnet approvals, OAuth client | Verify Split DNS, subnet routes, and API proxy (`ProxyGroup/homelab`) |
| **GitHub Repo Settings** | `marcinjurczak/homelab` | Flux webhook (`#674066669`), `protect-main` ruleset, Renovate GitHub App (`6315947`), Actions secrets (`CI_DISCORD_WEBHOOK_URL`, `RENOVATE_APP_ID`, `RENOVATE_APP_PRIVATE_KEY`) | Re-point webhook URL if `flux-webhook-receiver` token rotates |
| **Terramaster F4-424 NAS** | `192.168.0.200` | RAID-5 pool, NFS exports (`/media`, `immich-media`), NAS OS config | Verify NFS exports reachable from all cluster nodes |
| **Hardware Fault-Domain Note** | `Netgear GS308EP` PoE switch | Powers all `rpi5-1..3` nodes holding 100% of Longhorn replicas | Losing this switch drops all 3 replicas simultaneously; keep off-node backups independent of `rpi5-1..3` |

---

## 4. Cold Bootstrap & k3s `etcd` Recovery Reference

### Cold Bare-Metal Rebuild Order

1. **Provision OS & networking**: Install Debian on `minipc-1..3`, `rpi5-1..3`, `rpi4-1`; from `ansible/`, run `ansible-playbook playbooks/site.yaml` (converges
   `networking`, `sysctl`, `ssh_hardening`, `os_packages`, and writes `/etc/rancher/k3s/registries.yaml`; `k3s_addons` and k3s service restarts are safely
   skipped until k3s is installed).
2. **Bootstrap k3s HA & `kube-vip`**: Initialize embedded `etcd` on `minipc-1`, deploy `kube-vip-ds` (`192.168.0.222`), join `minipc-2..3` and workers.
3. **Apply k3s addon skips, label nodes & patch `local-path`**:
   - From `ansible/`, run `ansible-playbook playbooks/site.yaml --tags k3s_addons` to create `.skip` files for `coredns.yaml`, `metallb-crds.yaml`,
     `rke2-snapshots.yaml`, `local-storage.yaml`, `vip.yaml`, and `vip-rbac.yaml` now that `/var/lib/rancher/k3s/server/manifests` exists.
   - Label `minipc-1..3` with `is-minipc=true` and `rpi5-1..3` with `is-rpi=true` (do **not** label `rpi4-1` with `is-rpi=true`).
   - Confirm `StorageClass/local-path` is not marked `(default)`.
4. **Create `flux-system` bootstrap secrets**: Create `flux-system` namespace plus `sops-age` and `flux-system-ssh`.
5. **Install Flux Operator & `FluxInstance`**: Install `flux-operator` Helm chart and apply `clusters/homelab/flux-system/flux-instance.yaml`. Flux reconciles
   the full DAG (`bootstrap → infra-sources → {network, storage, controllers} → {gateway, observability, platform} → infra-configs → apps`).
6. **Restore Tier 0 → Tier 1 → Tier 2 data**: Restore databases/volumes from verified backups before unpausing user traffic.

### k3s Embedded `etcd` Snapshot Restore (`--cluster-reset`)

Use this procedure **only** when embedded `etcd` has permanently lost quorum (`≥ 2` of 3 `minipc-*` nodes unrecoverable) as escalated from
[runbooks/etcd-quorum-degraded.md](runbooks/etcd-quorum-degraded.md).

> **STOP condition:** Never run `--cluster-reset` while 2 of 3 `minipc-*` members are still healthy or recoverable, and never restore from an unverified or
> truncated snapshot file.

```bash
# UNVERIFIED — run via SSH directly on the surviving/replacement primary minipc-1 node

# 1. Inspect available local snapshots on all reachable minipc-* nodes and pick the newest non-zero file:
ssh minipc-1 "sudo ls -lh /var/lib/rancher/k3s/server/db/snapshots/"

# 2. Stop k3s on ALL control-plane nodes (minipc-1..3) so no stale etcd peer re-forms split-brain:
for host in minipc-1 minipc-2 minipc-3; do
  ssh "$host" "sudo systemctl stop k3s" || true
done

# 3. Restore the chosen snapshot on minipc-1 (creates a new single-member etcd cluster):
ssh minipc-1 "sudo k3s server --cluster-reset --cluster-reset-restore-path=/var/lib/rancher/k3s/server/db/snapshots/<snapshot-file>"

# 4. Once --cluster-reset exits cleanly, start k3s normally on minipc-1 and verify API + single-node Ready:
ssh minipc-1 "sudo systemctl start k3s"
kubectl get nodes -l node-role.kubernetes.io/etcd=true

# 5. Remove stale etcd state on minipc-2 and minipc-3 before re-joining them one at a time:
#    (Back up /var/lib/rancher/k3s/server/db first if forensics are needed)
ssh minipc-2 "sudo mv /var/lib/rancher/k3s/server/db /var/lib/rancher/k3s/server/db.bak-$(date +%F-%H%M) && sudo systemctl start k3s"
# Wait until minipc-2 is Ready and etcd shows 2 healthy members, then repeat for minipc-3.
```

---

## 5. Restore Drill Cadence & Verification Log

A backup is considered **unverified** until a dated restore drill into an isolated target validates data integrity and measures RTO.

- **Cadence**: Quarterly scratch restore drill covering at least one Tier 0 CNPG DB (`vaultwarden-postgres` or `immich-postgres`), one Tier 1 Longhorn volume
  (`home-assistant` SQLite `PRAGMA integrity_check`), and one k3s `etcd` snapshot integrity check.

| Date | Asset Tested | Restore Target | Integrity Check | Measured RTO | Result / Notes |
| --- | --- | --- | --- | --- | --- |
| `2026-12-30` | k3s `etcd` S3 snapshot (`verify-s3-setup-minipc-1-1798645291.zip`) | Offline `etcdutl v3.6.0` | `HASH=cfa70038`, `REVISION=357670962`, `3771` keys, `72 MB`, `SSE=AES256` | `< 1m` (download + verify) | **PASS** — S3 snapshot intact & encrypted |
| `2026-12-30` | `vaultwarden/vaultwarden-postgres` (CNPG PITR from AWS S3) | Isolated `dr-drill-cnpg` (`PG 18.6`, `longhorn-1rep`) | `pg_is_in_recovery()=f`, `users=1`, `ciphers=183` (100% match with live) | **`95s`** (`1m 35s`) | **PASS** — base backup + WAL replay verified; scratch namespace deleted |
| `2026-12-30` | `vaultwarden/vaultwarden-data` (`backup-vaultwarden-initial-verify` from AWS S3) | Isolated `dr-drill-longhorn` (`longhorn-static`, RO mount) | `rsa_key.pem` SHA-256 `98905f1e...42a610` (bit-for-bit match with live) | **`38s`** | **PASS** — Longhorn S3 restore verified; scratch NS/PV/volume deleted |

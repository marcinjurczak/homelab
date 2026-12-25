# Tier-0 Recovery: Vaultwarden and Immich — Runbook

**Severity**: SEV1 — Tier-0 irreplaceable household data (password manager `vaultwarden` and family photo/video archive `immich`).
**Owner**: Homelab platform operator · **Escalation**: NEVER delete `vaultwarden-data`, `vaultwarden-postgres`, `immich-postgres`, or `immich-media` PVs
before confirming a verified restore in a scratch target first.
**Last verified**: 2026-12-25 against `marcinjurczak/homelab` (`main` @ `900769a`, Vaultwarden chart `0.46.4`, Immich `v3.3.5`).

## Symptom & detection

Either `vaultwarden` (passwords, 2FA seeds, attachments, signing key) or `immich` (family photos/videos on NAS NFS + PostgreSQL vectorchord metadata) has
suffered data loss, corruption, or a full cluster rebuild and requires coordinated Tier-0 restoration.

- **Tier-0 asset map**:
  - **Vaultwarden** (`namespace: vaultwarden`):
    - Database: CNPG `Cluster/vaultwarden-postgres` (`PG 18.6`, Longhorn 4Gi)
    - Files: PVC `vaultwarden-data` (Longhorn 2Gi, mounted at `/data`, holds `rsa_key.pem`, attachments, sends, icon cache)
    - Secrets: SOPS-encrypted `vaultwarden-admin-secret`, `vaultwarden-authentik-secret`, and CNPG-generated `vaultwarden-postgres-app`
  - **Immich** (`namespace: immich`):
    - Photos/videos: PVC `immich-media` (`nfs-client`, 200Gi `Retain` on Terramaster NAS `192.168.0.200`)
    - Database: CNPG `Cluster/immich-postgres` (`ghcr.io/tensorchord/cloudnative-vectorchord:17.5-0.4.3`, Longhorn 4Gi)
    - Built-in DB dumps: `/usr/src/app/upload/backups/` on `immich-media` NFS (daily `.sql.gz`, 14 retained)
    - Rebuildable Tier-3 PVCs (do NOT need backup): `immich-machine-learning` (10Gi) and `immich-valkey` (1Gi)
- **What this is NOT**:
  - Authentik OIDC login fails while Vaultwarden `/alive` returns 200 → use [Authentik SSO & LDAP Outage](authentik-sso-outage.md).
  - Immich server pod crashlooping on DB connection during routine restart → use [CNPG Database Unhealthy](cnpg-database-unhealthy.md).

## First 60 seconds

Run these three read-only commands to confirm namespace pods, PVCs/reclaim policies, and backup availability.

1. Check Vaultwarden and Immich pods, CNPG clusters, and PVCs:

   ```bash
   kubectl -n vaultwarden get pods,pvc,clusters.postgresql.cnpg.io
   kubectl -n immich get pods,pvc,clusters.postgresql.cnpg.io
   ```

   - **Healthy**: All pods `Running`, CNPG clusters `Cluster in healthy state`, PVCs `Bound`.
   - **Unhealthy**: Missing/corrupt DB, missing `vaultwarden-data`, or `immich-media` NFS mount failing.

2. Verify underlying PV `reclaimPolicy` before making any change (must be `Retain` for safe recovery):

   ```bash
   kubectl get pv -o custom-columns=NAME:.metadata.name,CLAIM:.spec.claimRef.namespace/.spec.claimRef.name,RECLAIM:.spec.persistentVolumeReclaimPolicy,STATUS:.status.phase | grep -E 'vaultwarden|immich'
   ```

   - **Healthy**: `vaultwarden-data`, `vaultwarden-postgres-*`, `immich-postgres-*`, and `immich-media` all report `RECLAIM=Retain`.
   - **Unhealthy**: Any Tier-0 PV still reports `Delete` — patch it to `Retain` immediately (`kubectl patch pv <pv> -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'`)
     before touching any PVC.

3. Check available recovery points (CNPG backups, Longhorn snapshots, and Immich NFS dumps):

   ```bash
   kubectl get backups.postgresql.cnpg.io,volumesnapshot -n vaultwarden
   kubectl get backups.postgresql.cnpg.io,volumesnapshot -n immich
   ```

   - **Healthy**: Recovery points are visible and timestamped.
   - **Unhealthy**: Inspect Terramaster NAS directly (`192.168.0.200`) for `immich-media` and off-site 3-2-1 backup copies.

## Triage

- **Is Vaultwarden (`vaultwarden-postgres` and/or `vaultwarden-data`) affected?**
  - **YES** → Go to **Mitigation A** (coordinated restore of Postgres + `vaultwarden-data` `/data/rsa_key.pem`).
- **Is Immich (`immich-postgres` and/or `immich-media`) affected?**
  - **YES** → Go to **Mitigation B** (verify NAS `immich-media` first, then restore `immich-postgres` with `vectorchord`).

## Mitigations

### Mitigation A — Coordinated Vaultwarden recovery (`vaultwarden-postgres` + `vaultwarden-data`)

- **Blast radius**: Vaultwarden web vault and Bitwarden client sync are offline during cutover.
- **Preconditions**:
  - `flux-system/sops-age` is intact so Flux can decrypt `vaultwarden-admin-secret` and `vaultwarden-authentik-secret`.
  - Scratch restore of `vaultwarden-postgres` ([CNPG PITR Restore](cnpg-pitr-restore.md)) and `vaultwarden-data` ([Longhorn Volume Restore](longhorn-volume-restore.md))
    passed verification.
- **When NOT to use this**: Do not start `deploy/vaultwarden` against a restored DB while `vaultwarden-data` is empty — it will generate a new `rsa_key.pem`
  (invalidating existing JWT sessions) and lose attachments.

⚠️ **Changes state**:

```bash
# 1. Suspend Flux apps reconciliation and stop Vaultwarden writes:
flux suspend kustomization apps
kubectl -n vaultwarden scale deploy/vaultwarden --replicas=0

# 2. Restore vaultwarden-data PVC (confirm /data/rsa_key.pem and attachments/ exist) via Longhorn Volume Restore runbook.
# 3. Restore vaultwarden-postgres via CNPG PITR Restore runbook (ensure app role/secret vaultwarden-postgres-app exists).

# 4. Bring Vaultwarden back online and verify /alive plus login:
kubectl -n vaultwarden scale deploy/vaultwarden --replicas=1
kubectl -n vaultwarden rollout status deploy/vaultwarden --timeout=3m

# 5. Resume Flux once Vaultwarden is verified healthy and Git matches live state:
flux resume kustomization apps
```

- **Confirmation**:
  - `kubectl -n vaultwarden exec deploy/vaultwarden -- ls -la /data/rsa_key.pem` succeeds.
  - `https://vaultwarden.jurczak.site/alive` returns HTTP `200`, existing Bitwarden clients unlock and decrypt vault items, and `/admin` still redirects to
    Authentik ForwardAuth (`302`).
- **Rollback**: Keep the prior retained PVs for at least 24h after confirming vault items and attachments decrypt cleanly.

---

### Mitigation B — Coordinated Immich recovery (`immich-media` NFS + `immich-postgres`)

- **Blast radius**: Immich web/mobile uploads and viewing are offline during cutover.
- **Preconditions**:
  - Terramaster NAS (`192.168.0.200`) NFS share for `immich-media` is online and healthy (or restored from off-site backup first).
  - Scratch restore of `immich-postgres` using `ghcr.io/tensorchord/cloudnative-vectorchord:17.5-0.4.3` passed verification (either via CNPG PITR or the latest
    intact `.sql.gz` dump under `/usr/src/app/upload/backups/`).
- **When NOT to use this**: Never restore `immich-postgres` onto a stock PostgreSQL image without `vectorchord` — vector index/schema restoration will fail.

⚠️ **Changes state**:

```bash
# 1. Suspend Flux apps reconciliation and stop Immich server + machine-learning pods:
flux suspend kustomization apps
kubectl -n immich scale deploy/immich-server deploy/immich-machine-learning --replicas=0

# 2. Restore immich-postgres via CNPG PITR Restore runbook (Mitigation A or Mitigation B .sql.gz dump).
#    Ensure immich-media PVC is Bound to the intact NAS NFS export (reclaimPolicy: Retain).

# 3. Start Immich and verify database connectivity, photo thumbnails, and timeline:
kubectl -n immich scale deploy/immich-server deploy/immich-machine-learning --replicas=1
kubectl -n immich rollout status deploy/immich-server --timeout=5m

# 4. Resume Flux once verified:
flux resume kustomization apps
```

- **Confirmation**:
  - `kubectl -n immich get cluster immich-postgres` reports `Cluster in healthy state`.
  - Immich web UI loads timeline, opens full-resolution originals from `immich-media`, and search/smart-search succeeds.
  - If `immich-machine-learning` or `immich-valkey` PVCs were lost, they recreate automatically as Tier-3 caches (trigger ML re-indexing in Immich Admin Jobs
    only if embeddings were missing from the DB restore).
- **Rollback**: Retain previous `immich-postgres` PV for 24h; never modify files inside `immich-media` during DB cutover.

## Verification

```bash
kubectl -n vaultwarden get pods,pvc,clusters.postgresql.cnpg.io
kubectl -n immich get pods,pvc,clusters.postgresql.cnpg.io
kubectl get kustomizations.kustomize.toolkit.fluxcd.io -n flux-system
```

Confirm zero CrashLoopBackOff pods, `apps` Kustomization `Ready=True`, and both Vaultwarden and Immich pass end-to-end user verification.

## Escalation

Stop all mutations immediately if:

- `immich-media` NFS share is unreadable or shows signs of RAID degradation on Terramaster NAS (freeze writes and recover NAS/off-site copy first); OR
- `vaultwarden-data` `/data/rsa_key.pem` or SOPS Age key is missing (locate offline Age escrow key before continuing).

## Related

- [CNPG PITR Restore](cnpg-pitr-restore.md)
- [Longhorn Volume Restore](longhorn-volume-restore.md)
- [Backup & Snapshot Failure](backup-failure.md)
- [CNPG Database Unhealthy](cnpg-database-unhealthy.md)
- [Authentik SSO & LDAP Outage](authentik-sso-outage.md)

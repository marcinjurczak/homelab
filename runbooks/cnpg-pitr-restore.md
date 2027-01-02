# CloudNativePG: Point-in-Time Recovery (PITR) and Scratch Restore — Runbook

**Severity**: SEV1 for production restore of Tier-0/Tier-1 databases (`vaultwarden-postgres`, `immich-postgres`, `authentik-postgres`); SEV2 for Tier-2
databases (`n8n-postgres`, `mealie-postgres`, `grafana-postgres`, `gatus-postgres`, `qui-postgres`); SEV3 for scheduled scratch restore drills.
**Owner**: Homelab platform operator · **Escalation**: NEVER overwrite or delete a live CNPG `Cluster` or its PVC before verifying a complete restore in an
isolated scratch namespace first.
**Last verified**: 2027-01-01 against `marcinjurczak/homelab` (`main` @ `1c854fd`, CNPG `1.30.2`).

## Symptom & detection

A PostgreSQL database has suffered logical corruption, accidental table/row deletion, or unrecoverable storage loss and must be restored to a known-good point
in time (or you are executing a scheduled quarterly DR restore drill).

- **Scope** (all 8 active CNPG clusters):
  - Tier 0: `vaultwarden/vaultwarden-postgres` (`PG 18.6`), `immich/immich-postgres` (`vectorchord 17.5-0.4.3`)
  - Tier 1: `authentik/authentik-postgres` (`PG 18.7-system-trixie`, 2 instances), `n8n/n8n-postgres` (`PG 18.6`)
  - Tier 2: `mealie/mealie-postgres`, `monitoring/grafana-postgres`, `gatus/gatus-postgres`, `media/qui-postgres`
- **What this is NOT**:
  - Primary pod restarted or failed to attach PVC without data loss → use [CNPG Database Unhealthy](cnpg-database-unhealthy.md).
  - In-place major version upgrade Job failed → use [CNPG Major Upgrade Failed](cnpg-major-upgrade-failed.md).

## First 60 seconds

Run these three read-only commands to confirm available recovery points before touching any live workload.

1. Inspect live CNPG clusters and image versions (the recovery cluster MUST match the backup's PostgreSQL major version and extensions):

   ```bash
   kubectl get clusters.postgresql.cnpg.io -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,IMAGE:.spec.imageName,PHASE:.status.phase
   ```

   - **Healthy**: Target cluster image and namespace are identified cleanly.
   - **Unhealthy**: Missing CRD or CNPG operator down (`kubectl -n cnpg-system get pods`).

2. List available CNPG `Backup` objects and earliest/latest recoverability points:

   ```bash
   kubectl get backups.postgresql.cnpg.io -A
   kubectl -n <namespace> get cluster <cluster-name> -o jsonpath='{.status.firstRecoverabilityPoint}{" -> "}{.status.lastSuccessfulBackup}{"\n"}'
   ```

   - **Healthy**: Completed base backup exists before the desired `recoveryTarget.targetTime`.
   - **Unhealthy**: Zero CNPG backups exist (for `immich-postgres`, fall back to Mitigation B using the daily `.sql.gz` dumps on `immich-media` NFS; for other
     clusters, check Longhorn snapshots via [Longhorn Volume Restore](longhorn-volume-restore.md)).

3. Verify Longhorn `rpi5-1..3` has sufficient free space for a temporary scratch recovery PVC:

   ```bash
   kubectl -n longhorn-system get nodes.longhorn.io
   ```

   - **Healthy**: All 3 `rpi5-*` nodes report `READY=True` and `SCHEDULABLE=True`.
   - **Unhealthy**: Storage pool full (`>85%`); free space before starting a scratch restore.

## Triage

- **Is this a scheduled restore drill, or do you need to validate the backup before touching production?**
  - **YES** → Always run **Mitigation A** (isolated scratch namespace `dr-drill-cnpg`) first.
- **Are you recovering `immich-postgres` from its built-in `.sql.gz` dump on `immich-media` NFS (when CNPG object-store backups are unavailable)?**
  - **YES** → Go to **Mitigation B**.
- **Has the scratch restore passed integrity checks and do you need to cut production over?**
  - **YES** → Go to **Mitigation C** (controlled Flux suspend, app scale-down, cutover, and resume).

## Mitigations

### Mitigation A — Isolated CNPG PITR scratch restore drill (production STOP guardrail)

- **Blast radius**: Zero impact on production workloads; creates and later deletes an isolated `dr-drill-cnpg` namespace.
- **Preconditions**: Completed CNPG backup in the configured `ObjectStore` (or `barmanObjectStore`) and matching `imageName`.
- **STOP condition**: Do NOT create recovery clusters in the production namespace or reuse production PVC names during the drill.

⚠️ **Changes state**:

```bash
kubectl create namespace dr-drill-cnpg

# 1. Copy the CNPG S3 credentials Secret into dr-drill-cnpg (never commit decrypted Secrets):
kubectl -n cnpg-system get secret cnpg-s3-backup-secret -o json \
  | jq 'del(.metadata.namespace,.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.annotations,.metadata.labels,.metadata.managedFields)' \
  | kubectl -n dr-drill-cnpg apply -f -

# 2. Create a namespaced ObjectStore CR in dr-drill-cnpg pointing at the cluster-backups bucket:
BACKUP_S3_BUCKET="<your-cluster-backups-bucket>"
kubectl -n dr-drill-cnpg apply -f - <<EOF
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata:
  name: scratch-s3-store
spec:
  configuration:
    destinationPath: s3://${BACKUP_S3_BUCKET}/cnpg
    s3Credentials:
      accessKeyId:
        name: cnpg-s3-backup-secret
        key: AWS_ACCESS_KEY_ID
      secretAccessKey:
        name: cnpg-s3-backup-secret
        key: AWS_SECRET_ACCESS_KEY
      region:
        name: cnpg-s3-backup-secret
        key: AWS_DEFAULT_REGION
EOF

# 3. Apply a scratch recovery Cluster matching the source imageName
#    (18.6, 18.7-system-trixie, or vectorchord:17.5-0.4.3) and recoveryTarget:
kubectl -n dr-drill-cnpg apply -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: scratch-restore
spec:
  instances: 1
  enablePDB: false
  imageName: ghcr.io/cloudnative-pg/postgresql:18.6
  storage:
    size: 4Gi
    storageClass: longhorn-1rep
  bootstrap:
    recovery:
      source: backup-source
      recoveryTarget:
        # Omit targetTime to recover to latest WAL, or set RFC3339 UTC timestamp:
        # targetTime: "2026-12-25T00:00:00Z"
        exclusive: false
  externalClusters:
    - name: backup-source
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: scratch-s3-store
          serverName: <source-cluster-name>
EOF

kubectl -n dr-drill-cnpg wait --for=condition=Ready cluster/scratch-restore --timeout=10m
```

Verify row counts and database integrity inside the scratch pod before cleanup:

```bash
kubectl -n dr-drill-cnpg exec scratch-restore-1 -c postgres -- \
  psql -U postgres -d <db-name> -c "\dt+" -c "SELECT now(), pg_is_in_recovery();"
```

- **Confirmation**: `scratch-restore-1` reaches `Ready`, `pg_is_in_recovery()` is `f`, and expected tables/row counts match.
- **Rollback / cleanup**: `kubectl delete namespace dr-drill-cnpg` (confirm production cluster was untouched).

---

### Mitigation B — Restore `immich-postgres` from built-in NFS `.sql.gz` dump

- **Blast radius**: Restores into an isolated scratch `vectorchord` Postgres cluster first (zero impact on production until cutover).
- **Preconditions**: Verified `.sql.gz` dump exists under `/usr/src/app/upload/backups/` on `immich-media` NFS.
- **When NOT to use this**: Do not load a dump into a live running `immich-postgres` while `immich-server` is writing.

⚠️ **Changes state**:

```bash
# 1. Inspect available dumps on immich-media NFS (read-only):
kubectl -n immich exec deploy/immich-server -- ls -lh /usr/src/app/upload/backups/

# 2. Spin up a scratch CNPG cluster using ghcr.io/tensorchord/cloudnative-vectorchord:17.5-0.4.3
#    in dr-drill-cnpg, stream the selected dump via gunzip, and verify asset/user counts:
# gunzip -c immich-db-backup-<timestamp>.sql.gz | \
#   kubectl -n dr-drill-cnpg exec -i scratch-immich-1 -c postgres -- psql -U postgres
```

- **Confirmation**: `SELECT count(*) FROM assets;` and `SELECT count(*) FROM users;` return expected counts with zero `ERROR` lines during restore.
- **Rollback / cleanup**: `kubectl delete namespace dr-drill-cnpg`.

---

### Mitigation C — Production cutover after verified scratch restore

- **Blast radius**: Brief application downtime for `<namespace>` during cutover.
- **Preconditions**: Mitigation A or B passed data-integrity verification and a fresh Longhorn snapshot of the old broken PVC has been retained (`Retain`).
- **When NOT to use this**: Never skip suspending Flux (`flux suspend kustomization apps`) before replacing a live CNPG `Cluster`, or Flux will fight your changes.

⚠️ **Changes state**:

```bash
# 1. Suspend Flux reconciliation for the owning Kustomization (apps or infra-platform):
flux suspend kustomization <apps|infra-platform>

# 2. Scale down the dependent application Deployment so zero writes occur:
kubectl -n <namespace> scale deploy/<app-deploy> --replicas=0

# 3. Take a forensic Longhorn VolumeSnapshot of the existing broken PVC before replacement.
# 4. Update the CNPG Cluster manifest in Git with bootstrap.recovery (or stream verified pg_dump),
#    apply, wait for Ready, and verify app login/data.
# 5. Resume Flux once the recovered Cluster is healthy and Git matches live state:
flux resume kustomization <apps|infra-platform>
```

- **Confirmation**: Application pods are `Ready`, `kubectl -n <namespace> get cluster <cluster-name>` reports `Cluster in healthy state`, and `pg_stat_ssl`
  confirms `hostssl` connections succeed.
- **Rollback**: Keep the old PVC/PV (`reclaimPolicy: Retain`) until 24h of healthy post-recovery operation has elapsed.

## Verification

```bash
kubectl get clusters.postgresql.cnpg.io -A
kubectl get kustomizations.kustomize.toolkit.fluxcd.io -n flux-system
```

Record drill date, restored cluster, backup timestamp, measured recovery duration (RTO), and row-count check in `DISASTER_RECOVERY.md`.

## Escalation

Stop immediately and preserve the old Longhorn PV (`Retain`) if:

- `pg_restore` / PITR fails with `WAL segment missing` or `extension vectorchord not available`; OR
- Restored `authentik-postgres` fails to authenticate users (verify `authentik` role password Secret matches the restored cluster).

## Related

- [CNPG Database Unhealthy](cnpg-database-unhealthy.md)
- [CNPG Major Upgrade Failed](cnpg-major-upgrade-failed.md)
- [Backup & Snapshot Failure](backup-failure.md)
- [Tier-0 Recovery: Vaultwarden & Immich](vaultwarden-immich-recovery.md)
- [Longhorn Volume Restore](longhorn-volume-restore.md)

# Backup, WAL Archiving, and Snapshot Failure — Runbook

**Severity**: SEV2 if `CNPGWalArchivingFailing` fires on Tier-0/Tier-1 databases (`vaultwarden-postgres`, `immich-postgres`, `authentik-postgres`) or
unarchived WAL fills `PGDATA`; SEV3 for `CNPGBackupJobFailed`, `CNPGBackupStale`, `LonghornBackupFailed`, `LonghornBackupTargetUnavailable`, or
`LonghornRecurringJobFailed`.
**Owner**: Homelab platform operator · **Escalation**: Never disable WAL archiving or delete `pg_wal` manually while `CNPGWalArchivingFailing` is firing;
unarchived WAL buildup can fill the PVC and halt PostgreSQL writes.
**Last verified**: 2027-01-01 against `marcinjurczak/homelab` (`main` @ `1c854fd`, CNPG `1.30.2`, Longhorn `1.13.1`).

## Symptom & detection

A CloudNativePG WAL archive push, CNPG base backup, Longhorn off-node backup, or Longhorn `RecurringJob` (`daily-snapshot`, `daily-snapshot-cleanup`,
`filesystem-trim`, or backup job) has failed, degrading effective RPO.

- **Alerts** ([backup-alerts.yaml](../infrastructure/configs/kube-prometheus-stack/backup-alerts.yaml)):
  - `CNPGWalArchivingFailing` (`critical`, `for: 15m`): `cnpg_pg_stat_archiver_failed_count` increasing over 15m
  - `CNPGBackupJobFailed` (`warning`, `for: 10m`): `barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp > barman_cloud_cloudnative_pg_io_last_available_backup_timestamp`
  - `CNPGBackupStale` (`warning`, `for: 1h`): last successful CNPG base backup is older than 26h (`> 93600s`)
  - `LonghornBackupFailed` (`warning`, `for: 10m`): `longhorn_backup_state >= 4` (`Error` or `Unknown`)
  - `LonghornBackupTargetUnavailable` (`warning`, `for: 30m`): `longhorn_backup_target_available == 0`
  - `LonghornRecurringJobFailed` (`warning`, `for: 10m`): failed CronJob pod in `longhorn-system` (`daily-snapshot`, `daily-snapshot-cleanup`,
    `filesystem-trim`, or `*backup*`)
- **Dashboard / Explore**: Grafana Explore (`cnpg_pg_stat_archiver_failed_count`, `barman_cloud_cloudnative_pg_io_last_available_backup_timestamp`, `longhorn_backup_state`).
- **What this is NOT**:
  - The PostgreSQL database itself is down or rejecting queries → use [CNPG Database Unhealthy](cnpg-database-unhealthy.md).
  - A Longhorn volume is `degraded` or `faulted` → use [Longhorn Degraded Volume](longhorn-degraded-volume.md).

## First 60 seconds

Run these three read-only commands to identify whether the failure is in CNPG WAL/backup delivery, Longhorn backup target reachability, or a RecurringJob pod.

1. Check CNPG `Backup` / `ScheduledBackup` objects and cluster archiving status:

   ```bash
   kubectl get backups.postgresql.cnpg.io,scheduledbackups.postgresql.cnpg.io -A
   kubectl get clusters.postgresql.cnpg.io -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,PHASE:.status.phase,WAL:.status.conditions[?\(@.type==\"ContinuousArchiving\"\)].status
   ```

   - **Healthy**: Latest `Backup` objects are `completed` and `ContinuousArchiving=True`.
   - **Unhealthy**: Any `Backup` in `failed` phase or `ContinuousArchiving=False`.

2. Check Longhorn `BackupTarget`, `Backup`, and `RecurringJob` status:

   ```bash
   kubectl -n longhorn-system get backuptargets.longhorn.io,recurringjobs.longhorn.io
   kubectl -n longhorn-system get backups.longhorn.io --sort-by='.metadata.creationTimestamp' | tail -n 15
   ```

   - **Healthy**: Configured `BackupTarget` reports `AVAILABLE=true` and recent backups report `STATE=completed`.
   - **Unhealthy**: `BackupTarget` reports `AVAILABLE=false` or recent backups report `STATE=error` / `unknown`.

3. Inspect failed `longhorn-system` RecurringJob pods:

   ```bash
   kubectl -n longhorn-system get jobs,pods --field-selector=status.phase=Failed
   ```

   - **Healthy**: Zero failed pods for `daily-snapshot`, `daily-snapshot-cleanup`, `filesystem-trim`, or backup jobs.
   - **Unhealthy**: Failed Job pods present; inspect logs in Triage below.

## Triage

### Step 1: Diagnose CNPG WAL archiving or base backup failure (`CNPGWalArchivingFailing` / `CNPGBackupJobFailed` / `CNPGBackupStale`)

```bash
kubectl -n <namespace> describe cluster <cluster-name> | grep -A15 -E 'ContinuousArchiving|LastFailedBackup|Backup'
kubectl -n <namespace> logs <primary-pod> -c postgres --since=30m | grep -iE 'archive|barman|wal|s3|permission|denied|timeout' | tail -n 40
kubectl -n <namespace> get backups.postgresql.cnpg.io -o wide
```

- **Is the target S3/object-store endpoint unreachable, returning `403 AccessDenied`, or out of space?**
  - **YES** → Go to **Mitigation A** (restore S3 target reachability/credentials and trigger a fresh backup).
- **Is `PGDATA` nearing 85% full because failed WAL segments are piling up in `pg_wal`?**
  - **YES** → Escalate immediately and prioritize fixing S3 reachability before the volume fills (`df -h /var/lib/postgresql/data`).

### Step 2: Diagnose Longhorn backup or RecurringJob failure (`LonghornBackupFailed` / `LonghornBackupTargetUnavailable` / `LonghornRecurringJobFailed`)

```bash
kubectl -n longhorn-system describe backuptarget.longhorn.io default
kubectl -n longhorn-system logs job/<failed-job-name> --tail=60
kubectl -n longhorn-system get volumes.longhorn.io
```

- **Did a local `daily-snapshot` or `daily-snapshot-cleanup` job fail while volumes are healthy?**
  - **YES** → Go to **Mitigation B** (inspect volume lock/disk pressure and re-verify next run).
- **Did an off-node backup fail because the AWS S3 cluster-backups bucket is unreachable?**
  - **YES** → Go to **Mitigation C** (verify S3 connectivity/IAM credentials and retry the backup).

## Mitigations

### Mitigation A — Recover CNPG WAL archiving and run a verification backup

- **Blast radius**: Touches backup/archive delivery only; live PostgreSQL reads/writes remain online.
- **Preconditions**: AWS S3 cluster-backups bucket (`eu-north-1`) is reachable and per-workload IAM credentials in SOPS-encrypted
  `cnpg-s3-backup-secret` (mirrored by Reflector) are valid.
- **When NOT to use this**: Do NOT delete files in `pg_wal/` directly — doing so corrupts PostgreSQL recovery state.

⚠️ **Changes state**:

```bash
# If credentials were rotated in Git (SOPS), reconcile Flux first:
flux reconcile source git flux-system
flux reconcile kustomization infra-storage-plugins  # (or infra-platform before Plan 01)
flux reconcile kustomization infra-observability
flux reconcile kustomization apps

# Trigger an on-demand verification backup using plugin-barman-cloud (adjust cluster name and namespace):
kubectl -n <namespace> create -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  generateName: manual-verify-
spec:
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
  cluster:
    name: <cluster-name>
EOF
```

- **Confirmation**: New `Backup` reaches `PHASE=completed`, `ContinuousArchiving=True`, and `CNPGWalArchivingFailing` / `CNPGBackupJobFailed` clear.
- **Rollback**: Remove only the failed on-demand `Backup` CR (`kubectl -n <namespace> delete backup <name>`); never remove the `Cluster` CR.

---

### Mitigation B — Recover failed Longhorn `RecurringJob` (`daily-snapshot` / `snapshot-cleanup` / `filesystem-trim`)

- **Blast radius**: Clears failed Job pods or frees snapshot chain space on `rpi5-1..3`; workloads remain online.
- **Preconditions**: Confirmed `rpi5-1..3` disks are healthy (`LonghornDiskUnhealthy` not firing) and under 85% usage.
- **When NOT to use this**: Do not purge snapshots on a database PVC if a restore is currently needed.

⚠️ **Changes state**:

```bash
# Inspect and remove the failed Job once root cause (e.g. transient node reboot) is confirmed:
kubectl -n longhorn-system delete job <failed-job-name>
```

- **Confirmation**: Next scheduled `daily-snapshot` / `daily-snapshot-cleanup` run succeeds (`COMPLETIONS=1/1`) and `LonghornRecurringJobFailed` clears.
- **Rollback**: No rollback needed; Longhorn recreates the next CronJob run automatically.

---

### Mitigation C — Reconnect Longhorn `BackupTarget` and retry failed off-node backup

- **Blast radius**: Re-syncs Longhorn backup target metadata and retries the failed backup.
- **Preconditions**: AWS S3 cluster-backups bucket (`eu-north-1`, `s3://${BACKUP_S3_BUCKET}@eu-north-1/longhorn`) is reachable from `rpi5-1..3`.
- **When NOT to use this**: Do not modify `BackupTarget` URL to a different bucket while a restore is in progress.

⚠️ **Changes state**:

```bash
# Re-check BackupTarget availability after AWS S3 recovery:
kubectl -n longhorn-system get backuptargets.longhorn.io default -o wide

# Remove stale failed Backup CR so Longhorn stops reporting Error state after a newer backup succeeds:
kubectl -n longhorn-system delete backup.longhorn.io <failed-backup-name>
```

- **Confirmation**: `BackupTarget` reports `AVAILABLE=true`, a fresh backup reaches `STATE=completed`, and `LonghornBackupFailed` clears.
- **Rollback**: Re-apply `infrastructure/configs/longhorn/` via `flux reconcile kustomization infra-configs`.

## Verification

```bash
kubectl get backups.postgresql.cnpg.io -A
kubectl -n longhorn-system get backuptargets.longhorn.io,recurringjobs.longhorn.io
kubectl -n longhorn-system get jobs --field-selector=status.successful=0
```

Confirm zero active alerts in `backup-alerts` (`CNPGWalArchivingFailing`, `CNPGBackupJobFailed`, `CNPGBackupStale`, `LonghornBackupFailed`,
`LonghornBackupTargetUnavailable`, `LonghornRecurringJobFailed`).

## Escalation

Stop all mutations and escalate if:

- `PGDATA` usage on any CNPG primary exceeds 85% while `CNPGWalArchivingFailing` persists (risk of read-only/crash); OR
- Off-site bucket credentials return `403` unexpectedly (audit bucket policy and check for unauthorized credential changes).

## Related

- [CNPG Database Unhealthy](cnpg-database-unhealthy.md)
- [CNPG PITR Restore](cnpg-pitr-restore.md)
- [Longhorn Degraded Volume](longhorn-degraded-volume.md)
- [Longhorn Volume Restore](longhorn-volume-restore.md)
- [Backup PrometheusRule Alerts](../infrastructure/configs/kube-prometheus-stack/backup-alerts.yaml)

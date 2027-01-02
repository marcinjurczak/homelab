# Backup, WAL Archiving, and Snapshot Failure — Runbook

**Severity**: SEV2 if `CNPGWalArchivingFailing` fires on Tier-0/Tier-1 databases (`vaultwarden-postgres`, `immich-postgres`, `authentik-postgres`) or
unarchived WAL fills `PGDATA`; SEV3 for `CNPGBackupJobFailed`, `CNPGBackupStale`, `LonghornBackupFailed`, `LonghornBackupTargetUnavailable`, or
`LonghornRecurringJobFailed`.
**Owner**: Homelab platform operator · **Escalation**: Never disable WAL archiving or delete `pg_wal` manually while `CNPGWalArchivingFailing` is firing;
unarchived WAL buildup can fill the PVC and halt PostgreSQL writes.
**Last verified**: 2027-01-02 against `marcinjurczak/homelab` (`k3s v1.36.5+k3s1`, CNPG `1.30.2`, Longhorn `1.13.1`).

## Symptom & detection

A CloudNativePG WAL archive push, CNPG base backup, Longhorn off-node backup, or Longhorn `RecurringJob` (`daily-snapshot`, `daily-snapshot-cleanup`,
`filesystem-trim`, or backup job) has failed, degrading effective RPO.

- **Alerts** ([backup-alerts.yaml](../infrastructure/configs/kube-prometheus-stack/backup-alerts.yaml)):
  - `CNPGWalArchivingFailing` (`critical`, `for: 15m`): `cnpg_pg_stat_archiver_failed_count` increasing over 15m
  - `CNPGBackupJobFailed` (`warning`, `for: 10m`): `barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp > barman_cloud_cloudnative_pg_io_last_available_backup_timestamp`
  - `CNPGBackupStale` (`warning`, `for: 1h`): last successful CNPG base backup is older than 26h (`> 93600s`)
  - `CNPGBackupNeverSucceeded` (`warning`, `for: 26h`): active `*-postgres-rw` Service has had no successful barman-cloud backup (`> 0`) for 26h
  - `LonghornBackupFailed` (`warning`, `for: 10m`): `longhorn_backup_state >= 4` (`Error` or `Unknown`)
  - `LonghornBackupStale` (`warning`, `for: 1h`): last Longhorn S3 backup for an enrolled PVC is older than 8 days (`> 691200s`)
  - `LonghornBackupTargetUnavailable` (`warning`, `for: 2h`): `max by (backup_target) (longhorn_backup_target_status{condition="unavailable"}) == 1`
    (paired with `pollInterval: "1h0m0s"`)
  - `LonghornRecurringJobFailed` (`warning`, `for: 10m`): failed CronJob pod in `longhorn-system` (`daily-snapshot`, `daily-snapshot-cleanup`,
    `filesystem-trim`, or `*backup*`, including `longhorn-backup-enroller`)
  - `KasetyBackupFailed` (`critical`, `for: 10m`): failed `media/kasety-s3-archive-*` Job pod (Tier-0 Glacier Deep Archive)
  - `KasetyBackupStale` (`warning`, `for: 1h`): `media/kasety-s3-archive` has not succeeded in >8 days (`> 691200s`) or metric is absent
  - `EtcdS3SnapshotStale` (`critical`, `for: 30m`): newest k3s embedded `etcd` S3 snapshot across `minipc-1..3` is older than 18h (`> 64800s`)
    or collector metric is missing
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
- **Did an off-node backup fail because the NAS NFS export or S3 target is unreachable?**
  - **YES** → Go to **Mitigation C** (verify NAS/S3 connectivity and retry the backup).

## Mitigations

### Mitigation A — Recover CNPG WAL archiving and run a verification backup

- **Blast radius**: Touches backup/archive delivery only; live PostgreSQL reads/writes remain online.
- **Preconditions**: S3 endpoint (NAS MinIO/Garage or off-site bucket) is reachable and write-only credentials in the SOPS-managed Secret are valid.
- **When NOT to use this**: Do NOT delete files in `pg_wal/` directly — doing so corrupts PostgreSQL recovery state.

⚠️ **Changes state**:

```bash
# If credentials were rotated in Git (SOPS), reconcile Flux first:
flux reconcile kustomization apps
flux reconcile kustomization infra-platform

# Trigger an on-demand verification backup (adjust cluster name and namespace):
kubectl -n <namespace> create -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  generateName: manual-verify-
spec:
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
- **Preconditions**: NAS NFS export (`192.168.0.200`) or off-site S3 endpoint is online and accessible from `rpi5-1..3`.
- **When NOT to use this**: Do not modify `BackupTarget` URL to a different bucket while a restore is in progress.

⚠️ **Changes state**:

```bash
# Re-check BackupTarget availability after NAS/S3 recovery:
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

Confirm zero active alerts in `backup-alerts` (`CNPGWalArchivingFailing`, `CNPGBackupJobFailed`, `CNPGBackupStale`, `CNPGBackupNeverSucceeded`,
`LonghornBackupFailed`, `LonghornBackupStale`, `LonghornBackupTargetUnavailable`, `LonghornRecurringJobFailed`, `KasetyBackupFailed`, `KasetyBackupStale`,
`EtcdS3SnapshotStale`).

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

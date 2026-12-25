# Longhorn: VolumeSnapshot and Backup Restore — Runbook

**Severity**: SEV1 for Tier-0 volumes (`vaultwarden/vaultwarden-data`); SEV2 for Tier-1/SQLite volumes (`home-assistant`, `gotify`, `n8n-data`) or media
configs; SEV3 for scheduled scratch restore drills.
**Owner**: Homelab platform operator · **Escalation**: Never delete a live PVC or overwrite a live SQLite volume before validating the restored copy in a
scratch PVC first.
**Last verified**: 2026-12-25 against `marcinjurczak/homelab` (`main` @ `900769a`, Longhorn `1.13.0`, `snapshot-controller 5.4.1`).

## Symptom & detection

A Longhorn-backed PVC has suffered logical file deletion, SQLite corruption (`home-assistant_v2.db`, `gotify.db`), or unrecoverable volume fault, and must be
restored from a CSI `VolumeSnapshot` (`longhorn-snapshot`) or an off-node Longhorn backup.

- **Key non-Postgres stateful PVCs**:
  - Tier 0: `vaultwarden/vaultwarden-data` (`/data/rsa_key.pem`, attachments, sends)
  - Tier 1: `home-assistant/home-assistant-0` (`home-assistant_v2.db` SQLite + WAL), `n8n/n8n-data`
  - Tier 2: `gotify/gotify-data` (`gotify.db` SQLite), `mealie/mealie-data`, `media/*-config`
- **What this is NOT**:
  - Volume is `degraded` (1–2 replicas rebuilding after node reboot) with intact data → use [Longhorn Degraded Volume](longhorn-degraded-volume.md).
  - A PostgreSQL database needs point-in-time recovery → use [CNPG PITR Restore](cnpg-pitr-restore.md).

## First 60 seconds

Run these three read-only commands to confirm available CSI `VolumeSnapshot`s, Longhorn internal snapshots, and off-node backups.

1. Check CSI `VolumeSnapshotClass` and existing `VolumeSnapshot`s:

   ```bash
   kubectl get volumesnapshotclass
   kubectl get volumesnapshot -A
   ```

   - **Healthy**: `longhorn-snapshot` `VolumeSnapshotClass` exists; recent `VolumeSnapshot` objects report `READYTOUSE=true`.
   - **Unhealthy**: No CSI `VolumeSnapshot` exists for the target PVC (check Longhorn native snapshots/backups in Step 2).

2. Check Longhorn native snapshots and off-node backups:

   ```bash
   kubectl -n longhorn-system get volumes.longhorn.io
   kubectl -n longhorn-system get backups.longhorn.io --sort-by='.metadata.creationTimestamp' | tail -n 15
   ```

   - **Healthy**: Target volume has recent `daily-snapshot` snapshots or a completed off-node `Backup` CR.
   - **Unhealthy**: Zero snapshots and zero off-node backups (check application-level dumps inside `/config/Backups/` or NAS).

3. Verify `rpi5-1..3` storage nodes have headroom for a scratch restore PVC:

   ```bash
   kubectl -n longhorn-system get nodes.longhorn.io
   ```

   - **Healthy**: `rpi5-1..3` report `READY=True` and `SCHEDULABLE=True`.
   - **Unhealthy**: Any storage node full or `NotReady`.

## Triage

- **Are you restoring from a CSI `VolumeSnapshot` (or taking an on-demand snapshot first to test a scratch restore)?**
  - **YES** → Go to **Mitigation A** (clone into an isolated scratch PVC and verify checksums / SQLite `PRAGMA integrity_check`).
- **Are you restoring from an off-node Longhorn `Backup` (full volume loss / cold recovery)?**
  - **YES** → Go to **Mitigation B** (create a new Longhorn PVC with `fromBackup` via Longhorn UI or declarative `StorageClass`/PV).

## Mitigations

### Mitigation A — Isolated scratch restore from CSI `VolumeSnapshot` + integrity verification

- **Blast radius**: Zero production impact; provisions a read-only verification PVC in the same namespace (or scratch namespace) using `longhorn-1rep`.
- **Preconditions**: `VolumeSnapshotClass/longhorn-snapshot` is present and target `VolumeSnapshot` reports `READYTOUSE=true`.
- **STOP condition**: Do NOT detach or delete the production PVC during scratch verification.

⚠️ **Changes state**:

```bash
# 1. Optional: create an on-demand VolumeSnapshot of <source-pvc> (skip if restoring an existing snapshot):
kubectl -n <namespace> apply -f - <<'EOF'
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: drill-snap-<source-pvc>
spec:
  volumeSnapshotClassName: longhorn-snapshot
  source:
    persistentVolumeClaimName: <source-pvc>
EOF

kubectl -n <namespace> wait --for=jsonpath='{.status.readyToUse}'=true volumesnapshot/drill-snap-<source-pvc> --timeout=5m

# 2. Restore the VolumeSnapshot into an isolated scratch PVC:
kubectl -n <namespace> apply -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: scratch-restore-<source-pvc>
spec:
  storageClassName: longhorn-1rep
  dataSource:
    name: drill-snap-<source-pvc>
    kind: VolumeSnapshot
    apiGroup: snapshot.storage.k8s.io
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: <source-size>
EOF
```

Mount `scratch-restore-<source-pvc>` read-only in an ephemeral PSS-compliant pod to verify files:

- **SQLite volumes (`home-assistant`, `gotify`)**: Copy the `.db` (plus `-wal`/`-shm` if present) to `/tmp` inside the verification pod and run
  `sqlite3 /tmp/<db>.db "PRAGMA integrity_check;"` — must return `ok`. (Note: live WAL-mode SQLite snapshots can occasionally require WAL replay; always verify
  with `PRAGMA integrity_check` before trusting a snapshot.)
- **Vaultwarden (`vaultwarden-data`)**: Confirm `/mnt/rsa_key.pem` exists, is non-empty, and matches expected SHA-256 fingerprint.

- **Confirmation**: Verification pod reports `PRAGMA integrity_check` = `ok` or expected files/checksums match.
- **Rollback / cleanup**: Delete the verification pod, `scratch-restore-<source-pvc>`, and temporary `drill-snap-<source-pvc>`.

---

### Mitigation B — Restore from an off-node Longhorn `Backup` into a scratch PVC

- **Blast radius**: Creates a new volume/PVC from the off-node backup without altering live volumes.
- **Preconditions**: `BackupTarget/default` is `AVAILABLE=true` and target `Backup` reports `STATE=completed`.
- **When NOT to use this**: Never restore directly onto an attached live workload PVC name while the pod is still running.

⚠️ **Changes state**:

```bash
# 1. Inspect the backup URL from the Backup CR:
kubectl -n longhorn-system get backup.longhorn.io <backup-name> -o jsonpath='{.status.url}{"\n"}'

# 2. In Longhorn UI (https://longhorn.jurczak.site) -> Backup -> select volume -> Restore Latest/Specific Backup:
#    - Name the restored volume: scratch-restore-<pvc>
#    - Replica count: 1 (for drill) or 3 (for Tier-0/1 production cutover)
#    - Create PV/PVC bound to a scratch name, mount read-only, and verify integrity before any production cutover.
```

- **Confirmation**: Restored volume attaches cleanly, passes filesystem and SQLite/checksum checks, and measured RTO is recorded.
- **Rollback / cleanup**: Detach and delete the scratch PV/PVC and Longhorn volume once the drill completes.

## Verification

```bash
kubectl -n <namespace> get pvc,volumesnapshot
kubectl -n longhorn-system get volumes.longhorn.io
```

Confirm no orphan scratch PVCs or volumes remain after a drill, and all production volumes report `ROBUSTNESS=healthy`.

## Escalation

Stop all mutations immediately if:

- Restored SQLite database fails `PRAGMA integrity_check` (try the next older snapshot or off-node backup; keep the original broken PVC retained); OR
- Longhorn volume fails to attach with a stale `volumeattachment.longhorn.io` ticket (check [Longhorn Degraded Volume](longhorn-degraded-volume.md)).

## Related

- [Longhorn Degraded Volume](longhorn-degraded-volume.md)
- [Backup & Snapshot Failure](backup-failure.md)
- [Tier-0 Recovery: Vaultwarden & Immich](vaultwarden-immich-recovery.md)
- [CNPG PITR Restore](cnpg-pitr-restore.md)

# CloudNativePG: Failed or Stuck Major Version Upgrade — Runbook

**Severity**: SEV2 if a single app database (`mealie`, `gatus`, `qui`, `n8n`, `immich`, `grafana`) is halted; SEV1 if `authentik-postgres` is down (blocks SSO).
**Owner**: Homelab platform operator · **Escalation**: Stop and snapshot the Longhorn PVC before any destructive action if `PGDATA` state is ambiguous.
**Last verified**: 2026-12-01 against k3s cluster `default` (`v1.36.5+k3s1`, CNPG `1.30.2`, commit `c39111b`).

## Symptom & detection

A CloudNativePG (CNPG) `Cluster` remains in `Phase: Upgrading Postgres major version` with `0` ready instances, its `*-major-upgrade` Job is `Failed`
(`BackoffLimitExceeded`, because CNPG sets `backoffLimit: 0`) or stuck active, and dependent apps fail DB connections (`CrashLoopBackOff` or HTTP `503`).

- **Alerts** ([cnpg-alerts.yaml](../infrastructure/configs/kube-prometheus-stack/cnpg-alerts.yaml)):
  - `CNPGMajorUpgradeFailed` (`critical`, `for: 2m`): `kube_job_status_failed{job_name=~".*-major-upgrade.*"} > 0`
  - `CNPGMajorUpgradeStuck` (`warning`, `for: 15m`): `kube_job_status_active{job_name=~".*-major-upgrade.*"} > 0`
  - `CNPGClusterNotReady` (`critical`, `for: 3m`): `*-postgres-rw` Service has zero ready EndpointSlice endpoints
- **Routing**: Evaluated by Prometheus and routed via Alertmanager directly to Discord and `n8n-investigator` — works even when Grafana itself is down.
- **What this is NOT**:
  - Instance pod is running/restarting with no `*-major-upgrade` Job → use [CNPG Database Unhealthy](cnpg-database-unhealthy.md).
  - Pod is `Pending` due to degraded/faulted storage replicas → use [Longhorn Degraded Volume](longhorn-degraded-volume.md).

## First 60 seconds

Run these three read-only commands to identify affected clusters, failed upgrade jobs, and version state.

1. List all CNPG clusters, their current `PGDATA` major version, target version, and phase:

   ```bash
   kubectl get clusters.postgresql.cnpg.io -A \
     -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,SPEC:.spec.imageName,PGDATA:.status.pgDataImageInfo.majorVersion,TARGET:.status.targetPgDataImageInfo.majorVersion,PHASE:.status.phase
   ```

   - **Healthy**: `TARGET` is `<none>` and `PHASE` is `Cluster in healthy state`.
   - **Unhealthy**: `TARGET` is populated (e.g. `18`) and `PHASE` is `Upgrading Postgres major version`.

2. List major-upgrade Jobs and pods across namespaces:

   ```bash
   kubectl get jobs,pods -A -l cnpg.io/jobRole=major-upgrade -o wide
   ```

   - **Healthy**: `No resources found`.
   - **Unhealthy**: Job shows `Failed` (`0/1`) or pod shows `Unknown`, `Init:Unknown`, `Error`, or `OOMKilled`.

3. Check CNPG operator logs to confirm it is waiting on the job:

   ```bash
   kubectl -n cnpg-system logs deploy/cnpg-cloudnative-pg --tail=40
   ```

   - **Expected when halted**: Repeated `"Major upgrade job not completed."` entries for the stuck cluster.

## Triage

Set `<ns>` and `<cluster>` (for example `ns=mealie`, `cluster=mealie-postgres`, `pod=<upgrade-pod-name>`).

### Step 1: Determine whether `pg_upgrade` already swapped `PGDATA`

Inspect the upgrade pod container states and logs:

```bash
kubectl -n <ns> describe pod <upgrade-pod>
kubectl -n <ns> logs <upgrade-pod> -c major-upgrade --tail=50
```

- **Did `major-upgrade` log `"Moving the new data directory in place"` and `"Upgrade completed successfully"`?**
  - **YES** → `PGDATA` on the PVC is **already upgraded to the new major version** and the old data directory was deleted (this happens when `kubelet`/`k3s`
    restarts right after `pg_upgrade` finishes, marking the pod `Unknown / Exit Code 255`). Go to **Mitigation C**.
    **Do NOT revert `imageName` or delete the Job before patching status.**
  - **NO** (`bootstrap-controller` or `prepare` failed, `major-upgrade` never started, or `pg_upgrade` exited before moving `pgdata-new`) → `PGDATA` on the PVC
    is **still the untouched old major version**. Go to **Step 2**.

### Step 2: Check why the pre-swap upgrade failed

```bash
kubectl -n <ns> logs <upgrade-pod> -c bootstrap-controller --tail=30
kubectl -n <ns> logs <upgrade-pod> -c prepare --tail=30
kubectl -n <ns> logs <upgrade-pod> -c major-upgrade --tail=80
```

- **Transient infrastructure interruption** (e.g., `Reason: Unknown, Exit Code: 255`, node `k3s`/kubelet restart, `FailedMount` of `kube-root-ca.crt`, or
  temporary etcd timeout)?
  - **YES** → Confirm nodes are healthy (`kubectl get nodes`), then use **Mitigation A** (retry upgrade) or **Mitigation B** (safe rollback to old version).
  - **NO** (extension mismatch, library error, collation/checksum incompatibility, or `OOMKilled`) → Use **Mitigation B** (rollback to old version) to restore
    service immediately, then fix the incompatibility before retrying.

### Step 3: Check Longhorn PVC attachment health

```bash
PVC_VOL=$(kubectl -n <ns> get pvc <cluster>-1 -o jsonpath='{.spec.volumeName}')
kubectl -n longhorn-system get volume.longhorn.io,volumeattachment.longhorn.io "$PVC_VOL" -o yaml
```

- **Does `volumeattachment.longhorn.io` contain `snapshot-controller-*` tickets whose Snapshot CRs no longer exist?**
  - Check with `kubectl -n longhorn-system get snapshot.longhorn.io <snapshot-id>`.
  - If `NotFound` and a restarted instance pod stalls with `FailedAttachVolume`, remove the orphaned `snapshot-controller-*` ticket(s) (see **Mitigation D**).

## Mitigations

### Prerequisite (mandatory before every mitigation)

Because CNPG backups may not exist for every cluster, take a manual Longhorn snapshot of `<cluster>-1`'s volume (`$PVC_VOL`) in the Longhorn UI before making
any state change.

---

### Mitigation A — Retry an interrupted pre-swap upgrade

- **Blast radius**: Affected cluster only (remains offline for ~60–90s while `pg_upgrade` runs).
- **Preconditions**: Step 1 confirmed `PGDATA` was **not** swapped; failure cause was transient; Longhorn snapshot taken.
- **When NOT to use this**: Never use if `major-upgrade` logged `"Upgrade completed successfully"` (use **Mitigation C**) or if `pg_upgrade` failed due to an
  extension or config incompatibility (use **Mitigation B**).

⚠️ **Changes state**:

```bash
kubectl -n <ns> delete job <cluster>-1-major-upgrade
```

- **Confirmation**: CNPG automatically spawns a new `<cluster>-1-major-upgrade` Job, completes it, and starts `<cluster>-1`:

  ```bash
  kubectl -n <ns> get jobs,pods -l cnpg.io/cluster=<cluster> -w
  ```

- **Rollback**: If the new Job fails before swapping `PGDATA`, execute **Mitigation B**.

---

### Mitigation B — Safe rollback to previous PostgreSQL major version (pre-swap only)

- **Blast radius**: Affected cluster only (restores service on the old PostgreSQL major version).
- **Preconditions**: Step 1 confirmed `PGDATA` was **not** swapped (`"Moving the new data directory in place"` was NOT logged); Longhorn snapshot taken.
- **When NOT to use this**: **NEVER** use if `major-upgrade` already swapped `PGDATA` and deleted the old directory — the old PostgreSQL binary cannot open
  newer `PGDATA` files.

⚠️ **Changes state**:

1. Revert `spec.imageName` in the cluster's `postgres.yaml` in Git back to the previous major version (matching `.status.pgDataImageInfo.image`), commit, and
   push so Flux reconciles it (or for urgent recovery before Git push, suspend the Flux Kustomization and patch `spec.imageName`).
2. CNPG detects the reverted image, automatically deletes the failed `<cluster>-1-major-upgrade` Job, and boots `<cluster>-1` on the previous major version.

- **Confirmation**:

  ```bash
  kubectl -n <ns> get cluster.postgresql.cnpg.io <cluster>
  # Expected: READY 1, STATUS "Cluster in healthy state"
  ```

- **Rollback**: Re-apply the target major version commit once the underlying incompatibility is resolved.

---

### Mitigation C — Complete recovery when `pg_upgrade` already swapped `PGDATA` (post-swap)

- **Blast radius**: Affected cluster only (transitions CNPG status to match on-disk `PGDATA` and boots the new major version).
- **Preconditions**: Step 1 confirmed `"Moving the new data directory in place"` and `"Upgrade completed successfully"` in `major-upgrade` logs; Longhorn
  snapshot taken.
- **When NOT to use this**: **NEVER** use unless `major-upgrade` logs prove the swap completed. Patching `pgDataImageInfo` to a newer version while `PGDATA` is
  still on the old version will cause Postgres to crash on startup with a version mismatch.

⚠️ **Changes state** (run in this exact order — patching `/status` FIRST prevents CNPG from launching a second `pg_upgrade` against already-upgraded `PGDATA`):

```bash
# 1) Set Cluster status to match the already-upgraded PGDATA image and major version
kubectl -n <ns> patch cluster.postgresql.cnpg.io <cluster> \
  --subresource=status --type=merge \
  -p '{"status":{"pgDataImageInfo":{"image":"<target-image>","majorVersion":<target-major>},"targetPgDataImageInfo":null}}'

# 2) Delete the failed Job so CNPG exits the upgrade path and creates <cluster>-1
kubectl -n <ns> delete job <cluster>-1-major-upgrade
```

- **Confirmation**:

  ```bash
  kubectl -n <ns> get cluster.postgresql.cnpg.io <cluster>
  # Expected: READY 1, STATUS "Cluster in healthy state"
  kubectl -n <ns> exec <cluster>-1 -c postgres -- psql -U postgres -c "SELECT version();"
  # Expected: PostgreSQL <target-major>.x ...
  ```

- **Rollback**: If `<cluster>-1` fails to start, pause CNPG reconciliation
  (`kubectl -n <ns> annotate cluster.postgresql.cnpg.io <cluster> cnpg.io/reconciliationLoop=disabled`), inspect
  `kubectl -n <ns> logs <cluster>-1 -c postgres`, and restore the Longhorn snapshot taken in the prerequisite step before retrying.

---

### Mitigation D — Clear orphaned Longhorn `snapshot-controller` attachment tickets

- **Blast radius**: Single Longhorn volume metadata (`VolumeAttachment`); does not touch active `csi-attacher` tickets.
- **Preconditions**: Step 3 confirmed `kubectl -n longhorn-system get snapshot.longhorn.io <snapshot-id>` returns `NotFound`.
- **When NOT to use this**: Do not remove a ticket if its Snapshot CR still exists or if the ticket type is `csi-attacher`.

⚠️ **Changes state**:

```bash
kubectl -n longhorn-system patch volumeattachment.longhorn.io "$PVC_VOL" \
  --type=json \
  -p='[{"op":"remove","path":"/spec/attachmentTickets/snapshot-controller-<snapshot-id>"}]'
```

- **Confirmation**: `kubectl -n longhorn-system get volumeattachment.longhorn.io "$PVC_VOL" -o yaml` shows only the active `csi-attacher` ticket
  (`satisfied: true`).
- **Rollback**: None required; Longhorn recreates valid tickets automatically if a snapshot operation is requested.

## Verification

1. Confirm all CNPG clusters are healthy and on expected versions:

   ```bash
   kubectl get clusters.postgresql.cnpg.io -A
   ```

   Expected: every cluster reports `Cluster in healthy state` with `READY == INSTANCES`.

2. Confirm dependent applications and Flux Kustomizations recovered:

   ```bash
   kubectl -n <ns> get pods
   kubectl -n flux-system get kustomizations.kustomize.toolkit.fluxcd.io
   ```

   Expected: application pods are `Running` and `Ready`; `infra-observability`, `infra-configs`, and `apps` report `Ready=True`.

3. Refresh PostgreSQL optimizer statistics (per `pg_upgrade` guidance):

   ```bash
   # For PostgreSQL 18+:
   kubectl -n <ns> exec <cluster>-1 -c postgres -- vacuumdb -U postgres --all --analyze-in-stages --missing-stats-only

   # For PostgreSQL 17:
   kubectl -n <ns> exec <cluster>-1 -c postgres -- vacuumdb -U postgres --all --analyze-in-stages
   ```

## Escalation

Escalate / pause all cluster changes immediately if:

- Recovery does not restore `Cluster in healthy state` within **15 minutes**; OR
- `major-upgrade` logs are unavailable (pod already garbage-collected) and `PG_VERSION` on the PVC is unknown; OR
- `postgres` refuses to start with `database files are incompatible with server` or data-corruption errors.

Hand over: `kubectl -n <ns> get cluster <cluster> -o yaml`, `kubectl -n <ns> describe job,pod -l cnpg.io/cluster=<cluster>`, `major-upgrade` logs, Longhorn
snapshot name, and `journalctl -u k3s` from the scheduled node around failure time.

## Root cause & follow-up

- **2026-12-01 incident** (`investigations/2026-12-01-postgres-major-upgrade-stuck.md`): Renovate PR #112 bumped 6 live CNPG clusters across major PostgreSQL
  versions in a single commit (`c39111b`). Five upgrade Jobs scheduled onto `minipc-1` (etcd/control-plane), spiking CPU to 81.7% and disk I/O 25×; embedded
  `etcd` stalled, `kube-controller-manager` lost leader election, and `k3s.service` exited (`status=1/FAILURE`), killing `mealie-postgres` (post-swap) and
  `grafana-postgres` (pre-swap) with `Unknown / 255`.
- **Durable preventions in place**:
  - Renovate automated `major` updates for CNPG images are disabled in [renovate.json](../renovate.json) so major upgrades happen one cluster at a time.
  - All CNPG `Cluster` manifests prefer non-control-plane nodes and set cross-cluster `additionalPodAntiAffinity`.
  - `CNPGMajorUpgradeFailed`, `CNPGMajorUpgradeStuck`, and `CNPGClusterNotReady` alert via Prometheus/Alertmanager independently of Grafana.

## Related

- [CNPG Database Unhealthy](cnpg-database-unhealthy.md)
- [Longhorn Degraded Volume](longhorn-degraded-volume.md)
- [Flux Reconciliation Failure](flux-reconciliation-failure.md)
- [CNPG PrometheusRule Alerts](../infrastructure/configs/kube-prometheus-stack/cnpg-alerts.yaml)
- [Architecture Overview](../ARCHITECTURE.md)

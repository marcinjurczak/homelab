# CloudNativePG: Database Cluster Unhealthy — Runbook

**Severity**: SEV1 if `authentik-postgres` or `vaultwarden-postgres` is down (`CNPGClusterDown` / `CNPGClusterNotReady`); SEV2 if another single-app database
(`grafana-postgres`, `immich-postgres`, `mealie-postgres`, `gatus-postgres`, `qui-postgres`, `n8n-postgres`) is down; SEV3 for `CNPGHighConnectionUsage`,
`CNPGDeadlocksDetected`, or `CNPGHighLongRunningTransactions`.
**Owner**: Homelab platform operator · **Escalation**: Stop and take a manual Longhorn snapshot of the database PVC before any destructive action.
**Last verified**: 2026-12-20 against k3s cluster `default` (`v1.36.5+k3s1`, commit `660878a`).

## Symptom & detection

A CloudNativePG (CNPG) `Cluster` (`authentik-postgres`, `grafana-postgres`, `immich-postgres`, `n8n-postgres`, `mealie-postgres`, `gatus-postgres`,
`qui-postgres`, or `vaultwarden-postgres`) is no longer `Cluster in healthy state`, has zero ready write endpoints, is saturating `max_connections`, or is
experiencing sustained deadlocks or long-running transactions.

- **Alerts** ([cnpg-alerts.yaml](../infrastructure/configs/kube-prometheus-stack/cnpg-alerts.yaml)):
  - `CNPGClusterDown` (`critical`, `for: 10m`): `cnpg_collector_up == 0`
  - `CNPGClusterNotReady` (`critical`, `for: 10m`): `*-postgres-rw` Service has zero ready EndpointSlice endpoints
  - `CNPGHighConnectionUsage` (`warning`, `for: 10m`): `> 85%` of `max_connections`
  - `CNPGDeadlocksDetected` (`warning`, `for: 10m`): `>= 3` deadlocks over 15m
  - `CNPGHighLongRunningTransactions` (`warning`, `for: 10m`): active tx `> 5m` (`> 70m` for `immich`)
  - *(WAL archiving and backup failure alerts are covered in [Backup & Snapshot Failure](backup-failure.md).)*
- **Dashboard / Explore**: Grafana Explore (`cnpg_collector_up`, `cnpg_backends_total`, `cnpg_backends_max_tx_duration_seconds`).
- **What this is NOT**:
  - `PHASE` is `Upgrading Postgres major version` with a failed/active `*-major-upgrade` Job → use [CNPG Major Upgrade Failed](cnpg-major-upgrade-failed.md).
  - Pod stuck `Pending` because its Longhorn PVC is `faulted` or `FailedAttachVolume` → use [Longhorn Degraded Volume](longhorn-degraded-volume.md).

## First 60 seconds

Run these three read-only commands to identify which PostgreSQL cluster is degraded, its pod/PVC status, and CNPG operator errors.

1. List all 8 CNPG clusters, instance counts, readiness, and current phase:

   ```bash
   kubectl get clusters.postgresql.cnpg.io -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,INSTANCES:.spec.instances,READY:.status.readyInstances,PHASE:.status.phase
   ```

   - **Healthy**: All 8 clusters show `READY == INSTANCES` (`2/2` for `authentik-postgres`, `1/1` for the other 7) and `PHASE=Cluster in healthy state`.
   - **Unhealthy**: Any cluster has `READY < INSTANCES` or `PHASE` other than `Cluster in healthy state`.

2. Inspect pods and PVCs for the affected `<namespace>` and `<cluster-name>`:

   ```bash
   kubectl -n <namespace> get pods,pvc -l cnpg.io/cluster=<cluster-name> -o wide
   ```

   - **Healthy**: Primary (and replica for `authentik-postgres`) are `1/1 Running`, `RESTARTS` stable, PVCs `Bound`.
   - **Unhealthy**: Pod in `Pending`, `CrashLoopBackOff`, `OOMKilled`, or `0/1 Running`.

3. Check recent CNPG operator logs for reconciliation or failover errors:

   ```bash
   kubectl -n cnpg-system logs deploy/cnpg-cloudnative-pg --tail=60
   ```

   - **Healthy**: Routine reconciliation without repeated errors.
   - **Unhealthy**: Repeated volume attach, fencing, leader-election, or connection errors for `<cluster-name>`.

## Triage

### Step 1: Classify the failure mode from pod status and logs

```bash
kubectl -n <namespace> describe cluster <cluster-name>
kubectl -n <namespace> logs -l cnpg.io/cluster=<cluster-name> -c postgres --tail=80
```

- **Is the pod `Pending` with `FailedAttachVolume` / `FailedMount`?**
  - **YES** → Check Longhorn volume state (`kubectl -n longhorn-system get volumes.longhorn.io`) and follow [Longhorn Degraded Volume](longhorn-degraded-volume.md).
- **Was the pod terminated with `Reason: OOMKilled`?**
  - **YES** → Go to **Mitigation B** (raise memory limit via GitOps).
- **Is the pod `Running`, but `CNPGHighConnectionUsage`, `CNPGDeadlocksDetected`, or `CNPGHighLongRunningTransactions` is firing?**
  - **YES** → Go to **Step 2**.
- **Is a replica out of sync on a multi-instance cluster (`authentik-postgres`)?**
  - **YES** → Go to **Step 3**.

### Step 2: Inspect live connections, locks, and long-running transactions (read-only)

Replace `<primary-pod>` with the primary pod (for example `authentik-postgres-1`):

```bash
kubectl -n <namespace> exec <primary-pod> -c postgres -- psql -U postgres -c \
  "SELECT pid, usename, datname, state, now() - xact_start AS xact_age, left(query, 80) AS query FROM pg_stat_activity WHERE xact_start IS NOT NULL ORDER BY xact_age DESC LIMIT 15;"
```

- **Are there stuck `idle in transaction` sessions or runaway queries from an app pod?**
  - **YES** → Go to **Mitigation A** (terminate the offending backend or roll the leaking client app pod).
- **Are connections legitimately near `max_connections` with healthy queries?**
  - **YES** → Raise `max_connections` or tune app pool size in Git (`postgres.yaml` / app config).

### Step 3: Check streaming replication on multi-instance clusters (`authentik-postgres`)

```bash
kubectl -n authentik exec authentik-postgres-1 -c postgres -- psql -U postgres -c "SELECT count(*) FROM pg_stat_replication;"
kubectl -n authentik exec authentik-postgres-1 -c postgres -- psql -U postgres -c "SELECT client_addr, state, sync_state, write_lag, replay_lag FROM pg_stat_replication;"
```

- **Does `pg_stat_replication` return `0` rows or growing lag while `authentik-postgres-2` is unhealthy?**
  - **YES** → Inspect `kubectl -n authentik logs authentik-postgres-2 -c postgres --tail=80` and go to **Mitigation C**.

## Mitigations

### Mitigation A — Cancel or terminate stuck PostgreSQL backend / roll leaking app pod

- **Blast radius**: Aborts only the targeted PostgreSQL query/session (or restarts the single client Deployment holding leaked connections).
- **Preconditions**: Step 2 identified a specific stuck `<pid>` (`idle in transaction` or runaway query) that is blocking autovacuum or saturating `max_connections`.
- **When NOT to use this**: Do not kill a legitimate Immich `IntegrityService` read-only scan (<60m) or an active schema migration without confirming it is
  deadlocked.

⚠️ **Changes state**:

```bash
# 1) Try graceful query cancellation first (read-write SQL function):
kubectl -n <namespace> exec <primary-pod> -c postgres -- psql -U postgres -c "SELECT pg_cancel_backend(<pid>);"

# 2) Only if the session stays stuck in 'idle in transaction' after 30s:
kubectl -n <namespace> exec <primary-pod> -c postgres -- psql -U postgres -c "SELECT pg_terminate_backend(<pid>);"
```

- **Confirmation**: Re-run the Step 2 `pg_stat_activity` query and confirm the stuck PID is gone and active connections drop below 80%.
- **Rollback**: None required; client applications automatically reconnect and retry aborted transactions.

---

### Mitigation B — Fix `OOMKilled` PostgreSQL instance via GitOps

- **Blast radius**: Rolling restart of the single affected CNPG cluster (~30–60s brief write interruption for single-instance clusters).
- **Preconditions**: `kubectl -n <namespace> describe pod <pod>` confirmed `Last State: Terminated (Reason: OOMKilled)`.
- **When NOT to use this**: Do not use if OOM was caused by an unindexed runaway query that can be stopped first via **Mitigation A**.

⚠️ **Changes state**:

1. Edit `spec.resources.limits.memory` (and `shared_buffers` if oversized) in the cluster's `postgres.yaml` in Git, commit, and push.
2. Reconcile Flux (`flux reconcile source git flux-system && flux reconcile kustomization <ks-name>`).

- **Confirmation**:

  ```bash
  kubectl -n <namespace> get cluster.postgresql.cnpg.io <cluster-name>
  kubectl -n <namespace> get pods -l cnpg.io/cluster=<cluster-name>
  ```

  Expected: `Cluster in healthy state` with `0` new OOM restarts.

- **Rollback**: Revert the Git commit and reconcile Flux.

---

### Mitigation C — Recover a broken standby replica (multi-instance cluster only)

- **Blast radius**: Rebuilds the non-primary standby pod (`authentik-postgres-2`) from the healthy primary; primary writes remain online.
- **Preconditions**: Primary (`authentik-postgres-1`) is confirmed `Running` and `Cluster` primary; standby logs show diverged timeline or corrupted WAL.
- **When NOT to use this**: **NEVER** delete the primary pod or PVC, and **NEVER** use this on a 1-instance cluster!

⚠️ **Changes state**:

1. Verify which pod is the current primary:

   ```bash
   kubectl -n authentik get cluster.postgresql.cnpg.io authentik-postgres -o jsonpath='{.status.currentPrimary}{"\n"}'
   ```

2. Take a manual Longhorn snapshot of the primary PVC first, then delete ONLY the broken standby pod (never the primary) or use CNPG `destroy` on the standby
   instance if PVC recreation is required:

   ```bash
   kubectl -n authentik delete pod <standby-pod-name>
   ```

- **Confirmation**: `kubectl -n authentik get cluster authentik-postgres` returns `2/2` `Cluster in healthy state` and `pg_stat_replication` returns `1` row.
- **Rollback**: CNPG automatically re-provisions the standby from the live primary; if replication still fails, leave the primary untouched and escalate.

## Verification

```bash
kubectl get clusters.postgresql.cnpg.io -A
kubectl -n <namespace> get pods -o wide
```

Confirm all 8 CNPG clusters report `Cluster in healthy state` (`READY == INSTANCES`), dependent application pods pass readiness probes, and all CNPG alerts
(`CNPGClusterDown`, `CNPGClusterNotReady`, `CNPGHighConnectionUsage`, `CNPGDeadlocksDetected`, `CNPGHighLongRunningTransactions`) have cleared.

## Escalation

Escalate / halt all changes immediately if:

- The primary pod fails to start with WAL corruption, `PANIC`, or `database files are incompatible with server`; OR
- `authentik-postgres` remains down for >10 minutes (blocking SSO across protected services); OR
- Two or more CNPG clusters fail simultaneously (suspect shared Longhorn storage or `etcd` contention).

Collect `kubectl -n <namespace> describe cluster <cluster-name>`, `kubectl -n <namespace> logs <pod> -c postgres --previous`, and CNPG operator logs.

## Root cause & follow-up

- Seven of eight CNPG clusters run as single instances (`instances: 1`; only `authentik-postgres` runs `instances: 2`), so node/storage disruptions cause brief
  downtime until reattachment completes.
- Always check whether a recent Renovate PR or schema migration triggered the incident before modifying resources.

## Related

- [CNPG Major Upgrade Failed](cnpg-major-upgrade-failed.md)
- [CNPG PITR Restore](cnpg-pitr-restore.md)
- [Backup & Snapshot Failure](backup-failure.md)
- [Longhorn Degraded Volume](longhorn-degraded-volume.md)
- [Authentik SSO & LDAP Outage](authentik-sso-outage.md)
- [CNPG PrometheusRule Alerts](../infrastructure/configs/kube-prometheus-stack/cnpg-alerts.yaml)
- [Architecture Overview](../ARCHITECTURE.md)

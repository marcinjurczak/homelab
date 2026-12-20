# Logging Pipeline Degraded: Loki, RustFS & Alloy — Runbook

**Severity**: SEV2 if `LokiChunkFlushFailures` risks losing buffered logs before S3 flush; SEV3 for `LokiDiscardingLogs`, `AlloyDroppedLogEntries`, or
`AlloyNodeJournalSilent`.
**Owner**: Homelab platform operator · **Escalation**: Never delete `rustfs-data` or `storage-loki-0` PVCs — check Longhorn volume health first.
**Last verified**: 2026-12-20 against k3s cluster `default` (`v1.36.5+k3s1`, commit `660878a`).

## Symptom & detection

Loki (`logging/loki-0`) cannot flush log chunks to RustFS S3 (`logging/rustfs`), Loki is discarding incoming log lines, or Grafana Alloy (`logging/ds/alloy`)
is dropping log batches or failing to ship systemd host journal logs from one or more nodes.

- **Alerts** ([observability-alerts.yaml](../infrastructure/configs/kube-prometheus-stack/observability-alerts.yaml)):
  - `LokiChunkFlushFailures` (`critical`, `for: 10m`): `sum(rate(loki_ingester_chunk_flush_failures_total[5m])) > 0`
  - `LokiDiscardingLogs` (`warning`, `for: 10m`): `sum by (reason) (rate(loki_discarded_samples_total[5m])) > 1`
  - `AlloyDroppedLogEntries` (`warning`, `for: 15m`): `sum by (pod) (rate(loki_write_dropped_entries_total[5m])) > 0`
  - `AlloyNodeJournalSilent` (`warning`, `for: 1h`): `sum by (pod) (increase(loki_source_journal_target_lines_total[6h])) == 0`
- **Dashboard / Explore**: Grafana Explore (Loki datasource + Prometheus metrics `loki_ingester_chunk_flush_failures_total`, `loki_discarded_samples_total`,
  `loki_write_dropped_entries_total`, `loki_source_journal_target_lines_total`).
- **What this is NOT**:
  - Alertmanager delivery failure, empty Prometheus scrape pool, or Gatus down → use
    [Observability Self-Monitoring Degraded](observability-self-monitoring-degraded.md).
  - Zot OCI container registry down or returning 5xx → use [Zot Registry Degraded](zot-registry-degraded.md).
  - Underlying Longhorn PVC faulted (`rustfs-data`, `rustfs-logs`, `storage-loki-0`) → use [Longhorn Degraded Volume](longhorn-degraded-volume.md).

## First 60 seconds

Run these three read-only commands to inspect all `logging` pods/PVCs, Loki ingester errors, and RustFS S3 health.

1. List all `logging` pods, PVCs, and NetworkPolicies:

   ```bash
   kubectl -n logging get pods,pvc,netpol -o wide
   ```

   - **Healthy**: `loki-0` (`1/1`), `rustfs-*` (`1/1`), and 7 `alloy-*` pods (`2/2`, one per node) are `Running`; PVCs `rustfs-data` (`5Gi`), `rustfs-logs`
     (`2Gi`), and `storage-loki-0` (`5Gi`) are `Bound`.
   - **Unhealthy**: `loki-0` or `rustfs` restarting/`Pending`, or fewer than 7 `alloy-*` pods Ready.

2. Check recent Loki logs for chunk flush errors or ingestion rejections:

   ```bash
   kubectl -n logging logs sts/loki --tail=80
   ```

   - **Healthy**: Routine compaction/flush logs with zero S3 connection errors or sustained `entry too far behind` / rate-limit drops.
   - **Unhealthy**: Repeated S3 `503`/`connection refused` errors to `rustfs` (`LokiChunkFlushFailures`) or `entry too far behind` / `rate_limited`
     (`LokiDiscardingLogs`).

3. Check recent RustFS S3 backend logs:

   ```bash
   kubectl -n logging logs deploy/rustfs -c rustfs --tail=80
   ```

   - **Healthy**: Serving S3 API requests cleanly without `ENOSPC` / I/O errors.
   - **Unhealthy**: Disk full (`ENOSPC`), bucket errors, or pod stuck `ContainerCreating` (multi-attach on RWO PVC).

## Triage

### Step 1: Branch by firing alert

- **`LokiChunkFlushFailures` firing**:
  1. Check `rustfs` pod status and `rustfs-data` / `rustfs-logs` PVC capacity & Longhorn health (`kubectl -n longhorn-system get volumes.longhorn.io`).
  2. Confirm `deploy/rustfs` uses `strategy: Recreate` (so Renovate rollouts never deadlock on RWO PVCs).
  3. If `rustfs` is wedged or `loki-0` cannot reach `rustfs`, check `netpol/rustfs-ingress` and go to **Mitigation A**.
- **`LokiDiscardingLogs` or `AlloyDroppedLogEntries` firing**:
  1. Inspect Alloy logs for HTTP 400 (`entry too far behind` / `line_too_long`) vs HTTP 429 (`rate_limited`) vs connection timeouts:

     ```bash
     kubectl -n logging logs -l app.kubernetes.io/name=alloy -c alloy --tail=40
     ```

  2. Check `netpol/loki-ingress` and `netpol/logging-ingress-isolation` if Alloy reports connection timeouts to `loki.logging.svc.cluster.local:3100`.
  3. If a chatty workload is flooding Loki (`rate_limited`), identify the noisy namespace/pod in Grafana Explore and go to **Mitigation B**.
- **`AlloyNodeJournalSilent` firing**:
  1. Verify host journal directories inside the affected node's `<alloy-pod>`:

     ```bash
     kubectl -n logging exec <alloy-pod> -c alloy -- ls -la /var/log/journal /run/log/journal
     ```

     - **Expected**: Persistent journals under `/var/log/journal` on Debian 13 (`minipc-1..3`) or volatile journals under `/run/log/journal` on Debian 12
       (`rpi4-1`, `rpi5-1..3`).
  2. Confirm both journal paths are configured in `cm/alloy-config` and restart only the affected Alloy pod via **Mitigation C**.

## Mitigations

### Mitigation A — Recover RustFS S3 backend (`LokiChunkFlushFailures`)

- **Blast radius**: Brief (~15–30s) S3 unavailability during `rustfs` `Recreate` rollout; Loki buffers incoming chunks in its WAL (`storage-loki-0`) and
  flushes once RustFS returns.
- **Preconditions**: Longhorn volumes for `rustfs-data` and `rustfs-logs` are `healthy` and not 100% full (`kubectl -n longhorn-system get volumes.longhorn.io`).
- **When NOT to use this**: Do not restart `rustfs` if its Longhorn PVC is `faulted` (fix storage first via [Longhorn Degraded Volume](longhorn-degraded-volume.md))
  or if `rustfs-data` is 100% full (expand PVC or shorten Loki retention in Git first).

⚠️ **Changes state**:

```bash
kubectl -n logging rollout restart deploy/rustfs
kubectl -n logging rollout status deploy/rustfs --timeout=120s
```

- **Confirmation**: `kubectl -n logging logs sts/loki --tail=40` shows chunk flushes succeeding and `LokiChunkFlushFailures` clears.
- **Rollback**: If a recent `rustfs` image bump broke S3 compatibility, revert `infrastructure/observability/rustfs/` in Git and reconcile `infra-observability`.

---

### Mitigation B — Tune Loki ingestion limits or silence noisy log producer (`LokiDiscardingLogs`)

- **Blast radius**: Applies updated Loki ingestion limits via GitOps (brief `loki-0` StatefulSet restart) or fixes the noisy producer.
- **Preconditions**: `LokiDiscardingLogs` `reason` label identified (`rate_limited`, `line_too_long`, or `greater_than_max_sample_age`).
- **When NOT to use this**: Do not raise limits blindly when a crash-looping pod is emitting megabytes/sec of spam — fix the noisy workload first.

⚠️ **Changes state**:

1. If a specific workload is spamming logs, fix or scale down the noisy pod.
2. Otherwise adjust `limits_config` in `infrastructure/observability/loki/release.yaml`, commit, push, and reconcile:

   ```bash
   flux reconcile source git flux-system
   # Do NOT pass --with-source on infra-observability: it consumes an ExternalArtifact.
   flux reconcile kustomization infra-observability
   ```

- **Confirmation**: `loki_discarded_samples_total` stops increasing and `LokiDiscardingLogs` clears.
- **Rollback**: Revert the Git commit and reconcile `infra-observability`.

---

### Mitigation C — Restart a wedged Alloy DaemonSet pod (`AlloyNodeJournalSilent` / `AlloyDroppedLogEntries`)

- **Blast radius**: Restarts only the single affected node's Alloy pod (~10s log-shipping gap on that node; DaemonSet immediately recreates it).
- **Preconditions**: Step 1 confirmed host journal files exist under `/var/log/journal` or `/run/log/journal` and Loki is Ready (`loki-0` `1/1 Running`).
- **When NOT to use this**: Do not delete all Alloy pods when Loki itself is down or unreachable (fix Loki/NetworkPolicy first).

⚠️ **Changes state**:

```bash
kubectl -n logging delete pod <alloy-pod>
```

- **Confirmation**: New `alloy-*` pod on that node reaches `2/2 Running` and `loki_source_journal_target_lines_total` increments in Prometheus.
- **Rollback**: None required; DaemonSet recreates the pod automatically. If `alloy-config` is missing a journal path, fix it in Git under
  `infrastructure/observability/alloy/`.

## Verification

```bash
kubectl -n logging get pods,pvc -o wide
```

Confirm `loki-0`, `rustfs-*`, and all 7 `alloy-*` pods are `Running` and `Ready`, Grafana Explore returns recent pod and host journal logs from all 7 nodes
(`minipc-1..3`, `rpi5-1..3`, `rpi4-1`), and all 4 logging alerts (`LokiChunkFlushFailures`, `LokiDiscardingLogs`, `AlloyDroppedLogEntries`,
`AlloyNodeJournalSilent`) have cleared.

## Escalation

Escalate / pause log-retention increases if:

- `rustfs-data` reaches 100% capacity and blocks all S3 writes (verify Loki compactor retention and expand PVC via GitOps); OR
- `LokiChunkFlushFailures` persists >30 minutes (risk of losing un-flushed in-memory chunks if `loki-0` restarts).

## Root cause & follow-up

- `rustfs` uses `strategy: Recreate` so single-writer Longhorn PVCs (`rustfs-data`, `rustfs-logs`) never deadlock during image updates.
- Debian 13 (`minipc-1..3`) writes systemd journals to `/var/log/journal` while Debian 12 (`rpi*`) writes to `/run/log/journal`; both paths must stay mounted
  in Alloy.

## Related

- [Observability Self-Monitoring Degraded](observability-self-monitoring-degraded.md)
- [Zot Registry Degraded](zot-registry-degraded.md)
- [Longhorn Degraded Volume](longhorn-degraded-volume.md)
- [Observability PrometheusRule Alerts](../infrastructure/configs/kube-prometheus-stack/observability-alerts.yaml)
- [Architecture Overview](../ARCHITECTURE.md)

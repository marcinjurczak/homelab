# Runbook: Logging & Observability Pipeline Degraded

## Alerts

- `LokiChunkFlushFailures`
- `LokiDiscardingLogs`
- `AlloyDroppedLogEntries`
- `AlloyNodeJournalSilent`
- `AlertmanagerNotificationFailures`
- `PrometheusScrapePoolEmpty`
- `GatusDown`
- `ZotDown`
- `ZotHigh5xxRate`

## Symptom

Loki is unable to flush chunks to RustFS S3 or is discarding incoming logs, Alloy is dropping log entries or failing to read host systemd journals, or core
observability/registry components (Alertmanager receivers, Prometheus scrape pools, Gatus, or Zot) are failing.

## Triage (Read-Only)

```bash
kubectl -n logging get pods,pvc -o wide
kubectl -n logging logs sts/loki --tail=80
kubectl -n logging logs deploy/rustfs --tail=80
kubectl -n logging logs -l app.kubernetes.io/name=alloy --tail=40
kubectl -n monitoring logs alertmanager-prometheus-alertmanager-0 -c alertmanager --tail=60
kubectl -n gatus get pods -o wide
kubectl -n zot get pods -o wide
```

For `AlloyNodeJournalSilent`, verify host journal files on the affected node's Alloy pod:

```bash
kubectl -n logging exec <alloy-pod> -c alloy -- ls -la /var/log/journal /run/log/journal
```

For `PrometheusScrapePoolEmpty`, inspect the matching `ServiceMonitor` or `PodMonitor` selector against live Service/Pod labels:

```bash
kubectl get servicemonitors,podmonitors -A
```

## Mitigation

1. **Loki chunk flush failures (`LokiChunkFlushFailures`)**: Check `logging/rustfs` pod health and Longhorn PVCs (`rustfs-data`, `rustfs-logs`). If RustFS
   restarted mid-rollout, confirm `strategy: Recreate` is active and check RustFS logs for S3 errors.
2. **Alloy dropping entries or silent journal (`AlloyDroppedLogEntries`, `AlloyNodeJournalSilent`)**: Confirm Loki readiness (`http://loki.logging.svc:3100/ready`),
   verify `logging-ingress-isolation` NetworkPolicy allows Alloy → Loki `:3100`, and verify both `/var/log/journal` (Debian 13 `minipc-*`) and
   `/run/log/journal` (Debian 12 `rpi*`) paths are configured in `alloy-config`.
3. **Alertmanager notification failures**: Check Discord webhook secret (`alertmanager-discord-webhook-secret`) and Gatus Watchdog token
   (`alertmanager-watchdog-secret`) plus Alertmanager egress to Discord and `gatus.gatus.svc.cluster.local`.
4. **Empty scrape pool / Gatus or Zot down**: Reconcile the owning Flux `Kustomization` and verify target pod readiness, Service labels, and NetworkPolicies
   allowing `monitoring` ingress on the metrics port.

## Verification

```bash
kubectl -n logging get pods
kubectl -n monitoring get pods
kubectl -n gatus get pods
kubectl -n zot get pods
```

Confirm all pods are `Running`, Loki queries return recent logs from all 7 nodes (`minipc-1..3`, `rpi5-1..3`, `rpi4-1`), and `ALERTS{alertstate="firing"}`
shows only `Watchdog`.

# Observability Self-Monitoring Degraded: Alertmanager, Prometheus & Gatus — Runbook

**Severity**: SEV1 if `AlertmanagerNotificationFailures` breaks both Discord and Watchdog alerting (silent blindness); SEV2 if `GatusDown` stops external
uptime/deadman checks; SEV3 if a single non-critical `PrometheusScrapePoolEmpty` fires.
**Owner**: Homelab platform operator · **Escalation**: NEVER print decoded contents of `alertmanager-discord-webhook-secret` or `alertmanager-watchdog-secret`.
**Last verified**: 2026-12-20 against k3s cluster `default` (`v1.36.5+k3s1`, commit `660878a`).

## Symptom & detection

Alertmanager is failing to deliver alerts to Discord or the Gatus Watchdog receiver, Prometheus has a `ServiceMonitor`/`PodMonitor` scrape pool discovering
zero targets, or Gatus itself is unreachable by Prometheus.

- **Alerts** ([observability-alerts.yaml](../infrastructure/configs/kube-prometheus-stack/observability-alerts.yaml)):
  - `AlertmanagerNotificationFailures` (`warning`, `for: 10m`): `sum by (integration) (increase(alertmanager_notifications_failed_total[15m])) > 0`
  - `PrometheusScrapePoolEmpty` (`warning`, `for: 15m`): `prometheus_target_scrape_pool_targets == 0`
  - `GatusDown` (`warning`, `for: 10m`): `absent(up{namespace="gatus", service="gatus"} == 1)`
- **Dashboard / Explore**: Grafana Explore (`alertmanager_notifications_failed_total`, `prometheus_target_scrape_pool_targets`, `up{namespace="gatus"}`).
- **What this is NOT**:
  - Loki chunk flushes, RustFS S3 errors, or Alloy dropped logs → use [Logging Pipeline Degraded](logging-pipeline-degraded.md).
  - Zot OCI container registry down or returning 5xx → use [Zot Registry Degraded](zot-registry-degraded.md).
  - `gatus-postgres` database pod failing → use [CNPG Database Unhealthy](cnpg-database-unhealthy.md).

## First 60 seconds

Run these three read-only commands to inspect Alertmanager delivery logs, Prometheus/Alertmanager pods, and Gatus pod health.

1. Check Alertmanager, Prometheus, and Grafana pods in `monitoring`:

   ```bash
   kubectl -n monitoring get pods -o wide | grep -E 'NAME|alertmanager|prometheus-prometheus|grafana'
   ```

   - **Healthy**: `alertmanager-prometheus-alertmanager-0` (`2/2 Running`), `prometheus-prometheus-prometheus-0` (`2/2 Running`), `grafana-*` (`3/3 Running`).
   - **Unhealthy**: Any pod `0/2`, `CrashLoopBackOff`, or `Pending`.

2. Inspect Alertmanager logs for webhook/Discord/Watchdog delivery errors:

   ```bash
   kubectl -n monitoring logs alertmanager-prometheus-alertmanager-0 -c alertmanager --tail=60
   ```

   - **Healthy**: Clean config reloads and zero `Notify for alerts failed` / HTTP `4xx`/`5xx` lines.
   - **Unhealthy**: Repeated `401`/`403`/`404`/`500` or `dial tcp` timeout errors against Discord or `gatus.gatus.svc.cluster.local`.

3. Check Gatus and its CNPG database pods:

   ```bash
   kubectl -n gatus get pods,svc -o wide
   ```

   - **Healthy**: `gatus-*` (`1/1 Running`) and `gatus-postgres-1` (`1/1 Running`).
   - **Unhealthy**: `gatus-*` `CrashLoopBackOff`/`0/1` or `gatus-postgres-1` not Ready.

## Triage

### Step 1: Branch by firing alert

- **`AlertmanagerNotificationFailures` firing**:
  1. Check the `integration` label on the alert (`discord` vs `webhook` for Gatus Watchdog) and inspect the error code in Alertmanager logs.
  2. Verify both secret objects exist (metadata only — **do not** print values):

     ```bash
     kubectl -n monitoring get secret alertmanager-discord-webhook-secret alertmanager-watchdog-secret -o name
     ```

  3. If `integration="webhook"` fails against `gatus.gatus.svc.cluster.local`, check `gatus` pods first (if Gatus is down, fix Gatus via **Mitigation C**).
  4. If `integration="discord"` returns `401`/`404` (revoked webhook) or `429` (rate limit), go to **Mitigation A**.
- **`PrometheusScrapePoolEmpty` firing**:
  1. Read the `scrape_job` label from the alert, then list `ServiceMonitor`s and `PodMonitor`s to find the mismatched selector or down target:

     ```bash
     kubectl get servicemonitors,podmonitors -A
     ```

  2. Inspect the target namespace's Services, Pods, and `NetworkPolicy` (Prometheus scrapes from namespace `monitoring`):

     ```bash
     kubectl -n <target-ns> get pods,svc,networkpolicy --show-labels
     ```

  3. Go to **Mitigation B**.
- **`GatusDown` firing**:
  1. Inspect Gatus logs and `gatus-postgres` status:

     ```bash
     kubectl -n gatus logs -l app.kubernetes.io/name=gatus --tail=60
     kubectl -n gatus get cluster.postgresql.cnpg.io gatus-postgres
     ```

  2. If `gatus-postgres` is unhealthy, follow [CNPG Database Unhealthy](cnpg-database-unhealthy.md); otherwise go to **Mitigation C**.

## Mitigations

### Mitigation A — Rotate broken Discord webhook or Watchdog secret via SOPS (`AlertmanagerNotificationFailures`)

- **Blast radius**: Updates Alertmanager receiver credentials and reloads Alertmanager config (~5s reload; no alert state lost).
- **Preconditions**: Alertmanager logs confirmed HTTP `401`/`403`/`404` against Discord or Gatus Watchdog endpoint (not a transient ISP/Discord outage).
- **When NOT to use this**: Do not rotate secrets during a temporary WAN or Discord platform outage — wait for connectivity to recover.

⚠️ **Changes state**:

1. Update the rotated SOPS-encrypted secret under `infrastructure/observability/kube-prometheus-stack/` (Discord webhook or Watchdog token matching `apps/gatus/`),
   commit, and push.
2. Reconcile Flux:

   ```bash
   flux reconcile source git flux-system
   # Do NOT pass --with-source on infra-observability: it consumes an ExternalArtifact.
   flux reconcile kustomization infra-observability
   ```

- **Confirmation**: `kubectl -n monitoring logs alertmanager-prometheus-alertmanager-0 -c alertmanager --tail=30` shows `Completed loading of configuration file`
  and zero new failed notifications; `AlertmanagerNotificationFailures` clears.
- **Rollback**: Revert the SOPS secret commit in Git and reconcile `infra-observability`.

---

### Mitigation B — Fix mismatched `ServiceMonitor`/`PodMonitor` selector or `NetworkPolicy` (`PrometheusScrapePoolEmpty`)

- **Blast radius**: Affects only metrics discovery for the single target `<scrape_job>` (zero impact on application traffic).
- **Preconditions**: Step 1 confirmed the target workload is running, but its Service/Pod labels or `NetworkPolicy` changed (commonly after a Helm chart upgrade).
- **When NOT to use this**: Do not edit the `ServiceMonitor` if the target app is simply scaled to `0` or crashing — fix the target app instead.

⚠️ **Changes state**:

1. Update the `ServiceMonitor`/`PodMonitor` selector labels or the target namespace's `NetworkPolicy` (allowing ingress from `namespace: monitoring` on the
   metrics port) in Git, commit, and push.
2. Reconcile the owning Flux Kustomization (`infra-configs`, `infra-observability`, or `apps`):

   ```bash
   flux reconcile source git flux-system
   # Do NOT pass --with-source on infra-*/apps: they consume ExternalArtifacts.
   flux reconcile kustomization <ks-name>
   ```

- **Confirmation**: `prometheus_target_scrape_pool_targets{scrape_job="<job>"} > 0` in Grafana Explore and `PrometheusScrapePoolEmpty` clears.
- **Rollback**: Revert the Git commit and reconcile Flux.

---

### Mitigation C — Recover Gatus uptime monitor (`GatusDown`)

- **Blast radius**: Brief restart of `gatus/gatus` only (~10–15s UI gap; does not impact cluster workloads).
- **Preconditions**: `gatus-postgres` is `Cluster in healthy state` and `gatus` pod is wedged or failing readiness.
- **When NOT to use this**: Do not restart Gatus if `gatus-postgres` is down (fix DB first via [CNPG Database Unhealthy](cnpg-database-unhealthy.md)) or if only
  a `NetworkPolicy` is blocking Prometheus from scraping `gatus/gatus` (use **Mitigation B**).

⚠️ **Changes state**:

```bash
kubectl -n gatus rollout restart deploy/gatus
kubectl -n gatus rollout status deploy/gatus --timeout=120s
```

- **Confirmation**: `kubectl -n gatus get pods -o wide` shows `1/1 Running`, `https://status.jurczak.site` responds HTTP 200, and `GatusDown` clears.
- **Rollback**: If a recent `apps/gatus/` config change broke startup, revert the commit in Git and reconcile `apps`.

## Verification

```bash
kubectl -n monitoring get pods -o wide | grep -E 'NAME|alertmanager|prometheus-prometheus'
kubectl -n gatus get pods -o wide
```

Confirm Alertmanager, Prometheus, and Gatus are `Running` and `Ready`, `ALERTS{alertstate="firing"}` shows only `Watchdog`, and
`AlertmanagerNotificationFailures`, `PrometheusScrapePoolEmpty`, and `GatusDown` have cleared.

## Escalation

Escalate / check alternate notification channels (Gotify / Grafana UI) immediately if:

- `AlertmanagerNotificationFailures` persists >20 minutes on both Discord and Watchdog (you have no automated paging until restored); OR
- Prometheus itself is failing to scrape multiple namespaces simultaneously (check `monitoring` NetworkPolicies and `prometheus-prometheus-prometheus-0` memory).

## Root cause & follow-up

- Helm chart upgrades occasionally rename Service labels or metric ports; verify `ServiceMonitor` selectors whenever `PrometheusScrapePoolEmpty` fires after a
  Renovate PR.
- Keep the Gatus Watchdog deadman switch active so silent Alertmanager outages still alert out-of-band via Gotify.

## Related

- [Alertmanager & Watchdog Outage](alertmanager-watchdog-down.md)
- [Logging Pipeline Degraded](logging-pipeline-degraded.md)
- [Zot Registry Degraded](zot-registry-degraded.md)
- [CNPG Database Unhealthy](cnpg-database-unhealthy.md)
- [Flux Reconciliation Failure](flux-reconciliation-failure.md)
- [Observability PrometheusRule Alerts](../infrastructure/configs/kube-prometheus-stack/observability-alerts.yaml)
- [Architecture Overview](../ARCHITECTURE.md)

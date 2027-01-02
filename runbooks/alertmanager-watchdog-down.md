# Alertmanager & Watchdog Deadman Switch Outage — Runbook

**Severity**: SEV1 — silent alerting blindness (`AlertmanagerClusterDown` or Gatus Watchdog deadman alert firing on Gotify means real cluster outages will NOT
page Discord).
**Owner**: Homelab platform operator · **Escalation**: NEVER print decoded values of `alertmanager-discord-webhook-secret` or `alertmanager-watchdog-secret`.
**Last verified**: 2027-01-02 against k3s cluster `default` (`v1.36.5+k3s1`, commit `1c854fd`).

## Symptom & detection

Alertmanager (`monitoring/alertmanager-prometheus-alertmanager-0`) is down, failing to reload its configuration, inconsistent, OR the external/internal Gatus
Watchdog deadman switch has expired and alerted via Gotify (meaning Prometheus → Alertmanager → Gatus Watchdog heartbeats stopped arriving).

- **Alerts** (upstream `prometheus-alertmanager.rules` in `monitoring` + Gatus Watchdog on Gotify):
  - `AlertmanagerClusterDown` (`critical`): Alertmanager pod unavailable
  - `AlertmanagerFailedReload` (`critical`): Alertmanager `config-reloader` rejected the generated config
  - `AlertmanagerConfigInconsistent` (`critical`): Alertmanager config out of sync
  - `AlertmanagerFailedToSendAlerts` (`warning`): Alertmanager failing receiver delivery
  - **Out-of-band Watchdog deadman alert** (Gatus → Gotify, plus optional off-cluster `watchdog-external` receiver via `alertmanager-watchdog-external-secret`
    once enabled in Plan `07`): Prometheus `Watchdog` alert stopped pinging within its heartbeat interval
- **Dashboard / Explore**: Grafana Explore (`up{job=~".*alertmanager.*"}`, `alertmanager_config_last_reload_successful`, `ALERTS{alertname="Watchdog"}`).
- **What this is NOT**:
  - Alertmanager pod is up and healthy, only individual Discord webhook retries or `PrometheusScrapePoolEmpty` are firing → see also
    [Observability Self-Monitoring Degraded](observability-self-monitoring-degraded.md).
  - Prometheus itself cannot write TSDB or is `Pending` on a faulted PVC → check [Longhorn Degraded Volume](longhorn-degraded-volume.md).

## First 60 seconds

Run these three read-only commands to verify Prometheus, Alertmanager, and Gatus pod health plus Alertmanager config/delivery logs.

1. Check Alertmanager and Prometheus pods in `monitoring`:

   ```bash
   kubectl -n monitoring get pods -l app.kubernetes.io/name=alertmanager -o wide
   kubectl -n monitoring get pods -o wide | grep -E 'NAME|prometheus-prometheus|prometheus-operator'
   ```

   - **Healthy**: `alertmanager-prometheus-alertmanager-0` (`2/2 Running`), `prometheus-prometheus-prometheus-0` (`2/2 Running`), and
     `prometheus-kube-prometheus-operator-*` (`1/1 Running`).
   - **Unhealthy**: Any pod `0/2`, `CrashLoopBackOff`, `OOMKilled`, or `Pending`.

2. Inspect both Alertmanager containers (`alertmanager` and `config-reloader`) for reload or delivery errors:

   ```bash
   kubectl -n monitoring logs alertmanager-prometheus-alertmanager-0 -c alertmanager --tail=50
   kubectl -n monitoring logs alertmanager-prometheus-alertmanager-0 -c config-reloader --tail=30
   ```

   - **Healthy**: `Completed loading of configuration file` in `alertmanager`; zero syntax/secret errors in `config-reloader`.
   - **Unhealthy**: `Loading configuration file failed` (`AlertmanagerFailedReload`), missing secret reference, or Watchdog HTTP `401`/`5xx` delivery failures.

3. Check Gatus and Alertmanager secret presence (metadata only — **never** print secret contents):

   ```bash
   kubectl -n gatus get pods -o wide
   kubectl -n monitoring get secret alertmanager-discord-webhook-secret alertmanager-watchdog-secret -o name
   ```

   - **Healthy**: `gatus-*` and `gatus-postgres-1` are `1/1 Running`, and both secrets exist.
   - **Unhealthy**: Gatus down (blocks Watchdog endpoint) or secret missing.

## Triage

### Step 1: Trace the Watchdog heartbeat chain (Prometheus → Alertmanager → Gatus → Gotify)

1. **Is Prometheus (`prometheus-prometheus-prometheus-0`) down or not evaluating `Watchdog`?**
   - Check `kubectl -n monitoring describe pod prometheus-prometheus-prometheus-0` and
     `kubectl -n monitoring logs prometheus-prometheus-prometheus-0 -c prometheus --tail=50`.
   - If Prometheus is stuck on storage/memory, fix Prometheus first (see **Mitigation C** or [Longhorn Degraded Volume](longhorn-degraded-volume.md)).
2. **Is Alertmanager logging `Loading configuration file failed` (`AlertmanagerFailedReload`)?**
   - **YES** → A recent change to Alertmanager config (`infrastructure/observability/kube-prometheus-stack/release.yaml`) or a secret broke rendering. Go to
     **Mitigation A**.
3. **Is Alertmanager `Running` with valid config, but failing to reach `gatus.gatus.svc.cluster.local` or Discord?**
   - Check `kubectl -n gatus get pods,netpol` and `kubectl -n monitoring get netpol`.
   - If Gatus is down, follow [Observability Self-Monitoring Degraded](observability-self-monitoring-degraded.md) **Mitigation C**.
   - If Alertmanager is wedged on a stale DNS/socket state, go to **Mitigation B**.

## Mitigations

### Mitigation A — Revert broken Alertmanager config via GitOps (`AlertmanagerFailedReload`)

- **Blast radius**: Reverts only the offending `kube-prometheus-stack` Alertmanager config commit; restores alert routing within ~1 minute.
- **Preconditions**: `git log -n 5 -- infrastructure/observability/kube-prometheus-stack/` shows a recent change matching `AlertmanagerFailedReload` errors.
- **When NOT to use this**: Do not revert if the error is caused by a missing SOPS-encrypted secret rather than invalid Alertmanager YAML.

⚠️ **Changes state**:

```bash
git revert <bad-commit-sha>
git push origin main
flux reconcile source git flux-system
# Do NOT pass --with-source on infra-observability: it consumes an ExternalArtifact.
flux reconcile kustomization infra-observability
```

- **Confirmation**: `kubectl -n monitoring logs alertmanager-prometheus-alertmanager-0 -c alertmanager --tail=20` prints
  `Completed loading of configuration file` and `AlertmanagerFailedReload` clears.
- **Rollback**: Fix the Alertmanager config on a branch, test with `./scripts/validate-helm.sh`, and re-apply via PR.

---

### Mitigation B — Restart wedged Alertmanager pod (`AlertmanagerClusterDown` / stuck delivery)

- **Blast radius**: ~10–15s Alertmanager restart (single replica `alertmanager-prometheus-alertmanager-0`); Prometheus re-sends active firing alerts
  automatically on the next evaluation cycle.
- **Preconditions**: Alertmanager config is valid (`Completed loading of configuration file`), secrets exist, and the pod is stuck or failing liveness/readiness.
- **When NOT to use this**: Do not restart in a loop if `AlertmanagerFailedReload` shows invalid YAML (use **Mitigation A**) or if the pod is `OOMKilled`
  (raise memory limit in Git).

⚠️ **Changes state**:

```bash
kubectl -n monitoring delete pod alertmanager-prometheus-alertmanager-0
kubectl -n monitoring wait --for=condition=Ready pod/alertmanager-prometheus-alertmanager-0 --timeout=120s
```

- **Confirmation**: `alertmanager-prometheus-alertmanager-0` returns `2/2 Running`, Watchdog heartbeat resumes on Gatus (`https://status.jurczak.site`), and
  `AlertmanagerClusterDown` clears.
- **Rollback**: StatefulSet recreates the pod automatically; if it fails to start, inspect `kubectl -n monitoring describe pod alertmanager-prometheus-alertmanager-0`.

---

### Mitigation C — Restart wedged Prometheus pod (if Prometheus stopped sending `Watchdog`)

- **Blast radius**: ~30–60s Prometheus metrics/alert-evaluation gap while `prometheus-prometheus-prometheus-0` replays its WAL.
- **Preconditions**: Alertmanager and Gatus are healthy, but Prometheus stopped evaluating rules or reaching Alertmanager
  (`kubectl -n monitoring logs prometheus-prometheus-prometheus-0 -c prometheus --tail=50`).
- **When NOT to use this**: Do not restart Prometheus if its Longhorn TSDB PVC is `faulted` (fix storage first via
  [Longhorn Degraded Volume](longhorn-degraded-volume.md)).

⚠️ **Changes state**:

```bash
kubectl -n monitoring delete pod prometheus-prometheus-prometheus-0
kubectl -n monitoring wait --for=condition=Ready pod/prometheus-prometheus-prometheus-0 --timeout=180s
```

- **Confirmation**: `prometheus-prometheus-prometheus-0` returns `2/2 Running`, `ALERTS{alertname="Watchdog", alertstate="firing"}` is active, and Gatus
  Watchdog returns green.
- **Rollback**: StatefulSet recreates the pod automatically; if WAL replay fails or pod OOMs, increase Prometheus memory limit in
  `infrastructure/observability/kube-prometheus-stack/release.yaml`.

## Verification

```bash
kubectl -n monitoring get pods -l app.kubernetes.io/name=alertmanager -o wide
kubectl -n monitoring logs alertmanager-prometheus-alertmanager-0 -c alertmanager --tail=20
kubectl -n gatus get pods -o wide
```

Confirm Alertmanager (`2/2 Running`), Prometheus (`2/2 Running`), and Gatus (`1/1 Running`) are healthy, `alertmanager_config_last_reload_successful == 1`, the
Gatus Watchdog endpoint shows green, and all Alertmanager alerts have cleared.

## Escalation

Escalate / monitor the cluster manually via `kubectl` and Grafana until resolved if:

- Watchdog heartbeats remain red for >20 minutes (automated alerting is blind); OR
- Both Discord and Gotify channels fail simultaneously (suspect WAN/DNS outage — check [DNS Degraded](dns-degraded.md)).

## Root cause & follow-up

- The Watchdog deadman switch (`Prometheus` → `Alertmanager` → `Gatus` → `Gotify`) intentionally uses an independent notification path (Gotify) from normal
  Discord alerts so silent Alertmanager/Discord breakage is always detected (`observability-009`).

## Related

- [Observability Self-Monitoring Degraded](observability-self-monitoring-degraded.md)
- [Logging Pipeline Degraded](logging-pipeline-degraded.md)
- [Longhorn Degraded Volume](longhorn-degraded-volume.md)
- [DNS Degraded](dns-degraded.md)
- [Architecture Overview](../ARCHITECTURE.md)

# Node Hardware: Temperature High — Runbook

**Severity**: SEV2 if a control-plane node (`minipc-1..3`) or Longhorn storage node (`rpi5-1..3`) approaches `>= 90°C` (risk of thermal shutdown); SEV3 for
sustained `80–89°C` warning.
**Owner**: Homelab platform operator · **Escalation**: NEVER drain a `minipc-*` node if another `minipc-*` node is `NotReady` (breaks `etcd` quorum!).
**Last verified**: 2026-12-20 against k3s cluster `default` (`v1.36.5+k3s1`, commit `660878a`).

## Symptom & detection

A hardware thermal sensor (`node_hwmon_temp_celsius`) on a `minipc-*` or `rpi*` cluster node has exceeded `80°C` for at least 15 minutes, risking CPU thermal
throttling, degraded `etcd`/Longhorn latency, or abrupt hardware thermal shutdown.

- **Alerts** ([alerts.yaml](../infrastructure/configs/kube-prometheus-stack/alerts.yaml)):
  - `NodeTemperatureHigh` (`warning`, `for: 15m`): `max by (kubernetes_node) (node_hwmon_temp_celsius) > 80`
- **Dashboard / Explore**: Grafana Explore (`max by (kubernetes_node, chip, sensor) (node_hwmon_temp_celsius)`).
- **What this is NOT**:
  - High CPU/latency with normal temperatures (`< 75°C`) → inspect workload logs or [Traefik High 5xx / Latency](traefik-5xx.md).
  - Node already `NotReady` / powered off → check physical power/cooling, [k3s Embedded etcd Quorum Degraded](etcd-quorum-degraded.md) (if `minipc-*`), or
    [Longhorn Degraded Volume](longhorn-degraded-volume.md) (if `rpi5-*`).

## First 60 seconds

Run these three read-only commands to identify CPU saturation, runaway pods on the hot node, and overall cluster node health.

1. Check CPU and memory utilization across all 7 nodes:

   ```bash
   kubectl top nodes
   ```

   - **Healthy**: Typical idle/normal CPU `< 30%` on `minipc-1..3` and `< 25%` on `rpi*`.
   - **Unhealthy**: Target node pegged near `80–100%` CPU.

2. Identify the top CPU-consuming pods cluster-wide:

   ```bash
   kubectl top pods -A --sort-by=cpu | head -n 20
   ```

   - **Healthy**: No unexpected single pod pegging multiple cores continuously.
   - **Unhealthy**: A runaway workload (for example `jellyfin` transcoding, `immich-machine-learning`, an ARC runner job, or a tight crash loop) dominating CPU.

3. List all pods scheduled on the affected `<node>`:

   ```bash
   kubectl get pods -A --field-selector spec.nodeName=<node> -o wide
   ```

   - **Healthy**: Expected baseline workloads only.
   - **Unhealthy**: High-CPU batch/transcode/ML pod or unexpected workload pile-up on `<node>`.

## Triage

### Step 1: Distinguish runaway software load from hardware cooling failure

Optional host-level sensor inspection over SSH *(UNVERIFIED — confirm `lm-sensors` is installed on the target node before relying on `sensors`)*:

```bash
# UNVERIFIED — confirm lm-sensors on target node
ssh <node> "sensors || cat /sys/class/thermal/thermal_zone*/temp"
```

- **Is a single workload consuming high CPU on `<node>` (confirmed in `kubectl top pods`)?**
  - **YES** → Go to **Mitigation A** (stop or reschedule the runaway workload first — smallest blast radius!).
  - **NO** (CPU utilization is low `< 30%`, yet temperature stays `> 80°C`) → Suspect blocked airflow, dust buildup, failed fan, or high ambient room
    temperature. Go to **Mitigation B**, and if temperature climbs toward `90°C`, evaluate **Mitigation C**.

### Step 2: Check blast-radius preconditions BEFORE considering a node drain

```bash
kubectl get nodes -o wide
kubectl -n longhorn-system get volumes.longhorn.io | grep -v healthy | head -n 20
```

- **If `<node>` is `minipc-1`, `minipc-2`, or `minipc-3`**: All three `minipc-*` nodes MUST be `Ready` before draining or rebooting one (embedded `etcd`
  requires 2 of 3 members for quorum).
- **If `<node>` is `rpi5-1`, `rpi5-2`, or `rpi5-3`**: Confirm all 34 Longhorn volumes are currently `healthy` (draining an `rpi5-*` node degrades Longhorn
  replica redundancy on that node until `uncordon` and rebuild complete).

## Mitigations

### Mitigation A — Stop or restart a runaway CPU-bound workload on `<node>`

- **Blast radius**: Only the single runaway application/job pod.
- **Preconditions**: `kubectl top pods` confirmed a specific pod on `<node>` is saturating CPU.
- **When NOT to use this**: Do not kill a database pod (`*-postgres-*`) or `etcd` process; inspect database load first via
  [CNPG Database Unhealthy](cnpg-database-unhealthy.md).

⚠️ **Changes state**:

```bash
# Inspect why the pod is burning CPU first, then delete the runaway pod (or cancel the ARC workflow / Jellyfin transcode):
kubectl -n <namespace> logs <pod-name> --tail=50
kubectl -n <namespace> delete pod <pod-name>
```

- **Confirmation**: `kubectl top nodes` shows CPU on `<node>` dropping and `node_hwmon_temp_celsius` trending down below `75°C` within 5 minutes.
- **Rollback**: Deployment/StatefulSet controllers immediately recreate the pod; if it was a one-off CI job, re-run the GitHub Actions workflow once thermals
  normalize.

---

### Mitigation B — Physical cooling and airflow intervention

- **Blast radius**: Zero cluster disruption if done without unplugging power/network.
- **Preconditions**: Temperature stays `> 80°C` despite low/moderate CPU load, or fan noise indicates stall/dust blockage.
- **When NOT to use this**: If you must power off the node to clean/replace a fan, follow **Mitigation C** first to drain workloads cleanly.

1. Check intake/exhaust vents, dust filters, fan spin, and rack airflow around `<node>`.
2. Confirm ambient room temperature and ensure adjacent MiniPCs/RPis are not exhausting directly into `<node>`.

- **Confirmation**: `node_hwmon_temp_celsius` drops below `75°C` in Grafana.
- **Rollback**: Not applicable.

---

### Mitigation C — Emergency cordon and drain (temperature climbing toward `>= 90°C`)

- **Blast radius**: Evicts all non-DaemonSet pods off `<node>` onto other nodes.
  - On `minipc-1..3`: Control-plane `k3s`/`etcd` continues running unless powered off; draining moves workload pods off the hot MiniPC.
  - On `rpi5-1..3`: Draining moves workloads off `<node>`; if the node is subsequently powered down, all Longhorn volumes with replicas on `<node>` (up to 34
    volumes) enter `degraded` state until the node returns and rebuilds.
- **Preconditions**:
  1. Run `kubectl get nodes` and verify **all other nodes are `Ready`**.
  2. If `<node>` is `minipc-*`, confirm the other two `minipc-*` control-plane nodes are `Ready` (**NEVER** drain or power off a `minipc-*` if another
     `minipc-*` is `NotReady` — that destroys `etcd` quorum!).
  3. If `<node>` is `rpi5-*`, verify `kubectl -n longhorn-system get volumes.longhorn.io` shows zero `faulted` or `degraded` volumes before proceeding.
- **When NOT to use this**: NEVER drain if another `minipc-*` is down (for control-plane nodes) or if Longhorn volumes are already degraded (for `rpi5-*`
  nodes), unless imminent hardware fire/damage forces emergency shutdown.

⚠️ **Changes state**:

```bash
kubectl cordon <node>
kubectl drain <node> --ignore-daemonsets --delete-emptydir-data
```

- **Confirmation**:

  ```bash
  kubectl get node <node>
  kubectl get pods -A --field-selector spec.nodeName=<node>
  ```

  Expected: `<node>` shows `Ready,SchedulingDisabled` and only DaemonSet pods remain; `node_hwmon_temp_celsius` drops below `75°C`.

- **Rollback** (required once thermals normalize):

  ```bash
  kubectl uncordon <node>
  ```

  Confirm `kubectl get node <node>` returns `Ready` (no `SchedulingDisabled`) and any Longhorn volumes return `ROBUSTNESS=healthy`.

## Verification

1. Confirm `node_hwmon_temp_celsius` on `<node>` stays below `75°C` for 15 minutes in Grafana.
2. Confirm `<node>` is `Ready` (not cordoned) via `kubectl get nodes`.
3. Confirm `NodeTemperatureHigh` has cleared in Alertmanager.

## Escalation

Escalate / power down the affected node safely (after verifying quorum/replica safety) if:

- Temperature exceeds `95°C` or climbs steadily even after draining workloads (imminent hardware fan failure or heatsink detachment); OR
- Multiple nodes overheat simultaneously (ambient cooling / enclosure ventilation failure).

## Root cause & follow-up

- If a specific workload repeatedly triggers thermal alerts on `rpi*` or `minipc-*`, review its CPU limits and node affinity/anti-affinity so bursty tasks do
  not stack on a single node.
- Log hardware fan replacements or thermal paste refreshes in cluster maintenance notes.

## Related

- [k3s Embedded etcd Quorum Degraded](etcd-quorum-degraded.md)
- [Longhorn Degraded Volume](longhorn-degraded-volume.md)
- [Node Temperature Alert](../infrastructure/configs/kube-prometheus-stack/alerts.yaml)
- [Architecture Overview](../ARCHITECTURE.md)

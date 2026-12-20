# Longhorn: Degraded, Faulted Volume, or Node Storage Issue — Runbook

**Severity**: SEV1 if `LonghornVolumeFaulted` affects `authentik-postgres`, `vaultwarden-postgres`, or multiple workloads; SEV2 if a single non-critical volume
is faulted, `LonghornDiskUnhealthy` / `LonghornNVMeCriticalHealth` fires, or multiple volumes stay `degraded` past normal rebuild time; SEV3 for
`LonghornNodeStorageHigh`, `LonghornNodeNotReady`, `LonghornNVMeWearHigh`, or `LonghornNVMeSpareLow` with healthy volumes.
**Owner**: Homelab platform operator · **Escalation**: Stop before any volume salvage or replica deletion if a database PVC has no recent snapshot or backup.
**Last verified**: 2026-12-20 against k3s cluster `default` (`v1.36.5+k3s1`, commit `660878a`).

## Symptom & detection

One or more Longhorn replicated block volumes report `robustness: degraded` (missing replicas) or `faulted` (all replicas unavailable; consuming pods stall on
I/O), a Longhorn storage node exceeds 85% disk usage, or a `longhorn-manager` node reports `ready == 0`.

- **Alerts** ([platform-alerts.yaml](../infrastructure/configs/kube-prometheus-stack/platform-alerts.yaml)):
  - `LonghornVolumeFaulted` (`critical`, `for: 5m`): `max by (pvc_namespace, pvc, volume) (longhorn_volume_robustness{state="faulted"}) == 1`
  - `LonghornVolumeDegraded` (`warning`, `for: 15m`): `max by (pvc_namespace, pvc, volume) (longhorn_volume_robustness{state="degraded"}) == 1`
  - `LonghornNodeStorageHigh` (`warning`, `for: 15m`): node Longhorn storage usage `> 85%`
  - `LonghornNodeNotReady` (`warning`, `for: 10m`): `longhorn_node_status{condition="ready"} == 0`
  - `LonghornDiskUnhealthy` (`critical`, `for: 15m`): `min by (node, disk) (longhorn_disk_health) == 0`
  - `LonghornNVMeWearHigh` (`warning`, `for: 1h`): `max by (node, disk) (longhorn_disk_health_attribute_raw{attribute="PercentageUsed"}) >= 85`
  - `LonghornNVMeSpareLow` (`warning`, `for: 30m`): `min by (node, disk) (longhorn_disk_health_attribute_raw{attribute="AvailableSpare"}) < 80`
  - `LonghornNVMeCriticalHealth` (`critical`, `for: 10m`): NVMe SMART `MediaErrors > 0`, `CriticalWarning > 0`, or `AvailableSpare <= 20%`
- **Dashboard / UI**: Longhorn UI (`https://longhorn.jurczak.site`) and Grafana Explore (`longhorn_volume_robustness`,
  `longhorn_node_storage_usage_bytes`, `longhorn_disk_health_attribute_raw`).
- **Topology note**: Active Longhorn storage scheduling is enabled only on `rpi5-1`, `rpi5-2`, and `rpi5-3` (`allowScheduling: true`); `minipc-1..3` and
  `rpi4-1` run `longhorn-manager` with `allowScheduling: false` unless storage topology is later expanded.
- **What this is NOT**:
  - A CNPG PostgreSQL major-upgrade Job halted with `BackoffLimitExceeded` → use [CNPG Major Upgrade Failed](cnpg-major-upgrade-failed.md).
  - A node experiencing hardware thermal throttling (`>80°C`) → use [Node Temperature High](node-temperature-high.md).

## First 60 seconds

Run these three read-only commands to identify affected volumes, node scheduling health, and host disk pressure.

1. List Longhorn volumes and spot any that are `degraded`, `faulted`, or `detached` unexpectedly:

   ```bash
   kubectl -n longhorn-system get volumes.longhorn.io
   ```

   - **Healthy**: All attached volumes report `STATE=attached` and `ROBUSTNESS=healthy`.
   - **Unhealthy**: One or more rows report `ROBUSTNESS=degraded`, `ROBUSTNESS=faulted`, or `STATE=attaching`/`detaching` stuck.

2. Check Longhorn node readiness and scheduling status:

   ```bash
   kubectl -n longhorn-system get nodes.longhorn.io
   ```

   - **Healthy**: All 7 nodes report `READY=True`; `rpi5-1..3` report `ALLOWSCHEDULING=true` and `SCHEDULABLE=True`.
   - **Unhealthy**: Any node reports `READY=False` or any `rpi5-*` storage node reports `SCHEDULABLE=False`.

3. Check Kubernetes node `DiskPressure` conditions and Longhorn control-plane pods:

   ```bash
   kubectl get nodes -o custom-columns='NAME:.metadata.name,DISK_PRESSURE:.status.conditions[?(@.type=="DiskPressure")].status'
   ```

   - **Healthy**: Every node reports `DISK_PRESSURE=False`.
   - **Unhealthy**: Any node (especially `rpi5-1..3`) reports `DISK_PRESSURE=True`.

## Triage

### Step 1: Identify whether a node reboot or PoE/network drop caused the degradation

```bash
kubectl get nodes -o wide
kubectl -n longhorn-system get pods -o wide | grep -E 'longhorn-manager|instance-manager'
```

- **Is a single `rpi5-*` node currently rebooting (`kured` / OS update) or just returned `Ready` within the last 10 minutes?**
  - **YES** → Go to **Mitigation A** (allow automatic replica rebuild to complete; do not intervene prematurely).
  - **NO** → Go to **Step 2**.

### Step 2: Check whether storage space is exhausted (`LonghornNodeStorageHigh` / `SCHEDULABLE=False`)

```bash
kubectl -n longhorn-system get replicas.longhorn.io
kubectl -n longhorn-system describe node.longhorn.io rpi5-1 rpi5-2 rpi5-3 | grep -E 'Name:|Storage|Conditions:|Reason:|Message:'
```

- **Is a `rpi5-*` disk above 85% or reporting `DiskPressure` / `StorageScheduled` exhaustion?**
  - **YES** → Go to **Mitigation B** (prune orphaned replicas/snapshots and trim filesystem).
  - **NO** → Go to **Step 3**.

### Step 3: Inspect faulted volume replicas and attachment tickets

Set `<vol>` to the `pvc-*` Longhorn volume name from `kubectl -n longhorn-system get volumes.longhorn.io`:

```bash
kubectl -n longhorn-system get volume.longhorn.io <vol> -o yaml
kubectl -n longhorn-system get replicas.longhorn.io -l longhornvolume=<vol>
kubectl -n longhorn-system get volumeattachment.longhorn.io <vol> -o yaml
```

- **Does `volumeattachment.longhorn.io` show a stale `snapshot-controller-*` ticket whose Snapshot CR is `NotFound`?**
  - **YES** → Follow **Mitigation D** in [CNPG Major Upgrade Failed](cnpg-major-upgrade-failed.md) to clear the orphaned ticket.
- **Is the volume `faulted` with all replicas in `stopped` / `ERR` state?**
  - **YES** → Go to **Mitigation C** (controlled workload scale-down and Longhorn salvage).

### Step 4: Inspect NVMe/SATA SMART health (`LonghornDiskUnhealthy` / `LonghornNVMe*`)

Inspect Longhorn's disk health metrics in Grafana Explore (`longhorn_disk_health_attribute_raw{node="<node>"}`) or directly on the affected node over SSH:

```bash
ssh pi@<node-ip> 'sudo smartctl -a /dev/nvme0n1'
```

- **Did `LonghornNVMeWearHigh` or `LonghornNVMeSpareLow` fire with `MediaErrors == 0` and `CriticalWarning == 0`?**
  - **YES** → Check for abnormal write amplification or crash-looping host services (e.g., `rate(node_disk_written_bytes_total[1h])`,
    `systemctl list-units --state=failed,activating`) and schedule a proactive drive replacement before `PercentageUsed` reaches 100%.
- **Did `LonghornDiskUnhealthy` or `LonghornNVMeCriticalHealth` fire (`MediaErrors > 0`, `CriticalWarning > 0`, or `AvailableSpare <= 20%`)?**
  - **YES** → Go to **Mitigation D** (evict Longhorn replicas and drain node for immediate drive replacement).

## Mitigations

### Mitigation A — Wait for automatic replica rebuild after transient node reboot

- **Blast radius**: Zero (read-only observation).
- **Preconditions**: All 3 `rpi5-1..3` nodes are `Ready=True` and `longhorn-manager` / `instance-manager` pods are `Running`.
- **When NOT to use this**: Do not wait if a volume is `faulted` (I/O already stopped) or stays `degraded` with 0% rebuild progress for >20 minutes.

Monitor rebuild progress until all volumes return `healthy`:

```bash
kubectl -n longhorn-system get volumes.longhorn.io -w
```

- **Confirmation**: Every previously degraded volume transitions to `ROBUSTNESS=healthy` and `LonghornVolumeDegraded` clears.
- **Rollback**: Not applicable (read-only).

---

### Mitigation B — Reclaim space on full `rpi5-*` Longhorn storage nodes

- **Blast radius**: Reclaims unreferenced snapshots/deleted blocks on the target node; active volume data is preserved.
- **Preconditions**: Step 2 confirmed `rpi5-*` disk usage >85% or `SCHEDULABLE=False`.
- **When NOT to use this**: Never delete active snapshots that are your only pre-maintenance rollback point for a broken database upgrade.

⚠️ **Changes state**:

1. Open the Longhorn UI (`https://longhorn.jurczak.site`) → **Orphaned Data** and remove any confirmed orphaned replica directories on the full `rpi5-*` node.
2. In **Volume** → select the largest volumes → **Snapshots & Backups** → click **Purge Snapshots** to coalesce old system snapshots, then click
   **Trim Filesystem** on attached volumes with freed space.
3. Inspect reclaimable Longhorn snapshot CRs from CLI if the UI is unavailable:

   ```bash
   kubectl -n longhorn-system get snapshots.longhorn.io
   ```

- **Confirmation**: `kubectl -n longhorn-system get nodes.longhorn.io` shows `SCHEDULABLE=True` on all `rpi5-1..3` nodes and `LonghornNodeStorageHigh` clears.
- **Rollback**: Snapshot purges coalesce delta chains into the live volume head and cannot be undone; verify the volume is `healthy` before purging.

---

### Mitigation C — Controlled salvage of a `faulted` Longhorn volume

- **Blast radius**: Temporarily stops the single consuming workload (Deployment/StatefulSet/CNPG Cluster) while Longhorn salvages the best replica.
- **Preconditions**:
  1. Identify the consuming namespace, workload, and current replica count (`<ns>`, `<kind>/<name>`, `<orig-replicas>`).
  2. **CRITICAL FOR DATABASES**: If the faulted PVC belongs to `authentik-postgres`, `vaultwarden-postgres`, or any other CNPG cluster, check Longhorn UI
     replica timestamps/sizes and confirm whether a backup or valid replica exists **before** scaling down or salvaging. **NEVER delete the PVC.**
- **When NOT to use this**: Do not use if the volume is merely `degraded` (still serving I/O) or if a `rpi5-*` node is still offline and expected back shortly.

⚠️ **Changes state**:

1. Suspend the owning Flux `Kustomization` (for example `apps` or `infra-platform`) so Flux does not scale the workload back up mid-salvage:

   ```bash
   flux suspend kustomization <flux-ks-name>
   ```

2. Scale the consuming workload to `0` so the volume detaches cleanly:

   ```bash
   kubectl -n <ns> scale <deployment|statefulset>/<name> --replicas=0
   ```

   *(For a CNPG `Cluster`, pause reconciliation via `kubectl -n <ns> annotate cluster.postgresql.cnpg.io <cluster> cnpg.io/reconciliationLoop=disabled` rather than
   deleting pods blindly.)*

3. Wait for `STATE=detached` on `<vol>`, then in the Longhorn UI (`https://longhorn.jurczak.site` → **Volume** → `<vol>`) click **Salvage** and select the
   replica(s) with the newest `last-modified` timestamp and valid data size.
4. Scale the workload back up and resume Flux:

   ```bash
   kubectl -n <ns> scale <deployment|statefulset>/<name> --replicas=<orig-replicas>
   flux resume kustomization <flux-ks-name>
   ```

- **Confirmation**:

  ```bash
  kubectl -n longhorn-system get volume.longhorn.io <vol>
  kubectl -n <ns> get pods -o wide
  ```

  Expected: `<vol>` reports `STATE=attached`, `ROBUSTNESS=healthy` (or rebuilding toward `healthy`), and consuming pod is `Running` and `Ready`.

- **Rollback**: If the salvaged replica contains filesystem corruption, scale the workload back to `0` immediately, leave Flux suspended, and recover from
  backups or another replica before restarting writes.

---

### Mitigation D — Evict Longhorn replicas and drain node before replacing a failing disk

- **Blast radius**: Migrates Longhorn replicas and pods off the failing `rpi5-*` node onto the remaining healthy storage nodes (`rpi5-*`).
- **Preconditions**: At least two other `rpi5-*` storage nodes are `READY=True`, `SCHEDULABLE=True`, and have sufficient free space to hold evicted replicas.
- **When NOT to use this**: Do not evict or drain if another `rpi5-*` node is already offline or volumes are `degraded` without spare replica targets.

⚠️ **Changes state**:

1. In the Longhorn UI (`https://longhorn.jurczak.site` → **Node** → `<node>` → **Edit node and disks**), disable **Scheduling** and enable
   **Eviction Requested** on the failing disk, then wait until all replicas finish rebuilding on the remaining `rpi5-*` nodes (`ROBUSTNESS=healthy`).
2. Cordon and drain the node before powering it down to swap the NVMe drive:

   ```bash
   kubectl cordon <node>
   kubectl drain <node> --ignore-daemonsets --delete-emptydir-data
   ```

- **Confirmation**: `kubectl -n longhorn-system get volumes.longhorn.io` reports `ROBUSTNESS=healthy` for every volume with zero active replicas on `<node>`.
- **Rollback**: Re-enable scheduling (`kubectl uncordon <node>` and toggle **Scheduling** back on in Longhorn UI) if the disk alert was a false positive.

## Verification

```bash
kubectl -n longhorn-system get volumes.longhorn.io
kubectl -n longhorn-system get nodes.longhorn.io
```

Confirm all attached volumes show `STATE=attached` and `ROBUSTNESS=healthy`, all `rpi5-1..3` nodes show `READY=True` and `SCHEDULABLE=True`, and all Longhorn
alerts (`LonghornVolumeFaulted`, `LonghornVolumeDegraded`, `LonghornNodeStorageHigh`, `LonghornNodeNotReady`, `LonghornDiskUnhealthy`, `LonghornNVMeWearHigh`,
`LonghornNVMeSpareLow`, `LonghornNVMeCriticalHealth`) have cleared in Alertmanager.

## Escalation

Pause all cluster changes and stop destructive recovery immediately if:

- A `faulted` volume has zero salvageable replicas (all replicas show `0` size or missing head files); OR
- Two or more `rpi5-*` nodes are simultaneously `NotReady` (suspect the shared PoE switch / power supply rather than Longhorn itself); OR
- Volume rebuilds fail repeatedly with I/O errors (`dmesg` NVMe/SSD hardware failure on a `rpi5-*` node).

Capture `kubectl -n longhorn-system get volumes,replicas,nodes,volumeattachments -o yaml` and `kubectl -n longhorn-system logs -l app=longhorn-manager --tail=200`.

## Root cause & follow-up

- All 34 Longhorn volumes currently store replicas exclusively on `rpi5-1..3` (`allowScheduling: false` on `minipc-1..3` and `rpi4-1`). A PoE switch outage
  affecting all three Raspberry Pi 5 nodes will fault every Longhorn-backed workload simultaneously.
- After any faulted-volume incident, verify off-node backup coverage and track node/disk reliability follow-ups.

## Related

- [CNPG Database Unhealthy](cnpg-database-unhealthy.md)
- [CNPG Major Upgrade Failed](cnpg-major-upgrade-failed.md)
- [Node Temperature High](node-temperature-high.md)
- [Platform PrometheusRule Alerts](../infrastructure/configs/kube-prometheus-stack/platform-alerts.yaml)
- [Architecture Overview](../ARCHITECTURE.md)

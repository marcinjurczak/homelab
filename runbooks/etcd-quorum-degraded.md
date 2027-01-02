# k3s Embedded etcd: Quorum Loss, High fsync Latency, or Quota Exhaustion — Runbook

**Severity**: SEV1 if `etcdInsufficientMembers`, `etcdNoLeader`, or `etcdDatabaseQuotaLowSpace` (Kubernetes API writes fail cluster-wide); SEV2 if
`etcdMembersDown` (1 of 3 members down — quorum at risk!) or `etcdHighFsyncDurations`.
**Owner**: Homelab platform operator · **Escalation**: NEVER reboot or drain a second `minipc-*` node while one `minipc-*` is down or unhealthy.
**Last verified**: 2027-01-02 against k3s cluster `default` (`v1.36.5+k3s1`, commit `1c854fd`).

## Symptom & detection

The 3-member embedded `etcd` cluster running inside `k3s.service` on `minipc-1` (`192.168.0.241`), `minipc-2` (`192.168.0.242`), and `minipc-3`
(`192.168.0.243`) has lost a member, lost quorum/leader, is suffering disk fsync stalls (triggering `etcdserver: request timed out` and control-plane leader
flapping), or is approaching its storage quota.

- **Alerts** (upstream `prometheus-etcd` `PrometheusRule` in namespace `monitoring`):
  - `etcdMembersDown` (`warning`/`critical`): one `etcd` member unreachable
  - `etcdInsufficientMembers` (`critical`): fewer than 2 of 3 `etcd` members up (quorum lost — read-only/frozen API)
  - `etcdNoLeader` (`critical`): `etcd` cluster has no elected Raft leader
  - `etcdHighFsyncDurations` (`warning`/`critical`): WAL disk fsync p99 latency exceeds threshold
  - `etcdDatabaseQuotaLowSpace` (`critical`): `etcd` DB size nearing quota (triggers `NOSPACE` alarm and halts API writes)
  - `ControlPlaneDiskMediaErrors` (`critical`, `for: 15m`): SATA SMART media/error counters > 0 on `minipc-1..3`
    (`Reallocated_Sector_Ct`, `Current_Pending_Sector`, `Offline_Uncorrectable`, `Program_Fail_Cnt_Total`, `Erase_Fail_Count_Total`)
- **Dashboard / Explore**: Grafana Explore (`etcd_server_has_leader`, `etcd_disk_wal_fsync_duration_seconds_bucket`, `etcd_mvcc_db_total_size_in_bytes`).
- **What this is NOT**:
  - Only the API VIP `192.168.0.222:6443` fails while direct `192.168.0.241..243:6443` responds → use [MetalLB & kube-vip Outage](metallb-kube-vip-outage.md).
  - A `minipc-*` node is thermally throttling (`> 80°C`) → use [Node Temperature High](node-temperature-high.md).

## First 60 seconds

Run these three read-only commands to verify control-plane node readiness, resource contention on `minipc-1..3`, and recent `etcd` snapshots.

1. Check all 3 `etcd` control-plane nodes (`minipc-1..3`):

   ```bash
   kubectl get nodes -l node-role.kubernetes.io/etcd=true -o wide
   ```

   - **Healthy**: `minipc-1`, `minipc-2`, and `minipc-3` all report `STATUS=Ready`.
   - **Unhealthy**: One or more `minipc-*` nodes report `NotReady` (or `kubectl` itself times out — test direct server IP `https://192.168.0.241:6443` to
     distinguish `kube-vip` VIP loss from `etcd` quorum loss).

2. Check CPU/memory saturation and recent control-plane leader-election events:

   ```bash
   kubectl top nodes
   kubectl -n kube-system get events --sort-by='.lastTimestamp' | tail -n 25
   ```

   - **Healthy**: `minipc-1..3` CPU `< 40%` and zero repeated `LeaderElection` failovers.
   - **Unhealthy**: A `minipc-*` node pinned at `> 80%` CPU or repeated `kube-scheduler` / `kube-controller-manager` leader failovers.

3. Check recent local k3s `etcd` snapshots (confirms restore point availability before taking action):

   ```bash
   kubectl get etcdsnapshotfiles.k3s.cattle.io | tail -n 10
   ```

   - **Healthy**: Recent timestamped snapshots present across `minipc-1..3` (every 12h).
   - **Unhealthy**: No recent snapshots or API unreachable (inspect `/var/lib/rancher/k3s/server/db/snapshots/` directly over SSH on `minipc-1..3`).

## Triage

### Step 1: Identify whether the issue is I/O contention, a single down member, or DB quota exhaustion

Inspect `k3s.service` logs and `etcd` member/disk health over SSH on the affected `minipc-*` node *(UNVERIFIED — run directly on target `minipc-*` over SSH)*:

```bash
# UNVERIFIED — run directly on target minipc-* over SSH
ssh minipc-1 "sudo journalctl -u k3s --since '30 minutes ago' --no-pager | grep -iE 'etcd|fsync|ReadIndex|leaderelection|NOSPACE|timed out' | tail -n 40"
ssh minipc-1 "df -h /var/lib/rancher/k3s && iostat -xz 1 3"
```

- **Are `etcdHighFsyncDurations` or `ReadIndex` timeouts coinciding with heavy workload CPU/disk I/O on a `minipc-*` (e.g., concurrent DB upgrades or CI
  jobs)?**
  - **YES** → Go to **Mitigation A** (shed offending workload load off `minipc-*` immediately).
- **Is exactly 1 of 3 `minipc-*` nodes down (`etcdMembersDown`) while 2 members still maintain quorum?**
  - **YES** → Go to **Mitigation B** (recover `k3s.service` on the single failed `minipc-*`).
- **Is `etcdDatabaseQuotaLowSpace` firing or `journalctl` logging `mvcc: database space exceeded` (`NOSPACE`)?**
  - **YES** → Go to **Mitigation C** (compact & defragment `etcd` one member at a time).
- **Are 2 or more `minipc-*` nodes permanently lost (`etcdInsufficientMembers` / `etcdNoLeader` won't recover)?**
  - **YES** → Escalate immediately and follow the full `etcd` snapshot cluster-reset procedure documented in
    [DISASTER_RECOVERY.md](../DISASTER_RECOVERY.md) (do NOT improvise `--cluster-reset` without verifying the newest intact snapshot!).

## Mitigations

### Mitigation A — Relieve CPU/disk I/O contention on a `minipc-*` control-plane node (`etcdHighFsyncDurations`)

- **Blast radius**: Evicts only the offending non-control-plane workload pod(s) causing disk/CPU starvation on `<minipc-node>`; `etcd` remains online.
- **Preconditions**: `kubectl top pods -A --sort-by=cpu` or `kubectl get pods -A --field-selector spec.nodeName=<minipc-node>` identified heavy non-system pods
  (such as CNPG upgrade jobs, ARC runners, or media tasks) saturating the MiniPC.
- **When NOT to use this**: Do not delete `kube-system` or `flux-system` pods, and do NOT cordon/drain a `minipc-*` if another `minipc-*` is `NotReady`.

⚠️ **Changes state**:

```bash
# Identify heavy workload pods on the contended control-plane node:
kubectl get pods -A --field-selector spec.nodeName=<minipc-node> -o wide

# Cordon temporarily ONLY if all 3 minipc-* nodes are Ready, then delete the non-system heavy pod to reschedule it onto workers:
kubectl cordon <minipc-node>
kubectl -n <namespace> delete pod <heavy-pod-name>
```

- **Confirmation**: `etcd_disk_wal_fsync_duration_seconds` drops below 100ms p99, `etcdHighFsyncDurations` clears, and `kubectl get nodes` shows all 3
  `minipc-*` nodes `Ready`.
- **Rollback**: Always `kubectl uncordon <minipc-node>` once the heavy workload finishes or has affinity rules fixed in Git.

---

### Mitigation B — Restart `k3s.service` on a single failed `minipc-*` member (`etcdMembersDown`)

- **Blast radius**: Restarts only the already-unhealthy `minipc-*` control-plane node while the other two `minipc-*` nodes preserve 2/3 Raft quorum.
- **Preconditions**: Confirmed the OTHER two `minipc-*` nodes are `Ready` and serving API traffic cleanly.
- **When NOT to use this**: **NEVER** restart `k3s.service` on a healthy `minipc-*` while another `minipc-*` is already down (loses 2/3 quorum!).

⚠️ **Changes state** *(UNVERIFIED — run directly on the single failed `minipc-*` over SSH)*:

```bash
# UNVERIFIED — run on the single unhealthy minipc-* node ONLY after confirming the other 2 minipc-* nodes are Ready
ssh <failed-minipc> "sudo systemctl restart k3s && sudo systemctl status k3s --no-pager"
```

- **Confirmation**: `kubectl get nodes -l node-role.kubernetes.io/etcd=true -o wide` shows all 3 `minipc-1..3` nodes `Ready`, and `etcdMembersDown` clears.
- **Rollback**: If `k3s.service` fails to rejoin Raft with member mismatch errors, stop `k3s.service` on the failed node (`sudo systemctl stop k3s`), leave the
  2 healthy members untouched, and investigate before removing/re-adding the member.

---

### Mitigation C — Compact and defragment `etcd` (`etcdDatabaseQuotaLowSpace`)

- **Blast radius**: Brief (~1–5s) pause on one `etcd` member at a time during defragmentation; cluster remains available on the other 2 members.
- **Preconditions**: All 3 `minipc-*` nodes are `Ready` and a fresh snapshot has been taken first.
- **When NOT to use this**: **NEVER** defragment multiple `etcd` members concurrently, and NEVER run defragmentation while quorum is degraded (2/3 members).

⚠️ **Changes state** *(UNVERIFIED — run sequentially on one `minipc-*` at a time over SSH, non-leader members first)*:

```bash
# UNVERIFIED — take a safety snapshot first, then compact + defrag one member at a time
ssh minipc-1 "sudo k3s etcd-snapshot save --name pre-defrag-manual"
# Using k3s embedded etcd certs (/var/lib/rancher/k3s/server/tls/etcd/), check endpoint status, compact, defrag, and disarm NOSPACE alarm if triggered.
```

- **Confirmation**: `etcd_mvcc_db_total_size_in_bytes` drops well below quota, API writes succeed, and `etcdDatabaseQuotaLowSpace` clears.
- **Rollback**: Restore from the `pre-defrag-manual` snapshot only if `etcd` fails to start cleanly.

## Verification

```bash
kubectl get nodes -l node-role.kubernetes.io/etcd=true -o wide
kubectl get etcdsnapshotfiles.k3s.cattle.io | tail -n 10
```

Confirm all 3 `minipc-1..3` nodes are `Ready`, `etcd_server_has_leader == 1` across all 3 members in Grafana Explore, and all `prometheus-etcd` alerts have
cleared.

## Escalation

Stop all automated/manual mutations immediately if:

- Two or more `minipc-*` nodes are `NotReady` (`etcdInsufficientMembers` / `etcdNoLeader`) and restarting `k3s.service` does not restore quorum within 5
  minutes; OR
- `dmesg` / `smartctl` reports NVMe/SSD I/O errors on a `minipc-*` node (replace failing boot drive before re-joining the node).

Refer to [DISASTER_RECOVERY.md](../DISASTER_RECOVERY.md) for full k3s `etcd` snapshot restore and single-node `--cluster-reset` recovery procedures.

## Root cause & follow-up

- **2026-12-01 incident** (`investigations/2026-12-01-postgres-major-upgrade-stuck.md`): Five concurrent CNPG major-upgrade Jobs scheduled onto `minipc-1`,
  driving CPU to 81.7% and `sda` I/O 25× normal. Embedded `etcd` timed out on `ReadIndex`, `kube-controller-manager` lost leader election, and `k3s.service`
  exited (`status=1/FAILURE`), halting two PostgreSQL upgrades.
- **Preventive controls**: Keep heavy portable workloads and CNPG clusters preferring worker nodes (`rpi5-*`), keep Renovate major PostgreSQL upgrades
  disabled, and maintain automated off-node `etcd` snapshots (`dr-review-004`).

## Related

- [MetalLB & kube-vip Outage](metallb-kube-vip-outage.md)
- [Node Temperature High](node-temperature-high.md)
- [CNPG Major Upgrade Failed](cnpg-major-upgrade-failed.md)
- [Flux Reconciliation Failure](flux-reconciliation-failure.md)
- [Architecture Overview](../ARCHITECTURE.md)
- [Disaster Recovery Policy & Bootstrap Guide](../DISASTER_RECOVERY.md)

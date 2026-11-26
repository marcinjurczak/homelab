# Runbook: Longhorn Degraded Volume

## Alerts

- Longhorn degraded/faulted volume or node disk pressure alerts

## Symptom

One or more Longhorn volumes report `robustness: degraded` or `faulted`, or a Longhorn storage node becomes unschedulable due to disk pressure or offline replicas.

## Triage (Read-Only)

```bash
kubectl -n longhorn-system get volumes.longhorn.io
kubectl -n longhorn-system get replicas.longhorn.io
kubectl -n longhorn-system get nodes.longhorn.io
kubectl -n longhorn-system get pods -o wide
```

Check node disk space on storage nodes (`rpi5-1..3`, `minipc-1..3`):

```bash
kubectl get nodes -o custom-columns='NAME:.metadata.name,DISK_PRESSURE:.status.conditions[?(@.type=="DiskPressure")].status'
```

## Mitigation

1. **Transient node reboot (`kured`)**: Wait 5–10 minutes after the node returns `Ready`; Longhorn automatically rebuilds replicas when the node reconnects.
2. **Disk full / unschedulable node**: Check Longhorn UI (`https://longhorn.<domain>`) for orphaned replicas or old snapshots consuming space, and trigger a
   filesystem trim or prune unused snapshots.
3. **Stuck faulted volume**: Do NOT delete the PVC. Scale the consuming workload to 0 replicas, verify replica health in the Longhorn UI, salvage if required,
   then scale the workload back up.

## Verification

```bash
kubectl -n longhorn-system get volumes.longhorn.io
```

Confirm all attached volumes show `STATE=attached` and `ROBUSTNESS=healthy`.

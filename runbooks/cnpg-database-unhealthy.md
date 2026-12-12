# Runbook: CNPG Database Unhealthy

## Alerts

- CloudNativePG cluster unhealthy, failover, or WAL archiving alerts

## Symptom

A CloudNativePG `Cluster` (`authentik-postgres`, `grafana-postgres`, `immich-postgres`, `n8n-postgres`, `mealie-postgres`, `gatus-postgres`,
`qui-postgres`, or `vaultwarden-postgres`) is not reporting `Cluster in healthy state`, has a pod in `CrashLoopBackOff`/`Pending`, or is failing replication.

## Triage (Read-Only)

```bash
kubectl get clusters.postgresql.cnpg.io -A
kubectl -n <namespace> describe cluster <cluster-name>
kubectl -n <namespace> get pods,pvc -l cnpg.io/cluster=<cluster-name>
kubectl -n <namespace> logs -l cnpg.io/cluster=<cluster-name> --tail=100
```

Check the CNPG operator logs if reconciliation is stalled:

```bash
kubectl -n cnpg-system logs deploy/cnpg-cloudnative-pg --tail=100
```

## Mitigation

1. **Pod stuck `Pending` on volume attach**: Check Longhorn volume attachment status for the pod's PVC before deleting any pod.
2. **OOMKilled PostgreSQL instance**: Inspect `kubectl -n <namespace> describe pod <pod>` for `OOMKilled`, then raise `spec.resources.limits.memory` in the
   cluster's `postgres.yaml` via Git.
3. **Replica out of sync (multi-instance clusters like `authentik-postgres`)**: Inspect streaming replication status with
   `kubectl -n <namespace> exec <primary-pod> -- psql -U postgres -c "SELECT * FROM pg_stat_replication;"`.

## Verification

```bash
kubectl get clusters.postgresql.cnpg.io -A
```

Confirm the affected cluster reports `Cluster in healthy state` and dependent application pods pass readiness probes.

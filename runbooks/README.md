# Operational Runbooks

Concise incident-response procedures for alerts fired by Prometheus and Alertmanager in this homelab cluster.

## Index

| Runbook | Alerts Covered | Primary Scope |
| --- | --- | --- |
| [Flux Reconciliation Failure](flux-reconciliation-failure.md) | `FluxReconciliationFailure`, `FluxReconciliationStuck`, `FluxResourceSuspended`, `FluxControllerReconcileErrors`, `FluxInstanceNotReady`, `FluxControllerDown` | `flux-system` GitOps controllers & Kustomizations |
| [Node Temperature High](node-temperature-high.md) | `NodeTemperatureHigh` | Hardware thermal sensors on `minipc-*` and `rpi*` nodes |
| [Longhorn Degraded Volume](longhorn-degraded-volume.md) | Longhorn volume/node degradation alerts | `longhorn-system` replicated block storage |
| [CNPG Database Unhealthy](cnpg-database-unhealthy.md) | CloudNativePG cluster/replication alerts | `cnpg-system` and PostgreSQL clusters |

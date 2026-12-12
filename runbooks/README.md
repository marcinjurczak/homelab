# Operational Runbooks

Concise incident-response procedures for alerts fired by Prometheus and Alertmanager in this homelab cluster.

## Index

| Runbook | Alerts Covered | Primary Scope |
| --- | --- | --- |
| [Flux Reconciliation Failure](flux-reconciliation-failure.md) | `FluxReconciliationFailure`, `FluxReconciliationStuck`, `FluxResourceSuspended`, `FluxControllerReconcileErrors`, `FluxInstanceNotReady`, `FluxControllerDown` | `flux-system` GitOps controllers & Kustomizations |
| [Node Temperature High](node-temperature-high.md) | `NodeTemperatureHigh` | Hardware thermal sensors on `minipc-*` and `rpi*` nodes |
| [Longhorn Degraded Volume](longhorn-degraded-volume.md) | Longhorn volume/node degradation alerts | `longhorn-system` replicated block storage |
| [CNPG Database Unhealthy](cnpg-database-unhealthy.md) | `CNPGClusterDown`, `CNPGClusterNotReady`, `CNPGHighConnectionUsage`, `CNPGDeadlocksDetected`, `CNPGHighLongRunningTransactions` | `cnpg-system` and PostgreSQL clusters |
| [CNPG Major Upgrade Failed](cnpg-major-upgrade-failed.md) | `CNPGMajorUpgradeFailed`, `CNPGMajorUpgradeStuck`, `CNPGClusterNotReady` | Stuck/failed CNPG in-place major version upgrades (verified 2026-12-01) |
| [Cert-Manager Expiry](cert-manager-expiry.md) | `CertManagerCertExpiringSoon`, `CertManagerCertNotReady`, `CertManagerAbsent` | `cert-manager` wildcard TLS issuance & Reflector sync |
| [DNS Degraded](dns-degraded.md) | `CoreDNSDown`, `BlockyDown`, `BlockyUpstreamErrors` | Cluster CoreDNS & LAN Blocky HA VIPs (`192.168.0.212`/`.213`) |
| [Logging Pipeline Degraded](logging-pipeline-degraded.md) | `LokiChunkFlushFailures`, `LokiDiscardingLogs`, `AlloyDroppedLogEntries`, `AlloyNodeJournalSilent`, `AlertmanagerNotificationFailures`, `PrometheusScrapePoolEmpty`, `GatusDown`, `ZotDown`, `ZotHigh5xxRate` | `logging` (Loki/Alloy/RustFS), `monitoring`, `gatus`, and `zot` |
| [Traefik High 5xx / Latency](traefik-5xx.md) | `TraefikServiceHigh5xxRate`, `TraefikEntrypointHighLatency` | `traefik` ingress (`192.168.0.211`), Authentik ForwardAuth & backends |

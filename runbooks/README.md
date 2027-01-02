# Operational Runbooks

Concise 03:00 incident-response procedures for alerts fired by Prometheus and Alertmanager in this homelab cluster.
For RPO/RTO recovery tiers, storage deletion guardrails, SOPS key escrow, and cold-bootstrap / `etcd` snapshot restore procedures, see
[DISASTER_RECOVERY.md](../DISASTER_RECOVERY.md).

## Index

| Runbook | Severity | Alerts Covered | Primary Scope | Owner | Last verified |
| --- | --- | --- | --- | --- | --- |
| [Flux Reconciliation Failure](flux-reconciliation-failure.md) | SEV2–SEV3 | `FluxReconciliationFailure`, `FluxReconciliationStuck`, `FluxResourceSuspended`, `FluxControllerReconcileErrors`, `FluxInstanceNotReady`, `FluxControllerDown` | `flux-system` GitOps controllers & Kustomizations | Homelab platform operator | 2026-12-20 |
| [Node Temperature High](node-temperature-high.md) | SEV2–SEV3 | `NodeTemperatureHigh` | Hardware thermal sensors on `minipc-*` and `rpi*` nodes | Homelab platform operator | 2026-12-20 |
| [Longhorn Degraded Volume](longhorn-degraded-volume.md) | SEV1–SEV3 | `LonghornVolumeFaulted`, `LonghornVolumeDegraded`, `LonghornNodeStorageHigh`, `LonghornNodeNotReady`, `LonghornDiskUnhealthy`, `LonghornNVMeWearHigh`, `LonghornNVMeSpareLow`, `LonghornNVMeCriticalHealth` | `longhorn-system` replicated block storage (`rpi5-1..3`) | Homelab platform operator | 2026-12-20 |
| [CNPG Database Unhealthy](cnpg-database-unhealthy.md) | SEV1–SEV3 | `CNPGClusterDown`, `CNPGClusterNotReady`, `CNPGHighConnectionUsage`, `CNPGDeadlocksDetected`, `CNPGHighLongRunningTransactions` | `cnpg-system` and 8 PostgreSQL clusters | Homelab platform operator | 2026-12-20 |
| [CNPG Major Upgrade Failed](cnpg-major-upgrade-failed.md) | SEV1–SEV2 | `CNPGMajorUpgradeFailed`, `CNPGMajorUpgradeStuck`, `CNPGClusterNotReady` | Stuck/failed CNPG in-place major version upgrades | Homelab platform operator | 2026-12-01 |
| [Cert-Manager Expiry](cert-manager-expiry.md) | SEV1–SEV2 | `CertManagerCertExpiringSoon`, `CertManagerCertExpiryCritical`, `CertManagerCertNotReady`, `CertManagerAbsent` | `cert-manager` wildcard TLS issuance & Reflector sync | Homelab platform operator | 2026-12-20 |
| [DNS Degraded](dns-degraded.md) | SEV1–SEV3 | `CoreDNSDown`, `CoreDNSHighServfailRate`, `BlockyDown`, `BlockyUpstreamErrors`, `BlockyHighErrorRate`, `BlockyListRefreshStale` | Cluster CoreDNS & LAN Blocky HA VIPs (`192.168.0.212`/`.213`) | Homelab platform operator | 2026-12-20 |
| [Logging Pipeline Degraded](logging-pipeline-degraded.md) | SEV2–SEV3 | `LokiChunkFlushFailures`, `LokiDiscardingLogs`, `AlloyDroppedLogEntries`, `AlloyNodeJournalSilent` | `logging` namespace (Loki, RustFS S3, Alloy DaemonSet) | Homelab platform operator | 2026-12-20 |
| [Observability Self-Monitoring Degraded](observability-self-monitoring-degraded.md) | SEV1–SEV3 | `AlertmanagerNotificationFailures`, `PrometheusScrapePoolEmpty`, `GatusDown` | Alertmanager delivery, Prometheus scrape pools & Gatus | Homelab platform operator | 2026-12-20 |
| [Zot Registry Degraded](zot-registry-degraded.md) | SEV2–SEV3 | `ZotDown`, `ZotHigh5xxRate` | `zot` OCI container registry & pull-through cache | Homelab platform operator | 2026-12-20 |
| [Traefik High 5xx / Latency](traefik-5xx.md) | SEV1–SEV2 | `TraefikServiceHigh5xxRate`, `TraefikEntrypointHighLatency` | `traefik` ingress (`192.168.0.211`), Authentik ForwardAuth & backends | Homelab platform operator | 2026-12-20 |
| [k3s Embedded etcd Quorum Degraded](etcd-quorum-degraded.md) | SEV1–SEV2 | `etcdMembersDown`, `etcdInsufficientMembers`, `etcdNoLeader`, `etcdHighFsyncDurations`, `etcdDatabaseQuotaLowSpace` | 3-member k3s embedded `etcd` on `minipc-1..3` | Homelab platform operator | 2026-12-20 |
| [Authentik SSO & LDAP Outage](authentik-sso-outage.md) | SEV1–SEV2 | `AuthentikServerDown`, `AuthentikLDAPOutpostDown` | Authentik core SSO, Traefik ForwardAuth & Jellyfin LDAP outpost | Homelab platform operator | 2026-12-20 |
| [Remote Ingress: Tailscale & Cloudflare Down](remote-ingress-tailscale-cloudflare-down.md) | SEV2–SEV3 | Gatus external/Tailscale probes (out-of-band) | `tailscale` connectors/API proxy (`ProxyGroup/homelab`) & `cloudflare-tunnel` | Homelab platform operator | 2026-12-20 |
| [Alertmanager & Watchdog Outage](alertmanager-watchdog-down.md) | SEV1 | `AlertmanagerClusterDown`, `AlertmanagerFailedReload`, `AlertmanagerConfigInconsistent`, `AlertmanagerFailedToSendAlerts`, Watchdog deadman (Gotify) | `monitoring` Alertmanager, Prometheus Watchdog & Gatus deadman switch | Homelab platform operator | 2026-12-20 |
| [MetalLB L2 VIP & kube-vip Outage](metallb-kube-vip-outage.md) | SEV1–SEV2 | LAN VIP / API reachability (out-of-band) | MetalLB VIPs (`.211`/`.212`/`.213`) & `kube-vip-ds` API VIP (`192.168.0.222`) | Homelab platform operator | 2026-12-20 |
| [Backup & Snapshot Failure](backup-failure.md) | SEV2–SEV3 | `CNPGWalArchivingFailing`, `CNPGBackupJobFailed`, `CNPGBackupStale`, `CNPGBackupNeverSucceeded`, `LonghornBackupFailed`, `LonghornBackupStale`, `LonghornBackupTargetUnavailable`, `LonghornRecurringJobFailed`, `KasetyBackupFailed`, `KasetyBackupStale`, `EtcdS3SnapshotStale` | CNPG WAL/backups, Longhorn backups/RecurringJobs, `kasety` Glacier & `etcd` S3 | Homelab platform operator | 2027-01-02 |
| [CNPG PITR Restore](cnpg-pitr-restore.md) | SEV1–SEV3 | DR / recovery drill (on-demand) | Point-in-time recovery & scratch restore drills across 8 CNPG clusters | Homelab platform operator | 2026-12-25 |
| [Longhorn Volume Restore](longhorn-volume-restore.md) | SEV1–SEV3 | DR / recovery drill (on-demand) | CSI `VolumeSnapshot` & Longhorn backup restores + SQLite/checksum checks | Homelab platform operator | 2026-12-25 |
| [Tier-0 Recovery: Vaultwarden & Immich](vaultwarden-immich-recovery.md) | SEV1 | DR / Tier-0 recovery (on-demand) | Coordinated Vaultwarden (`postgres` + `rsa_key.pem`) & Immich (`vectorchord` + NFS) recovery | Homelab platform operator | 2026-12-25 |

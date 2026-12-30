# DNS Degraded: CoreDNS & Blocky — Runbook

**Severity**: SEV1 if `CoreDNSDown` (breaks in-cluster service discovery) or `BlockyDown` (breaks LAN/split-horizon DNS on `192.168.0.212`/`.213`); SEV2 for
`CoreDNSHighServfailRate`, `BlockyUpstreamErrors`, or `BlockyHighErrorRate`; SEV3 for `BlockyListRefreshStale`.
**Owner**: Homelab platform operator · **Escalation**: Verify WAN connectivity on the home router (`192.168.0.1`) before modifying DNS manifests.
**Last verified**: 2026-12-20 against k3s cluster `default` (`v1.36.5+k3s1`, commit `660878a`).

## Symptom & detection

In-cluster DNS (`CoreDNS`, Service IP `10.43.0.10`) or LAN/split-horizon DNS (`Blocky`, MetalLB VIPs `192.168.0.212` and `192.168.0.213`) is down, returning
high `SERVFAIL`/upstream errors, or failing to refresh ad-block lists.

- **Alerts** ([platform-alerts.yaml](../infrastructure/configs/kube-prometheus-stack/platform-alerts.yaml)):
  - `CoreDNSDown` (`critical`, `for: 5m`): `absent(up{namespace="kube-system", job="coredns"} == 1)` or `0` available `coredns` replicas
  - `CoreDNSHighServfailRate` (`warning`, `for: 10m`): `> 5%` `SERVFAIL` responses with `> 0.5 req/s`
  - `BlockyDown` (`critical`, `for: 5m`): `absent(up{namespace="blocky", job="blocky-http"} == 1)` or `0` available `blocky` replicas
  - `BlockyUpstreamErrors` (`warning`, `for: 10m`): `> 5%` Blocky query error ratio with `> 0.1 req/s`
  - `BlockyHighErrorRate` (`warning`, `for: 10m`): `sum(rate(blocky_error_total[5m])) > 0.1`
  - `BlockyListRefreshStale` (`warning`, `for: 1h`): newest Blocky denylist refresh older than `48h`
- **Dashboard / Explore**: Grafana Explore (`coredns_dns_responses_total`, `blocky_error_total`, `blocky_query_total`,
  `blocky_last_list_group_refresh_timestamp_seconds`).
- **What this is NOT**:
  - Both Blocky pods are `Running` and answer locally, but `192.168.0.212`/`.213` are unreachable from LAN → use
    [MetalLB L2 VIP & kube-vip Outage](metallb-kube-vip-outage.md).
  - DNS resolves `*.jurczak.site` to `192.168.0.211` properly, but HTTPS returns 502/503/504 → use [Traefik High 5xx / Latency](traefik-5xx.md).

## First 60 seconds

Run these three read-only commands to verify Blocky/CoreDNS pod health, MetalLB VIP assignment, and live DNS answers.

1. Check Blocky pods, LoadBalancer Services (`192.168.0.212`/`.213`), and PDB:

   ```bash
   kubectl -n blocky get pods,svc,pdb -o wide
   ```

   - **Healthy**: 2 Blocky pods `1/1 Running` across separate nodes; `blocky-dns-primary` = `192.168.0.212`, `blocky-dns-secondary` = `192.168.0.213`.
   - **Unhealthy**: `0` Ready pods, `CrashLoopBackOff`, or `<pending>` `EXTERNAL-IP`.

2. Check CoreDNS pods in `kube-system`:

   ```bash
   kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide
   ```

   - **Healthy**: 3 `coredns-*` pods `1/1 Running`.
   - **Unhealthy**: Fewer than 2 pods Ready or repeated restarts.

3. Test direct DNS resolution against both Blocky VIPs and the LAN router fallback (`192.168.0.1`):

   ```bash
   dig @192.168.0.212 nas.local +short
   dig @192.168.0.213 cloudflare.com +short
   dig @192.168.0.1 cloudflare.com +short
   ```

   - **Healthy**: `nas.local` returns `192.168.0.200`; `cloudflare.com` returns valid Cloudflare A records from both `.213` and `.1`.
   - **Unhealthy**: Timeout (`connection timed out; no servers could be reached`) or `SERVFAIL`.

## Triage

### Step 1: Separate WAN outage from Blocky/MetalLB/CoreDNS failure

```bash
kubectl -n blocky logs -l app.kubernetes.io/name=blocky --tail=80
kubectl -n kube-system logs -l k8s-app=kube-dns --tail=80
kubectl -n metallb-system logs -l app.kubernetes.io/component=speaker --tail=50
```

- **Does `dig @192.168.0.1 cloudflare.com +short` ALSO fail while `nas.local` succeeds on `.212`?**
  - **YES** → Upstream ISP / WAN outage (not a cluster bug). Confirm WAN status on router `192.168.0.1`; LAN split-horizon DNS continues serving local records.
- **Are Blocky pods `Running` but `dig @192.168.0.212` times out from LAN?**
  - **YES** → MetalLB L2 speaker / ARP announcement issue. Follow [MetalLB L2 VIP & kube-vip Outage](metallb-kube-vip-outage.md).
- **Are Blocky pods in `CrashLoopBackOff` or logging upstream DoT/DoH / blocklist download errors?**
  - **YES** → Go to **Mitigation A** (check `blocky-config` / restart stuck pod) or **Mitigation C** (upstream DoT/DoH / denylist source).
- **Is `CoreDNSDown` or `CoreDNSHighServfailRate` firing?**
  - **YES** → Go to **Mitigation B**.

## Mitigations

### Mitigation A — Restart a wedged Blocky pod or recover denylist startup loop

- **Blast radius**: Rolling restart of `blocky` (2 replicas behind PDB `minAvailable: 1`; zero DNS downtime when one replica stays healthy).
- **Preconditions**: Blocky logs (`kubectl -n blocky logs -l app.kubernetes.io/name=blocky --tail=80`) show a wedged resolver or stalled blocklist fetch; confirm
  `blocky-config` uses `blocking.loading.strategy: fast` and `deploy/blocky` includes a `startupProbe`.
- **When NOT to use this**: Do not restart all Blocky pods at once if only one replica is unhealthy, and do not restart during a full WAN outage (would clear
  in-memory DNS cache).

⚠️ **Changes state**:

```bash
# Rolling restart (respects PDB minAvailable=1):
kubectl -n blocky rollout restart deploy/blocky
kubectl -n blocky rollout status deploy/blocky --timeout=120s
```

- **Confirmation**: `kubectl -n blocky get pods -o wide` shows `2/2` replicas `1/1 Running`, and `dig @192.168.0.212 nas.local +short` returns `192.168.0.200`.
- **Rollback**: If a recent `blocky-config` change broke startup, revert the commit in `infrastructure/gateway/blocky/` and reconcile `infra-gateway`.

---

### Mitigation B — Recover CoreDNS deployment or Flux HelmRelease

- **Blast radius**: Rolling restart of `kube-system/coredns` (3 replicas; preserves cluster DNS during rollout).
- **Preconditions**: `kubectl -n kube-system describe pod -l k8s-app=kube-dns` and `flux get hr coredns -n kube-system` confirm `coredns` pods are stuck or
  misconfigured.
- **When NOT to use this**: Do not restart CoreDNS if `SERVFAIL` is caused by upstream WAN failure (Step 1).

⚠️ **Changes state**:

```bash
kubectl -n kube-system rollout restart deploy/coredns
kubectl -n kube-system rollout status deploy/coredns --timeout=120s
```

- **Confirmation**: `kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide` shows 3/3 `Running` and `CoreDNSDown` / `CoreDNSHighServfailRate` clear.
- **Rollback**: If a Corefile edit in `infrastructure/network/coredns/` caused the crash, revert the Git commit and reconcile `infra-network`.

---

### Mitigation C — Remove a broken upstream blocklist URL (`BlockyListRefreshStale`)

- **Blast radius**: Disables only the broken upstream denylist source via GitOps; DNS resolution continues uninterrupted.
- **Preconditions**: `kubectl -n blocky logs -l app.kubernetes.io/name=blocky` shows repeated HTTP 404/5xx or timeout errors for a specific denylist URL for
  >48h while WAN is healthy.
- **When NOT to use this**: Do not edit lists during a transient <24h upstream CDN outage.

⚠️ **Changes state**:

1. Remove or replace the failing list URL in `infrastructure/gateway/blocky/configmap.yaml`, commit, and push.
2. Reconcile Flux (`flux reconcile source git flux-system && flux reconcile kustomization infra-gateway`).

- **Confirmation**: `blocky_last_list_group_refresh_timestamp_seconds` updates and `BlockyListRefreshStale` clears.
- **Rollback**: Revert the Git commit and reconcile `infra-gateway`.

## Verification

```bash
kubectl -n blocky get pods,svc -o wide
kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide
dig @192.168.0.212 nas.local +short
dig @192.168.0.213 cloudflare.com +short
```

Confirm all Blocky (`2/2`) and CoreDNS (`3/3`) replicas are `Running`, `nas.local` resolves to `192.168.0.200`, external lookups succeed on both VIPs, and all
6 DNS alerts (`CoreDNSDown`, `CoreDNSHighServfailRate`, `BlockyDown`, `BlockyUpstreamErrors`, `BlockyHighErrorRate`, `BlockyListRefreshStale`) have cleared.

## Escalation

Escalate / fail LAN clients over to router DNS (`192.168.0.1`) temporarily if:

- Both Blocky VIPs (`192.168.0.212`, `192.168.0.213`) remain unreachable for >10 minutes; OR
- `CoreDNSDown` persists across all 3 replicas (check `etcd` and node networking immediately).

## Root cause & follow-up

- Blocky runs with `blocking.loading.strategy: fast` and a `startupProbe` so slow upstream blocklist servers cannot crash-loop LAN DNS on startup.
- Verify `ansible/playbooks/site.yaml --tags networking` (`roles/networking`) keeps router/upstream fallback DNS configured on nodes so host OS lookups survive
  a cluster DNS outage.

## Related

- [MetalLB L2 VIP & kube-vip Outage](metallb-kube-vip-outage.md)
- [Traefik High 5xx / Latency](traefik-5xx.md)
- [Flux Reconciliation Failure](flux-reconciliation-failure.md)
- [Platform PrometheusRule Alerts](../infrastructure/configs/kube-prometheus-stack/platform-alerts.yaml)
- [Architecture Overview](../ARCHITECTURE.md)

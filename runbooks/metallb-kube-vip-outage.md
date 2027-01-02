# MetalLB L2 VIP & kube-vip Control-Plane VIP Outage — Runbook

**Severity**: SEV1 if `kube-vip` API VIP (`192.168.0.222:6443`) is unreachable or MetalLB drops Traefik (`192.168.0.211`) / Blocky (`192.168.0.212`,
`192.168.0.213`); SEV2 if only a single Blocky VIP or one `metallb-speaker` / `kube-vip-ds` pod is degraded while failover holds.
**Owner**: Homelab platform operator · **Escalation**: NEVER delete all `metallb-speaker` or `kube-vip-ds` pods simultaneously — restart one pod at a time.
**Last verified**: 2027-01-02 against k3s cluster `default` (`v1.36.5+k3s1`, commit `1c854fd`).

## Symptom & detection

LAN traffic cannot reach cluster Layer-2 Virtual IPs (connection timeout / ARP failure) even though the underlying workload pods are `Running`:

- **Alerts** ([platform-alerts.yaml](../infrastructure/configs/kube-prometheus-stack/platform-alerts.yaml)):
  - `MetalLBControllerDown` (`critical`, `for: 5m`): `metallb-controller` has 0 available replicas
  - `MetalLBSpeakerDown` (`warning`, `for: 10m`): `metallb-speaker` DaemonSet degraded
  - `KubeVipDown` (`critical`, `for: 5m`): `kube-system/kube-vip-ds` has fewer than 2 Ready pods
- **Control-plane API VIP**: `192.168.0.222:6443` managed by `kube-system/ds/kube-vip-ds` across `minipc-1..3` (`192.168.0.241..243`).
- **MetalLB LoadBalancer VIPs** (`IPAddressPool/homelab`: `192.168.0.210-192.168.0.220`, `L2Advertisement/homelab`):
  - `192.168.0.211` → `traefik/traefik` (HTTPS ingress)
  - `192.168.0.212` → `blocky/blocky-dns-primary` (LAN DNS primary)
  - `192.168.0.213` → `blocky/blocky-dns-secondary` (LAN DNS secondary)
- **Direct API fallback** (when `192.168.0.222:6443` fails): point `kubectl --server=https://192.168.0.241:6443` (or `.242`/`.243`) directly at a healthy
  `minipc-*` node IP.
- **What this is NOT**:
  - `192.168.0.211:443` completes TLS handshake and returns HTTP 502/503/504 → use [Traefik High 5xx / Latency](traefik-5xx.md).
  - Direct `minipc-1..3` `:6443` ALSO times out with `etcdserver: request timed out` → use [etcd Quorum Degraded](etcd-quorum-degraded.md).
  - Blocky pods are `0/2` crashing while `192.168.0.212` still responds to ARP → use [DNS Degraded](dns-degraded.md).

## First 60 seconds

Run these three read-only commands to verify MetalLB pools/advertisements/speakers, LoadBalancer IP assignments, and `kube-vip-ds` health.

1. Inspect MetalLB `IPAddressPool`, `L2Advertisement`, controller, and speaker pods:

   ```bash
   kubectl -n metallb-system get ipaddresspools,l2advertisements,pods -o wide
   ```

   - **Healthy**: `IPAddressPool/homelab` (`192.168.0.210-192.168.0.220`), `L2Advertisement/homelab`, `metallb-controller-*` (`1/1 Running`), and 7
     `metallb-speaker-*` pods (`1/1 Running`, one per node).
   - **Unhealthy**: Missing pool/advertisement, controller down, or speakers missing on `minipc-*`/`rpi*` nodes.

2. Verify all `LoadBalancer` Services hold their expected `EXTERNAL-IP`s:

   ```bash
   kubectl get svc -A --field-selector spec.type=LoadBalancer
   ```

   - **Healthy**: `traefik/traefik` = `192.168.0.211`, `blocky/blocky-dns-primary` = `192.168.0.212`, `blocky/blocky-dns-secondary` = `192.168.0.213`.
   - **Unhealthy**: Any service shows `<pending>` or a wrong/missing IP.

3. Inspect `kube-vip-ds` DaemonSet and pods on `minipc-1..3` (note live label selector is `name=kube-vip-ds`):

   ```bash
   kubectl -n kube-system get ds,pods -l name=kube-vip-ds -o wide
   ```

   - **Healthy**: `DESIRED=3`, `READY=3` across `minipc-1..3` (`192.168.0.241..243`).
   - **Unhealthy**: Fewer than 3 `kube-vip-ds` pods Ready or rapid restart loop (`CrashLoopBackOff`).

## Triage

### Step 1: Isolate `kube-vip` API VIP vs. MetalLB L2 VIP failure

```bash
kubectl -n metallb-system logs -l app.kubernetes.io/component=speaker --tail=40
kubectl -n metallb-system logs -l app.kubernetes.io/component=controller --tail=40
kubectl -n kube-system logs -l name=kube-vip-ds --tail=40
```

- **Is `192.168.0.222:6443` unreachable while `https://192.168.0.241:6443` works?**
  - **YES** → Inspect `kube-vip-ds` logs and previous crash logs (`kubectl -n kube-system logs <kube-vip-pod> --previous --tail=40`) for leader-election lease
    failures (`kube-system/plndr-cp-lock`), ARP conflicts, or interface errors. Go to **Mitigation A**.
- **Are `192.168.0.211`, `.212`, or `.213` `<pending>` in `kubectl get svc -A`?**
  - **YES** → Check `metallb-controller` logs and `flux get hr metallb -n metallb-system` + `flux get ks infra-gateway` (MetalLB CRs live in `infra-gateway`).
    Go to **Mitigation B**.
- **Are `EXTERNAL-IP`s assigned properly, yet LAN clients cannot ARP/connect to `.211`/`.212`/`.213`?**
  - **YES** → Check which node is announcing the VIP (`kubectl -n <ns> describe svc <svc>` → `nodeAssigned` event) and inspect `metallb-speaker` logs on that
    node (watch for `wlan0`/wrong-interface ARP flapping vs wired NIC). Go to **Mitigation C**.

## Mitigations

### Mitigation A — Fail over or restart a wedged `kube-vip-ds` pod (`192.168.0.222:6443`)

- **Blast radius**: Brief (~2–5s) API VIP ARP failover to one of the other two healthy `minipc-*` `kube-vip-ds` pods.
- **Preconditions**: Verified at least 2 of 3 `minipc-1..3` nodes are `Ready` and running `kube-vip-ds`
  (`kubectl --server=https://192.168.0.241:6443 get pods -n kube-system -l name=kube-vip-ds`).
- **When NOT to use this**: **NEVER** delete all 3 `kube-vip-ds` pods at once, and do not touch `kube-vip` if `etcd` quorum itself is down (check
  [etcd Quorum Degraded](etcd-quorum-degraded.md) first).

⚠️ **Changes state**:

```bash
# Delete ONLY the single wedged or leader-stuck kube-vip pod (DaemonSet recreates it; peer minipc assumes 192.168.0.222):
kubectl -n kube-system delete pod <wedged-kube-vip-pod>
kubectl -n kube-system get pods -l name=kube-vip-ds -o wide
```

- **Confirmation**: `kubectl --server=https://192.168.0.222:6443 get nodes` succeeds and all 3 `kube-vip-ds` pods are `1/1 Running`.
- **Rollback**: DaemonSet recreates the pod automatically; if `192.168.0.222` remains unreachable, continue operating via direct `https://192.168.0.241:6443`
  while investigating host NIC / ARP state on `minipc-1..3`.

---

### Mitigation B — Reconcile MetalLB controller & L2 pool configuration

- **Blast radius**: Reconciles MetalLB CRs (`IPAddressPool/homelab`, `L2Advertisement/homelab`) or restarts `metallb-controller` (existing L2 announcements on
  speakers remain intact).
- **Preconditions**: Step 1 showed `IPAddressPool/homelab` missing or `metallb-controller` failing to assign VIPs.
- **When NOT to use this**: Do not reconcile broken local edits; verify `infrastructure/gateway/metallb/` on `main` is valid first.

⚠️ **Changes state**:

```bash
flux reconcile source git flux-system
# Do NOT pass --with-source on infra-network/infra-gateway: they consume ExternalArtifacts.
flux reconcile kustomization infra-network
flux reconcile kustomization infra-gateway

# Only if metallb-controller itself is wedged:
kubectl -n metallb-system rollout restart deploy/metallb-controller
kubectl -n metallb-system rollout status deploy/metallb-controller --timeout=120s
```

- **Confirmation**: `kubectl get svc -A --field-selector spec.type=LoadBalancer` shows `.211`, `.212`, and `.213` assigned.
- **Rollback**: Revert any recent MetalLB manifest change in Git and reconcile `infra-network` / `infra-gateway`.

---

### Mitigation C — Trigger L2 VIP failover by restarting the announcing `metallb-speaker` pod

- **Blast radius**: ~2–5s gratuitous ARP failover for VIPs announced by that single speaker pod onto another healthy node.
- **Preconditions**: `kubectl -n <ns> describe svc <svc>` identified the specific node announcing the unreachable VIP, and other `metallb-speaker` pods are
  `1/1 Running`.
- **When NOT to use this**: **NEVER** delete all `metallb-speaker` pods simultaneously (causes total LAN VIP outage across Traefik and Blocky).

⚠️ **Changes state**:

```bash
# Identify the speaker pod on the affected node and delete ONLY that single pod:
kubectl -n metallb-system get pods -l app.kubernetes.io/component=speaker -o wide
kubectl -n metallb-system delete pod <speaker-pod-on-affected-node>
```

- **Confirmation**: `kubectl -n <ns> describe svc <svc>` records a new `nodeAssigned` event on a healthy node, `dig @192.168.0.212 nas.local +short` returns
  `192.168.0.200`, and `https://grafana.jurczak.site` responds over `192.168.0.211`.
- **Rollback**: DaemonSet immediately recreates the deleted speaker pod; if ARP still fails on a specific host, inspect switch port / `wlan0` vs wired NIC on
  that node.

## Verification

```bash
kubectl -n metallb-system get ipaddresspools,l2advertisements,pods -o wide
kubectl get svc -A --field-selector spec.type=LoadBalancer
kubectl -n kube-system get ds,pods -l name=kube-vip-ds -o wide
dig @192.168.0.212 nas.local +short
dig @192.168.0.213 cloudflare.com +short
```

Confirm all 7 `metallb-speaker` pods, `metallb-controller`, and all 3 `kube-vip-ds` pods are `1/1 Running`, `192.168.0.222:6443` answers `kubectl`, both
Blocky VIPs resolve DNS, and Traefik VIP `192.168.0.211` serves HTTPS.

## Escalation

Escalate / check physical L2 switching (`Netgear` switch / router `192.168.0.1` ARP table) immediately if:

- VIP failover moves to a second node yet LAN clients still time out (suspect duplicate static IP conflict on the `192.168.0.210-222` range or switch port
  flap); OR
- `kube-vip-ds` enters a tight restart loop across all 3 `minipc-1..3` nodes.

## Root cause & follow-up

- `kube-vip-ds` is managed via Flux in `infrastructure/network/kube-vip/` (`kustomize.toolkit.fluxcd.io/prune: disabled`), pinned to `127.0.0.1:6443`
  (local control-plane apiserver instead of ClusterIP `10.43.0.1:443`) with `30s/20s/5s` leader-election timings, `system-node-critical` priority, and
  `IfNotPresent` pull policy to eliminate periodic leader-lease panic restarts during API/etcd bursts.
- Keep `192.168.0.210-192.168.0.222` strictly excluded from the LAN router DHCP pool so non-cluster devices never cause ARP collisions with MetalLB or
  `kube-vip`.
- Never persist the `kube-vip` VIP (`192.168.0.222/32`) in a node's NetworkManager connection profile
  (`/etc/NetworkManager/system-connections/eth0.nmconnection`). If `192.168.0.222/32` is saved ahead of the node's `/24` IP, K3s Flannel
  (`--flannel-iface=eth0`) binds `flannel.1` to `local 192.168.0.222` on reboot before `kube-vip` strips the VIP, blackholing cross-node pod and webhook
  traffic (e.g., Flux `dry-run` timeouts against `metallb-webhook-service` and `cnpg-webhook-service`). Check `flannel.alpha.coreos.com/public-ip` on all
  nodes and `ip -d link show flannel.1`; recover by removing `192.168.0.222/32` with `nmcli con modify`, deleting `flannel.1`, and restarting `k3s`. The
  Ansible `networking` role (`ansible/roles/networking/`) pins only the node's non-`/32` static CIDR and explicitly rejects `networking_excluded_ipv4`
  (`192.168.0.222`).

## Related

- [etcd Quorum Degraded](etcd-quorum-degraded.md)
- [DNS Degraded](dns-degraded.md)
- [Traefik High 5xx / Latency](traefik-5xx.md)
- [Remote Ingress: Tailscale & Cloudflare Down](remote-ingress-tailscale-cloudflare-down.md)
- [Architecture Overview](../ARCHITECTURE.md)

# Runbook: DNS Degraded (Blocky / CoreDNS)

## Alerts

- `CoreDNSDown`
- `BlockyDown`
- `BlockyUpstreamErrors`

## Symptom

In-cluster DNS (`CoreDNS`, `10.43.0.10`) or LAN/split-horizon DNS (`Blocky`, MetalLB VIPs `192.168.0.212` and `192.168.0.213`) is down or returning upstream
resolution errors, causing failed service discovery, broken `*.<CLUSTER_DOMAIN>` resolution, or LAN internet outages.

## Triage (Read-Only)

```bash
kubectl -n blocky get pods,svc,pdb -o wide
kubectl -n blocky logs -l app=blocky --tail=80
kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide
kubectl -n kube-system logs -l k8s-app=kube-dns --tail=80
kubectl -n metallb-system get pods -o wide
```

Verify DNS resolution directly against both Blocky VIPs and upstream router fallback (`192.168.0.1`):

```bash
dig @192.168.0.212 nas.local +short
dig @192.168.0.213 cloudflare.com +short
dig @192.168.0.1 cloudflare.com +short
```

## Mitigation

1. **Blocky CrashLoopBackOff on denylist fetch**: Check `kubectl -n blocky logs -l app=blocky` for stalled upstream blocklists. Ensure `blocky-config` uses
   `blocking.loading.strategy: fast` and `deploy/blocky` includes a `startupProbe`.
2. **MetalLB L2 VIP unreachable**: Check `kubectl -n metallb-system logs -l component=speaker --tail=50` and verify `192.168.0.212`/`.213` are assigned to
   `blocky-dns-primary` and `blocky-dns-secondary`.
3. **Upstream DoT/DoH failures (`BlockyUpstreamErrors`)**: Verify WAN connectivity from a cluster node and test `1.1.1.1:853` / `9.9.9.9:853`.
4. **CoreDNS down**: Check `kubectl -n kube-system describe pod -l k8s-app=kube-dns` and confirm `coredns` HelmRelease in `infra-network` is `Ready=True`.

## Verification

```bash
kubectl -n blocky get pods -o wide
kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide
dig @192.168.0.212 nas.local +short
dig @192.168.0.213 cloudflare.com +short
```

Confirm all Blocky and CoreDNS replicas are `Running` and both VIPs return valid answers (`nas.local` → `192.168.0.200`).

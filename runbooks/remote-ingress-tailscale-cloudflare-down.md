# Remote Ingress Outage: Tailscale & Cloudflare Tunnel — Runbook

**Severity**: SEV2 if both Tailscale VPN (`ProxyGroup/homelab`, `Connector/ts-pod-cidrs`) and Cloudflare Tunnel are down while remote; SEV3 if only one path
is degraded (local LAN `192.168.0.211` / `192.168.0.222:6443` and Flux Git polling remain operational).
**Owner**: Homelab platform operator · **Escalation**: NEVER print Tailscale OAuth or Cloudflare tunnel secret values; use `-o name` only.
**Last verified**: 2027-01-02 against k3s cluster `default` (`v1.36.5+k3s1`, commit `1c854fd`).

## Symptom & detection

Remote access to homelab services or the Kubernetes API over Tailscale (`https://homelab.tail4fbec4.ts.net`, subnet routes `10.40.0.0/14` &
`192.168.0.211..213/32`, exit node `ts-exit-node`) fails, OR public ingress / GitHub Flux webhook delivery through `cloudflare-tunnel` returns Cloudflare
`502`/`530` tunnel errors.

- **Alerts** ([platform-alerts.yaml](../infrastructure/configs/kube-prometheus-stack/platform-alerts.yaml)):
  - `CloudflaredDown` (`critical`, `for: 5m`): Cloudflare Tunnel Deployment has 0 available replicas
  - `CloudflaredNoActiveTunnels` (`critical`, `for: 10m`): `cloudflared_tunnel_ha_connections` is 0 or unscraped
  - `TailscaleOperatorDown` (`warning`, `for: 10m`): Tailscale operator has 0 available replicas
  - `TailscaleProxyDown` (`critical`, `for: 5m`): `homelab` or `ts-ts-pod-cidrs-*` StatefulSet has 0 ready replicas
- **Detection**:
  - External Gatus uptime probes (`https://status.jurczak.site`) fail or Gotify alerts fire.
  - Remote `kubectl` via `homelab.tail4fbec4.ts.net` times out, or GitHub webhook deliveries return `530` / `502` (Flux still converges on periodic Git
    polling).
- **Local LAN fallback** (works even if both Tailscale and Cloudflare are down):
  - HTTPS ingress directly on LAN: `192.168.0.211` (`*.jurczak.site` via Blocky split-horizon DNS)
  - Kubernetes API directly on LAN: `https://192.168.0.222:6443` (or individual `minipc-1..3` IPs `192.168.0.241..243:6443`)
- **What this is NOT**:
  - Both local LAN `192.168.0.211` AND remote access return HTTP 502/503/504 → use [Traefik High 5xx / Latency](traefik-5xx.md).
  - Home ISP WAN link is completely down → verify router `192.168.0.1` WAN status first (neither Tailscale nor Cloudflare can tunnel without WAN).

## First 60 seconds

Run these three read-only commands (from LAN or working kubeconfig) to inspect Tailscale operator/connectors/ProxyGroup, Cloudflare Tunnel pods, and recent
tunnel connection logs.

1. Inspect Tailscale pods, `Connector`s (`ts-pod-cidrs`, `ts-exit-node`), and `ProxyGroup/homelab`:

   ```bash
   kubectl -n tailscale get pods,connectors,proxygroups -o wide
   ```

   - **Healthy**: `operator-*`, `homelab-0`/`homelab-1`, `ts-ts-pod-cidrs-*-0`/`-1`, `ts-ts-exit-node-*-0` all `1/1 Running`; Connectors report
     `STATUS=ConnectorCreated`; `ProxyGroup/homelab` reports `STATUS=ProxyGroupReady`.
   - **Unhealthy**: Any proxy pod `CrashLoopBackOff`/`Pending`, Connector not `ConnectorCreated`, or `ProxyGroup` not `ProxyGroupReady`.

2. Inspect Cloudflare Tunnel pods and PDB:

   ```bash
   kubectl -n cloudflare get pods,pdb -o wide
   ```

   - **Healthy**: 2 `cloudflare-tunnel-cloudflare-tunnel-remote-*` pods `1/1 Running`, PDB `ALLOWED DISRUPTIONS=1`.
   - **Unhealthy**: `0` Ready pods or repeated restarts.

3. Check recent Tailscale operator and `cloudflared` tunnel registration logs:

   ```bash
   kubectl -n tailscale logs -l app=operator --tail=30
   kubectl -n cloudflare logs -l pod=cloudflared --tail=30
   ```

   - **Healthy**: Tailscale operator logs `Connector resources synced`; `cloudflared` logs `Registered tunnel connection` (QUIC connections active).
   - **Unhealthy**: Tailscale OAuth `401`/`403` errors, unapproved subnet routes, or `cloudflared` `ERR Failed to create new quic connection` / invalid token.

## Triage

### Step 1: Distinguish WAN outage from Tailscale vs. Cloudflare Tunnel failure

- **Are BOTH Tailscale and Cloudflare logging dial/DNS timeouts to external endpoints simultaneously?**
  - **YES** → Check WAN connectivity (`dig @192.168.0.1 cloudflare.com +short`) and [DNS Degraded](dns-degraded.md) before touching tunnel pods.
- **Is Tailscale `ProxyGroup/homelab` or `Connector/ts-pod-cidrs` failing while Cloudflare works?**
  - **YES** → Inspect `kubectl -n tailscale describe proxygroup homelab` and `kubectl -n tailscale describe connector ts-pod-cidrs`.
    - Check Tailscale Admin Console (`https://login.tailscale.com/admin/machines`) for unapproved subnet routes (`192.168.0.211/32`, `.212/32`, `.213/32`,
      `10.40.0.0/14`) or expired OAuth client credentials.
    - Go to **Mitigation A** (restart wedged proxy/operator) or **Mitigation C** (rotate OAuth credentials via SOPS).
- **Is Cloudflare Tunnel (`cloudflared`) failing while Tailscale and LAN Traefik work?**
  - **YES** → Inspect `kubectl -n cloudflare describe pod -l pod=cloudflared` and Cloudflare Zero Trust dashboard (Tunnel status & routes). Go to
    **Mitigation B**.

## Mitigations

### Mitigation A — Restart wedged Tailscale `ProxyGroup` / `Connector` pod or operator

- **Blast radius**: Rolling restart of only the targeted Tailscale component (~10–20s reconnect; `homelab` ProxyGroup and `ts-pod-cidrs` each run 2 replicas).
- **Preconditions**: WAN is up, Tailscale Admin Console shows routes approved, and logs indicate a wedged proxy/operator session rather than invalid OAuth
  credentials.
- **When NOT to use this**: Do not restart all Tailscale pods simultaneously if you are currently connected ONLY through Tailscale — you will sever your own
  `kubectl` session! Roll one pod at a time or use LAN `192.168.0.222:6443`.

⚠️ **Changes state**:

```bash
# Restart operator only (does not drop active proxy pods):
kubectl -n tailscale rollout restart deploy/operator
kubectl -n tailscale rollout status deploy/operator --timeout=120s

# Or delete ONE wedged proxy pod at a time (StatefulSet recreates it while the peer stays up):
kubectl -n tailscale delete pod <homelab-0-or-ts-pod-cidrs-pod>
```

- **Confirmation**: `kubectl -n tailscale get pods,connectors,proxygroups` shows all pods `1/1 Running`, `ConnectorCreated`, and `ProxyGroupReady`.
- **Rollback**: If a recent `infrastructure/gateway/tailscale/` or `infrastructure/configs/tailscale/` change broke routing, revert the commit in Git and
  reconcile `infra-gateway` / `infra-configs`.

---

### Mitigation B — Rolling restart of `cloudflare-tunnel`

- **Blast radius**: Rolling restart across 2 `cloudflared` replicas behind PDB `minAvailable: 1` (zero public ingress downtime while one replica stays up).
- **Preconditions**: WAN is up and `cloudflared` logs show dropped QUIC connections rather than an invalid/revoked tunnel token.
- **When NOT to use this**: Do not restart if Cloudflare Zero Trust status page reports a Cloudflare edge outage or if the tunnel token was revoked (rotate
  via SOPS in Git instead).

⚠️ **Changes state**:

```bash
kubectl -n cloudflare rollout restart deploy/cloudflare-tunnel-cloudflare-tunnel-remote
kubectl -n cloudflare rollout status deploy/cloudflare-tunnel-cloudflare-tunnel-remote --timeout=120s
```

- **Confirmation**: `kubectl -n cloudflare logs -l pod=cloudflared --tail=20` shows `Registered tunnel connection` on both pods and public URLs / GitHub
  webhook delivery succeed.
- **Rollback**: If a recent `infrastructure/gateway/cloudflare/` HelmRelease bump broke startup, revert the commit in Git and reconcile `infra-gateway`.

---

### Mitigation C — Rotate expired Tailscale OAuth or Cloudflare Tunnel token via SOPS

- **Blast radius**: Updates only the affected tunnel's credentials via GitOps (~30s reconnect).
- **Preconditions**: Logs confirmed `401`/`403` OAuth failure (Tailscale) or invalid tunnel token (Cloudflare).
- **When NOT to use this**: Do not rotate credentials for transient network blips.

⚠️ **Changes state**:

1. Re-encrypt the updated secret with `sops` under `infrastructure/gateway/tailscale/` or `infrastructure/gateway/cloudflare/`, commit, and push.
2. Reconcile Flux:

   ```bash
   flux reconcile source git flux-system
   # Do NOT pass --with-source on infra-gateway: it consumes an ExternalArtifact.
   flux reconcile kustomization infra-gateway
   ```

- **Confirmation**: Operator/`cloudflared` logs confirm successful authentication and active connections.
- **Rollback**: Revert the SOPS commit in Git and reconcile `infra-gateway`.

## Verification

```bash
kubectl -n tailscale get pods,connectors,proxygroups -o wide
kubectl -n cloudflare get pods,pdb -o wide
```

Confirm all Tailscale pods (`operator`, `homelab-0..1`, `ts-pod-cidrs`, `ts-exit-node`) and both `cloudflared` pods are `1/1 Running`, remote Tailscale Split
DNS / API proxy connects cleanly, and external HTTPS via Cloudflare responds HTTP 200.

## Escalation

Switch to local LAN access (`192.168.0.211` / `192.168.0.222:6443`) or check ISP modem/router (`192.168.0.1`) if:

- Both Tailscale and Cloudflare remain disconnected for >15 minutes despite healthy pods; OR
- Tailscale Admin Console ACLs or Cloudflare Zero Trust dashboard show account/policy blocks.

## Root cause & follow-up

- Both `cloudflare-tunnel`, `homelab` API ProxyGroup, and `ts-pod-cidrs` run 2 replicas across separate nodes with PDBs so single-node reboots (`kured`) do not
  interrupt remote access.
- After any Tailscale Connector recreation, verify subnet route approval in the Tailscale Admin Console (`audit-011`).

## Related

- [Traefik High 5xx / Latency](traefik-5xx.md)
- [DNS Degraded](dns-degraded.md)
- [MetalLB & kube-vip Outage](metallb-kube-vip-outage.md)
- [Flux Reconciliation Failure](flux-reconciliation-failure.md)
- [Architecture Overview](../ARCHITECTURE.md)

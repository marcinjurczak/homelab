# Traefik: High 5xx Rate or Tail Latency — Runbook

**Severity**: SEV1 if `TraefikServiceHigh5xxRate` affects multiple Authentik-protected apps simultaneously or `TraefikEntrypointHighLatency` stalls all
`websecure` traffic; SEV2 if a single backend service returns >5% 5xx.
**Owner**: Homelab platform operator · **Escalation**: Check Authentik ForwardAuth health before restarting individual backend apps.
**Last verified**: 2026-12-20 against k3s cluster `default` (`v1.36.5+k3s1`, commit `660878a`).

## Symptom & detection

A backend exposed via Traefik (`192.168.0.211`, entrypoint `websecure`) returns HTTP 5xx on `> 5%` of requests for 10m (with `> 0.05 req/s`), or overall
`websecure` p95 latency exceeds `2s` for 10m.

- **Alerts** ([traefik-alerts.yaml](../infrastructure/configs/kube-prometheus-stack/traefik-alerts.yaml)):
  - `TraefikServiceHigh5xxRate` (`warning`, `for: 10m`): `> 5%` 5xx ratio by `exported_service`
  - `TraefikEntrypointHighLatency` (`warning`, `for: 10m`): `websecure` p95 duration `> 2s`
- **Dashboard / Explore**: Grafana Explore (`traefik_service_requests_total`, `traefik_entrypoint_request_duration_seconds_bucket`).
- **What this is NOT**:
  - Client cannot connect to `192.168.0.211:443` at all (TCP timeout / ARP issue) → use
    [MetalLB L2 VIP & kube-vip Outage](metallb-kube-vip-outage.md) and [DNS Degraded](dns-degraded.md).
  - TLS handshake fails with expired certificate → use [Cert-Manager Expiry](cert-manager-expiry.md).

## First 60 seconds

Run these three read-only commands to inspect Traefik replicas, Traefik error logs, and Authentik ForwardAuth health.

1. Check Traefik pods, LoadBalancer Service (`192.168.0.211`), and PDB:

   ```bash
   kubectl -n traefik get pods,svc,pdb -o wide
   ```

   - **Healthy**: 3 `traefik-*` pods `1/1 Running`, `EXTERNAL-IP=192.168.0.211`, PDB `ALLOWED DISRUPTIONS=2`.
   - **Unhealthy**: Fewer than 2 pods Ready, `CrashLoopBackOff`, or `<pending>` `EXTERNAL-IP`.

2. Inspect recent Traefik logs for upstream 502/503/504 errors or TLS/middleware failures:

   ```bash
   kubectl -n traefik logs -l app.kubernetes.io/name=traefik --tail=100
   ```

   - **Healthy**: Clean request handling without sustained `502`/`503`/`504` or `i/o timeout` bursts.
   - **Unhealthy**: Repeated `connection refused`, `context deadline exceeded`, or `forwardAuth` errors pointing to a specific backend or Authentik.

3. Check Authentik ForwardAuth pods (a degraded `authentik-server` impacts every ForwardAuth-protected `IngressRoute`):

   ```bash
   kubectl -n authentik get pods -o wide
   ```

   - **Healthy**: 2 `authentik-server-*`, 1 `authentik-worker-*`, 1 `ak-outpost-ldap-*`, and 2 `authentik-postgres-*` pods all `1/1 Running`.
   - **Unhealthy**: Any `authentik-server` or `authentik-postgres` pod restarting, `0/1`, or `CrashLoopBackOff`.

## Triage

Identify the failing namespace and service from the alert's `exported_service` label (format `<namespace>-<service>-<port>@kubernetes`), then inspect the
target namespace:

```bash
kubectl -n <namespace> get pods,svc,endpoints,ingressroutes -o wide
kubectl -n <namespace> logs <pod-name> --tail=80
```

*(Use the exact `<pod-name>` returned by `get pods` rather than guessing a label selector, because workload labels vary across namespaces such as `media`.)*

### Step 1: Distinguish Authentik ForwardAuth outage from single-backend failure

- **Are multiple Authentik-protected apps returning 502/504 simultaneously, or is `authentik-server` unhealthy?**
  - **YES** → Follow [Authentik SSO & LDAP Outage](authentik-sso-outage.md) and check `authentik-postgres` via
    [CNPG Database Unhealthy](cnpg-database-unhealthy.md).
- **Is only a single `<namespace>/<service>` returning 502/503?**
  - **YES** → Go to **Step 2**.
- **Is `TraefikEntrypointHighLatency` firing with 2xx/504 responses across normal backends?**
  - **YES** → Go to **Step 3**.

### Step 2: Check backend pod health, database dependency, and NetworkPolicy

```bash
kubectl -n <namespace> describe pod <pod-name>
kubectl -n <namespace> get networkpolicy
```

- **Is `endpoints` empty because the backend pod is `OOMKilled` / `CrashLoopBackOff` / waiting on PostgreSQL?**
  - **YES** → If database-backed, check [CNPG Database Unhealthy](cnpg-database-unhealthy.md); otherwise inspect pod logs and go to **Mitigation A**.
- **Is the pod `1/1 Running` with valid Endpoints, yet Traefik logs `i/o timeout` to the pod IP?**
  - **YES** → Check whether a recent `NetworkPolicy` in `<namespace>` dropped ingress from `namespace: traefik` on the target container port; go to
    **Mitigation B**.

### Step 3: Check node saturation and TLS certificate health

```bash
kubectl top nodes
kubectl -n traefik get secret homelab-tls -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -dates
```

- **Is a node hosting Traefik or the backend CPU/I/O-saturated or thermally throttling?**
  - **YES** → Check [Node Temperature High](node-temperature-high.md) and [Longhorn Degraded Volume](longhorn-degraded-volume.md).
- **Is `traefik/homelab-tls` expired or missing?**
  - **YES** → Follow [Cert-Manager Expiry](cert-manager-expiry.md).

## Mitigations

### Mitigation A — Restart a wedged single backend Deployment

- **Blast radius**: Brief restart of only the affected `<namespace>/<deployment>` (no impact on other Traefik routes).
- **Preconditions**: Step 2 confirmed the pod is stuck/deadlocked (not `OOMKilled` from memory pressure and not blocked on an unavailable CNPG database).
- **When NOT to use this**: Do not restart a single-replica stateful pod while its Longhorn PVC is `degraded`/`faulted`, and do not restart backends when
  Authentik ForwardAuth is the real culprit.

⚠️ **Changes state**:

```bash
kubectl -n <namespace> rollout restart deploy/<deployment>
kubectl -n <namespace> rollout status deploy/<deployment> --timeout=120s
```

- **Confirmation**: `kubectl -n <namespace> get pods,endpoints` shows ready endpoints and `https://<app>.jurczak.site` returns HTTP 2xx/3xx.
- **Rollback**: If the new pod fails with the same error after a recent deploy, revert the app change in Git via [Flux Reconciliation Failure](flux-reconciliation-failure.md).

---

### Mitigation B — Revert a broken Traefik `IngressRoute`, `Middleware`, or `NetworkPolicy` via GitOps

- **Blast radius**: Reverts only the offending routing or NetworkPolicy commit on `main`.
- **Preconditions**: `git log -n 5` shows a recent change to Traefik config, `IngressRoute`, `Middleware`, or `<namespace>` `NetworkPolicy` matching the onset
  of 5xx errors.
- **When NOT to use this**: Do not revert unrelated commits; confirm timestamps match the alert start time.

⚠️ **Changes state**:

```bash
git revert <bad-commit-sha>
git push origin main
flux reconcile source git flux-system
# Do NOT pass --with-source on infra-*/apps: they consume ExternalArtifacts.
flux reconcile kustomization <infra-gateway|infra-configs|apps>
```

- **Confirmation**: Traefik logs stop emitting 502/503/504 for `<exported_service>` and `TraefikServiceHigh5xxRate` clears.
- **Rollback**: Fix the configuration on a branch, validate with `./scripts/validate.sh`, and re-apply via PR.

---

### Mitigation C — Rolling restart of Traefik pods (only if Traefik itself is wedged)

- **Blast radius**: Rolling restart across 3 Traefik replicas behind PDB `minAvailable: 1` (brief active-connection resets on the rolling pod only).
- **Preconditions**: Traefik logs show stuck provider watch or stale TLS/routing state while backends and Authentik are confirmed healthy.
- **When NOT to use this**: Do not restart Traefik if only one backend is failing or if MetalLB VIP `192.168.0.211` is unreachable.

⚠️ **Changes state**:

```bash
kubectl -n traefik rollout restart deploy/traefik
kubectl -n traefik rollout status deploy/traefik --timeout=120s
```

- **Confirmation**: `kubectl -n traefik get pods -o wide` shows `3/3` `1/1 Running` and `TraefikEntrypointHighLatency` / `TraefikServiceHigh5xxRate` clear.
- **Rollback**: If Traefik fails readiness after a chart bump, revert the HelmRelease commit in `infrastructure/gateway/traefik/` and reconcile `infra-gateway`.

## Verification

```bash
kubectl -n traefik get pods -o wide
kubectl -n <namespace> get pods -o wide
```

Confirm all 3 Traefik pods and target backend pods are `Running` and `Ready`, `https://<app>.jurczak.site` serves HTTP 2xx/3xx, and both
`TraefikServiceHigh5xxRate` and `TraefikEntrypointHighLatency` clear in Alertmanager.

## Escalation

Escalate / pause deployments if:

- Multiple unrelated apps return 5xx for >10 minutes despite healthy `traefik` and `authentik-server` pods (check `etcd`, CoreDNS, and Longhorn health); OR
- Traefik fails to bind or serve TLS on `192.168.0.211:443`.

## Root cause & follow-up

- Inspect whether a missing `NetworkPolicy` allowance, tight backend readiness probe, or Authentik ForwardAuth timeout caused the 5xx burst, and codify the
  fix in Git.

## Related

- [Authentik SSO & LDAP Outage](authentik-sso-outage.md)
- [MetalLB L2 VIP & kube-vip Outage](metallb-kube-vip-outage.md)
- [Cert-Manager Expiry](cert-manager-expiry.md)
- [CNPG Database Unhealthy](cnpg-database-unhealthy.md)
- [DNS Degraded](dns-degraded.md)
- [Flux Reconciliation Failure](flux-reconciliation-failure.md)
- [Traefik PrometheusRule Alerts](../infrastructure/configs/kube-prometheus-stack/traefik-alerts.yaml)
- [Architecture Overview](../ARCHITECTURE.md)

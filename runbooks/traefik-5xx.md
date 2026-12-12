# Runbook: Traefik High 5xx Rate or Tail Latency

## Alerts

- `TraefikServiceHigh5xxRate`
- `TraefikEntrypointHighLatency`

## Symptom

A backend exposed via Traefik (`192.168.0.211`, `websecure`) is returning HTTP 5xx on >5% of requests for 10m, or overall `websecure` p95 latency exceeds 2s.

## Triage (Read-Only)

Identify the failing backend (`exported_service` label in Prometheus) and inspect Traefik, Authentik ForwardAuth, and the target app pods:

```bash
kubectl -n traefik get pods,svc,pdb -o wide
kubectl -n traefik logs -l app.kubernetes.io/name=traefik --tail=100
kubectl -n authentik get pods -o wide
kubectl -n authentik logs -l app.kubernetes.io/component=server --tail=60
```

Inspect the specific backend namespace reported by `{{ $labels.exported_service }}`:

```bash
kubectl -n <namespace> get pods,svc,endpoints,ingressroutes -o wide
kubectl -n <namespace> logs -l app.kubernetes.io/name=<app> --tail=80
```

## Mitigation

1. **502 / 503 Bad Gateway on a single backend**: Check whether the backend pod is restarting (`OOMKilled`, `CrashLoopBackOff`, or CNPG DB down) or whether a
   namespace `NetworkPolicy` is blocking ingress from `namespace: traefik` on the target container port.
2. **502 / 504 across multiple Authentik-protected apps**: Check `authentik/authentik-server` and `authentik-postgres` health; a slow or unhealthy Authentik
   outpost stalls every ForwardAuth-protected `IngressRoute`.
3. **504 Gateway Timeout / high `websecure` p95 latency**: Check node CPU/I/O saturation (`kubectl top nodes`), Longhorn volume health, and recent large uploads
   or media scans on the backend pod.
4. **Traefik TLS or cert errors**: Confirm `traefik/homelab-tls` is present and valid (see [Cert-Manager Expiry](cert-manager-expiry.md)).

## Verification

```bash
kubectl -n traefik get pods -o wide
kubectl -n <namespace> get pods -o wide
```

Confirm the affected backend returns HTTP 2xx/3xx through `https://<app>.<domain>` and `TraefikServiceHigh5xxRate` / `TraefikEntrypointHighLatency` clear.

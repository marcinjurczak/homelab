# cert-manager: TLS Certificate Expiry or Issuance Failure — Runbook

**Severity**: SEV1 if `CertManagerCertExpiryCritical` (`< 5 days` remaining) or `CertManagerAbsent` (blinds expiry monitoring); SEV2 for
`CertManagerCertExpiringSoon` (`< 14 days`) or `CertManagerCertNotReady`.
**Owner**: Homelab platform operator · **Escalation**: NEVER print full `default/homelab-tls` annotations or `-o yaml` (exposes TLS private key material!).
**Last verified**: 2026-12-20 against k3s cluster `default` (`v1.36.5+k3s1`, commit `660878a`).

## Symptom & detection

The wildcard TLS certificate (`default/homelab-certificate`, secret `default/homelab-tls` reflected to `traefik/homelab-tls`) is approaching expiration
(`Let's Encrypt` renews at 30 days remaining), failing ACME DNS-01 issuance, failing Reflector sync to `traefik`, or the `cert-manager` controller itself is down.

- **Alerts** ([cert-manager-alerts.yaml](../infrastructure/configs/kube-prometheus-stack/cert-manager-alerts.yaml)):
  - `CertManagerCertExpiringSoon` (`warning`, `for: 1h`): certificate expires in `< 14 days`
  - `CertManagerCertExpiryCritical` (`critical`, `for: 30m`): certificate expires in `< 5 days`
  - `CertManagerCertNotReady` (`warning`, `for: 30m`): `certmanager_certificate_ready_status{condition="True"} != 1`
  - `CertManagerAbsent` (`critical`, `for: 10m`): `absent(up{namespace="cert-manager", job="cert-manager"} == 1)` or `0` available `cert-manager` replicas
- **Dashboard / Explore**: Grafana Explore (`certmanager_certificate_expiration_timestamp_seconds`, `certmanager_certificate_ready_status`).
- **What this is NOT**:
  - Certificate is `READY=True` with >30 days remaining, but HTTPS requests return 502/503/504 → use [Traefik High 5xx / Latency](traefik-5xx.md).
  - DNS resolution for `*.jurczak.site` fails before TLS handshake → use [DNS Degraded](dns-degraded.md).

## First 60 seconds

Run these three read-only commands to check certificate readiness, `cert-manager` pod health, and live `traefik/homelab-tls` expiration dates.

1. Inspect all `Certificate`, `CertificateRequest`, `Order`, and `Challenge` objects across namespaces:

   ```bash
   kubectl get certificates,certificaterequests,orders,challenges -A
   ```

   - **Healthy**: `default/homelab-certificate` shows `READY=True`, `SECRET=homelab-tls`, and zero pending/failing `Orders` or `Challenges`.
   - **Unhealthy**: `READY=False` or stuck `Order`/`Challenge` in `pending` or `errored`.

2. Check `cert-manager` controller, webhook, and cainjector pods:

   ```bash
   kubectl -n cert-manager get pods -o wide
   ```

   - **Healthy**: `cert-manager-*` (1), `cert-manager-cainjector-*` (1), and `cert-manager-webhook-*` (2) are all `1/1 Running`.
   - **Unhealthy**: `cert-manager` controller `0/1`, `CrashLoopBackOff`, or missing (`CertManagerAbsent`).

3. Check the live public certificate expiration dates in `traefik/homelab-tls` (reads public `tls.crt` only — zero private key output):

   ```bash
   kubectl -n traefik get secret homelab-tls -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -dates
   ```

   - **Healthy**: `notAfter` is >30 days in the future.
   - **Unhealthy**: `notAfter` is <14 days away (or differs from `default/homelab-tls`, indicating Reflector sync failure).

## Triage

### Step 1: Check `cert-manager` controller and ClusterIssuer health

```bash
kubectl -n cert-manager logs deploy/cert-manager --tail=80
kubectl -n default describe certificate homelab-certificate
kubectl get clusterissuers -o wide
kubectl describe clusterissuer letsencrypt-production
```

- **Is `cert-manager` controller down (`CertManagerAbsent`)?**
  - **YES** → Inspect `kubectl -n cert-manager describe pod -l app.kubernetes.io/instance=cert-manager` and `flux get hr cert-manager -n cert-manager`; go to
    **Mitigation A**.
- **Does `describe certificate` or `describe challenge` show Cloudflare API authentication errors (`401`/`403`, invalid token, or missing `Zone:DNS:Edit`)?**
  - **YES** → Go to **Mitigation B** (rotate Cloudflare DNS-01 token via SOPS).
- **Is `default/homelab-certificate` `READY=True` with a fresh date, but `traefik/homelab-tls` still serves the old certificate?**
  - **YES** → Go to **Step 2** (Reflector sync check).
- **Is an ACME DNS-01 `Challenge` stuck waiting on propagation or stale `_acme-challenge` TXT records?**
  - **YES** → Go to **Mitigation C**.

### Step 2: Safely verify Reflector annotation on `default/homelab-tls`

> **SECURITY WARNING**: NEVER run `kubectl -n default get secret homelab-tls -o yaml` or dump all `.metadata.annotations` — `default/homelab-tls` can contain
> `kubectl.kubernetes.io/last-applied-configuration` with historical TLS key material! Always use the scoped `jsonpath` below.

```bash
kubectl -n default get secret homelab-tls -o jsonpath='{.metadata.annotations.reflector\.v1\.k8s\.emberstack\.com/reflection-allowed}{"\n"}'
kubectl -n reflector logs deploy/reflector --tail=50
```

- **Healthy**: First command prints strictly `true` (zero secret/key fields); Reflector logs `Auto-reflected default/homelab-tls where permitted`.
- **Unhealthy**: Empty output (annotation missing) or Reflector errors → Go to **Mitigation D**.

## Mitigations

### Mitigation A — Recover `cert-manager` controller (`CertManagerAbsent`)

- **Blast radius**: Rolling restart of `cert-manager` controller only (existing TLS secrets remain valid and served by Traefik).
- **Preconditions**: `cert-manager` pod is wedged/unready and `flux get hr cert-manager -n cert-manager` shows no manifest error.
- **When NOT to use this**: Do not restart if the pod is failing because of a broken chart upgrade in Git (revert via
  [Flux Reconciliation Failure](flux-reconciliation-failure.md) instead).

⚠️ **Changes state**:

```bash
kubectl -n cert-manager rollout restart deploy/cert-manager
kubectl -n cert-manager rollout status deploy/cert-manager --timeout=120s
```

- **Confirmation**: `kubectl -n cert-manager get pods -o wide` shows `1/1 Running` and `CertManagerAbsent` clears.
- **Rollback**: If the chart upgrade is broken, revert `infrastructure/controllers/cert-manager/` in Git and reconcile `infra-controllers`.

---

### Mitigation B — Rotate expired Cloudflare DNS-01 API token via SOPS

- **Blast radius**: Updates only `cert-manager`'s Cloudflare DNS-01 credentials; existing serving certs are untouched until renewal completes.
- **Preconditions**: `cert-manager` logs or `describe challenge` confirmed Cloudflare `401`/`403` authentication failure.
- **When NOT to use this**: Do not rotate the token if Cloudflare API is simply experiencing a transient outage or Let's Encrypt rate limit.

⚠️ **Changes state**:

1. Create a scoped Cloudflare API token with `Zone:DNS:Edit` permission for `jurczak.site`.
2. Update `infrastructure/gateway/cert-manager/issuers/cf-token-secret.yaml` encrypted with `sops`, commit, and push.
3. Reconcile Flux:

   ```bash
   flux reconcile source git flux-system
   # Do NOT pass --with-source on infra-gateway: it consumes an ExternalArtifact.
   flux reconcile kustomization infra-gateway
   ```

- **Confirmation**: `kubectl -n default get certificate homelab-certificate` transitions to `READY=True` and `traefik/homelab-tls` shows a renewed `notAfter`.
- **Rollback**: Revert the SOPS secret commit in Git if the new token has incorrect zone scopes.

---

### Mitigation C — Clear a stuck ACME DNS-01 `Challenge` / stale TXT record

- **Blast radius**: Triggers a clean ACME retry for `default/homelab-certificate`; existing `homelab-tls` secret remains active during renewal.
- **Preconditions**: `kubectl describe challenge <name> -n default` shows a permanently failed or stale DNS-01 challenge after fixing DNS/token issues.
- **When NOT to use this**: **NEVER** delete `Challenge`/`Order` in a tight loop during a Let's Encrypt rate-limit error (5 failures/hour per hostname).

⚠️ **Changes state**:

1. Remove any orphaned `_acme-challenge.jurczak.site` TXT records in the Cloudflare dashboard if confirmed stale.
2. Delete the stuck `Order` so `cert-manager` issues a clean retry:

   ```bash
   kubectl -n default delete order <stuck-order-name>
   ```

- **Confirmation**: `kubectl get orders,challenges -A` progresses to `valid` and `default/homelab-certificate` reports `READY=True`.
- **Rollback**: None required; `cert-manager` manages `Order` lifecycles automatically.

---

### Mitigation D — Reconcile Reflector sync to `traefik/homelab-tls`

- **Blast radius**: Restarts only the `reflector` pod to force a fresh secret-mirroring pass; zero traffic interruption.
- **Preconditions**: Step 2 confirmed `default/homelab-tls` has `reflection-allowed: "true"` and a newer `notAfter` than `traefik/homelab-tls`.
- **When NOT to use this**: Do not restart Reflector if `default/homelab-tls` itself is still expired (fix renewal first via **Mitigation B/C**).

⚠️ **Changes state**:

```bash
kubectl -n reflector rollout restart deploy/reflector
kubectl -n reflector rollout status deploy/reflector --timeout=120s
```

- **Confirmation**: Re-run the `openssl x509 -noout -dates` check on `traefik/homelab-tls` and confirm it matches `default/homelab-tls` (>30 days remaining).
- **Rollback**: None required; Reflector is stateless.

## Verification

```bash
kubectl -n default get certificate homelab-certificate
kubectl -n traefik get secret homelab-tls -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -dates
kubectl -n cert-manager get pods -o wide
```

Confirm `READY=True`, `notAfter` is >30 days remaining, `cert-manager` pods are `Running`, and all 4 alerts (`CertManagerCertExpiringSoon`,
`CertManagerCertExpiryCritical`, `CertManagerCertNotReady`, `CertManagerAbsent`) have cleared.

## Escalation

Escalate / pause cluster changes immediately if:

- Certificate expiry is `< 48 hours` away and Let's Encrypt production rate limits block issuance (switch temporarily or inspect staging issuer
  `letsencrypt-staging` to debug without burning production quota); OR
- `cert-manager-webhook` fails admission across the cluster.

## Root cause & follow-up

- Set a calendar reminder or Cloudflare token-expiry policy so DNS-01 tokens are rotated proactively before expiration.
- Keep `CertManagerAbsent` active so controller outages are detected weeks before any certificate approaches expiry.

## Related

- [Traefik High 5xx / Latency](traefik-5xx.md)
- [DNS Degraded](dns-degraded.md)
- [Flux Reconciliation Failure](flux-reconciliation-failure.md)
- [cert-manager PrometheusRule Alerts](../infrastructure/configs/kube-prometheus-stack/cert-manager-alerts.yaml)
- [Architecture Overview](../ARCHITECTURE.md)

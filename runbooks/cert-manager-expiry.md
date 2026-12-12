# Runbook: cert-manager Certificate Expiry or Issuance Failure

## Alerts

- `CertManagerCertExpiringSoon`
- `CertManagerCertNotReady`
- `CertManagerAbsent`

## Symptom

The wildcard TLS certificate (`default/homelab-certificate`) or another cert-manager `Certificate` is expiring within the renewal threshold, failing ACME DNS-01
issuance, or the `cert-manager` controller is down. Reflected TLS secrets (such as `traefik/homelab-tls`) risk serving expired certificates.

## Triage (Read-Only)

```bash
kubectl get certificates,certificaterequests,orders,challenges -A
kubectl -n cert-manager get pods -o wide
kubectl -n cert-manager logs deploy/cert-manager --tail=80
kubectl -n default describe certificate homelab-certificate
kubectl -n traefik get secret homelab-tls -o jsonpath='{.metadata.annotations}{"\n"}'
```

Verify Cloudflare DNS-01 issuer readiness:

```bash
kubectl get clusterissuers -o wide
kubectl describe clusterissuer letsencrypt-production
```

## Mitigation

1. **Cloudflare API token expired or lacks `Zone:DNS:Edit`**: Rotate the token in Cloudflare, update
   `infrastructure/gateway/cert-manager/issuers/cf-token-secret.yaml` via `sops`, commit/push, and reconcile `infra-gateway`.
2. **Stuck ACME challenge**: Inspect `kubectl get challenges -A` and `kubectl describe challenge <name> -n <ns>`. Check for stale `_acme-challenge` TXT records
   in Cloudflare DNS or transient Let's Encrypt rate limits.
3. **Reflector failed to sync `homelab-tls` to `traefik`**: Inspect `kubectl -n reflector logs deploy/reflector --tail=50` and confirm `default/homelab-tls`
   carries the `reflector.v1.k8s.emberstack.com/reflection-allowed: "true"` annotation.
4. **cert-manager controller down**: Check `kubectl -n cert-manager describe pod -l app.kubernetes.io/instance=cert-manager` and `flux get hr cert-manager -n cert-manager`.

## Verification

```bash
kubectl -n default get certificate homelab-certificate
kubectl -n traefik get secret homelab-tls -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -dates
```

Confirm `READY=True` and the certificate `notAfter` date is renewed (>30 days remaining).

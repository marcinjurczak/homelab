# Authentik: SSO, ForwardAuth & LDAP Outpost Outage — Runbook

**Severity**: SEV1 if `AuthentikServerDown` breaks SSO / Traefik ForwardAuth across all protected apps; SEV2 if `AuthentikLDAPOutpostDown` breaks Jellyfin
LDAP logins or `authentik-worker` stalls blueprint sync.
**Owner**: Homelab platform operator · **Escalation**: Do NOT restart/scale Authentik manually for liveness-probe restart loops — tune probes via GitOps only.
**Last verified**: 2026-12-20 against k3s cluster `default` (`v1.36.5+k3s1`, commit `660878a`).

## Symptom & detection

Users cannot sign in to `https://authentik.jurczak.site`, Traefik ForwardAuth-protected apps return HTTP `502`/`504`, `authentik-server` pods enter
liveness-driven restart loops, or Jellyfin LDAP authentication fails because `ak-outpost-ldap` is down or disconnected.

- **Alerts** ([platform-alerts.yaml](../infrastructure/configs/kube-prometheus-stack/platform-alerts.yaml)):
  - `AuthentikServerDown` (`critical`, `for: 5m`): `absent(up{namespace="authentik", job="authentik-server-metrics"} == 1)` or `0` available
    `authentik-server` replicas
  - `AuthentikLDAPOutpostDown` (`warning`, `for: 10m`): `absent(up{namespace="authentik", job="ak-outpost-ldap-metrics"} == 1)` or `0` available
    `ak-outpost-ldap` replicas
- **Dashboard / Explore**: Grafana Explore (`up{namespace="authentik"}`, `kube_pod_container_status_restarts_total{namespace="authentik"}`).
- **What this is NOT**:
  - `authentik-postgres` (`instances: 2`) is unhealthy or down → fix database first via [CNPG Database Unhealthy](cnpg-database-unhealthy.md).
  - Only a single non-Authentik backend app returns 502 while `https://authentik.jurczak.site` works → use [Traefik High 5xx / Latency](traefik-5xx.md).

## First 60 seconds

Run these three read-only commands to inspect all Authentik workloads, PDB, PostgreSQL cluster, and server/LDAP outpost logs.

1. Check all Authentik pods, PDBs, and the 2-instance `authentik-postgres` CNPG cluster:

   ```bash
   kubectl -n authentik get pods,pdb,cluster -o wide
   ```

   - **Healthy**: 2 `authentik-server-*` (`1/1 Running`), 1 `authentik-worker-*` (`1/1 Running`), 1 `ak-outpost-ldap-*` (`1/1 Running`), 2 `authentik-postgres-*`
     (`1/1 Running`), `authentik-postgres` = `Cluster in healthy state`, PDB `authentik-server` `ALLOWED DISRUPTIONS=1`.
   - **Unhealthy**: Server/worker/LDAP pods restarting, `0/1`, or `authentik-postgres` degraded/down.

2. Inspect recent `authentik-server` logs for `/health/live/` 500s, high request latency (`runtime` >3000ms), or DB connection errors:

   ```bash
   kubectl -n authentik logs -l app.kubernetes.io/component=server --tail=60
   ```

   - **Healthy**: `/health/live/` and `/health/ready/` return `status: 200` with `runtime` well under 500ms.
   - **Unhealthy**: `status: 500` on `/health/live/`, `failed to send health live request to server`, or multi-second `runtime` values triggering kubelet TERM.

3. Inspect `ak-outpost-ldap` and `authentik-worker` logs:

   ```bash
   kubectl -n authentik logs -l app.kubernetes.io/name=authentik-outpost-ldap --tail=40
   kubectl -n authentik logs -l app.kubernetes.io/component=worker --tail=40
   ```

   - **Healthy**: `ak-outpost-ldap` logs `Update providers` / `initialized direct binder`; `authentik-worker` logs clean `/-/health/live/` `status: 200`.
   - **Unhealthy**: Repeated outpost API timeouts, invalid token errors, or stuck blueprint apply tracebacks.

## Triage

### Step 1: Rule out `authentik-postgres` database failure first

```bash
kubectl -n authentik get cluster.postgresql.cnpg.io authentik-postgres
kubectl -n authentik get events --sort-by='.lastTimestamp' | tail -n 25
```

- **Is `authentik-postgres` NOT in `Cluster in healthy state`?**
  - **YES** → Fix the database first via [CNPG Database Unhealthy](cnpg-database-unhealthy.md); Authentik cannot serve without PostgreSQL.
- **NO** (`authentik-postgres` is healthy) → Go to **Step 2**.

### Step 2: Classify the Authentik failure mode

```bash
kubectl -n authentik describe deployment authentik-server
kubectl -n authentik describe pod -l app.kubernetes.io/component=server | grep -E 'Name:|State:|Last State:|Reason:|Exit Code:|Warning|Unhealthy'
```

- **Are `authentik-server` pods restarting gracefully (`Exit Code: 0` / `Completed` after `failed liveness probe` or `context deadline exceeded`)?**
  - **YES** → Known liveness-probe vs. internal Unix socket/outpost latency failure mode (`investigations/2026-11-26-authentik-server-latency-restarts.md`).
    **Do NOT restart manually** — go to **Mitigation A** (verify/tune liveness probe via GitOps).
- **Is `ak-outpost-ldap` down or failing Jellyfin LDAP binds while `authentik-server` is healthy?**
  - **YES** → Inspect `kubectl -n authentik get netpol authentik-ldap-outpost-ingress` and `authentik-ldap-bind-secret` (`-o name` only); go to **Mitigation B**.
- **Did a recent Authentik Helm chart upgrade or blueprint ConfigMap change (`authentik-blueprints`) break startup?**
  - **YES** → Check `flux get hr authentik -n authentik` and go to **Mitigation C**.

## Mitigations

### Mitigation A — Fix liveness-induced `authentik-server` restart loop via GitOps

- **Blast radius**: Controlled rolling update of `authentik-server` (2 replicas behind PDB `minAvailable: 1`; zero full SSO outage).
- **Preconditions**: Step 2 confirmed kubelet is terminating healthy servers on liveness probe timeouts (`Exit Code: 0`, not OOM or DB crash).
- **When NOT to use this**: Do not loosen probes to hide an actual `OOMKilled` crash or broken database connection.

⚠️ **Changes state**:

1. Inspect `server.livenessProbe` and `server.startupProbe` in `infrastructure/platform/authentik/release.yaml` (ensure timeout/failure budget comfortably
   exceeds observed internal outpost latency, e.g., `timeoutSeconds: 10`, `failureThreshold: 6`).
2. Commit and push the probe adjustment, then reconcile Flux:

   ```bash
   flux reconcile source git flux-system
   # Do NOT pass --with-source on infra-platform: it consumes an ExternalArtifact.
   flux reconcile kustomization infra-platform
   ```

- **Confirmation**: `kubectl -n authentik get pods -o wide` shows 2/2 `authentik-server` pods `1/1 Running` with zero new restarts over 15 minutes, and
  `AuthentikServerDown` clears.
- **Rollback**: Revert the probe commit in Git and reconcile `infra-platform`.

---

### Mitigation B — Recover wedged `ak-outpost-ldap` (`AuthentikLDAPOutpostDown`)

- **Blast radius**: Brief (~10s) LDAP authentication interruption for Jellyfin only; web SSO/ForwardAuth is unaffected.
- **Preconditions**: `authentik-server` is `2/2 Running` and `ak-outpost-ldap` logs show a stuck WebSocket/API connection to Authentik core (not an invalid
  outpost token or NetworkPolicy drop).
- **When NOT to use this**: Do not restart `ak-outpost-ldap` if `authentik-server` itself is down (recover server first).

⚠️ **Changes state**:

```bash
kubectl -n authentik rollout restart deploy/ak-outpost-ldap
kubectl -n authentik rollout status deploy/ak-outpost-ldap --timeout=120s
```

- **Confirmation**: `kubectl -n authentik logs -l app.kubernetes.io/name=authentik-outpost-ldap --tail=20` logs `Update providers` cleanly and
  `AuthentikLDAPOutpostDown` clears.
- **Rollback**: If the outpost deployment is managed by Authentik's Kubernetes Service Connection and fails token auth, verify the outpost config in the
  Authentik Admin UI (`https://authentik.jurczak.site/if/admin/`) rather than editing the Deployment manually.

---

### Mitigation C — Revert a broken Authentik chart upgrade or blueprint commit via GitOps

- **Blast radius**: Rolls back `infrastructure/platform/authentik/` to the last known-good revision.
- **Preconditions**: `git log -n 5 -- infrastructure/platform/authentik/` shows a recent HelmRelease or `authentik-blueprints` change matching failure onset,
  and no irreversible DB schema migration prevents downgrade (check Authentik release notes before reverting a major version!).
- **When NOT to use this**: Do not revert across a major Authentik database migration without checking PostgreSQL backup/snapshot availability first.

⚠️ **Changes state**:

```bash
git revert <bad-commit-sha>
git push origin main
flux reconcile source git flux-system
# Do NOT pass --with-source on infra-platform: it consumes an ExternalArtifact.
flux reconcile kustomization infra-platform
```

- **Confirmation**: `flux get hr authentik -n authentik` shows `READY=True` and all Authentik pods are `1/1 Running`.
- **Rollback**: Fix the blueprint/values on a branch, verify with `./scripts/validate.sh && ./scripts/validate-helm.sh`, and re-apply via PR.

## Verification

```bash
kubectl -n authentik get pods,pdb,cluster -o wide
```

Confirm 2/2 `authentik-server`, 1/1 `authentik-worker`, 1/1 `ak-outpost-ldap`, and 2/2 `authentik-postgres` pods are `Running` and `Ready`, ForwardAuth login
succeeds on a protected app (e.g. `https://grafana.jurczak.site`), Jellyfin LDAP login works, and `AuthentikServerDown` / `AuthentikLDAPOutpostDown` clear.

## Escalation

Escalate / pause cluster changes immediately if:

- Both `authentik-server` replicas remain down for >10 minutes (all ForwardAuth-protected homelab UIs are blocked — note `kubectl` over LAN `192.168.0.222`
  and SSH remain accessible independently of Authentik); OR
- `authentik-postgres` shows primary/replica corruption.

## Root cause & follow-up

- **2026-11-26 incident** (`investigations/2026-11-26-authentik-server-latency-restarts.md`): Default 3-second liveness probes killed otherwise-healthy
  `authentik-server` pods during internal Unix socket startup and 2–5.6s outpost API calls. Probes were relaxed via GitOps (`k8s-review-018`) to prevent
  self-inflicted restart storms.

## Related

- [CNPG Database Unhealthy](cnpg-database-unhealthy.md)
- [Traefik High 5xx / Latency](traefik-5xx.md)
- [Flux Reconciliation Failure](flux-reconciliation-failure.md)
- [Platform PrometheusRule Alerts](../infrastructure/configs/kube-prometheus-stack/platform-alerts.yaml)
- [Architecture Overview](../ARCHITECTURE.md)

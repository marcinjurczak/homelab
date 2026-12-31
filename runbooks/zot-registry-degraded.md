# Zot OCI Container Registry Degraded — Runbook

**Severity**: SEV2 if `ZotDown` blocks pulls of private `homelab/**` images or CI pushes; SEV3 if only pull-through caching is degraded
(`ansible/roles/k3s_registries` falls back directly to upstream `docker.io`/`ghcr.io`/`quay.io`) or `ZotHigh5xxRate` is isolated.
**Owner**: Homelab platform operator · **Escalation**: NEVER run `kubectl -n zot exec sts/zot -- sh` — the Zot container image is distroless (no shell!).
**Last verified**: 2026-12-31 against k3s cluster `default` (`v1.36.5+k3s1`).

## Symptom & detection

The Zot OCI registry (`zot/sts/zot`, NodePort `30500`, PVC `zot-pvc-zot-0` `40Gi`) is unreachable by Prometheus or returning HTTP 5xx on `> 5%` of requests.
Because k3s `ansible/roles/k3s_registries` (`playbooks/site.yaml --tags registries`) configures direct upstream fallback, public image pulls (`docker.io`,
`ghcr.io`, `quay.io`) continue working while Zot is down, but private images and registry UI/pushes fail.

- **Alerts** ([observability-alerts.yaml](../infrastructure/configs/kube-prometheus-stack/observability-alerts.yaml)):
  - `ZotDown` (`warning`, `for: 10m`): `absent(up{namespace="zot", service="zot"} == 1)`
  - `ZotHigh5xxRate` (`warning`, `for: 10m`): `> 5%` HTTP 5xx responses with `> 0.05 req/s`
- **Dashboard / Explore**: Grafana Explore (`up{namespace="zot"}`, `zot_http_requests_total`, `kubelet_volume_stats_used_bytes{namespace="zot"}`).
- **What this is NOT**:
  - Loki/RustFS/Alloy logging failures → use [Logging Pipeline Degraded](logging-pipeline-degraded.md).
  - Alertmanager/Prometheus/Gatus self-monitoring alerts → use [Observability Self-Monitoring Degraded](observability-self-monitoring-degraded.md).
  - Underlying Longhorn PVC `zot-pvc-zot-0` faulted → use [Longhorn Degraded Volume](longhorn-degraded-volume.md).

## First 60 seconds

Run these three read-only commands to inspect the Zot StatefulSet pod/PVC/Service, Zot application logs, and Longhorn PVC health.

1. Inspect Zot pod, `40Gi` PVC, NodePort `30500` Service, and NetworkPolicy:

   ```bash
   kubectl -n zot get pods,pvc,svc,netpol -o wide
   ```

   - **Healthy**: `zot-0` `1/1 Running`, `zot-pvc-zot-0` `Bound` (`40Gi`), `service/zot` `NodePort 5000:30500/TCP`.
   - **Unhealthy**: `zot-0` in `Pending`, `CrashLoopBackOff`, `OOMKilled`, or `0/1 Running`.

2. Inspect recent Zot JSON logs (Zot is distroless — diagnose via `kubectl logs`, never `exec -- sh`):

   ```bash
   kubectl -n zot logs sts/zot --tail=60
   ```

   - **Healthy**: Clean HTTP 2xx/3xx serving and periodic garbage-collection/sync logs (occasional `skipping missing manifest blob` GC warnings are non-fatal).
   - **Unhealthy**: `no space left on device`, `htpasswd`/auth parse errors, OIDC errors against Authentik, or upstream sync failures causing HTTP 500/502.

3. Check Longhorn volume health for `zot-pvc-zot-0`:

   ```bash
   ZOT_VOL=$(kubectl -n zot get pvc zot-pvc-zot-0 -o jsonpath='{.spec.volumeName}')
   kubectl -n longhorn-system get volume.longhorn.io "$ZOT_VOL"
   ```

   - **Healthy**: `STATE=attached` and `ROBUSTNESS=healthy`.
   - **Unhealthy**: `ROBUSTNESS=faulted` or `STATE=detached` while `zot-0` is `Pending`.

## Triage

### Step 1: Isolate storage, auth, network, or crash-loop root cause

```bash
kubectl -n zot describe pod zot-0
kubectl -n zot get secret zot-htpasswd-secret -o name
```

- **Is `zot-0` stuck `Pending` or logging `no space left on device` (`zot-pvc-zot-0` `40Gi` full)?**
  - **YES** → If Longhorn volume is faulted, follow [Longhorn Degraded Volume](longhorn-degraded-volume.md); if PVC is full, go to **Mitigation B** (expand PVC
    or tighten GC retention in Git).
- **Are Zot logs showing HTTP 5xx during UI login (`oidc`) or `zot-htpasswd-secret` errors?**
  - **YES** → Check Authentik pod health (`kubectl -n authentik get pods -o wide`) and confirm `zot-htpasswd-secret` exists; if Zot config or secret changed
    recently, revert via GitOps (**Mitigation C**).
- **Is `zot-0` `1/1 Running`, yet `ZotDown` fires because Prometheus cannot scrape `zot/zot:5000`?**
  - **YES** → Inspect `kubectl -n zot describe netpol zot-allow-pull-clients` and confirm namespace `monitoring` is allowed to scrape `/metrics`; fix via
    [Observability Self-Monitoring Degraded](observability-self-monitoring-degraded.md) **Mitigation B**.
- **Is `zot-0` wedged after a transient node/storage blip while `zot-pvc-zot-0` is healthy?**
  - **YES** → Go to **Mitigation A**.

## Mitigations

### Mitigation A — Restart wedged `zot-0` StatefulSet pod

- **Blast radius**: ~15–30s Zot registry interruption (single replica `zot-0`); public image pulls fall back to upstream registries via `ansible/roles/k3s_registries`.
- **Preconditions**: `zot-pvc-zot-0` Longhorn volume is `healthy` and `zot-0` logs show a transient hang rather than config error or full disk.
- **When NOT to use this**: Do not restart `zot-0` if its Longhorn volume is `faulted` (follow [Longhorn Degraded Volume](longhorn-degraded-volume.md) first) or
  if `zot-0` is crashing on invalid `config.json` (use **Mitigation C**).

⚠️ **Changes state**:

```bash
kubectl -n zot rollout restart sts/zot
kubectl -n zot rollout status sts/zot --timeout=120s
```

- **Confirmation**: `kubectl -n zot get pods -o wide` shows `zot-0` `1/1 Running`, `kubectl -n zot logs sts/zot --tail=20` shows clean startup, and `ZotDown` /
  `ZotHigh5xxRate` clear.
- **Rollback**: If `zot-0` fails readiness after a chart/image upgrade, revert `infrastructure/platform/zot/` in Git and reconcile `infra-platform`.

---

### Mitigation B — Expand `zot-pvc-zot-0` or tighten GC retention when registry storage fills

- **Blast radius**: Tightening GC/retention in Git causes a brief `zot-0` restart (~15–30s); expanding `zot-pvc-zot-0` on Longhorn `v1` requires a ~30s
  offline detach window. Public image pulls fall back to upstream registries via `ansible/roles/k3s_registries`; zero loss of cached or private images.
- **Preconditions**: Prometheus `kubelet_volume_stats_used_bytes{namespace="zot"}` or Zot logs confirm `zot-pvc-zot-0` (`40Gi`) is near 100% full, a recent
  Longhorn snapshot exists for `zot-pvc-zot-0`, and `rpi5-1..3` Longhorn storage nodes have free capacity (if expanding).
- **When NOT to use this**: Do not expand the PVC if `rpi5-*` Longhorn storage nodes are already alerting `LonghornNodeStorageHigh` (>85% full).
- **Important Kubernetes & Longhorn constraints**:
  - `StatefulSet.spec.volumeClaimTemplates` is **immutable**—changing `pvc.storage` in `infrastructure/platform/zot/release.yaml` without orphan-deleting `sts/zot`
    causes Flux `HelmRelease/zot` upgrade to fail with `Forbidden: updates to statefulset spec...`.
  - Longhorn `v1` data engine requires **offline volume expansion** (the volume must be detached while resizing the block device; ext4 grows automatically on mount).

⚠️ **Changes state**:

- **Tighten GC / retention only** (no PVC resize):
  1. Update `gcInterval`, `retention.delay`, or `keepTags` (`pulledWithin` / `mostRecentlyPulledCount`) in `infrastructure/platform/zot/release.yaml`, commit,
     and push.
  2. Reconcile Flux:

     ```bash
     flux reconcile source git flux-system
     # Do NOT pass --with-source on infra-platform: it consumes an ExternalArtifact.
     flux reconcile kustomization infra-platform
     ```

- **Expand `zot-pvc-zot-0`** (replace `<NEW_SIZE>`, e.g. `60Gi`):
  1. Update `pvc.storage: <NEW_SIZE>` in `infrastructure/platform/zot/release.yaml` in Git, commit, and merge/push.
  2. Suspend Flux, detach the volume, expand the PVC, and wait for Longhorn to finish block resize (`FileSystemResizePending`):

     ```bash
     flux suspend helmrelease zot -n zot
     kubectl -n zot scale sts zot --replicas=0
     kubectl -n zot wait --for=delete pod/zot-0 --timeout=60s
     kubectl -n zot patch pvc zot-pvc-zot-0 -p '{"spec":{"resources":{"requests":{"storage":"<NEW_SIZE>"}}}}'
     kubectl -n zot get pvc zot-pvc-zot-0 -w
     ```

  3. Orphan-delete `sts/zot` (`persistentVolumeClaimRetentionPolicy: Retain` + `reclaimPolicy: Retain` preserve `zot-pvc-zot-0`) and resume Flux so Helm recreates
     the StatefulSet with the new template and mounts the resized volume (completing online ext4 expansion):

     ```bash
     kubectl -n zot delete sts zot --cascade=orphan
     flux resume helmrelease zot -n zot
     flux reconcile source git flux-system
     # Do NOT pass --with-source on infra-platform: it consumes an ExternalArtifact.
     flux reconcile kustomization infra-platform
     flux reconcile helmrelease zot -n zot
     ```

- **Confirmation**: `kubectl -n zot get pvc,pod,sts,hr -o wide` shows `zot-pvc-zot-0` at `<NEW_SIZE>`, `zot-0` `1/1 Running`, `HelmRelease/zot` `Ready=True`, and
  `ZotHigh5xxRate` clears.
- **Rollback**: Revert GC config commits in Git (note: Kubernetes/Longhorn PVCs cannot be shrunk in-place once expanded; restore from the Longhorn snapshot or
  recreate the PVC if rollback of size is required).

---

### Mitigation C — Revert broken Zot config or chart bump via GitOps

- **Blast radius**: Reverts `infrastructure/platform/zot/` to the last known-good revision.
- **Preconditions**: `git log -n 5 -- infrastructure/platform/zot/` shows a recent change matching the onset of `CrashLoopBackOff` or `ZotHigh5xxRate`.
- **When NOT to use this**: Do not revert if the failure is external (Authentik OIDC outage or Longhorn storage fault).

⚠️ **Changes state**:

```bash
git revert <bad-commit-sha>
git push origin main
flux reconcile source git flux-system
# Do NOT pass --with-source on infra-platform: it consumes an ExternalArtifact.
flux reconcile kustomization infra-platform
```

- **Confirmation**: `zot-0` returns `1/1 Running` and `ZotDown` / `ZotHigh5xxRate` clear.
- **Rollback**: Fix the configuration on a feature branch, run `./scripts/validate.sh && ./scripts/validate-helm.sh`, and re-apply via PR.

## Verification

```bash
kubectl -n zot get pods,pvc,svc -o wide
kubectl -n zot logs sts/zot --tail=20
```

Confirm `zot-0` is `1/1 Running`, `zot-pvc-zot-0` is `Bound` and `healthy`, `https://zot.jurczak.site` loads cleanly (with Authentik OIDC), and both `ZotDown`
and `ZotHigh5xxRate` have cleared in Alertmanager.

## Escalation

Escalate / pause CI image builds if:

- `zot-pvc-zot-0` reports filesystem/I/O corruption on Longhorn; OR
- `ZotDown` persists >30 minutes and blocks deployments requiring private images.

## Root cause & follow-up

- Zot uses a distroless image (`no shell`), so all runtime inspection relies on structured JSON logs, Prometheus `/metrics`, and Longhorn volume metadata.
- Pull-through cache fallback in `ansible/roles/k3s_registries` (`playbooks/site.yaml --tags registries`) protects cluster workload scheduling during brief Zot
  maintenance or outages.

## Related

- [Logging Pipeline Degraded](logging-pipeline-degraded.md)
- [Observability Self-Monitoring Degraded](observability-self-monitoring-degraded.md)
- [Longhorn Degraded Volume](longhorn-degraded-volume.md)
- [Flux Reconciliation Failure](flux-reconciliation-failure.md)
- [Observability PrometheusRule Alerts](../infrastructure/configs/kube-prometheus-stack/observability-alerts.yaml)
- [Architecture Overview](../ARCHITECTURE.md)

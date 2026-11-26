# Runbook: Flux Reconciliation Failure

## Alerts

- `FluxReconciliationFailure`
- `FluxReconciliationStuck`
- `FluxResourceSuspended`
- `FluxControllerReconcileErrors`
- `FluxInstanceNotReady`
- `FluxControllerDown`

## Symptom

One or more Flux `Kustomization`, `HelmRelease`, `GitRepository`, or `FluxInstance` objects failed to reconcile, are stuck in `Unknown`, or a controller in
`flux-system` has zero available replicas.

## Triage (Read-Only)

```bash
flux get all -A
kubectl -n flux-system get pods -o wide
kubectl -n flux-system get events --sort-by='.lastTimestamp' | tail -n 30
flux logs --level=error --since=30m
```

Check the specific failing resource:

```bash
kubectl -n <namespace> describe kustomization <name>
kubectl -n <namespace> describe helmrelease <name>
```

## Mitigation

1. **Transient source/network failure**: Force a fresh reconciliation:

   ```bash
   flux reconcile source git flux-system
   flux reconcile kustomization <name> --with-source
   ```

2. **HelmRelease stuck in `RetryOnFailure` / `Unknown`**: Inspect the Helm release status and pod events in the target namespace before forcing reconciliation:

   ```bash
   helm -n <namespace> status <release>
   kubectl -n <namespace> get pods,events
   ```

3. **Accidental suspension**: Resume only after confirming no maintenance is in progress:

   ```bash
   flux resume kustomization <name>
   ```

4. **Bad commit on `main`**: Revert the offending commit in Git rather than editing live cluster objects directly.

## Verification

```bash
flux get kustomizations -A
flux get helmreleases -A
```

Confirm all expected resources report `READY=True` and the alert clears in Alertmanager.

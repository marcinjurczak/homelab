# Runbook: Node Temperature High

## Alerts

- `NodeTemperatureHigh` (`node_hwmon_temp_celsius > 80` for 15 minutes)

## Symptom

A hardware thermal sensor on a `minipc-*` or `rpi*` node has exceeded 80°C for at least 15 minutes, risking CPU thermal throttling or hardware shutdown.

## Triage (Read-Only)

```bash
kubectl top nodes
kubectl top pods -A --sort-by=cpu | head -n 20
kubectl get pods -A --field-selector spec.nodeName=<node> -o wide
```

Inspect live sensor readings and fan/throttling status on the node over SSH:

```bash
ssh <node> "sensors || cat /sys/class/thermal/thermal_zone*/temp"
```

## Mitigation

1. **Runaway workload on the node**: Identify the top CPU consumer (for example, media transcoding, Immich ML, or a stuck CI runner pod) and inspect its logs
   before restarting or scaling it down.
2. **Physical airflow / cooling**: Check dust filters, fan operation, and ambient room temperature around the affected MiniPC or Raspberry Pi.
3. **Emergency drain**: If temperature continues rising toward 90°C, cordon and drain non-critical workloads off the node:

   ```bash
   kubectl cordon <node>
   kubectl drain <node> --ignore-daemonsets --delete-emptydir-data
   ```

   Remember to uncordon once thermals normalize:

   ```bash
   kubectl uncordon <node>
   ```

## Verification

Confirm `node_hwmon_temp_celsius` drops below 75°C in Grafana and `NodeTemperatureHigh` resolves.

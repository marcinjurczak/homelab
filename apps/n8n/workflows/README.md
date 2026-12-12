# Alertmanager -> n8n -> Ephemeral Google Colab Ollama Triage

> **Status: Disabled / Reference Only.** Both workflows are currently unpublished on `n8n-main` startup and the Alertmanager `n8n-investigator` route is muted
> (`n8n` itself remains deployed). Keep this document and the JSON files as reference templates if re-enabling later.

Automated, context-aware, credit-safe incident investigation pipeline using your **200 monthly Google Colab Compute Units** (Google AI Pro) on demand.

## Architecture Overview

```mermaid
flowchart LR
    AM["Alertmanager (critical/warning firing)"] -->|"POST /webhook/alertmanager-triage"| N8N["n8n Filter, 6h Dedup & Budget Guard"]
    N8N -->|"Read-only PromQL (Alerts, Pod/Node & Flux Health)"| PROM["Prometheus :9090"]
    N8N -->|"Read-only LogQL (Pod/Node Logs + K8s Events)"| LOKI["Loki :3100"]
    N8N -->|"ARCHITECTURE.md, Manifest, Runbook, Commits"| GH_CTX["GitHub Repo Context"]
    N8N -->|"Budget OK"| LOOP["Quota-Safe GPU Wait Loop (up to 35-45m, 8 attempts)"]
    LOOP -->|"Attempts 1-8: L4 -> T4 -> L4 -> A100 -> L4/T4"| GPU["Colab MCP: create_runtime"]
    GPU -->|"Busy (2-7m) / 429 Quota (8m+)"| WAIT["Wait Node -> Recheck Alert Still Firing"] --> LOOP
    GPU -->|"Ready"| EXEC["create_session -> execute_code (127.0.0.1 Ollama) -> delete_runtime"]
    GPU -->|"OAuth Error / 45m Cap Exhausted"| FALLBACK["Structured Telemetry Fallback"]
    N8N -->|"Budget Cap Exceeded"| FALLBACK
    EXEC --> OUT["4-Channel Delivery"]
    FALLBACK --> OUT
    OUT --> GH["GitHub Issue"]
    OUT --> DC["Discord Webhook"]
    OUT --> GT["Gotify Push"]
    OUT --> OB["Obsidian Markdown (/home/node/.n8n-files/obsidian-runbooks)"]
    CRON["n8n 5m Cron: Colab Runtime Reaper"] -->|"Deletes homelab-triage-* > 15m & Alerts on OAuth/Delete Errors"| MCP["Colab MCP: list_runtimes / delete_runtime"]
```

### Files in This Directory

| File | Purpose |
| --- | --- |
| `alertmanager-colab-triage.json` | Main n8n workflow (dedup, deep Prom/Loki/K8s-events + GitOps context, 45m GPU wait loop, teardown, 4-channel delivery) |
| `colab-runtime-reaper.json` | 5-minute watchdog cron reaping orphaned `homelab-triage-*` runtimes > 15m and alerting on OAuth/delete errors |
| `colab_triage_runner.py` | Reference Python script embedded verbatim into `alertmanager-colab-triage.json` and run via Colab MCP `execute_code` |

### Key Capabilities

- **Homelab-aware triage context**: Before invoking Ollama, n8n fetches live cluster signals (firing alerts, container waiting/terminated reasons such as
  `OOMKilled`/`CrashLoopBackOff`, memory/PVC/node pressure, unhealthy Flux resources, pod- or node-scoped Loki logs, and Kubernetes cluster events from Alloy)
  plus live GitOps context from `marcinjurczak/homelab` (`ARCHITECTURE.md`, the mapped component `release.yaml`/`deployment.yaml`, the matching runbook from
  `runbooks/`, and the last 8 Git commits).
- **Secret redaction**: Logs and annotations are scrubbed for Bearer tokens, auth headers, passwords, JWTs, and URL credentials before leaving the cluster;
  fallback GitHub Issues omit raw log dumps.
- **Timeout-safe, quota-friendly GPU acquisition (35–45m)**: Makes at most **one** `create_runtime` request per wait cycle (8 attempts, ~35m nominal wait,
  hard-capped at 45m so executions always finish well before `EXECUTIONS_TIMEOUT_MAX=7200`). Starts on **L4** (`qwen3-coder:30b`) and unlocks **T4**
  (`qwen3:8b`, `think=False` with bounded `num_predict`) on attempt 2 so L4/A100 scarcity doesn't stall triage for 20+ minutes. After every wait,
  n8n re-queries Prometheus and
  aborts cleanly if the alert already resolved (bypassed for synthetic dry-run tests). HTTP `429` (`Create Runtime requests` quota) triggers a >=8m cooldown,
  while genuine `401`/`403` OAuth errors fail fast. Each attempt stamps a fresh `runtimeId` so the 15-minute reaper never kills a runtime acquired after waiting.
- **CU-safe accounting**: Daily (`10`) and monthly (`150`) caps only increment once a Colab GPU actually provisions.

---

## Step 1: Google Cloud & Colab OAuth 2.0 Setup

1. Open [Google Cloud Console](https://console.cloud.google.com/) using the **same Google account** that holds your Google AI Pro subscription.
2. Create or select a project (e.g. `homelab-colab-triage`).
3. Navigate to **APIs & Services -> Library**, search for **Colaboratory API** (`colaboratory.googleapis.com`), and click **Enable**.
4. Configure the OAuth Consent Screen (**APIs & Services -> OAuth consent screen**, which opens **Google Auth Platform**):
   - If prompted with **Get started**:
     - **App name**: `homelab-colab-triage` (any descriptive name)
     - **User support email**: your Google AI Pro email
     - **Audience**: select **External**
     - **Contact Information**: your email -> click **Finish** / **Create**
   - In the left menu under **Google Auth Platform**:
     - Open **Audience** -> under **Test users**, click **+ Add users**, add your Google AI Pro email, and save.
     - Open **Data Access** -> click **Add or remove scopes**, scroll to **Manually add scopes**, paste
       `https://www.googleapis.com/auth/colaboratory`, click **Add to table**, then **Update** and **Save**.
   - > **Important note on Testing mode:** Google expires OAuth refresh tokens after **7 days** for apps in Testing mode. To avoid weekly re-auth,
     > under **Audience** click **Publish app** (leave verification unsubmitted for personal use up to 100 users). The `Colab Runtime Reaper`
     > will also push a Gotify alert (rate-limited every 6h) if `list_runtimes` starts failing with an auth error.
5. Create the OAuth 2.0 Web Client:
   - Go to **APIs & Services -> Credentials** (in the left sidebar).
   - Click **+ Create credentials** at the top -> choose **OAuth client ID**.
   - On the **Create OAuth client ID** page:
     - **Application type**: select **Web application** from the dropdown.
     - **Name**: `n8n-colab-triage`
     - **Use this client for an AI-powered agent**: **check this box** (required by Google's hosted MCP endpoints such as `colaboratory.googleapis.com/mcp`).
     - Under **Authorized redirect URIs**, click **+ Add URI** and enter:
       `https://n8n.<CLUSTER_DOMAIN>/rest/oauth2-credential/callback`
     - Click **Create**.
6. In the confirmation dialog, copy the **Client ID** and **Client secret** (or click **Download JSON** and keep it outside Git).

---

## Step 2: Fully IaC Credentials & GitOps Workflow Sync

Both JSON workflows and **all 5 credentials** are automatically synced and published on `n8n-main` pod startup via `apps/n8n/kustomization.yaml`
(`configMapGenerator` hashed by `kustomizeconfig.yaml`) and `apps/n8n/release.yaml` (which dynamically resolves the personal `projectId` from PostgreSQL
and creates `/home/node/.n8n-files/obsidian-runbooks`).

Populate your secrets once via SOPS (any key left as `REPLACE_ME` is safely skipped so existing live credentials are never overwritten):

```bash
sops apps/n8n/n8n-triage-credentials-secret.yaml
```

| Secret Key | Target n8n Credential | Notes |
| --- | --- | --- |
| `alertmanager-bearer-token` | `Alertmanager Webhook Bearer` (`eoNw1YngbA5Q4CES`) | Raw token or `Bearer <token>` (matching `alertmanager-n8n-webhook-secret`) |
| `github-issues-token` | `GitHub Issues Bearer` (`H9FcoSc4AHNTrbSN`) | GitHub PAT with `Issues: Read and write` + `Contents: Read-only` (raw token or `Bearer <token>`) |
| `gotify-app-token` | `Gotify App Token` (`qpTTF1hQq78Ydrhj`) | Gotify application token (`X-Gotify-Key`) |
| `colab-client-id` / `colab-client-secret` | `Google Colab OAuth2` (`9YxF0xrOTj9LlxnO`) | From Step 1; only created if missing so restarts never wipe an active OAuth token |
| `colab-refresh-token` *(optional)* | `Google Colab OAuth2` (`9YxF0xrOTj9LlxnO`) | Optional for zero-click DR (leave `REPLACE_ME` to keep interactive OAuth sign-in) |

Discord (`Homelab Discord Webhook`, `discordWebhookHomelab1`) is synced separately from `apps/n8n/n8n-discord-secret.yaml`.

*(Optional)* Enable `Obsidian Webhook (Optional)` in the n8n UI after attaching a Bearer Auth credential and setting `<OBSIDIAN_REST_HOST>`; otherwise
markdown files are saved automatically to `/home/node/.n8n-files/obsidian-runbooks/` on the `n8n-data` PVC.

---

## Step 3: Synthetic Dry-Run Test

Send a synthetic `firing` webhook directly to n8n to test telemetry collection, live GitOps context fetch, Colab provisioning, Ollama execution, teardown,
and all 4 output channels:

```bash
curl -fsS -X POST "https://n8n.<CLUSTER_DOMAIN>/webhook/alertmanager-triage" \
  -H "Authorization: Bearer <ALERTMANAGER_N8N_WEBHOOK_TOKEN>" \
  -H "Content-Type: application/json" \
  -d '{
    "version": "4",
    "status": "firing",
    "commonLabels": {
      "alertname": "KubePodCrashLooping",
      "namespace": "media",
      "severity": "warning"
    },
    "commonAnnotations": {
      "summary": "Synthetic dry-run test for Colab Ollama triage pipeline"
    },
    "alerts": [
      {
        "status": "firing",
        "labels": {
          "alertname": "KubePodCrashLooping",
          "namespace": "media",
          "pod": "sonarr-synthetic-test",
          "severity": "warning"
        },
        "annotations": {
          "summary": "Synthetic dry-run test: pod sonarr-synthetic-test is crash-looping",
          "description": "Synthetic test alert to validate n8n -> Colab Ollama triage."
        },
        "startsAt": "2026-12-01T09:00:00Z"
      }
    ]
  }'
```

*(Internal cluster URL for Alertmanager: `http://n8n-main.n8n.svc.cluster.local:5678/webhook/alertmanager-triage`.)*

---

## Step 4: Alertmanager Receiver (GitOps + SOPS)

Alertmanager is wired in `infrastructure/observability/kube-prometheus-stack/release.yaml` (with `alertmanager-n8n-secret.yaml`) to send firing `critical`
and `warning` alerts to `n8n-investigator` in parallel with Discord (`continue: true`, `repeat_interval: 6h`, `send_resolved: false`).

---

## Step 5: End-to-End Verification Checklist

- [ ] **NetworkPolicies reconciled**: confirm `monitoring-ingress-isolation` (`monitoring`) and `logging-ingress-isolation` (`logging`) include `n8n`.
- [ ] **Context & root-cause quality**: Confirm the generated GitHub Issue cites actual Prometheus health signals, K8s events, recent Git commits, and the
  mapped manifest path (e.g. `apps/media/sonarr/deployment.yaml`).
- [ ] **Cold-start & runtime timings**: Check the `Mode` / `GPU Wait` / `Timings (s)` banner in the generated GitHub Issue (target ~90–240s on A100/L4).
- [ ] **CU consumption check**: Note your Colab Compute Units balance at `https://colab.research.google.com/` before and after 1 synthetic run.
- [ ] **Zero orphaned runtimes**: Confirm `Runtime Teardown: deleted` in the issue banner and verify zero `homelab-triage-*` runtimes remain.
- [ ] **Reaper cron test**: Verify `Colab Runtime Reaper (15m TTL Watchdog)` executes every 5 minutes without errors (and alerts Gotify if OAuth expires or
  deletion fails).

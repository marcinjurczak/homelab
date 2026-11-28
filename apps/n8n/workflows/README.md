# Alertmanager -> n8n -> Ephemeral Google Colab Ollama Triage

Automated, credit-safe incident investigation pipeline using your **200 monthly Google Colab Compute Units** (Google AI Pro) on demand.

## Architecture Overview

```mermaid
flowchart LR
    AM["Alertmanager (critical/warning firing)"] -->|"POST /webhook/alertmanager-triage"| N8N["n8n Filter, 6h Dedup & Budget Guard"]
    N8N -->|"Read-only PromQL"| PROM["Prometheus :9090"]
    N8N -->|"Read-only LogQL"| LOKI["Loki :3100"]
    N8N -->|"Budget OK"| A100["Colab MCP: create_runtime (A100, qwen3-coder:30b)"]
    A100 -->|"FAILED_PRECONDITION / Error"| L4["Colab MCP: create_runtime (L4, qwen3-coder:30b)"]
    L4 -->|"FAILED_PRECONDITION / Error"| T4["Colab MCP: create_runtime (T4, qwen3:8b)"]
    A100 -->|"Ready"| EXEC["create_session -> execute_code (127.0.0.1 Ollama) -> delete_runtime"]
    L4 -->|"Ready"| EXEC
    T4 -->|"Ready"| EXEC
    T4 -->|"Unavailable"| FALLBACK["Raw Telemetry Fallback"]
    N8N -->|"Budget Cap Exceeded"| FALLBACK
    EXEC --> OUT["4-Channel Delivery"]
    FALLBACK --> OUT
    OUT --> GH["GitHub Issue"]
    OUT --> DC["Discord Webhook"]
    OUT --> GT["Gotify Push"]
    OUT --> OB["Obsidian Markdown (/home/node/.n8n-files/obsidian-runbooks)"]
    CRON["n8n 15m Cron: Colab Runtime Reaper"] -->|"Deletes homelab-triage-* > 15m"| MCP["Colab MCP: list_runtimes / delete_runtime"]
```

### Files in This Directory

| File | Purpose |
| --- | --- |
| `alertmanager-colab-triage.json` | Main n8n workflow (webhook, dedup/budget guard, Prom/Loki fetch, A100->L4->T4->raw fallback, guaranteed teardown, 4-channel delivery) |
| `colab-runtime-reaper.json` | 15-minute watchdog cron that deletes any orphaned `homelab-triage-*` Colab runtimes older than 15 minutes |
| `colab_triage_runner.py` | Reference Python script matching the payload executed inside Colab via MCP `execute_code` |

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
     > under **Audience** click **Publish app** (leave verification unsubmitted for personal use up to 100 users) or check the `Colab Runtime Reaper`
     > execution log weekly.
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

## Step 2: Import & Configure the n8n Workflows

1. Open `https://n8n.<CLUSTER_DOMAIN>`, go to **Overview** (or **Personal**) in the left sidebar -> open the **Credentials** tab -> click
   **Create credential** (or click the top-left **`+`** button -> **Credential**), and create these 4 credentials:
   - **Google OAuth2 API** (name it `Google Colab OAuth2`):
     - Grant Type: `Authorization Code`
     - Authorization URL: `https://accounts.google.com/o/oauth2/v2/auth`
     - Access Token URL: `https://oauth2.googleapis.com/token`
     - Client ID & Client Secret: paste from Step 1
     - Scope: `https://www.googleapis.com/auth/colaboratory`
     - Auth URI Query Parameters: `access_type=offline&prompt=consent`
     - Click **Sign in with Google** and approve access.
   - **Header Auth** (name it `Alertmanager Webhook Bearer`):
     - Name: `Authorization`
     - Value: `Bearer <ALERTMANAGER_N8N_WEBHOOK_TOKEN>` (generate with `openssl rand -hex 32`)
   - **Header Auth** (name it `GitHub Issues Bearer`):
     - Name: `Authorization`
     - Value: `Bearer <GITHUB_PAT_WITH_ISSUES_WRITE>`
   - **Header Auth** (name it `Gotify App Token`):
     - Name: `X-Gotify-Key`
     - Value: `<GOTIFY_APP_TOKEN>` (create an application in Gotify named `Alert Triage`)
2. Import both JSON workflows (pushing to Git does **not** auto-import workflows into n8n's database):
   - Click **Create workflow** -> open the **`...`** menu in the top-right corner of the editor -> **Import from File...**
   - Import `apps/n8n/workflows/alertmanager-colab-triage.json` and save.
   - Repeat for `apps/n8n/workflows/colab-runtime-reaper.json` and save.
3. Replace placeholders in `alertmanager-colab-triage.json` inside the n8n UI:
   - `Fetch Existing Runbooks Index` & `Create GitHub Issue`: replace `<GITHUB_OWNER>/<GITHUB_REPO>` with your repository slug.
   - `Notify Discord`: replace `<DISCORD_WEBHOOK_URL>` with your Discord webhook URL.
   - Re-bind the 4 credential dropdowns on the corresponding HTTP/Webhook nodes in both workflows.
   - *(Optional)* Enable `Obsidian Webhook (Optional)` if you expose Obsidian Local REST API over Tailscale; otherwise markdown files are saved
     automatically to `/home/node/.n8n-files/obsidian-runbooks/` on the `n8n-data` PVC.
4. Ensure `/home/node/.n8n-files/obsidian-runbooks` exists inside the n8n pod (one-time check) and **Publish / Activate** both workflows:

```bash
kubectl -n n8n exec deploy/n8n-main -- mkdir -p /home/node/.n8n-files/obsidian-runbooks
```

---

## Step 3: Synthetic Dry-Run Test (Before Wiring Alertmanager)

Before touching Alertmanager's config, send a synthetic `firing` webhook directly to n8n to test telemetry collection, Colab L4 provisioning,
Ollama execution, teardown, and all 4 output channels:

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
          "pod": "synthetic-test-pod",
          "severity": "warning"
        },
        "annotations": {
          "summary": "Synthetic dry-run test: pod synthetic-test-pod is crash-looping",
          "description": "Synthetic test alert to validate n8n -> Colab Ollama triage."
        },
        "startsAt": "2026-11-27T15:00:00Z"
      }
    ]
  }'
```

*(Internal cluster URL for Alertmanager: `http://n8n-main.n8n.svc.cluster.local:5678/webhook/alertmanager-triage`.)*

---

## Step 4: Activate Alertmanager Receiver (GitOps + SOPS)

Once the synthetic dry-run succeeds cleanly, wire Alertmanager to send firing `critical` (and optionally `warning`) alerts to n8n in parallel
with Discord (`continue: true`).

1. Create and SOPS-encrypt `infrastructure/observability/kube-prometheus-stack/alertmanager-n8n-secret.yaml`:

   ```bash
   cat <<'EOF' > infrastructure/observability/kube-prometheus-stack/alertmanager-n8n-secret.yaml
   apiVersion: v1
   kind: Secret
   metadata:
     name: alertmanager-n8n-webhook-secret
     namespace: monitoring
   type: Opaque
   stringData:
     token: "<ALERTMANAGER_N8N_WEBHOOK_TOKEN>"
   EOF

   sops --encrypt --in-place infrastructure/observability/kube-prometheus-stack/alertmanager-n8n-secret.yaml
   ```

2. Add `- alertmanager-n8n-secret.yaml` to `infrastructure/observability/kube-prometheus-stack/kustomization.yaml`.
3. Update `infrastructure/observability/kube-prometheus-stack/release.yaml`:
   - Mount `alertmanager-n8n-webhook-secret` under `alertmanager.alertmanagerSpec.secrets`.
   - Add `n8n-investigator` under `alertmanager.config.receivers`:

     ```yaml
               - name: n8n-investigator
                 webhook_configs:
                   - url: http://n8n-main.n8n.svc.cluster.local:5678/webhook/alertmanager-triage
                     send_resolved: false
                     http_config:
                       authorization:
                         type: Bearer
                         credentials_file: /etc/alertmanager/secrets/alertmanager-n8n-webhook-secret/token
     ```

   - Add a `continue: true` route right before `discord-receiver` under `alertmanager.config.route.routes`:

     ```yaml
                 - receiver: n8n-investigator
                   matchers:
                     - severity =~ "critical|warning"
                   group_wait: 30s
                   repeat_interval: 6h
                   continue: true
     ```

---

## Step 5: End-to-End Verification Checklist

- [ ] **NetworkPolicies reconciled**: confirm `monitoring-ingress-isolation` (`monitoring`) and `logging-ingress-isolation` (`logging`) include `n8n`.
- [ ] **Cold-start & runtime timings**: Check the `Mode` / `Timings (s)` banner in the generated GitHub Issue (target ~90–240s total on L4).
- [ ] **CU consumption check**: Note your Colab Compute Units balance at `https://colab.research.google.com/` before and after 1 synthetic run
  (expect ~0.10–0.20 CUs on L4).
- [ ] **Zero orphaned runtimes (normal path)**: Run `Colab Runtime Reaper` manually (or call `list_runtimes` on Colab MCP) and confirm zero
  `homelab-triage-*` runtimes remain.
- [ ] **Zero orphaned runtimes (failure path)**: Test with a bogus model name (e.g., `nonexistent:model`); confirm `Delete Colab Runtime` still
  cleans up and emits a `raw_telemetry_colab_error` fallback.
- [ ] **Reaper cron test**: Verify `Colab Runtime Reaper (15m TTL Watchdog)` executes every 15 minutes with green status in n8n Executions.

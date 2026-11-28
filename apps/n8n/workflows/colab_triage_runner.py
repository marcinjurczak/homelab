"""Ephemeral Colab Ollama triage runner executed inside a Colab GPU runtime.

This standalone module mirrors the exact Python payload injected by the n8n
workflow (`alertmanager-colab-triage.json`) via the Google Colab MCP
`execute_code` tool. It binds Ollama strictly to 127.0.0.1:11434 (no public
tunnel), pulls the selected model, runs read-only alert triage against the
base64-encoded evidence bundle, and prints structured JSON between sentinel
markers so n8n can parse it deterministically.
"""

import base64
import json
import os
import re
import shutil
import subprocess
import time
import urllib.error
import urllib.request

# These three values are injected dynamically by n8n before execute_code.
MODEL_NAME = "qwen3-coder:30b"
GPU_TIER = "A100"
EVIDENCE_B64 = ""

OLLAMA_HOST = "127.0.0.1:11434"
OLLAMA_URL = f"http://{OLLAMA_HOST}"
START_MARKER = "<<<TRIAGE_JSON_START>>>"
END_MARKER = "<<<TRIAGE_JSON_END>>>"

SYSTEM_PROMPT = """You are a senior Kubernetes, FluxCD, and Prometheus SRE triaging a firing homelab alert.
Follow these strict rules:
1. Base every claim strictly on the provided Alertmanager payload, Prometheus query output, Loki logs, and existing runbook index. Never invent pod names, node names, metrics, or log lines not present in the evidence.
2. If evidence is missing or inconclusive, explicitly state what is missing and provide read-only commands to collect it.
3. Recommend strictly read-only triage commands first, followed by safe mitigation steps (preferring GitOps/Flux commits over live cluster mutations) and verification commands.
4. Output clean GitHub-flavored Markdown following this exact 5-section structure (no preamble or chain-of-thought tags):

# Runbook: <Alertname> (<Namespace>)

## Alerts

- `<Alertname>` (`severity=<severity>`)

## Symptom

<1-3 sentences summarizing the firing alert and observed evidence>

## Triage (Read-Only)

```bash
<kubectl / flux / promql read-only checks>
```

## Mitigation

1. **<Most likely cause>**: <safe step + rollback note>
2. **<Secondary cause>**: <safe step>

## Verification

```bash
<commands to confirm recovery and alert clearance>
```
"""


def wait_for_ollama(timeout_sec: int = 30) -> None:
    """Poll local Ollama HTTP tags endpoint until the daemon responds."""
    deadline = time.monotonic() + timeout_sec
    last_err = "unknown"
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(f"{OLLAMA_URL}/api/tags", timeout=2) as resp:
                if resp.status == 200:
                    return
        except Exception as exc:  # noqa: BLE001
            last_err = str(exc)
        time.sleep(1)
    raise RuntimeError(f"Ollama daemon failed to become ready within {timeout_sec}s: {last_err}")


def detect_gpu_name() -> str:
    """Return GPU name from nvidia-smi if available."""
    try:
        res = subprocess.run(
            ["nvidia-smi", "--query-gpu=name,memory.total", "--format=csv,noheader"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        if res.returncode == 0 and res.stdout.strip():
            return res.stdout.strip().splitlines()[0]
    except Exception:  # noqa: BLE001
        pass
    return "unknown"


def run_triage(model_name: str, gpu_tier: str, evidence_b64: str) -> dict:
    """Install Ollama locally, pull the model, run chat inference, and clean up."""
    t_total_start = time.monotonic()
    timings = {}
    server_proc = None
    gpu_info = detect_gpu_name()

    try:
        evidence_raw = base64.b64decode(evidence_b64.encode("utf-8")).decode("utf-8")
        evidence = json.loads(evidence_raw)

        t0 = time.monotonic()
        if shutil.which("ollama") is None:
            subprocess.run(
                "apt-get update -qq && apt-get install -y -qq zstd pciutils && curl -fsSL https://ollama.com/install.sh | sh",
                shell=True,
                check=True,
                timeout=240,
            )
        timings["ollama_install"] = round(time.monotonic() - t0, 2)

        env = os.environ.copy()
        env["OLLAMA_HOST"] = OLLAMA_HOST
        env["OLLAMA_FLASH_ATTENTION"] = "1"

        server_proc = subprocess.Popen(
            ["ollama", "serve"],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        wait_for_ollama(timeout_sec=30)

        t1 = time.monotonic()
        subprocess.run(
            ["ollama", "pull", model_name],
            env=env,
            check=True,
            timeout=300,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.STDOUT,
        )
        timings["model_pull"] = round(time.monotonic() - t1, 2)

        user_prompt = "\n".join(
            [
                "Investigate this firing homelab alert and write a concise fix runbook.",
                "",
                "### Evidence Bundle (JSON)",
                "```json",
                json.dumps(evidence, indent=2),
                "```",
            ]
        )

        num_ctx = 16384 if gpu_tier in ("A100", "L4") else 8192
        payload = {
            "model": model_name,
            "stream": False,
            "think": False,
            "options": {
                "temperature": 0.2,
                "num_ctx": num_ctx,
            },
            "messages": [
                {"role": "system", "content": SYSTEM_PROMPT},
                {"role": "user", "content": user_prompt},
            ],
        }

        t2 = time.monotonic()
        req = urllib.request.Request(
            f"{OLLAMA_URL}/api/chat",
            data=json.dumps(payload).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=240) as resp:
            chat_data = json.loads(resp.read().decode("utf-8"))
        timings["inference"] = round(time.monotonic() - t2, 2)
        timings["total"] = round(time.monotonic() - t_total_start, 2)

        ps_proc = subprocess.run(
            ["ollama", "ps"],
            env=env,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        ollama_ps = ps_proc.stdout.strip().splitlines()[-1] if ps_proc.stdout.strip() else ""

        runbook_md = chat_data.get("message", {}).get("content", "")
        runbook_md = re.sub(r"<think>[\s\S]*?</think>\s*", "", runbook_md).strip()
        if not runbook_md:
            raise RuntimeError("Ollama returned an empty response")

        first_lines = [line.strip() for line in runbook_md.splitlines() if line.strip() and not line.startswith("#")]
        summary = first_lines[0][:280] if first_lines else "Runbook generated via ephemeral Colab Ollama."

        return {
            "ok": True,
            "gpu_tier": gpu_tier,
            "gpu_info": gpu_info,
            "ollama_ps": ollama_ps,
            "model": model_name,
            "timings_sec": timings,
            "summary": summary,
            "runbook_markdown": runbook_md,
        }
    except Exception as exc:  # noqa: BLE001
        timings["total"] = round(time.monotonic() - t_total_start, 2)
        return {
            "ok": False,
            "gpu_tier": gpu_tier,
            "gpu_info": gpu_info,
            "model": model_name,
            "timings_sec": timings,
            "error": str(exc),
        }
    finally:
        if server_proc is not None and server_proc.poll() is None:
            server_proc.terminate()
            try:
                server_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                server_proc.kill()


if __name__ == "__main__":
    result = run_triage(MODEL_NAME, GPU_TIER, EVIDENCE_B64)
    print(START_MARKER)
    print(json.dumps(result))
    print(END_MARKER)

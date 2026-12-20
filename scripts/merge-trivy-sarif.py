#!/usr/bin/env python3
"""Merge per-image Trivy SARIF 2.1.0 files into one GitHub Code Scanning SARIF.

Filters to CRITICAL vulnerability rules so the merged upload stays well below
GitHub Code Scanning's 5,000-result limit while full CRITICAL + HIGH counts
remain in GITHUB_STEP_SUMMARY.
"""

from __future__ import annotations

import glob
import json
import sys
from typing import Any

MAX_GITHUB_SARIF_RESULTS = 4500


def is_critical_rule(rule: dict[str, Any]) -> bool:
    tags = ((rule.get("properties") or {}).get("tags")) or []
    if any(str(t).upper() == "CRITICAL" for t in tags):
        return True
    help_text = ((rule.get("help") or {}).get("text")) or ""
    return "Severity: CRITICAL" in help_text


def merge_sarif(sarif_dir: str, out_path: str) -> None:
    rules_by_id: dict[str, dict[str, Any]] = {}
    results: list[dict[str, Any]] = []
    tool_driver: dict[str, Any] = {
        "name": "Trivy",
        "informationUri": "https://github.com/aquasecurity/trivy",
        "rules": [],
    }

    for path in sorted(glob.glob(f"{sarif_dir}/*.sarif")):
        try:
            with open(path, "r", encoding="utf-8") as fh:
                doc = json.load(fh)
        except Exception:
            continue

        for run in doc.get("runs") or []:
            driver = (run.get("tool") or {}).get("driver") or {}
            if driver.get("version") and "version" not in tool_driver:
                tool_driver["version"] = driver["version"]

            crit_rule_ids: set[str] = set()
            for rule in driver.get("rules") or []:
                rid = rule.get("id")
                if not rid or not is_critical_rule(rule):
                    continue
                crit_rule_ids.add(rid)
                if rid not in rules_by_id:
                    rules_by_id[rid] = rule

            for res in run.get("results") or []:
                if res.get("ruleId") not in crit_rule_ids:
                    continue
                if len(results) < MAX_GITHUB_SARIF_RESULTS:
                    results.append(res)

    tool_driver["rules"] = list(rules_by_id.values())
    merged = {
        "$schema": "https://json.schemastore.org/sarif-2.1.0.json",
        "version": "2.1.0",
        "runs": [
            {
                "tool": {"driver": tool_driver},
                "results": results,
            }
        ],
    }

    with open(out_path, "w", encoding="utf-8") as fh:
        json.dump(merged, fh, indent=2)

    print(
        f"Merged {len(results)} CRITICAL SARIF results ({len(rules_by_id)} unique rules) into {out_path}"
    )


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print(f"Usage: {sys.argv[0]} <sarif_dir> <output_sarif>", file=sys.stderr)
        raise SystemExit(2)
    merge_sarif(sys.argv[1], sys.argv[2])

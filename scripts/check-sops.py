#!/usr/bin/env python3
"""Verify that every Git-tracked Kubernetes Secret document is SOPS-encrypted."""

from __future__ import annotations

import pathlib
import re
import subprocess
import sys
from typing import Any

import yaml

SOPS_ENC_VALUE_RE = re.compile(r"^ENC\[AES256_GCM,data:[^,]+,iv:[^,]+,tag:[^,]+,type:[^\]]+\]$")
SECRET_KIND_RE = re.compile(r"(?m)^\s*kind:\s*['\"]?Secret['\"]?\s*$")


def check_encrypted_value(path: str, doc_idx: int, field_path: str, value: Any, failed: list[str]) -> None:
    if isinstance(value, dict):
        for key, item in value.items():
            check_encrypted_value(path, doc_idx, f"{field_path}.{key}", item, failed)
    elif isinstance(value, list):
        for idx, item in enumerate(value):
            check_encrypted_value(path, doc_idx, f"{field_path}[{idx}]", item, failed)
    elif isinstance(value, str):
        if value and not SOPS_ENC_VALUE_RE.match(value):
            failed.append(f"{path} (doc #{doc_idx}): unencrypted or malformed SOPS secret value at {field_path}")
    elif value is not None:
        failed.append(f"{path} (doc #{doc_idx}): non-string unencrypted secret value at {field_path}")


def main(paths: list[str]) -> int:
    if not paths:
        output = subprocess.check_output(["git", "ls-files", "*.yaml", "*.yml"]).decode()
        paths = [line for line in output.splitlines() if line]

    failed: list[str] = []
    secret_docs = 0

    for file_path in paths:
        text = pathlib.Path(file_path).read_text(encoding="utf-8", errors="ignore")
        if not SECRET_KIND_RE.search(text):
            continue

        try:
            docs = list(yaml.safe_load_all(text))
        except yaml.YAMLError as exc:
            failed.append(f"{file_path}: failed to parse YAML containing kind: Secret ({exc})")
            continue

        for doc_idx, doc in enumerate(docs, 1):
            if not isinstance(doc, dict) or doc.get("kind") != "Secret":
                continue
            secret_docs += 1

            if not isinstance(doc.get("sops"), dict):
                failed.append(f"{file_path} (doc #{doc_idx}): missing sops metadata block")
                continue

            for field in ("data", "stringData"):
                section = doc.get(field)
                if section is None:
                    continue
                if not isinstance(section, dict):
                    failed.append(f"{file_path} (doc #{doc_idx}): unexpected non-mapping {field}")
                    continue
                check_encrypted_value(file_path, doc_idx, field, section, failed)

    if failed:
        print("\n".join(failed), file=sys.stderr)
        return 1

    print(f"All {secret_docs} tracked Kubernetes Secret documents are SOPS-encrypted.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))

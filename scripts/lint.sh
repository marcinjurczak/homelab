#!/usr/bin/env bash

set -euo pipefail

echo "=== Linting Ansible ==="
ansible-lint ansible/

echo -e "\n=== Linting Kubernetes ==="
# kube-linter lint . --config .kube-linter.yaml

echo -e "\n=== Linting Markdown ==="
markdownlint "**/*.md"

echo -e "\n=== Linting Shell ==="
shellcheck scripts/*.sh

echo -e "\n=== Linting YAML ==="
yamllint .

echo -e "\n=== Spellchecking ==="
codespell .

echo -e "\n=== Secret Scanning ==="
gitleaks detect --source . --config .gitleaks.toml

echo -e "\n✅ All linters passed!"

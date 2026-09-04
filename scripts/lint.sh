#!/usr/bin/env bash

set -euo pipefail

# Track overall failure across commands
exit_code=0

run_linter() {
  local label="$1"
  shift
  echo -e "\n=== ${label} ==="
  if "$@"; then
    echo "✔ Success"
  else
    echo "✖ Failed"
    exit_code=1
  fi
}

run_linter "Linting Ansible" ansible-lint ansible/
run_linter "Linting Kubernetes" kube-linter lint . --config .kube-linter.yaml
run_linter "Linting Markdown" markdownlint "**/*.md"
run_linter "Linting Shell" shellcheck scripts/*.sh
run_linter "Linting YAML" yamllint .
run_linter "Spellchecking" codespell .
run_linter "Secret Scanning" gitleaks detect --source . --config .gitleaks.toml

echo ""
if [ "$exit_code" -ne 0 ]; then
  echo "❌ One or more linters failed."
  exit "$exit_code"
else
  echo "✅ All linters passed!"
fi

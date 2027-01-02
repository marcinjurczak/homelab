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

syntax_check_ansible() {
  local tmp_inv rc=0 pb
  tmp_inv="$(mktemp /tmp/homelab-hosts.XXXXXX.yaml)"
  cp ansible/inventory/hosts.yaml.example "${tmp_inv}"
  for pb in ansible/playbooks/*.yaml; do
    if ! ANSIBLE_CONFIG=ansible/ansible.cfg ansible-playbook -i "${tmp_inv}" --syntax-check "${pb}"; then
      rc=1
    fi
  done
  rm -f "${tmp_inv}"
  return "${rc}"
}

run_linter "Linting Ansible" env ANSIBLE_CONFIG=ansible/ansible.cfg ansible-lint ansible/
if command -v ansible-playbook >/dev/null 2>&1; then
  run_linter "Syntax-checking Ansible Playbooks" syntax_check_ansible
else
  echo -e "\n=== Syntax-checking Ansible Playbooks ===\n⚠ SKIPPED: ansible-playbook not installed"
fi
run_linter "Linting Kubernetes" kube-linter lint . --config .kube-linter.yaml
run_linter "Linting Markdown" markdownlint "**/*.md"
run_linter "Linting Shell" bash -c 'find . -name "*.sh" -not -path "./.git/*" -exec shellcheck {} +'
if command -v actionlint >/dev/null 2>&1; then
  run_linter "Linting GitHub Actions" actionlint
else
  echo -e "\n=== Linting GitHub Actions ===\n⚠ SKIPPED: actionlint not installed"
fi
run_linter "Linting YAML" yamllint .
run_linter "Spellchecking" codespell .
run_linter "Secret Scanning" gitleaks detect --source . --config .gitleaks.toml
run_linter "Verifying SOPS Secrets" python3 scripts/check-sops.py
run_linter "Checking NetworkPolicy & PDB Coverage" python3 scripts/check-policy-coverage.py
if command -v terraform >/dev/null 2>&1; then
  run_linter "Checking Terraform Formatting" terraform fmt -check -recursive terraform/
else
  echo -e "\n=== Checking Terraform Formatting ===\n⚠ SKIPPED: terraform not installed"
fi
if command -v trivy >/dev/null 2>&1; then
  run_linter "Scanning Configs with Trivy" \
    trivy config --skip-dirs terraform --ignorefile .trivyignore.yaml --severity CRITICAL,HIGH --exit-code 1 .
else
  echo -e "\n=== Scanning Configs with Trivy ===\n⚠ SKIPPED: trivy not installed"
fi

echo ""
if [ "$exit_code" -ne 0 ]; then
  echo "❌ One or more linters failed."
  exit "$exit_code"
else
  echo "✅ All linters passed!"
fi

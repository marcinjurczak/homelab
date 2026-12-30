# Ansible Node Management

Bare-metal configuration and maintenance for the homelab K3s nodes (`minipc-*` control-plane servers and `rpi*` workers).

## Directory Structure

```text
ansible/
├── README.md
├── ansible.cfg
├── requirements.yaml
├── inventory/
│   ├── hosts.yaml.example
│   └── group_vars/
│       ├── k3s_nodes.yaml
│       └── k3s_servers.yaml
├── playbooks/
│   ├── site.yaml
│   ├── networking.yaml
│   ├── sysctl.yaml
│   ├── harden_ssh.yaml
│   ├── packages.yaml
│   ├── k3s_addons.yaml
│   ├── registries.yaml
│   ├── update_nodes.yaml
│   └── etcd_s3_snapshots.yaml
└── roles/
    ├── networking/
    ├── sysctl/
    ├── ssh_hardening/
    ├── os_packages/
    ├── k3s_addons/
    ├── k3s_registries/
    └── k3s_etcd_snapshots/
```

## Setup

Run commands from the `ansible/` directory so `ansible.cfg` is picked up automatically:

```bash
cd ansible
ansible-galaxy collection install -r requirements.yaml
cp inventory/hosts.yaml.example inventory/hosts.yaml
```

Edit `inventory/hosts.yaml` with real node addresses if they differ from the example. Real inventories (`inventory/hosts.yaml`, `inventory/hosts.ini`, and legacy
`inventory.ini`) are gitignored and excluded from Flux artifacts via `.sourceignore`.

## Playbooks

| Playbook | Target Group | Serial | Tags | Purpose |
| --- | --- | --- | --- | --- |
| `playbooks/site.yaml` | `k3s_nodes` / `k3s_servers` | per play | all baseline tags | Converge baseline config (`networking` → `sysctl` → `harden_ssh` → `packages` → `k3s_addons` → `registries`) |
| `playbooks/networking.yaml` | `k3s_nodes` | `1` | `networking` | Static DNS (Blocky primary/secondary + router fallback) via NetworkManager |
| `playbooks/sysctl.yaml` | `k3s_nodes` | — | `sysctl` | Kernel and networking sysctl tuning (`/etc/sysctl.d/99-kubernetes.conf`) |
| `playbooks/harden_ssh.yaml` | `k3s_nodes` | `1` | `ssh` | Lockout-safe SSH daemon drop-in (`/etc/ssh/sshd_config.d/99-homelab-hardening.conf`) |
| `playbooks/packages.yaml` | `k3s_nodes` | — | `packages` | Install baseline operator utility packages |
| `playbooks/k3s_addons.yaml` | `k3s_servers` | — | `k3s_addons` | Maintain `.skip` markers for Flux-managed K3s server manifests |
| `playbooks/registries.yaml` | `k3s_nodes` | `1` | `registries` | Configure K3s `containerd` pull-through mirrors via Zot with upstream fallback |
| `playbooks/update_nodes.yaml` | `k3s_nodes` / `k3s_servers` | `1` | `updates`, `packages`, `k3s_addons` | Rolling `apt dist-upgrade`, utility install, reboot check, and K3s `.skip` enforcement |
| `playbooks/etcd_s3_snapshots.yaml` | `k3s_servers` | `1` | `etcd_s3` | Rolling K3s off-node `etcd` S3 snapshot config (requires runtime env vars or `-e`) |

## Roles

| Role | Responsibility |
| --- | --- |
| `networking` | Detects the active NetworkManager connection and configures static IPv4 gateway & DNS |
| `sysctl` | Ensures `/etc/sysctl.d` exists and applies `sysctl_settings` |
| `ssh_hardening` | Renders and validates (`sshd -t`) the lockout-safe SSH hardening drop-in |
| `os_packages` | Updates apt cache, optionally runs `dist-upgrade` + reboot check, and installs utility packages |
| `k3s_addons` | Touches `.skip` files under `/var/lib/rancher/k3s/server/manifests` on server nodes |
| `k3s_registries` | Renders `/etc/rancher/k3s/registries.yaml`, restarts `k3s`/`k3s-agent`, and waits for node `Ready` |
| `k3s_etcd_snapshots` | Writes `0600` `/etc/rancher/k3s/config.yaml.d/50-etcd-s3.yaml` (`no_log`), restarts `k3s` serially, and verifies API + node readiness |

## Common Usage

```bash
# Dry-run baseline convergence with diffs
ansible-playbook playbooks/site.yaml --check --diff

# Converge only specific domains
ansible-playbook playbooks/site.yaml --tags networking,sysctl

# Rolling OS update, reboot check, and K3s addon skip enforcement
ansible-playbook playbooks/update_nodes.yaml

# Limit execution to a single node
ansible-playbook playbooks/registries.yaml --limit rpi5-1

# Configure K3s off-node etcd S3 snapshots (credentials provided at runtime only)
export ETCD_S3_BUCKET="homelab-cluster-backups-..."
export ETCD_S3_REGION="eu-north-1"
export ETCD_S3_FOLDER="etcd"
export ETCD_S3_ACCESS_KEY="..."
export ETCD_S3_SECRET_KEY="..."
ansible-playbook playbooks/etcd_s3_snapshots.yaml -e run_test_snapshot=true
```

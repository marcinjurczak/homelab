#!/usr/bin/env python3
"""Static coverage and kured-safety checks for NetworkPolicy and PodDisruptionBudget manifests."""

from __future__ import annotations

import collections
import json
import pathlib
import subprocess
import sys
from typing import Any

try:
    import yaml  # type: ignore[import-untyped]
except ModuleNotFoundError:
    yaml = None

# Namespaces intentionally exempted from having any NetworkPolicy manifest in Git.
# Every entry must map to a namespace present in apps/ or infrastructure/; stale entries fail CI.
NETWORKPOLICY_NAMESPACE_ALLOWLIST: dict[str, str] = {}

# Namespaces where a wildcard `podSelector: {}` NetworkPolicy is forbidden because
# system, hostNetwork, operator-managed, or WireGuard proxy pods live alongside
# targeted workloads; these namespaces MUST use pod-scoped NetworkPolicies only.
FORBIDDEN_WILDCARD_NETPOL_NAMESPACES: dict[str, str] = {
    "default": "Contains cluster default Service and ephemeral e2e-smoke pods; scope policies to specific workloads.",
    "flux-system": "FluxInstance manages controller NetworkPolicies (spec.cluster.networkPolicy: true); scope extras to flux-operator.",
    "kube-system": "Contains k3s system components (metrics-server, local-path-provisioner); scope policies to CoreDNS only.",
    "longhorn-system": "Longhorn chart manages 6 internal component NetworkPolicies plus dynamic instance-manager pods; use pod-scoped policies.",
    "metallb-system": "metallb-speaker runs with hostNetwork: true for L2 ARP/NDP and memberlist; scope policy to metallb-controller only.",
    "tailscale": "ProxyGroup/Connector/exposed-service pods carry WireGuard UDP and routed traffic; scope policy to app: operator only.",
}

# Workloads with >=2 replicas intentionally exempted from having a PodDisruptionBudget.
# Keys are "<namespace>/<name>". Stale entries fail CI.
MULTI_REPLICA_PDB_ALLOWLIST: dict[str, str] = {}

# Workloads whose PDB is managed natively by an operator (e.g. CloudNativePG creates
# primary/replica PDBs when instances >= 2 and enablePDB is not false).
OPERATOR_MANAGED_PDB_WORKLOADS: dict[str, str] = {
    "authentik/authentik-postgres": "CloudNativePG operator manages PDBs automatically for instances >= 2 (enablePDB defaults to true).",
}

# Namespaces where at least one NetworkPolicy must enforce Egress isolation.
EGRESS_REQUIRED_NAMESPACES: set[str] = {
    "arc-runners",
    "cloudflare",
    "vaultwarden",
    "authentik",
    "zot",
    "n8n",
    "media",
}

SCAN_ROOTS = ("apps", "infrastructure")
WORKLOAD_KINDS = {"HelmRelease", "Deployment", "StatefulSet", "DaemonSet"}


def git_yaml_files() -> list[pathlib.Path]:
    output = subprocess.check_output(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard", "*.yaml", "*.yml"],
        text=True,
    )
    files: list[pathlib.Path] = []
    for line in output.splitlines():
        if not line:
            continue
        p = pathlib.Path(line)
        if p.parts and p.parts[0] in SCAN_ROOTS and p.is_file():
            files.append(p)
    return sorted(files)


def load_yaml_docs(path: pathlib.Path, errors: list[str]) -> list[dict[str, Any]]:
    if yaml is not None:
        try:
            raw = list(yaml.safe_load_all(path.read_text(encoding="utf-8")))
        except yaml.YAMLError as exc:
            errors.append(f"{path}: failed to parse YAML ({exc})")
            return []
        return [doc for doc in raw if isinstance(doc, dict)]

    # Fallback for minimal runners (e.g. self-hosted ARC runners) that have yq v4 but no PyYAML
    try:
        out = subprocess.check_output(
            ["yq", "eval-all", "-o=json", "[.]", str(path)],
            stderr=subprocess.PIPE,
            text=True,
        )
        raw = json.loads(out) if out.strip() else []
    except (subprocess.CalledProcessError, json.JSONDecodeError) as exc:
        errors.append(f"{path}: failed to parse YAML via yq ({exc})")
        return []
    return [doc for doc in raw if isinstance(doc, dict)]


def build_kustomization_index(files: list[pathlib.Path], errors: list[str]) -> set[pathlib.Path]:
    """Return every file path explicitly referenced by any kustomization.yaml."""
    referenced: set[pathlib.Path] = set()
    for path in files:
        if path.name != "kustomization.yaml":
            continue
        for doc in load_yaml_docs(path, errors):
            if doc.get("kind") != "Kustomization":
                continue
            for entry in doc.get("resources") or []:
                if isinstance(entry, str):
                    target = (path.parent / entry).resolve()
                    referenced.add(target)
    return referenced


def labels_match(selector: dict[str, Any], labels: dict[str, str]) -> bool:
    if not selector:
        return True
    for k, v in (selector.get("matchLabels") or {}).items():
        if labels.get(k) != v:
            return False
    for expr in selector.get("matchExpressions") or []:
        key = expr.get("key")
        op = expr.get("operator")
        vals = set(expr.get("values") or [])
        present = key in labels
        val = labels.get(key)
        if op == "In" and (not present or val not in vals):
            return False
        if op == "NotIn" and (present and val in vals):
            return False
        if op == "Exists" and not present:
            return False
        if op == "DoesNotExist" and present:
            return False
    return True


def has_postrenderer_always_allow(spec: dict[str, Any]) -> bool:
    for pr in spec.get("postRenderers") or []:
        kust = (pr or {}).get("kustomize") or {}
        for patch in kust.get("patches") or []:
            target = (patch or {}).get("target") or {}
            patch_body = str((patch or {}).get("patch") or "")
            if target.get("kind") == "PodDisruptionBudget" and "AlwaysAllow" in patch_body:
                return True
    return False


def find_helm_pdb_blocks(obj: Any, prefix: str = "") -> list[tuple[str, dict[str, Any], dict[str, Any]]]:
    """Return (dot_path, pdb_cfg, parent_dict) for every enabled PDB block in Helm values."""
    found: list[tuple[str, dict[str, Any], dict[str, Any]]] = []
    if not isinstance(obj, dict):
        return found
    for key, val in obj.items():
        path = f"{prefix}.{key}" if prefix else key
        if key in ("podDisruptionBudget", "pdb") and isinstance(val, dict):
            enabled = val.get("enabled")
            has_budget = any(k in val and val[k] not in (None, "") for k in ("minAvailable", "maxUnavailable"))
            if enabled is True or (enabled is None and has_budget):
                found.append((path, val, obj))
        else:
            found.extend(find_helm_pdb_blocks(val, path))
    return found


def find_helm_multi_replica_components(values: dict[str, Any]) -> list[tuple[str, int, dict[str, Any]]]:
    """Inspect common Helm value shapes for explicit replicas >= 2."""
    results: list[tuple[str, int, dict[str, Any]]] = []

    def check_block(label: str, block: dict[str, Any]) -> None:
        for key in ("replicas", "replicaCount"):
            val = block.get(key)
            if isinstance(val, int) and val >= 2:
                results.append((label, val, block))

    check_block("root", values)
    for subkey in ("deployment", "server", "worker", "webhook", "controller", "cainjector"):
        sub = values.get(subkey)
        if isinstance(sub, dict):
            check_block(subkey, sub)
    return results


def main() -> int:
    errors: list[str] = []
    files = git_yaml_files()
    referenced_files = build_kustomization_index(files, errors)

    namespaces_with_workloads: dict[str, list[str]] = collections.defaultdict(list)
    netpol_namespaces: set[str] = set()
    netpol_files: list[pathlib.Path] = []
    netpol_docs: list[tuple[pathlib.Path, dict[str, Any]]] = []
    pdb_files: list[pathlib.Path] = []
    pdb_docs: list[tuple[pathlib.Path, dict[str, Any]]] = []
    pdb_namespaces: set[str] = set()

    single_replica_static: list[tuple[str, str, str, dict[str, str]]] = []
    multi_replica_workloads: dict[str, tuple[pathlib.Path, str, int]] = {}
    cnpg_clusters: list[tuple[pathlib.Path, str, str, dict[str, Any]]] = []
    helm_releases: list[tuple[pathlib.Path, str, str, dict[str, Any]]] = []

    for path in files:
        for doc in load_yaml_docs(path, errors):
            kind = doc.get("kind")
            api_version = str(doc.get("apiVersion") or "")
            meta = doc.get("metadata") or {}
            name = str(meta.get("name") or "")
            ns = str(meta.get("namespace") or "")
            spec = doc.get("spec") or {}

            if kind == "Namespace" and name:
                namespaces_with_workloads.setdefault(name, [])

            elif kind in WORKLOAD_KINDS and ns:
                namespaces_with_workloads[ns].append(f"{kind}/{name} ({path})")
                if kind in ("Deployment", "StatefulSet"):
                    replicas = spec.get("replicas", 1)
                    pod_labels = ((spec.get("template") or {}).get("metadata") or {}).get("labels") or {}
                    if isinstance(replicas, int) and replicas == 1:
                        single_replica_static.append((ns, f"{kind}/{name}", str(path), pod_labels))
                    elif isinstance(replicas, int) and replicas >= 2:
                        multi_replica_workloads[f"{ns}/{name}"] = (path, kind, replicas)
                elif kind == "HelmRelease":
                    helm_releases.append((path, ns, name, spec))

            elif kind == "Cluster" and api_version.startswith("postgresql.cnpg.io/"):
                if ns:
                    namespaces_with_workloads[ns].append(f"CNPGCluster/{name} ({path})")
                cnpg_clusters.append((path, ns, name, spec))

            elif kind in ("ProxyGroup", "Connector") and api_version.startswith("tailscale.com/"):
                ts_ns = ns or "tailscale"
                replicas = spec.get("replicas", 1)
                parent_labels = {"tailscale.com/parent-resource": name}
                if isinstance(replicas, int) and replicas == 1:
                    single_replica_static.append((ts_ns, f"{kind}/{name}", str(path), parent_labels))
                elif isinstance(replicas, int) and replicas >= 2:
                    multi_replica_workloads[f"{ts_ns}/{name}"] = (path, kind, replicas)

            elif kind == "NetworkPolicy":
                if ns:
                    netpol_namespaces.add(ns)
                netpol_files.append(path)
                netpol_docs.append((path, doc))

            elif kind == "PodDisruptionBudget":
                if ns:
                    pdb_namespaces.add(ns)
                pdb_files.append(path)
                pdb_docs.append((path, doc))

    # 1. Verify every NetworkPolicy and PDB file is wired into a kustomization.yaml
    for policy_file in sorted(set(netpol_files + pdb_files)):
        if policy_file.resolve() not in referenced_files:
            errors.append(f"{policy_file}: policy manifest is not referenced in any kustomization.yaml")

    # 2. Verify every namespace has NetworkPolicy coverage or an explicit allowlist entry
    all_namespaces = set(namespaces_with_workloads.keys())
    for ns in sorted(all_namespaces):
        if ns not in netpol_namespaces and ns not in NETWORKPOLICY_NAMESPACE_ALLOWLIST:
            workloads = ", ".join(namespaces_with_workloads[ns]) or "Namespace only"
            errors.append(f"namespace '{ns}' has no NetworkPolicy and is not in NETWORKPOLICY_NAMESPACE_ALLOWLIST ({workloads})")

    for allow_ns in sorted(NETWORKPOLICY_NAMESPACE_ALLOWLIST):
        if allow_ns not in all_namespaces:
            errors.append(f"stale NETWORKPOLICY_NAMESPACE_ALLOWLIST entry: namespace '{allow_ns}' does not exist")
        elif allow_ns in netpol_namespaces:
            errors.append(f"stale NETWORKPOLICY_NAMESPACE_ALLOWLIST entry: namespace '{allow_ns}' now has a NetworkPolicy")

    # 3. Forbid wildcard podSelector: {} in protected system/mixed/hostNetwork namespaces
    egress_namespaces: set[str] = set()
    for path, doc in netpol_docs:
        meta = doc.get("metadata") or {}
        ns = str(meta.get("namespace") or "")
        name = str(meta.get("name") or "?")
        spec = doc.get("spec") or {}
        if "Egress" in (spec.get("policyTypes") or []) and ns:
            egress_namespaces.add(ns)
        pod_sel = spec.get("podSelector")
        if ns in FORBIDDEN_WILDCARD_NETPOL_NAMESPACES and pod_sel == {}:
            errors.append(
                f"{path}: NetworkPolicy/{name} uses wildcard podSelector: {{}} in protected namespace '{ns}' "
                f"({FORBIDDEN_WILDCARD_NETPOL_NAMESPACES[ns]})"
            )

    for req_ns in sorted(EGRESS_REQUIRED_NAMESPACES):
        if req_ns not in egress_namespaces:
            errors.append(f"namespace '{req_ns}' is in EGRESS_REQUIRED_NAMESPACES but has no NetworkPolicy with policyTypes containing 'Egress'")

    # 4. Validate standalone PodDisruptionBudget hygiene and kured drain safety
    for path, doc in pdb_docs:
        meta = doc.get("metadata") or {}
        name = meta.get("name", "?")
        ns = meta.get("namespace", "")
        api_version = doc.get("apiVersion")
        spec = doc.get("spec") or {}

        if api_version != "policy/v1":
            errors.append(f"{path}: PodDisruptionBudget/{name} must use apiVersion: policy/v1 (got {api_version!r})")

        if spec.get("unhealthyPodEvictionPolicy") != "AlwaysAllow":
            errors.append(
                f"{path}: PodDisruptionBudget/{name} must set unhealthyPodEvictionPolicy: AlwaysAllow for kured drain safety"
            )

        selector = spec.get("selector") or {}
        for w_ns, w_id, w_path, w_labels in single_replica_static:
            if w_ns == ns and labels_match(selector, w_labels):
                errors.append(
                    f"{path}: PodDisruptionBudget/{name} matches single-replica {w_ns}/{w_id} ({w_path}), "
                    "which can deadlock kured node drains"
                )

    # 5. Validate static multi-replica workloads have PDB coverage
    for key, (path, kind, replicas) in sorted(multi_replica_workloads.items()):
        ns = key.split("/", 1)[0]
        if ns not in pdb_namespaces and key not in MULTI_REPLICA_PDB_ALLOWLIST:
            errors.append(f"{path}: multi-replica {kind} {key} (replicas={replicas}) has no PDB and is not allowlisted")

    # 6. Validate HelmRelease PDB hygiene and multi-replica coverage
    for path, ns, name, spec in helm_releases:
        values = spec.get("values") or {}
        pdb_blocks = find_helm_pdb_blocks(values)
        pr_always_allow = has_postrenderer_always_allow(spec)

        for block_path, pdb_cfg, parent_dict in pdb_blocks:
            parent_rep = parent_dict.get("replicas", parent_dict.get("replicaCount"))
            if isinstance(parent_rep, int) and parent_rep <= 1:
                errors.append(
                    f"{path}: HelmRelease {ns}/{name} enables PDB at values.{block_path} with replicas={parent_rep}, "
                    "which can deadlock kured node drains"
                )
            if pdb_cfg.get("unhealthyPodEvictionPolicy") != "AlwaysAllow" and not pr_always_allow:
                errors.append(
                    f"{path}: HelmRelease {ns}/{name} enables PDB at values.{block_path} without "
                    "unhealthyPodEvictionPolicy: AlwaysAllow (directly or via postRenderers)"
                )

        for comp, replicas, _ in find_helm_multi_replica_components(values):
            key = f"{ns}/{name}" if comp == "root" else f"{ns}/{name}-{comp}"
            has_pdb = bool(pdb_blocks) or (ns in pdb_namespaces)
            if not has_pdb and key not in MULTI_REPLICA_PDB_ALLOWLIST:
                errors.append(
                    f"{path}: HelmRelease {ns}/{name} ({comp}, replicas={replicas}) has no PDB and is not allowlisted"
                )

    # 7. Validate CNPG Clusters: single-instance MUST set enablePDB: false; multi-instance tracked
    for path, ns, name, spec in cnpg_clusters:
        instances = spec.get("instances", 1)
        enable_pdb = spec.get("enablePDB", True)
        key = f"{ns}/{name}"
        if isinstance(instances, int) and instances == 1 and enable_pdb is not False:
            errors.append(
                f"{path}: single-instance CNPG Cluster {key} (instances=1) must set enablePDB: false "
                "to avoid deadlocking kured node drains"
            )
        elif isinstance(instances, int) and instances >= 2 and enable_pdb is False:
            if key not in MULTI_REPLICA_PDB_ALLOWLIST:
                errors.append(f"{path}: multi-instance CNPG Cluster {key} (instances={instances}) has enablePDB: false")

    # 8. Check stale PDB allowlist entries
    known_multi = set(multi_replica_workloads.keys()) | set(OPERATOR_MANAGED_PDB_WORKLOADS.keys())
    for allow_key in sorted(MULTI_REPLICA_PDB_ALLOWLIST):
        if allow_key not in known_multi:
            errors.append(f"stale MULTI_REPLICA_PDB_ALLOWLIST entry: '{allow_key}'")

    if errors:
        print("Policy coverage check failed:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(
        f"Policy coverage check passed: {len(all_namespaces)} namespaces covered by NetworkPolicies "
        f"({len(set(netpol_files))} files), {len(pdb_docs)} standalone PDBs and "
        f"{len(cnpg_clusters)} CNPG clusters verified for kured drain safety."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

# AWS S3 Disaster Recovery Backup Infrastructure

Terraform stack managing the off-site AWS S3 backup infrastructure for `marcinjurczak/homelab` in **`eu-north-1` (Stockholm)**.

## Architecture & Cost Model (Option A)

| Bucket | Storage Class | Object Lock (WORM) | Purpose | Est. Cost (`eu-north-1`) |
| --- | --- | --- | --- | --- |
| `homelab-cluster-backups-<acct>-eu-north-1` | **S3 Standard** (`$0.023/GB-mo`) | Versioning + `Deny DeleteObjectVersion` *(default lock opt-in via `enable_cluster_object_lock`)* | Active cluster backups: `cnpg/` (8 PostgreSQL DBs + WAL), `longhorn/` (Tier 0–2 PVCs), `etcd/` (k3s snapshots) | ~$0.55/mo (~20 GB retained + requests) |
| `homelab-kasety-archive-<acct>-eu-north-1` | **Glacier Deep Archive** (`$0.00099/GB-mo`, Day-0 lifecycle for objects >= 128 KiB) | `GOVERNANCE` (`180d` default) | Cold archive for irreplaceable homemade old tapes from `media` PVC (`kasety/` subdir) | ~$0.10/mo per 100 GB |

- **Why two buckets?** Cluster backups (`cnpg/`, `longhorn/`, `etcd/`) need synchronous reads and 14–30 day pruning without Glacier's 90–180 day early-deletion
  penalties. Homemade tapes (`kasety/`) are large write-once files where Glacier Deep Archive cuts storage cost by ~96%.
- **What is excluded by design:** `immich-media` (backed up in Google Photos), Tier-3 rebuildable Longhorn caches (`prometheus`, `loki`, `rustfs`, `zot`,
  `immich-ml`, `immich-valkey`, `pgadmin`), and `media/media` outside `kasety/`.

### Estimated AWS Cost Breakdown (`eu-north-1`, USD)

Estimates below use published AWS `eu-north-1` (Stockholm) on-demand pricing and live homelab volume sizes (~6.2 GB raw across 8 CNPG databases, ~3.2 GB raw
across Tier 0–2 Longhorn PVCs, and <1 GB compressed k3s `etcd` snapshots).

| Cost Component | Unit Pricing (`eu-north-1`) | Assumed Usage | Est. Monthly Cost |
| --- | --- | --- | --- |
| Cluster DR storage (`cnpg/` — 8 DBs + WAL) | `$0.023 / GB-mo` (S3 Standard) | ~8–12 GB compressed base backups + WAL | `$0.18 – $0.28` |
| Cluster DR storage (`longhorn/` — Tier 0–2 PVCs) | `$0.023 / GB-mo` (S3 Standard) | ~5–10 GB deduplicated block backups | `$0.12 – $0.23` |
| Cluster DR storage (`etcd/` — k3s snapshots) | `$0.023 / GB-mo` (S3 Standard) | <1 GB retained snapshots | `~$0.02` |
| Noncurrent version buffer (`35d` lifecycle > `14d` lock) | `$0.023 / GB-mo` | ~25% extra while expired backups age out | `$0.08 – $0.13` |
| S3 API requests (WAL uploads, Longhorn blocks, LIST/GET) | `$0.005 / 1k` PUT/LIST · `$0.0004 / 1k` GET | ~20k–50k PUT/LIST + ~20k GET per month | `$0.11 – $0.26` |
| Kasety cold archive (`kasety/` — Glacier Deep Archive) | `$0.00099 / GB-mo` + `$0.05 / 1k` PUT | Per 100 GB archived (+ 40 KB/object metadata) | `~$0.10 / 100 GB` |
| Encryption (`SSE-S3 AES256`), IAM, Budgets, Data Transfer IN | `$0` (optional KMS CMK: `$1.00 / mo`) | Default `enable_kms_encryption = false` | `$0.00` |
| **Total Steady-State Estimate** | — | **~15–25 GB cluster DR + 100–500 GB tapes** | **`~$0.60 – $1.50 / mo`** |

- **Quarterly restore drills (S3 Standard):** AWS includes **100 GB/month free** internet data transfer OUT (`$0.09/GB` beyond 100 GB/mo), so quarterly scratch
  CNPG PITR and Longhorn volume restore drills (<10 GB) cost **`$0`**.
- **One-time Glacier Deep Archive restore (`kasety/`, DR only):** Bulk retrieval (48h) costs `$0.0025/GB` + `$0.025/1k` requests (`~$0.25` per 100 GB); Standard
  retrieval (12h) costs `$0.02/GB` + `$0.10/1k` requests (`~$2.00` per 100 GB), plus `$0.09/GB` egress above the 100 GB/month free tier.
- **Cost guardrail:** Optional `budget_alert_email` provisions a `$0/mo` AWS Budget alerting at `50%` actual, `100%` actual, and `100%` forecasted against
  `budget_limit_usd` (default **`$5/mo`**). When `manage_cost_allocation_tag = true` (default), Terraform activates the `Project` User-Defined Cost
  Allocation Tag via `aws_ce_cost_allocation_tag.project` (requires IAM access to Billing data on the AWS root account; Cost Explorer API calls cost
  `$0.01/request`). GitHub CI runs `terraform validate` only — run `aws ce list-cost-allocation-tags --tag-keys Project` and
  `aws budgets describe-budget` locally to verify live state.

## Security Controls

- **Ransomware immutability (WORM):** S3 Versioning is enabled on both buckets (`35d` noncurrent retention on cluster backups, `180d` on `kasety`), and
  `homelab-kasety-archive` enforces `GOVERNANCE` Object Lock (`180d` default; `COMPLIANCE` opt-in). Cluster default Object Lock is opt-in
  (`enable_cluster_object_lock = false`) because k3s `etcd-snapshot` (`minio-go`) and Longhorn do not attach `Content-MD5`/`x-amz-checksum-*` headers on
  multipart `UploadPart` requests; bucket policies explicitly deny `s3:BypassGovernanceRetention`, `s3:DeleteObjectVersion`,
  `s3:PutBucketObjectLockConfiguration`, `s3:PutLifecycleConfiguration`, and `s3:PutObjectRetention` for all automated backup identities.
- **Strictly append-only tapes archive:** `homelab-backup-kasety` is denied `s3:DeleteObject`, `s3:DeleteObjectVersion`, and `s3:RestoreObject` at both IAM and
  bucket-policy layers. Restores must be initiated out-of-band by an AWS administrator.
- **Per-workload least-privilege IAM:** Four isolated IAM users (via dedicated IAM groups: `cnpg`, `longhorn`, `etcd`, `kasety`). Each cluster backup user is
  locked to its own S3 prefix (`s3:prefix` condition + prefix-scoped object ARN). `kasety`, `cnpg`, and `longhorn` use strict `StringLike` on `s3:prefix`
  (blocking prefix-less listing); `etcd` keeps `StringLikeIfExists` (`allow_head_bucket = true`) because `k3s etcd-snapshot` (`minio-go`) calls `HeadBucket`.
  When `enable_kms_encryption = true`, KMS IAM statements enforce `aws:SourceIp` (when `allowed_source_cidrs` is set) and bucket policies deny mismatched
  `s3:x-amz-server-side-encryption-aws-kms-key-id` headers (`DenyWrongKmsKey`).
- **Zero secrets in Terraform state:** Access keys are intentionally **not** managed by `aws_iam_access_key` so plaintext secrets never enter
  `terraform.tfstate`.
- **Encryption & transport:** TLS-only (`DenyInsecureTransport`), `BlockPublicAccess` (all 4 flags), `BucketOwnerEnforced` (ACLs disabled),
  `prevent_destroy = true`, `force_destroy = false`, and `SSE-S3` (`AES256`, `$0/mo`) with `SSE-C` explicitly blocked (optional `$1/mo` KMS CMK via
  `enable_kms_encryption = true`).

## Deployment

### 1. Initialize remote state and apply

```bash
cd terraform/aws-backups
cp backend.hcl.example backend.hcl
cp terraform.tfvars.example terraform.tfvars
# Edit backend.hcl (replace <ACCOUNT_ID>) and terraform.tfvars (optional budget_alert_email)

terraform init -backend-config=backend.hcl
terraform plan -out=tfplan
terraform apply tfplan
rm -f tfplan
```

### 2. Provision IAM access keys out-of-band (never stored in Terraform state)

Generate one key per workload and encrypt it immediately with SOPS (`scripts/sops-updatekeys.sh` / `sops -e`) for Kubernetes Secrets or NAS sync config:

```bash
aws iam create-access-key --user-name homelab-backup-cnpg
aws iam create-access-key --user-name homelab-backup-longhorn
aws iam create-access-key --user-name homelab-backup-etcd
aws iam create-access-key --user-name homelab-backup-kasety
```

### 3. Sync `media/kasety` tapes to Glacier Deep Archive (append-only)

Run from your Terramaster NAS (or a read-only Kubernetes `CronJob` mounting the `media` PVC `subPath: kasety` using `homelab-backup-kasety` credentials).
Never pass `--delete` — the IAM user is intentionally append-only:

```bash
# Example using AWS CLI (uploads go straight to DEEP_ARCHIVE; day-0 lifecycle is also a safety net)
aws s3 sync /path/to/media/kasety "s3://$(terraform output -raw kasety_archive_bucket_name)/kasety" \
  --storage-class DEEP_ARCHIVE \
  --only-show-errors

# Example using rclone (append-only flags matching the zero-GetObject/zero-DeleteObject IAM policy)
rclone copy /path/to/media/kasety kasety-s3:homelab-kasety-archive-<ACCOUNT_ID>-eu-north-1/kasety \
  --s3-storage-class DEEP_ARCHIVE \
  --s3-no-head \
  --s3-no-check-bucket \
  --ignore-existing \
  --fast-list
```

### 4. Restore tapes from Glacier Deep Archive (DR / out-of-band admin)

Because `DEEP_ARCHIVE` objects require thawing before download (12h Standard or 48h Bulk — Bulk costs `$0.0025/GB` vs `$0.02/GB` Standard), run with an AWS
admin session:

```bash
BUCKET="$(terraform output -raw kasety_archive_bucket_name)"

# 1. Initiate Bulk restore (48h, cheapest) for a file (keeps temporary copy for 7 days):
aws s3api restore-object \
  --bucket "${BUCKET}" \
  --key "kasety/<filename>" \
  --restore-request '{"Days":7,"GlacierJobParameters":{"Tier":"Bulk"}}'

# 2. Check restore status (look for ongoing-request="false"):
aws s3api head-object --bucket "${BUCKET}" --key "kasety/<filename>" --query Restore

# 3. Download once thawed:
aws s3 cp "s3://${BUCKET}/kasety/<filename>" "./<filename>"
```

## Validation

```bash
terraform fmt -check -recursive terraform/
terraform -chdir=terraform/aws-backups init -backend=false -lockfile=readonly
terraform -chdir=terraform/aws-backups validate
trivy config --severity HIGH,CRITICAL --ignorefile terraform/aws-backups/.trivyignore.yaml terraform/aws-backups
```

variable "project_name" {
  description = "Project prefix used in bucket names, IAM resources, and AWS Cost Allocation Tags."
  type        = string
  default     = "homelab"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,20}[a-z0-9]$", var.project_name))
    error_message = "project_name must be 3-22 lowercase alphanumeric characters or hyphens."
  }
}

variable "aws_region" {
  description = "AWS region for backup buckets (eu-north-1 Stockholm gives US-East-equivalent S3/Glacier pricing with low EU latency)."
  type        = string
  default     = "eu-north-1"

  validation {
    condition     = can(regex("^[a-z]{2}-[a-z]+-[0-9]$", var.aws_region))
    error_message = "aws_region must be a valid AWS region identifier (e.g. eu-north-1)."
  }
}

variable "github_repository" {
  description = "GitHub repository tag value recorded on AWS resources."
  type        = string
  default     = "marcinjurczak/homelab"

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "github_repository must be in 'owner/repo' format."
  }
}

variable "enable_kms_encryption" {
  description = "Use a dedicated KMS CMK with automatic rotation ($1/month) instead of SSE-S3 AES256 ($0/month). SSE-C is always blocked."
  type        = bool
  default     = false
}

variable "enable_cluster_object_lock" {
  description = "Apply default S3 Object Lock retention to the cluster-backups bucket. Defaults to false because k3s etcd-snapshot (minio-go) and Longhorn backupstore do not attach Content-MD5 / x-amz-checksum-* headers on multipart UploadPart requests required by Object Lock default retention; versioning + Deny s3:DeleteObjectVersion provide ransomware protection instead."
  type        = bool
  default     = false
}

variable "cluster_object_lock_mode" {
  description = "S3 Object Lock default retention mode for cluster-backups ('GOVERNANCE' recommended so root/admin can recover from misconfig; 'COMPLIANCE' is irreversible)."
  type        = string
  default     = "GOVERNANCE"

  validation {
    condition     = contains(["GOVERNANCE", "COMPLIANCE"], var.cluster_object_lock_mode)
    error_message = "cluster_object_lock_mode must be GOVERNANCE or COMPLIANCE."
  }
}

variable "cluster_object_lock_days" {
  description = "Default S3 Object Lock retention in days for cluster-backups (CNPG, Longhorn, etcd)."
  type        = number
  default     = 14

  validation {
    condition     = var.cluster_object_lock_days >= 1 && var.cluster_object_lock_days <= 365 && floor(var.cluster_object_lock_days) == var.cluster_object_lock_days
    error_message = "cluster_object_lock_days must be a whole number between 1 and 365."
  }
}

variable "cluster_noncurrent_retention_days" {
  description = "Days to retain noncurrent object versions in cluster-backups before lifecycle expiration (should exceed cluster_object_lock_days)."
  type        = number
  default     = 35

  validation {
    condition     = var.cluster_noncurrent_retention_days >= 1 && var.cluster_noncurrent_retention_days <= 730 && floor(var.cluster_noncurrent_retention_days) == var.cluster_noncurrent_retention_days
    error_message = "cluster_noncurrent_retention_days must be a whole number between 1 and 730."
  }
}

variable "kasety_object_lock_mode" {
  description = "S3 Object Lock default retention mode for kasety-archive ('GOVERNANCE' recommended; 'COMPLIANCE' cannot be shortened even by AWS root)."
  type        = string
  default     = "GOVERNANCE"

  validation {
    condition     = contains(["GOVERNANCE", "COMPLIANCE"], var.kasety_object_lock_mode)
    error_message = "kasety_object_lock_mode must be GOVERNANCE or COMPLIANCE."
  }
}

variable "kasety_object_lock_days" {
  description = "Default S3 Object Lock retention in days for kasety-archive (180 days matches Glacier Deep Archive minimum billing duration)."
  type        = number
  default     = 180

  validation {
    condition     = var.kasety_object_lock_days >= 180 && var.kasety_object_lock_days <= 3650 && floor(var.kasety_object_lock_days) == var.kasety_object_lock_days
    error_message = "kasety_object_lock_days must be a whole number between 180 (Glacier Deep Archive minimum) and 3650."
  }
}

variable "kasety_noncurrent_retention_days" {
  description = "Days to retain noncurrent object versions in kasety-archive before lifecycle expiration (>= 180 avoids Glacier Deep Archive early-deletion charges)."
  type        = number
  default     = 180

  validation {
    condition     = var.kasety_noncurrent_retention_days >= 180 && var.kasety_noncurrent_retention_days <= 3650 && floor(var.kasety_noncurrent_retention_days) == var.kasety_noncurrent_retention_days
    error_message = "kasety_noncurrent_retention_days must be a whole number between 180 and 3650."
  }
}

variable "allowed_source_cidrs" {
  description = "Optional list of public IPv4 CIDRs allowed to use the backup IAM credentials (e.g. ['203.0.113.10/32']). Leave empty for dynamic residential ISP IPs."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for cidr in var.allowed_source_cidrs : can(cidrhost(cidr, 0))])
    error_message = "Every entry in allowed_source_cidrs must be a valid CIDR block (e.g. '203.0.113.10/32')."
  }
}

variable "budget_alert_email" {
  description = "Optional email address for the homelab-backups monthly AWS Budget alert ($0/month). Leave empty to skip creating the budget."
  type        = string
  default     = ""
  sensitive   = true

  validation {
    condition     = var.budget_alert_email == "" || can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.budget_alert_email))
    error_message = "budget_alert_email must be empty or a valid email address."
  }
}

variable "budget_limit_usd" {
  description = "Monthly USD threshold for the homelab AWS Budget cost guardrail."
  type        = string
  default     = "5"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]{1,2})?$", var.budget_limit_usd)) && tonumber(var.budget_limit_usd) > 0
    error_message = "budget_limit_usd must be a positive numeric USD amount (e.g. '5' or '2.50')."
  }
}

variable "manage_cost_allocation_tag" {
  description = "Declaratively activate the 'Project' User-Defined Cost Allocation Tag in AWS Cost Explorer so the Project=homelab budget filter tracks real spend instead of $0.00."
  type        = bool
  default     = true
}

check "budget_alert_email_configured" {
  assert {
    condition     = var.budget_alert_email != ""
    error_message = "budget_alert_email is empty; the $0/month AWS Budgets cost guardrail will NOT be created. Set budget_alert_email in terraform.tfvars or TF_VAR_budget_alert_email."
  }
}

check "cluster_noncurrent_exceeds_lock" {
  assert {
    condition     = !var.enable_cluster_object_lock || var.cluster_noncurrent_retention_days >= var.cluster_object_lock_days
    error_message = "cluster_noncurrent_retention_days should be >= cluster_object_lock_days so lifecycle expiration does not attempt to delete locked versions."
  }
}

check "kasety_noncurrent_exceeds_lock" {
  assert {
    condition     = var.kasety_noncurrent_retention_days >= var.kasety_object_lock_days
    error_message = "kasety_noncurrent_retention_days should be >= kasety_object_lock_days."
  }
}

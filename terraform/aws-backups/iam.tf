# ------------------------------------------------------------------------------
# Least-Privilege IAM Users & Groups (One Isolated Identity Per Backup Tool)
#
# Access keys are intentionally NOT created by Terraform so plaintext secret
# access keys are never written into terraform.tfstate. Provision keys via
# `aws iam create-access-key` directly into SOPS-encrypted Kubernetes Secrets
# (see README.md).
# ------------------------------------------------------------------------------

locals {
  cluster_workloads = {
    cnpg = {
      prefix            = "cnpg"
      description       = "CloudNativePG PostgreSQL base backups and WAL archiving"
      allow_head_bucket = false
    }
    longhorn = {
      prefix            = "longhorn"
      description       = "Longhorn Tier 0-2 incremental PVC backups"
      allow_head_bucket = false
    }
    etcd = {
      prefix            = "etcd"
      description       = "k3s control-plane embedded etcd snapshots"
      # Keep true: k3s etcd-snapshot (minio-go BucketExists) calls HeadBucket without s3:prefix.
      # To eliminate prefix-less listing for etcd, move etcd into a dedicated S3 bucket.
      allow_head_bucket = true
    }
  }
}

# --- Cluster Backup IAM Users (cnpg, longhorn, etcd) --------------------------

resource "aws_iam_user" "cnpg" {
  name = "${var.project_name}-backup-cnpg"
  path = "/homelab-backups/"
}

resource "aws_iam_user" "longhorn" {
  name = "${var.project_name}-backup-longhorn"
  path = "/homelab-backups/"
}

resource "aws_iam_user" "etcd" {
  name = "${var.project_name}-backup-etcd"
  path = "/homelab-backups/"
}

resource "aws_iam_user" "kasety" {
  name = "${var.project_name}-backup-kasety"
  path = "/homelab-backups/"
}

resource "aws_iam_group" "cluster_workload" {
  for_each = local.cluster_workloads

  name = "${var.project_name}-backup-${each.key}"
  path = "/homelab-backups/"
}

resource "aws_iam_user_group_membership" "cnpg" {
  user   = aws_iam_user.cnpg.name
  groups = [aws_iam_group.cluster_workload["cnpg"].name]
}

resource "aws_iam_user_group_membership" "longhorn" {
  user   = aws_iam_user.longhorn.name
  groups = [aws_iam_group.cluster_workload["longhorn"].name]
}

resource "aws_iam_user_group_membership" "etcd" {
  user   = aws_iam_user.etcd.name
  groups = [aws_iam_group.cluster_workload["etcd"].name]
}

data "aws_iam_policy_document" "cluster_workload" {
  for_each = local.cluster_workloads

  # s3:GetBucketLocation never populates s3:prefix, so it must live outside the prefix condition.
  statement {
    sid       = "GetClusterBucketLocation"
    effect    = "Allow"
    actions   = ["s3:GetBucketLocation"]
    resources = [aws_s3_bucket.cluster.arn]

    dynamic "condition" {
      for_each = length(var.allowed_source_cidrs) > 0 ? [1] : []
      content {
        test     = "IpAddress"
        variable = "aws:SourceIp"
        values   = var.allowed_source_cidrs
      }
    }
  }

  # Strict StringLike prevents prefix-less ListObjectsV2 enumeration across sibling
  # prefixes. allow_head_bucket = true uses StringLikeIfExists only for clients
  # (currently etcd/minio-go) that require HeadBucket (which omits s3:prefix).
  statement {
    sid       = "ListOwnPrefixOnly"
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.cluster.arn]

    condition {
      test     = each.value.allow_head_bucket ? "StringLikeIfExists" : "StringLike"
      variable = "s3:prefix"
      values   = [each.value.prefix, "${each.value.prefix}/*"]
    }

    dynamic "condition" {
      for_each = length(var.allowed_source_cidrs) > 0 ? [1] : []
      content {
        test     = "IpAddress"
        variable = "aws:SourceIp"
        values   = var.allowed_source_cidrs
      }
    }
  }

  statement {
    sid    = "ReadWriteOwnPrefixOnly"
    effect = "Allow"
    actions = [
      "s3:AbortMultipartUpload",
      "s3:DeleteObject",
      "s3:GetObject",
      "s3:ListMultipartUploadParts",
      "s3:PutObject",
    ]
    resources = ["${aws_s3_bucket.cluster.arn}/${each.value.prefix}/*"]

    dynamic "condition" {
      for_each = length(var.allowed_source_cidrs) > 0 ? [1] : []
      content {
        test     = "IpAddress"
        variable = "aws:SourceIp"
        values   = var.allowed_source_cidrs
      }
    }
  }

  dynamic "statement" {
    for_each = var.enable_kms_encryption ? [1] : []
    content {
      sid    = "UseBackupKmsKey"
      effect = "Allow"
      actions = [
        "kms:Decrypt",
        "kms:DescribeKey",
        "kms:Encrypt",
        "kms:GenerateDataKey",
        "kms:ReEncryptFrom",
        "kms:ReEncryptTo",
      ]
      resources = [aws_kms_key.backups[0].arn]

      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["s3.${var.aws_region}.amazonaws.com"]
      }

      dynamic "condition" {
        for_each = length(var.allowed_source_cidrs) > 0 ? [1] : []
        content {
          test     = "IpAddress"
          variable = "aws:SourceIp"
          values   = var.allowed_source_cidrs
        }
      }
    }
  }
}

resource "aws_iam_group_policy" "cluster_workload" {
  for_each = local.cluster_workloads

  name   = "${var.project_name}-backup-${each.key}-s3-policy"
  group  = aws_iam_group.cluster_workload[each.key].name
  policy = data.aws_iam_policy_document.cluster_workload[each.key].json
}

# --- Kasety Archive IAM Group (Strictly Append-Only / Write-Once) -------------

resource "aws_iam_group" "kasety" {
  name = "${var.project_name}-backup-kasety"
  path = "/homelab-backups/"
}

resource "aws_iam_user_group_membership" "kasety" {
  user   = aws_iam_user.kasety.name
  groups = [aws_iam_group.kasety.name]
}

data "aws_iam_policy_document" "kasety" {
  statement {
    sid       = "GetKasetyBucketLocation"
    effect    = "Allow"
    actions   = ["s3:GetBucketLocation"]
    resources = [aws_s3_bucket.kasety.arn]

    dynamic "condition" {
      for_each = length(var.allowed_source_cidrs) > 0 ? [1] : []
      content {
        test     = "IpAddress"
        variable = "aws:SourceIp"
        values   = var.allowed_source_cidrs
      }
    }
  }

  # Strict StringLike prevents prefix-less ListObjectsV2 calls; safe because
  # kasety-s3-archive passes --s3-no-check-bucket --s3-no-head and never calls HeadBucket.
  statement {
    sid       = "ListKasetyPrefixOnly"
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.kasety.arn]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["kasety", "kasety/*"]
    }

    dynamic "condition" {
      for_each = length(var.allowed_source_cidrs) > 0 ? [1] : []
      content {
        test     = "IpAddress"
        variable = "aws:SourceIp"
        values   = var.allowed_source_cidrs
      }
    }
  }

  # Append-only sync: PutObject + metadata inspection for rclone/aws s3 sync diffing.
  # Zero DeleteObject, zero DeleteObjectVersion, zero GetObject, zero RestoreObject.
  # Restores must be initiated out-of-band by an AWS administrator.
  statement {
    sid    = "AppendOnlyKasetyUpload"
    effect = "Allow"
    actions = [
      "s3:AbortMultipartUpload",
      "s3:GetObjectAttributes",
      "s3:ListMultipartUploadParts",
      "s3:PutObject",
    ]
    resources = ["${aws_s3_bucket.kasety.arn}/kasety/*"]

    dynamic "condition" {
      for_each = length(var.allowed_source_cidrs) > 0 ? [1] : []
      content {
        test     = "IpAddress"
        variable = "aws:SourceIp"
        values   = var.allowed_source_cidrs
      }
    }
  }

  # S3 SSE-KMS multipart uploads (>5 MB) require both kms:GenerateDataKey and kms:Decrypt;
  # scoped to S3 via kms:ViaService, and the user still has zero s3:GetObject/s3:RestoreObject.
  dynamic "statement" {
    for_each = var.enable_kms_encryption ? [1] : []
    content {
      sid    = "EncryptWithBackupKmsKey"
      effect = "Allow"
      actions = [
        "kms:Decrypt",
        "kms:DescribeKey",
        "kms:Encrypt",
        "kms:GenerateDataKey",
      ]
      resources = [aws_kms_key.backups[0].arn]

      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["s3.${var.aws_region}.amazonaws.com"]
      }

      dynamic "condition" {
        for_each = length(var.allowed_source_cidrs) > 0 ? [1] : []
        content {
          test     = "IpAddress"
          variable = "aws:SourceIp"
          values   = var.allowed_source_cidrs
        }
      }
    }
  }
}

resource "aws_iam_group_policy" "kasety" {
  name   = "${var.project_name}-backup-kasety-append-only"
  group  = aws_iam_group.kasety.name
  policy = data.aws_iam_policy_document.kasety.json
}

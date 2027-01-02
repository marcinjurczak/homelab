data "aws_caller_identity" "current" {}

locals {
  account_id          = data.aws_caller_identity.current.account_id
  cluster_bucket_name = "${var.project_name}-cluster-backups-${local.account_id}-${var.aws_region}"
  kasety_bucket_name  = "${var.project_name}-kasety-archive-${local.account_id}-${var.aws_region}"
  sse_algorithm       = var.enable_kms_encryption ? "aws:kms" : "AES256"
}

# Optional dedicated KMS CMK ($1/month) when var.enable_kms_encryption = true.
# Default is SSE-S3 AES256 ($0/month) with SSE-C explicitly blocked.
resource "aws_kms_key" "backups" {
  count = var.enable_kms_encryption ? 1 : 0

  description             = "KMS CMK for ${var.project_name} S3 DR backup buckets"
  deletion_window_in_days = 30
  enable_key_rotation     = true

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "backups" {
  count = var.enable_kms_encryption ? 1 : 0

  name          = "alias/${var.project_name}-dr-backups"
  target_key_id = aws_kms_key.backups[0].key_id
}

# ------------------------------------------------------------------------------
# Bucket 1: Active Cluster Backups (S3 Standard + Object Lock)
# Prefixes: cnpg/ (PostgreSQL base backups + WAL), longhorn/ (Tier 0-2 PVCs), etcd/ (k3s snapshots)
# ------------------------------------------------------------------------------
resource "aws_s3_bucket" "cluster" {
  bucket              = local.cluster_bucket_name
  force_destroy       = false
  object_lock_enabled = true

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_ownership_controls" "cluster" {
  bucket = aws_s3_bucket.cluster.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "cluster" {
  bucket = aws_s3_bucket.cluster.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "cluster" {
  bucket = aws_s3_bucket.cluster.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "cluster" {
  bucket = aws_s3_bucket.cluster.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = local.sse_algorithm
      kms_master_key_id = var.enable_kms_encryption ? aws_kms_key.backups[0].arn : null
    }
    bucket_key_enabled       = var.enable_kms_encryption
    blocked_encryption_types = ["SSE-C"]
  }
}

resource "aws_s3_bucket_object_lock_configuration" "cluster" {
  count = var.enable_cluster_object_lock ? 1 : 0

  bucket     = aws_s3_bucket.cluster.id
  depends_on = [aws_s3_bucket_versioning.cluster]

  rule {
    default_retention {
      mode = var.cluster_object_lock_mode
      days = var.cluster_object_lock_days
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "cluster" {
  bucket     = aws_s3_bucket.cluster.id
  depends_on = [aws_s3_bucket_versioning.cluster]

  rule {
    id     = "cleanup-noncurrent-cluster-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = var.cluster_noncurrent_retention_days
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  rule {
    id     = "cleanup-expired-cluster-delete-markers"
    status = "Enabled"

    filter {}

    expiration {
      expired_object_delete_marker = true
    }
  }
}

data "aws_iam_policy_document" "cluster_bucket_policy" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    resources = [
      aws_s3_bucket.cluster.arn,
      "${aws_s3_bucket.cluster.arn}/*",
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  # Reject uploads that pass a mismatched SSE header while allowing clients (k3s,
  # Longhorn, barman-cloud) that omit the header to inherit bucket default encryption.
  # Null = false is required because StringNotEquals evaluates to true when a key is absent.
  statement {
    sid     = "DenyIncorrectEncryptionHeader"
    effect  = "Deny"
    actions = ["s3:PutObject"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    resources = ["${aws_s3_bucket.cluster.arn}/*"]

    condition {
      test     = "Null"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["false"]
    }

    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption"
      values   = [local.sse_algorithm]
    }
  }

  # When KMS CMK encryption is enabled, reject uploads specifying a different KMS key.
  dynamic "statement" {
    for_each = var.enable_kms_encryption ? [1] : []
    content {
      sid     = "DenyWrongKmsKey"
      effect  = "Deny"
      actions = ["s3:PutObject"]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      resources = ["${aws_s3_bucket.cluster.arn}/*"]

      condition {
        test     = "Null"
        variable = "s3:x-amz-server-side-encryption-aws-kms-key-id"
        values   = ["false"]
      }

      condition {
        test     = "StringNotEquals"
        variable = "s3:x-amz-server-side-encryption-aws-kms-key-id"
        values = [
          aws_kms_key.backups[0].arn,
          aws_kms_key.backups[0].key_id,
        ]
      }
    }
  }

  statement {
    sid    = "DenyObjectLockAndLifecycleTamperingByBackupUsers"
    effect = "Deny"
    actions = [
      "s3:BypassGovernanceRetention",
      "s3:DeleteObjectVersion",
      "s3:PutBucketObjectLockConfiguration",
      "s3:PutLifecycleConfiguration",
      "s3:PutObjectLegalHold",
      "s3:PutObjectRetention",
    ]

    principals {
      type = "AWS"
      identifiers = [
        aws_iam_user.cnpg.arn,
        aws_iam_user.longhorn.arn,
        aws_iam_user.etcd.arn,
      ]
    }

    resources = [
      aws_s3_bucket.cluster.arn,
      "${aws_s3_bucket.cluster.arn}/*",
    ]
  }
}

resource "aws_s3_bucket_policy" "cluster" {
  bucket     = aws_s3_bucket.cluster.id
  policy     = data.aws_iam_policy_document.cluster_bucket_policy.json
  depends_on = [aws_s3_bucket_public_access_block.cluster]
}

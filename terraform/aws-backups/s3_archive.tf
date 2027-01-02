# ------------------------------------------------------------------------------
# Bucket 2: Homemade Old Tapes Cold Archive (Glacier Deep Archive + Object Lock)
# Source: media PVC -> kasety/ subdirectory (append-only from cluster/NAS)
# ------------------------------------------------------------------------------
resource "aws_s3_bucket" "kasety" {
  bucket              = local.kasety_bucket_name
  force_destroy       = false
  object_lock_enabled = true

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_ownership_controls" "kasety" {
  bucket = aws_s3_bucket.kasety.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "kasety" {
  bucket = aws_s3_bucket.kasety.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "kasety" {
  bucket = aws_s3_bucket.kasety.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "kasety" {
  bucket = aws_s3_bucket.kasety.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = local.sse_algorithm
      kms_master_key_id = var.enable_kms_encryption ? aws_kms_key.backups[0].arn : null
    }
    bucket_key_enabled       = var.enable_kms_encryption
    blocked_encryption_types = ["SSE-C"]
  }
}

resource "aws_s3_bucket_object_lock_configuration" "kasety" {
  bucket     = aws_s3_bucket.kasety.id
  depends_on = [aws_s3_bucket_versioning.kasety]

  rule {
    default_retention {
      mode = var.kasety_object_lock_mode
      days = var.kasety_object_lock_days
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "kasety" {
  bucket     = aws_s3_bucket.kasety.id
  depends_on = [aws_s3_bucket_versioning.kasety]

  # Safety net: automatically transition any object >= 128 KiB uploaded without
  # --storage-class DEEP_ARCHIVE straight into Glacier Deep Archive on day 0.
  # Smaller manifest/metadata files remain in Standard to avoid 40 KB Glacier metadata overhead.
  rule {
    id     = "transition-kasety-to-deep-archive"
    status = "Enabled"

    filter {
      object_size_greater_than = 131072
    }

    transition {
      days          = 0
      storage_class = "DEEP_ARCHIVE"
    }

    noncurrent_version_transition {
      noncurrent_days = 0
      storage_class   = "DEEP_ARCHIVE"
    }
  }

  rule {
    id     = "cleanup-noncurrent-kasety-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = var.kasety_noncurrent_retention_days
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  rule {
    id     = "cleanup-expired-kasety-delete-markers"
    status = "Enabled"

    filter {}

    expiration {
      expired_object_delete_marker = true
    }
  }
}

data "aws_iam_policy_document" "kasety_bucket_policy" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    resources = [
      aws_s3_bucket.kasety.arn,
      "${aws_s3_bucket.kasety.arn}/*",
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  # Reject uploads that pass a mismatched SSE header while allowing clients (rclone)
  # that omit the header to inherit bucket default encryption.
  # Null = false is required because StringNotEquals evaluates to true when a key is absent.
  statement {
    sid     = "DenyIncorrectEncryptionHeader"
    effect  = "Deny"
    actions = ["s3:PutObject"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    resources = ["${aws_s3_bucket.kasety.arn}/*"]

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

      resources = ["${aws_s3_bucket.kasety.arn}/*"]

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

  # Strict append-only guardrail: the automated kasety sync user can NEVER
  # delete objects, delete versions, bypass Object Lock, or alter lifecycle rules.
  statement {
    sid    = "DenyDeletionAndLockTamperingByKasetySyncUser"
    effect = "Deny"
    actions = [
      "s3:BypassGovernanceRetention",
      "s3:DeleteObject",
      "s3:DeleteObjectVersion",
      "s3:PutBucketObjectLockConfiguration",
      "s3:PutLifecycleConfiguration",
      "s3:PutObjectLegalHold",
      "s3:PutObjectRetention",
      "s3:RestoreObject",
    ]

    principals {
      type        = "AWS"
      identifiers = [aws_iam_user.kasety.arn]
    }

    resources = [
      aws_s3_bucket.kasety.arn,
      "${aws_s3_bucket.kasety.arn}/*",
    ]
  }
}

resource "aws_s3_bucket_policy" "kasety" {
  bucket     = aws_s3_bucket.kasety.id
  policy     = data.aws_iam_policy_document.kasety_bucket_policy.json
  depends_on = [aws_s3_bucket_public_access_block.kasety]
}

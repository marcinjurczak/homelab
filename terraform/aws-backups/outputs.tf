output "aws_region" {
  description = "AWS region hosting the backup buckets."
  value       = var.aws_region
}

output "cluster_backups_bucket_name" {
  description = "S3 Standard + Object Lock bucket name for CNPG, Longhorn, and k3s etcd backups."
  value       = aws_s3_bucket.cluster.bucket
}

output "cluster_backups_bucket_arn" {
  description = "ARN of the cluster backups S3 bucket."
  value       = aws_s3_bucket.cluster.arn
}

output "cluster_backup_prefixes" {
  description = "Isolated S3 URI prefixes for each cluster backup workload."
  value = {
    cnpg     = "s3://${aws_s3_bucket.cluster.bucket}/cnpg"
    longhorn = "s3://${aws_s3_bucket.cluster.bucket}@${var.aws_region}/longhorn"
    etcd     = "s3://${aws_s3_bucket.cluster.bucket}/etcd"
  }
}

output "kasety_archive_bucket_name" {
  description = "S3 Glacier Deep Archive + Object Lock bucket name for media/kasety homemade tapes."
  value       = aws_s3_bucket.kasety.bucket
}

output "kasety_archive_bucket_arn" {
  description = "ARN of the kasety cold archive S3 bucket."
  value       = aws_s3_bucket.kasety.arn
}

output "iam_user_names" {
  description = "Dedicated least-privilege IAM usernames (create access keys out-of-band directly into SOPS secrets)."
  value = {
    cnpg     = aws_iam_user.cnpg.name
    longhorn = aws_iam_user.longhorn.name
    etcd     = aws_iam_user.etcd.name
    kasety   = aws_iam_user.kasety.name
  }
}

output "kms_key_arn" {
  description = "Optional KMS CMK ARN when enable_kms_encryption = true (null when using $0/mo SSE-S3 AES256)."
  value       = var.enable_kms_encryption ? aws_kms_key.backups[0].arn : null
}

output "budget_guardrail_enabled" {
  description = "Whether the monthly AWS Budgets cost guardrail is active."
  value       = nonsensitive(var.budget_alert_email != "")
}

output "budget_name" {
  description = "Name of the AWS Budgets cost guardrail (null when budget_alert_email is unset)."
  value       = nonsensitive(var.budget_alert_email != "") ? aws_budgets_budget.homelab_backups[0].name : null
}

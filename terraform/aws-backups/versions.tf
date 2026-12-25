terraform {
  required_version = ">= 1.10.0, < 2.0.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.69"
    }
  }

  # Configured via `terraform init -backend-config=backend.hcl`
  # Uses Terraform 1.10+ native S3 state locking (no DynamoDB table required).
  backend "s3" {
    encrypt      = true
    use_lockfile = true
  }
}

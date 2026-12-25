provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = var.project_name
      Component = "dr-backups"
      ManagedBy = "terraform"
      Repo      = var.github_repository
    }
  }
}

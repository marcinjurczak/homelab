# Declaratively activate the 'Project' User-Defined Cost Allocation Tag so the
# Project=homelab budget filter tracks actual spend instead of $0.00.
# Requires IAM access to Billing data on the AWS root account (Cost Explorer API
# calls cost $0.01/request). On brand-new accounts, pass -var=manage_cost_allocation_tag=false
# on day 0 and flip to true after ~24h once tagged resources appear in Cost Explorer.
resource "aws_ce_cost_allocation_tag" "project" {
  count = var.budget_alert_email != "" && var.manage_cost_allocation_tag ? 1 : 0

  tag_key = "Project"
  status  = "Active"
}

# Free AWS Budgets cost guardrail ($0/month) scoped specifically to homelab-tagged
# resources via the Project Cost Allocation Tag (avoids colliding with account-wide
# Cost Anomaly Detection monitors managed in other stacks).
resource "aws_budgets_budget" "homelab_backups" {
  count = var.budget_alert_email != "" ? 1 : 0

  depends_on = [aws_ce_cost_allocation_tag.project]

  name         = "${var.project_name}-backups-monthly-cost-guardrail"
  budget_type  = "COST"
  limit_amount = var.budget_limit_usd
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = "TagKeyValue"
    values = ["user:Project$${var.project_name}"]
  }

  cost_types {
    include_credit             = false
    include_discount           = true
    include_other_subscription = true
    include_recurring          = true
    include_refund             = false
    include_subscription       = true
    include_support            = true
    include_tax                = true
    include_upfront            = true
    use_amortized              = false
    use_blended                = false
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 50
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.budget_alert_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.budget_alert_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.budget_alert_email]
  }
}

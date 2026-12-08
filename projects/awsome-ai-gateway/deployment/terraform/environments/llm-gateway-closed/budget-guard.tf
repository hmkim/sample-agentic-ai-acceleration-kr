# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# A12 — PoC 비용 가드: Amazon Bedrock 월 예산 + Budget Action(IAM Deny 부착) (관리형, 코드 0)
# ------------------------------------------------------------------------------
#  - 예산 필터 Service: Cost Explorer 실측(2026-08~10, 이 계정)에서 모델 추론 비용은 **"Amazon Bedrock Service"** 로,
#    소액이 "Amazon Bedrock" 으로 집계됐다("Amazon Bedrock AgentCore" 는 별도). "Amazon Bedrock" 하나만 걸면 추론 비용을
#    놓친다 → 두 서비스 이름을 모두 필터에 넣는다(변수 poc_budget_services).
#  - Budget Action: 실제 비용이 임계(%)를 넘으면 IRSA 게이트웨이 역할에 Deny 정책을 자동 부착(APPLY_IAM_POLICY, AUTOMATIC).
#    ⚠️ Budgets 집계는 하루 2~3회 → **수 시간 지연 하드스톱**. 실시간은 게이트웨이 팀 예산 HARD_BLOCK.
#  - 해제(런북): 액션 상태를 되돌리거나 `aws iam detach-role-policy --role-name <IRSA> --policy-arn <deny>` 1회.
#  - 과금: 액션 있는 예산 2개까지 무료(이 계정 현재 0개), 이후 $0.10/일.
# ==============================================================================

variable "poc_budget_services" {
  description = "예산 Service 필터(Cost Explorer SERVICE 차원 값). 계정마다 다를 수 있다 — `aws ce get-dimension-values --dimension SERVICE --search-string Bedrock` 으로 확인."
  type        = list(string)
  default     = ["Amazon Bedrock", "Amazon Bedrock Service"]
}

locals {
  # IRSA 게이트웨이 역할 이름(irsa 모듈 role_name 규칙과 동일) — module.irsa 출력 대신 이름으로 조립(-target 격리).
  gateway_irsa_role_name = "${var.project}-${var.environment}-gateway-proxy-bedrock"
  poc_budget_name        = "${local.cluster_name}-bedrock-poc"
}

resource "aws_budgets_budget" "bedrock_poc" {
  count = var.enable_poc_budget_guard ? 1 : 0

  name         = local.poc_budget_name
  budget_type  = "COST"
  limit_amount = tostring(var.poc_budget_limit_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = "Service"
    values = var.poc_budget_services
  }

  cost_types {
    include_credit             = false
    include_refund             = false
    include_discount           = true
    include_tax                = false
    include_subscription       = true
    include_support            = false
    include_upfront            = true
    include_recurring          = true
    include_other_subscription = true
    use_amortized              = false
    use_blended                = false
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = var.budget_notification_emails
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = var.budget_notification_emails
  }

  lifecycle {
    precondition {
      condition     = length(var.budget_notification_emails) > 0
      error_message = "enable_poc_budget_guard = true 면 budget_notification_emails 에 구독 이메일이 1개 이상 필요합니다(tfvars)."
    }
  }

  tags = merge(var.tags, { Component = "A12-budget-guard" })
}

# 임계 초과 시 IRSA 역할에 붙는 Deny — Bedrock 호출만 막는다(게이트웨이의 다른 권한·헬스체크는 유지).
data "aws_iam_policy_document" "bedrock_deny" {
  count = var.enable_poc_budget_guard ? 1 : 0
  statement {
    sid       = "PocBudgetExceededDenyBedrockInvoke"
    effect    = "Deny"
    actions   = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream", "bedrock:Converse", "bedrock:ConverseStream", "bedrock-mantle:CreateInference"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "bedrock_deny" {
  count       = var.enable_poc_budget_guard ? 1 : 0
  name        = "${local.cluster_name}-poc-budget-deny-bedrock"
  description = "Attached by AWS Budgets action when the PoC Bedrock budget is exceeded; detach to restore (or lower usage and wait for the next period)"
  policy      = data.aws_iam_policy_document.bedrock_deny[0].json
  tags        = merge(var.tags, { Component = "A12-budget-guard" })
}

# Budgets 서비스 역할 — 정확히 이 Deny 정책을, 정확히 IRSA 역할에만 붙이고 뗄 수 있다.
data "aws_iam_policy_document" "budgets_trust" {
  count = var.enable_poc_budget_guard ? 1 : 0
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["budgets.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

data "aws_iam_policy_document" "budgets_action" {
  count = var.enable_poc_budget_guard ? 1 : 0
  statement {
    sid       = "AttachDetachDenyOnGatewayRole"
    effect    = "Allow"
    actions   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
    resources = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${local.gateway_irsa_role_name}"]
    condition {
      test     = "ArnEquals"
      variable = "iam:PolicyARN"
      values   = [aws_iam_policy.bedrock_deny[0].arn]
    }
  }
  statement {
    sid       = "ReadGatewayRole"
    effect    = "Allow"
    actions   = ["iam:GetRole", "iam:ListAttachedRolePolicies", "iam:GetPolicy"]
    resources = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${local.gateway_irsa_role_name}", aws_iam_policy.bedrock_deny[0].arn]
  }
}

resource "aws_iam_role" "budgets_action" {
  count              = var.enable_poc_budget_guard ? 1 : 0
  name               = "${local.cluster_name}-poc-budget-action"
  description        = "AWS Budgets action execution role: attach/detach the PoC deny policy on the gateway IRSA role"
  assume_role_policy = data.aws_iam_policy_document.budgets_trust[0].json
  tags               = merge(var.tags, { Component = "A12-budget-guard" })
}

resource "aws_iam_role_policy" "budgets_action" {
  count  = var.enable_poc_budget_guard ? 1 : 0
  name   = "${local.cluster_name}-poc-budget-action"
  role   = aws_iam_role.budgets_action[0].id
  policy = data.aws_iam_policy_document.budgets_action[0].json
}

resource "aws_budgets_budget_action" "bedrock_poc" {
  count = var.enable_poc_budget_guard ? 1 : 0

  budget_name        = aws_budgets_budget.bedrock_poc[0].name
  action_type        = "APPLY_IAM_POLICY"
  approval_model     = var.poc_budget_action_approval_model
  notification_type  = "ACTUAL"
  execution_role_arn = aws_iam_role.budgets_action[0].arn

  action_threshold {
    action_threshold_type  = "PERCENTAGE"
    action_threshold_value = var.poc_budget_action_threshold_pct
  }

  definition {
    iam_action_definition {
      policy_arn = aws_iam_policy.bedrock_deny[0].arn
      roles      = [local.gateway_irsa_role_name]
    }
  }

  dynamic "subscriber" {
    for_each = var.budget_notification_emails
    content {
      address           = subscriber.value
      subscription_type = "EMAIL"
    }
  }

  depends_on = [aws_iam_role_policy.budgets_action]
}

output "poc_budget_name" {
  value = var.enable_poc_budget_guard ? aws_budgets_budget.bedrock_poc[0].name : null
}

output "poc_budget_deny_policy_arn" {
  value = var.enable_poc_budget_guard ? aws_iam_policy.bedrock_deny[0].arn : null
}

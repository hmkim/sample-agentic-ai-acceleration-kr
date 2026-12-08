# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# A4 — CloudWatch Logs 데이터 보호 정책(조회 시 PII 마스킹) (modules/log-data-protection)
# ------------------------------------------------------------------------------
# 대상 = A1 앱 로그 그룹(들) ∪ (A3 ON 이면) 서울 invocation 로그 그룹. 그룹 이름은 결정적이라 이름으로 조립하고,
# 생성 순서만 depends_on 으로 건다(정책은 그룹이 있어야 붙는다). 원문 조회 = audit-reader(data-api.tf) 의 logs:Unmask.
# ==============================================================================

locals {
  dpp_log_group_names = toset(concat(
    var.enable_app_log_router ? [for ns in local.app_log_namespaces : "/aws/eks/${local.cluster_name}/${ns}"] : [],
    var.enable_invocation_logging_seoul ? ["/aws/bedrock/modelinvocations"] : [],
  ))
}

module "log_data_protection" {
  count  = var.enable_log_data_protection ? 1 : 0
  source = "../../modules/log-data-protection"

  policy_name           = "${local.cluster_name}-pii-mask"
  log_group_names       = local.dpp_log_group_names
  account_regex_enabled = var.pii_regex_account_enabled

  depends_on = [module.app_log_router, module.bedrock_invocation_logging_seoul]
}

output "dpp_protected_log_groups" {
  value = var.enable_log_data_protection ? module.log_data_protection[0].protected_log_groups : []
}

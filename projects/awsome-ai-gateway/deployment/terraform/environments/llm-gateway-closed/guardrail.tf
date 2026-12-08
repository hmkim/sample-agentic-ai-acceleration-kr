# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# A5 — Bedrock Guardrail(민감정보 필터, 서울 리전 내 처리) (modules/bedrock-guardrail)
# ------------------------------------------------------------------------------
# 켜면: 가드레일 + 숫자 버전 1개 + IRSA bedrock:ApplyGuardrail Allow(main.tf module "irsa" 의 guardrail_arn 인자).
# 전달 자체는 B1(gateway-proxy env GUARDRAIL_ID/VERSION) 이 하고, 강제(A6)는 enforce_guardrail_iam.
# enable_guardrail_cross_region 은 provider >= 6.6.0 전까지 모듈 precondition 이 거부한다(설계 §13.3, 결과 문서 §6).
# ==============================================================================

module "bedrock_guardrail" {
  count  = var.enable_guardrail ? 1 : 0
  source = "../../modules/bedrock-guardrail"

  name                  = "${local.cluster_name}-pii"
  pii_action            = var.guardrail_pii_action
  regex_account_enabled = var.pii_regex_account_enabled

  enable_cross_region          = var.enable_guardrail_cross_region
  guardrail_profile_identifier = var.guardrail_profile_identifier
  version_description          = "managed-first S0 A5 — ${var.guardrail_pii_action}, regex account=${var.pii_regex_account_enabled}"

  tags = merge(var.tags, { Component = "A5-guardrail" })
}

output "guardrail_id" {
  value = var.enable_guardrail ? module.bedrock_guardrail[0].guardrail_id : null
}

output "guardrail_arn" {
  value = var.enable_guardrail ? module.bedrock_guardrail[0].guardrail_arn : null
}

output "guardrail_version" {
  description = "gateway-proxy GUARDRAIL_VERSION 에 넣는 숫자 버전"
  value       = var.enable_guardrail ? module.bedrock_guardrail[0].guardrail_version : null
}

output "guardrail_version_arn" {
  description = "A6 조건키 값(<arn>:<version>)"
  value       = var.enable_guardrail ? module.bedrock_guardrail[0].guardrail_version_arn : null
}

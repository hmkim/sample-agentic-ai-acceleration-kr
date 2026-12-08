# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# A3 — 서울(ap-northeast-2) Bedrock model-invocation logging (modules/bedrock-invocation-logging 두 번째 인스턴스)
# ------------------------------------------------------------------------------
# ⚠️ 계정×리전 스위치: 켜면 같은 계정의 **모든 서울 Bedrock 호출 본문** 이 수집된다. 3단 게이트 뒤에만:
#    ① 결정 a3-seoul-switch = ON ② 사용자가 채팅으로 "같은 계정의 다른 서울 Bedrock 워크로드 확인"
#    ③ 적용 직전 `aws bedrock get-model-invocation-logging-configuration --region ap-northeast-2` 가 비어 있음.
# 기존 us-east-2 인스턴스(main.tf module "bedrock_invocation_logging", enabled=false)는 그대로 둔다.
# providers = { aws.logs = aws } 로 기본(서울) provider 를 **명시** 전달 — 모듈의 configuration_aliases 가 요구하는 형식.
# invocation log 의 input 은 가드레일과 무관하게 항상 원문 → A4 데이터 보호 정책이 이 로그 그룹에도 붙는다(log-data-protection.tf).
# S3 전량 사본(s3_delivery_enabled)은 A13 Athena 조인용 — enable_audit_athena 와 함께 켜진다. 사본은 원문(DPP 미적용).
# ==============================================================================

module "bedrock_invocation_logging_seoul" {
  source = "../../modules/bedrock-invocation-logging"
  providers = {
    aws.logs = aws
  }

  enabled     = var.enable_invocation_logging_seoul
  project     = var.project
  environment = var.environment

  log_region  = var.aws_region
  allow_seoul = true # 이 파일의 존재 자체가 의도 — 토글은 enable_invocation_logging_seoul

  log_retention_days        = var.audit_log_retention_days
  large_body_retention_days = var.audit_log_retention_days
  log_group_class           = var.invocation_log_class
  log_group_kms_key_arn     = var.enable_invocation_logging_seoul ? aws_kms_key.audit[0].arn : ""
  large_body_kms_key_arn    = var.enable_invocation_logging_seoul ? aws_kms_key.audit[0].arn : ""
  s3_delivery_enabled       = var.enable_audit_athena
  modalities                = ["text"]

  tags = merge(var.tags, { Component = "A3-invocation-logging-seoul" })
}

output "invocation_log_group_seoul" {
  value = module.bedrock_invocation_logging_seoul.log_group_name
}

output "invocation_log_bucket_seoul" {
  description = "큰 본문(large-data/) + (Athena ON) 전량 사본(invocations/) sidecar 버킷"
  value       = module.bedrock_invocation_logging_seoul.large_body_bucket
}

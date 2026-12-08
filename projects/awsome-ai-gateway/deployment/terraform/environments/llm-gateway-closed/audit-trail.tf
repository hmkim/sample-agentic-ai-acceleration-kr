# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# A2 — 감사용 CloudTrail + audit 버킷 (+ A13 Athena 워크그룹) (modules/audit-trail)
# ------------------------------------------------------------------------------
# 켜기 전 사전 체크(tests/managed/v00_preflight.sh): `aws cloudtrail describe-trails --include-shadow-trails` 가
# 비어 있지 않으면 이 trail 은 관리 이벤트의 **추가 사본**(유료, $2/10만 이벤트) 이다 — 사용자 결정 뒤 켠다.
# trail 이름은 audit-kms.tf 의 local.audit_trail_name 과 같다(키 정책 SourceArn 조건).
# audit-reader 역할(data-api.tf, A8)이 있으면 버킷 정책에 읽기 Allow 가 붙는다 → A8 apply 때 module.audit_trail 도 -target 에 포함.
# ==============================================================================

module "audit_trail" {
  count  = var.enable_cloudtrail ? 1 : 0
  source = "../../modules/audit-trail"

  name             = local.audit_trail_name
  bucket_name      = "${local.cluster_name}-audit-${data.aws_caller_identity.current.account_id}"
  kms_key_arn      = aws_kms_key.audit[0].arn
  retention_days   = var.audit_log_retention_days
  object_lock_days = var.cloudtrail_object_lock_days
  force_destroy    = !var.retain_audit_data

  audit_reader_role_arn = var.enable_data_api ? aws_iam_role.audit_reader[0].arn : ""
  # A10 V16: CloudWatch Logs 내보내기 목적지(cwl/). 보존 = audit_log_retention_days.
  cloudwatch_logs_export_prefix = "cwl"

  enable_athena                 = var.enable_audit_athena
  athena_workgroup_name         = "${local.cluster_name}-audit"
  athena_results_retention_days = 7

  tags = merge(var.tags, { Component = "A2-audit-trail" })
}

output "audit_trail_arn" {
  value = var.enable_cloudtrail ? module.audit_trail[0].trail_arn : null
}

output "audit_bucket_name" {
  value = var.enable_cloudtrail ? module.audit_trail[0].audit_bucket_name : null
}

output "audit_trail_s3_prefix" {
  description = "Athena cloudtrail_logs LOCATION"
  value       = var.enable_cloudtrail ? module.audit_trail[0].trail_s3_prefix : null
}

output "audit_athena_workgroup" {
  value = var.enable_cloudtrail && var.enable_audit_athena ? module.audit_trail[0].athena_workgroup_name : null
}

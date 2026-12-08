# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# A7 — 원장 S3 내보내기(Aurora 클러스터 직접, EventBridge Scheduler 일 1회) (modules/ledger-export)
# ------------------------------------------------------------------------------
# 켜면: ledger 버킷(KMS, lifecycle 7일), export 역할, Scheduler 역할·스케줄(KST 03:30). 코드/Lambda 0.
# 수동 1회 실행(V13 --write): aws rds start-export-task --export-task-identifier ledger-manual-<ts> --source-arn <cluster>
#   --s3-bucket-name <bucket> --s3-prefix ledger --iam-role-arn <export role> --kms-key-id <audit key> --export-only gateway.usage.usage_logs gateway.audit.audit_logs
# audit-kms.tf 키 정책: export.rds.amazonaws.com CreateGrant·DescribeKey(enable_ledger_export 조건부) — 같은 apply 에 포함.
# ==============================================================================

module "ledger_export" {
  count  = var.enable_ledger_export ? 1 : 0
  source = "../../modules/ledger-export"

  name                = "${local.cluster_name}-ledger"
  bucket_name         = local.ledger_bucket_name
  kms_key_arn         = aws_kms_key.audit[0].arn
  cluster_arn         = module.aurora.cluster_arn
  export_only         = var.ledger_export_tables
  schedule_expression = var.ledger_export_schedule
  retention_days      = 7
  force_destroy       = !var.retain_audit_data

  audit_reader_role_arn = var.enable_data_api ? aws_iam_role.audit_reader[0].arn : ""

  tags = merge(var.tags, { Component = "A7-ledger-export" })
}

output "ledger_bucket_name" {
  value = var.enable_ledger_export ? module.ledger_export[0].ledger_bucket_name : null
}

output "ledger_export_role_arn" {
  value = var.enable_ledger_export ? module.ledger_export[0].export_role_arn : null
}

output "ledger_s3_location" {
  value = var.enable_ledger_export ? module.ledger_export[0].s3_location : null
}

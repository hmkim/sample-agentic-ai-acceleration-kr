# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# 감사용 KMS CMK 1개 — A1 앱 로그 그룹 · A2 CloudTrail/audit 버킷 · A3 invocation 로그/버킷 ·
# A7 ledger 버킷·내보내기 · A13 Athena 결과. 키 하나로 통일(월 $1, 정책 한 곳 — 설계 §4.1).
# ------------------------------------------------------------------------------
# 키 정책 원칙
#  - 계정 root 에 kms:* → 이 계정의 IAM 정책(audit-reader 역할·운영자 역할)으로 사용 권한을 위임.
#    audit-reader 의 Decrypt/DescribeKey 는 역할 정책(data-api.tf)에서 부여한다.
#  - 서비스 주체 문장은 해당 토글이 켜진 것만 렌더링(불필요한 권한을 남기지 않는다).
#  - 서비스 문장마다 EncryptionContext / SourceArn 조건으로 "이 계정의 이 리소스" 로 한정.
#  - bedrock.amazonaws.com(GenerateDataKey) 문장은 A3 모듈 output(kms_key_policy_statement)을 그대로
#    포함한다(태스크 10, invocation-logging-seoul.tf).
# ==============================================================================

locals {
  audit_kms_enabled = anytrue([
    var.enable_app_log_router,
    var.enable_cloudtrail,
    var.enable_invocation_logging_seoul,
    var.enable_ledger_export,
    var.enable_audit_athena,
  ])

  # A2 trail 이름 — 키 정책 SourceArn 조건과 audit-trail 모듈이 같은 값을 쓴다(순환 의존 없이 ARN 조립).
  audit_trail_name = "${local.cluster_name}-audit"
  audit_trail_arn  = "arn:aws:cloudtrail:${var.aws_region}:${data.aws_caller_identity.current.account_id}:trail/${local.audit_trail_name}"

  # A3(서울 invocation logging) — bedrock.amazonaws.com 이 sidecar 버킷(SSE-KMS)·로그 그룹에 쓰기 위한 GenerateDataKey.
  # 모듈 output kms_key_policy_statement 와 같은 내용을 **루트에서 조립** 한다: 모듈은 이 키 ARN 을 입력으로 받으므로
  # 모듈 output 을 키 정책에 넣으면 순환 의존이 된다. 조건(SourceAccount·SourceArn 리전 한정)은 모듈 문장과 동일.
  audit_kms_extra_statements = var.enable_invocation_logging_seoul ? [
    {
      Sid       = "AllowBedrockLargeBodyEncryption"
      Effect    = "Allow"
      Principal = { Service = "bedrock.amazonaws.com" }
      Action    = ["kms:GenerateDataKey", "kms:Decrypt", "kms:DescribeKey"]
      Resource  = "*"
      Condition = {
        StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id }
        ArnLike      = { "aws:SourceArn" = "arn:aws:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:*" }
      }
    },
  ] : []

  audit_kms_statements = concat(
    [
      {
        Sid       = "EnableRootAndIamPolicies"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
    ],
    # CloudWatch Logs(앱 로그 그룹 A1 · invocation 로그 그룹 A3) — 이 계정·리전의 로그 그룹 컨텍스트만
    (var.enable_app_log_router || var.enable_invocation_logging_seoul) ? [
      {
        Sid       = "CloudWatchLogsUseKey"
        Effect    = "Allow"
        Principal = { Service = "logs.${var.aws_region}.amazonaws.com" }
        Action    = ["kms:Encrypt*", "kms:Decrypt*", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:Describe*"]
        Resource  = "*"
        Condition = {
          ArnLike = {
            "kms:EncryptionContext:aws:logs:arn" = "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:*"
          }
        }
      },
    ] : [],
    # CloudWatch Logs → S3 내보내기(A13 V16): SSE-KMS 버킷으로 내보낼 때 Logs 서비스 주체에 조건 없는 GenerateDataKey/Decrypt 필요
    # (docs S3ExportTasksConsole "Allow CWL Service Principal usage"; 위 로그 그룹 EncryptionContext 조건으로는 S3 PutObject 경로가 막힌다)
    var.enable_audit_athena ? [
      {
        Sid       = "CloudWatchLogsExportToS3"
        Effect    = "Allow"
        Principal = { Service = "logs.${var.aws_region}.amazonaws.com" }
        Action    = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource  = "*"
      },
    ] : [],
    # CloudTrail(A2) — 이 계정의 audit trail 만
    var.enable_cloudtrail ? [
      {
        Sid       = "CloudTrailEncryptLogs"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = ["kms:GenerateDataKey*"]
        Resource  = "*"
        Condition = {
          StringEquals = { "aws:SourceArn" = local.audit_trail_arn }
          StringLike   = { "kms:EncryptionContext:aws:cloudtrail:arn" = "arn:aws:cloudtrail:*:${data.aws_caller_identity.current.account_id}:trail/*" }
        }
      },
      {
        Sid       = "CloudTrailDescribeKey"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = ["kms:DescribeKey"]
        Resource  = "*"
        Condition = {
          StringEquals = { "aws:SourceArn" = local.audit_trail_arn }
        }
      },
    ] : [],
    # Aurora 클러스터 → S3 내보내기(A7): 문서 요구 = export.rds.amazonaws.com 의 CreateGrant·DescribeKey
    var.enable_ledger_export ? [
      {
        Sid       = "RdsExportCreateGrant"
        Effect    = "Allow"
        Principal = { Service = "export.rds.amazonaws.com" }
        Action    = ["kms:CreateGrant", "kms:DescribeKey"]
        Resource  = "*"
        Condition = {
          StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id }
        }
      },
    ] : [],
    # Bedrock invocation logging(A3) — 모듈 output 문장(태스크 10 에서 invocation-logging-seoul.tf 가 local 로 공급)
    local.audit_kms_extra_statements,
  )
}

resource "aws_kms_key" "audit" {
  count = local.audit_kms_enabled ? 1 : 0

  description             = "${local.cluster_name} audit: app logs, CloudTrail, Bedrock invocation logs, ledger export, Athena results"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = local.audit_kms_statements
  })

  tags = merge(var.tags, { Name = "${local.cluster_name}-audit", Component = "audit-kms" })
}

resource "aws_kms_alias" "audit" {
  count         = local.audit_kms_enabled ? 1 : 0
  name          = "alias/${local.cluster_name}-audit"
  target_key_id = aws_kms_key.audit[0].key_id
}

output "audit_kms_key_arn" {
  description = "감사용 CMK ARN(토글이 전부 false 면 null)"
  value       = local.audit_kms_enabled ? aws_kms_key.audit[0].arn : null
}

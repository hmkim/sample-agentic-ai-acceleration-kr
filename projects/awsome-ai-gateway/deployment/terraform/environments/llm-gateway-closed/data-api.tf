# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# A8 — Aurora Data API 조회 경로: audit_ro DB 롤 시크릿 + audit-reader IAM 역할(감사 조회 전용)
# ------------------------------------------------------------------------------
#  - 클러스터의 HTTP 엔드포인트는 main.tf module "aurora" 의 enable_http_endpoint = var.enable_data_api.
#  - rds-data VPC 엔드포인트는 tfvars interface_endpoints 에 "rds-data" 를 추가(vpc 모듈이 1종 추가; JumpBox 서브넷만 ingress).
#  - DB 롤 audit_ro 자체는 SQL 로 1회 생성(tests/managed/sql/audit_ro.sql, JumpBox psql, --write). 비밀번호는 여기 random_password
#    → Secrets Manager 에만 있고, SQL 실행 스크립트가 jq 로 읽어 psql 변수로 넘긴다(화면 출력 없음).
#  - audit-reader 역할 = "원문을 볼 수 있는 유일한 주체" 의 실체: logs:Unmask(A4), Data API 실행, 감사 버킷 읽기, Athena 실행.
#    운영자 Admin 역할도 기술적으로 가능한 점은 테스트 계정 한계로 문서화(고객 계정은 권한 경계로 분리 권고).
# ==============================================================================

locals {
  # 이름이 결정적인 버킷들 — 모듈 출력 대신 이름으로 ARN 을 조립해 -target 그래프 결합을 피한다(설계 §1.3).
  audit_bucket_name            = "${local.cluster_name}-audit-${data.aws_caller_identity.current.account_id}"
  ledger_bucket_name           = "${local.cluster_name}-ledger-${data.aws_caller_identity.current.account_id}"
  invocation_bucket_name_seoul = "${var.project}-${var.environment}-bedrock-invlogs-${data.aws_caller_identity.current.account_id}-${var.aws_region}"

  audit_reader_bucket_names = concat(
    var.enable_cloudtrail ? [local.audit_bucket_name] : [],
    var.enable_ledger_export ? [local.ledger_bucket_name] : [],
    var.enable_invocation_logging_seoul ? [local.invocation_bucket_name_seoul] : [],
    # A13: v_request_audit 가 기존 ALB 액세스 로그 테이블(llm_gateway_closed_logs.alb_access, 버킷 = var.log_bucket_name)을 조인한다 (V6 에서 발견)
    var.enable_audit_athena && var.log_bucket_name != "" ? [var.log_bucket_name] : [],
  )
  audit_reader_bucket_arns = [for b in local.audit_reader_bucket_names : "arn:aws:s3:::${b}"]
  audit_reader_object_arns = [for b in local.audit_reader_bucket_names : "arn:aws:s3:::${b}/*"]

  # 로그 그룹(A1 앱 로그 · A3 서울 invocation) — 이름으로 조립
  audit_reader_log_group_arns = concat(
    var.enable_app_log_router ? [for ns in local.app_log_namespaces : "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/eks/${local.cluster_name}/${ns}:*"] : [],
    var.enable_invocation_logging_seoul ? ["arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/bedrock/modelinvocations:*"] : [],
  )

  athena_workgroup_arn = "arn:aws:athena:${var.aws_region}:${data.aws_caller_identity.current.account_id}:workgroup/${local.cluster_name}-audit"
  glue_db_names        = ["llm_gateway_closed_audit", "llm_gateway_closed_logs"]
}

# ─── audit_ro 시크릿 ───
resource "random_password" "audit_ro" {
  count            = var.enable_data_api ? 1 : 0
  length           = 32
  special          = true
  override_special = "!#%^*-_=+" # psql 변수·JSON·URL 에서 이스케이프가 필요한 문자(' " \ @ : / ?)는 제외
}

resource "aws_secretsmanager_secret" "audit_ro" {
  count = var.enable_data_api ? 1 : 0

  name                    = "/${var.project}/${var.environment}/audit-ro"
  description             = "Aurora read-only DB role for audit queries via RDS Data API (usage, audit schemas)"
  recovery_window_in_days = 7 # 토글 OFF 롤백 시 7일 복구창(설계 §11.1)

  tags = merge(var.tags, { Component = "A8-data-api" })
}

resource "aws_secretsmanager_secret_version" "audit_ro" {
  count     = var.enable_data_api ? 1 : 0
  secret_id = aws_secretsmanager_secret.audit_ro[0].id
  secret_string = jsonencode({
    username = "audit_ro"
    password = random_password.audit_ro[0].result
    engine   = "postgres"
    host     = module.aurora.cluster_endpoint
    port     = module.aurora.cluster_port
    dbname   = module.aurora.database_name
  })
}

# ─── audit-reader 역할 ───
data "aws_iam_policy_document" "audit_reader_trust" {
  count = var.enable_data_api ? 1 : 0
  statement {
    sid     = "AssumeFromTrustedPrincipals"
    effect  = "Allow"
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "AWS"
      identifiers = var.audit_reader_trusted_arns
    }
  }
}

resource "aws_iam_role" "audit_reader" {
  count = var.enable_data_api ? 1 : 0

  name                 = "${local.cluster_name}-audit-reader"
  description          = "Audit read-only: Data API as audit_ro, logs:Unmask on audit log groups, audit buckets read, Athena audit workgroup"
  assume_role_policy   = data.aws_iam_policy_document.audit_reader_trust[0].json
  max_session_duration = 3600

  lifecycle {
    precondition {
      condition     = length(var.audit_reader_trusted_arns) > 0
      error_message = "enable_data_api = true 면 audit_reader_trusted_arns 에 assume 주체 ARN 이 1개 이상 필요합니다(tfvars)."
    }
  }

  tags = merge(var.tags, { Component = "A8-data-api" })
}

data "aws_iam_policy_document" "audit_reader" {
  count = var.enable_data_api ? 1 : 0

  statement {
    sid       = "DataApiExecute"
    effect    = "Allow"
    actions   = ["rds-data:ExecuteStatement", "rds-data:BatchExecuteStatement"]
    resources = [module.aurora.cluster_arn]
  }

  statement {
    sid       = "ReadAuditRoSecret"
    effect    = "Allow"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = [aws_secretsmanager_secret.audit_ro[0].arn]
  }

  statement {
    sid       = "DescribeCluster"
    effect    = "Allow"
    actions   = ["rds:DescribeDBClusters", "rds:DescribeExportTasks"]
    resources = ["*"]
  }

  # A1·A3 로그 그룹: 조회 + 원문 해제(Unmask). 토글이 꺼진 그룹은 목록에 없다.
  dynamic "statement" {
    for_each = length(local.audit_reader_log_group_arns) > 0 ? [1] : []
    content {
      sid    = "AuditLogGroupsReadAndUnmask"
      effect = "Allow"
      actions = [
        "logs:Unmask", "logs:GetLogEvents", "logs:FilterLogEvents", "logs:StartQuery",
        "logs:DescribeLogStreams", "logs:GetLogGroupFields",
      ]
      resources = local.audit_reader_log_group_arns
    }
  }

  statement {
    sid       = "LogsInsightsResults"
    effect    = "Allow"
    actions   = ["logs:GetQueryResults", "logs:StopQuery", "logs:DescribeLogGroups", "logs:DescribeQueries"]
    resources = ["*"]
  }

  # 감사 버킷(audit·ledger·invocation) 읽기
  dynamic "statement" {
    for_each = length(local.audit_reader_bucket_arns) > 0 ? [1] : []
    content {
      sid       = "AuditBucketsRead"
      effect    = "Allow"
      actions   = ["s3:GetObject", "s3:GetObjectVersion", "s3:ListBucket", "s3:GetBucketLocation"]
      resources = concat(local.audit_reader_bucket_arns, local.audit_reader_object_arns)
    }
  }

  # Athena(A13): 워크그룹 한정 + 결과 prefix 쓰기 + Glue 카탈로그 읽기
  dynamic "statement" {
    for_each = var.enable_audit_athena ? [1] : []
    content {
      sid    = "AthenaAuditWorkgroup"
      effect = "Allow"
      actions = [
        "athena:StartQueryExecution", "athena:GetQueryExecution", "athena:GetQueryResults", "athena:StopQueryExecution",
        "athena:GetWorkGroup", "athena:ListQueryExecutions", "athena:BatchGetQueryExecution",
      ]
      resources = [local.athena_workgroup_arn]
    }
  }
  dynamic "statement" {
    for_each = var.enable_audit_athena ? [1] : []
    content {
      sid       = "AthenaResultsWrite"
      effect    = "Allow"
      actions   = ["s3:PutObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]
      resources = ["arn:aws:s3:::${local.audit_bucket_name}/athena-results/*"]
    }
  }
  dynamic "statement" {
    for_each = var.enable_audit_athena ? [1] : []
    content {
      sid    = "GlueCatalogRead"
      effect = "Allow"
      actions = [
        "glue:GetDatabase", "glue:GetDatabases", "glue:GetTable", "glue:GetTables", "glue:GetPartition", "glue:GetPartitions",
        "glue:BatchGetPartition",
      ]
      resources = concat(
        ["arn:aws:glue:${var.aws_region}:${data.aws_caller_identity.current.account_id}:catalog"],
        [for db in local.glue_db_names : "arn:aws:glue:${var.aws_region}:${data.aws_caller_identity.current.account_id}:database/${db}"],
        [for db in local.glue_db_names : "arn:aws:glue:${var.aws_region}:${data.aws_caller_identity.current.account_id}:table/${db}/*"],
      )
    }
  }

  # 감사용 CMK(로그 그룹·버킷·Athena 결과 복호화, 결과 암호화)
  dynamic "statement" {
    for_each = local.audit_kms_enabled ? [1] : []
    content {
      sid       = "AuditKmsUse"
      effect    = "Allow"
      actions   = ["kms:Decrypt", "kms:DescribeKey", "kms:GenerateDataKey"]
      resources = [aws_kms_key.audit[0].arn]
    }
  }
}

resource "aws_iam_role_policy" "audit_reader" {
  count  = var.enable_data_api ? 1 : 0
  name   = "${local.cluster_name}-audit-reader"
  role   = aws_iam_role.audit_reader[0].id
  policy = data.aws_iam_policy_document.audit_reader[0].json
}

output "audit_reader_role_arn" {
  value = var.enable_data_api ? aws_iam_role.audit_reader[0].arn : null
}

output "audit_ro_secret_arn" {
  value = var.enable_data_api ? aws_secretsmanager_secret.audit_ro[0].arn : null
}

output "aurora_cluster_arn" {
  value = module.aurora.cluster_arn
}

# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# ledger-export — 원장(usage.usage_logs · audit.audit_logs) Aurora → S3 Parquet 일 1회 내보내기 (A7, 코드 0)
# ------------------------------------------------------------------------------
#  - EventBridge Scheduler 유니버설 타깃 `aws-sdk:rds:startExportTask` 가 **클러스터 직접 내보내기**(라이브 클러스터 클론,
#    무중단, 서울 지원)를 호출한다. 자동 스냅샷 ARN 은 매일 바뀌어 정적 입력에 못 쓰지만 클러스터 ARN 은 고정이다.
#  - ExportTaskIdentifier = ledger-<aws.scheduler.execution-id>(컨텍스트 속성, 실행마다 유일). 산출 경로:
#    s3://<bucket>/<prefix>/ledger-<id>/gateway/usage.usage_logs/…parquet
#  - 과금: 전체 클러스터 크기 × $0.010/GB(문서: 전체 기준) + S3. KMS 키 정책에 export.rds.amazonaws.com CreateGrant·DescribeKey.
#  - rds:StartExportTask 는 리소스 수준 제한이 없다(Service Authorization Reference: 리소스 유형 열 비어 있음) → Resource "*".
#    대신 iam:PassRole 을 export 역할 1개 + iam:PassedToService 로 한정한다.
# ==============================================================================

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  prefix       = trimsuffix(var.s3_prefix, "/")
  schedule_arn = "arn:${data.aws_partition.current.partition}:scheduler:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:schedule/default/${var.name}"
  # 신뢰 정책 aws:SourceArn 은 스케줄 그룹 ARN 이어야 한다(개별 스케줄 ARN 은 CreateSchedule 검증 실패 — docs cross-service-confused-deputy-prevention)
  schedule_group_arn = "arn:${data.aws_partition.current.partition}:scheduler:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:schedule-group/default"
  readers            = compact(concat([var.audit_reader_role_arn], var.collector_role_arns))
}

# ─── 버킷 ───
resource "aws_s3_bucket" "ledger" {
  bucket        = var.bucket_name
  force_destroy = var.force_destroy
  tags          = merge(var.tags, { Name = var.bucket_name })
}

resource "aws_s3_bucket_public_access_block" "ledger" {
  bucket                  = aws_s3_bucket.ledger.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "ledger" {
  bucket = aws_s3_bucket.ledger.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "ledger" {
  bucket = aws_s3_bucket.ledger.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = var.kms_key_arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "ledger" {
  bucket = aws_s3_bucket.ledger.id
  rule {
    id     = "expire-ledger-exports"
    status = "Enabled"
    filter {
      prefix = "${local.prefix}/"
    }
    expiration {
      days = var.retention_days
    }
  }
  rule {
    id     = "abort-incomplete-multipart"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

data "aws_iam_policy_document" "bucket" {
  dynamic "statement" {
    for_each = length(local.readers) > 0 ? [1] : []
    content {
      sid     = "LedgerReaders"
      effect  = "Allow"
      actions = ["s3:GetObject", "s3:ListBucket", "s3:GetBucketLocation"]
      principals {
        type        = "AWS"
        identifiers = local.readers
      }
      resources = [aws_s3_bucket.ledger.arn, "${aws_s3_bucket.ledger.arn}/*"]
    }
  }
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    resources = [aws_s3_bucket.ledger.arn, "${aws_s3_bucket.ledger.arn}/*"]
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "ledger" {
  bucket     = aws_s3_bucket.ledger.id
  policy     = data.aws_iam_policy_document.bucket.json
  depends_on = [aws_s3_bucket_public_access_block.ledger]
}

# ─── export 역할(RDS 가 S3 에 쓸 때 맡는 역할) ───
data "aws_iam_policy_document" "export_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["export.rds.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

data "aws_iam_policy_document" "export" {
  statement {
    sid       = "LedgerBucketList"
    effect    = "Allow"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [aws_s3_bucket.ledger.arn]
  }
  statement {
    sid       = "LedgerObjectsWrite"
    effect    = "Allow"
    actions   = ["s3:PutObject*", "s3:GetObject*", "s3:DeleteObject*"]
    resources = ["${aws_s3_bucket.ledger.arn}/${local.prefix}/*"]
  }
  statement {
    sid       = "LedgerKms"
    effect    = "Allow"
    actions   = ["kms:Encrypt", "kms:Decrypt", "kms:GenerateDataKey*", "kms:ReEncrypt*", "kms:DescribeKey", "kms:CreateGrant", "kms:RetireGrant"]
    resources = [var.kms_key_arn]
  }
}

resource "aws_iam_role" "export" {
  name               = "${var.name}-export"
  description        = "Assumed by export.rds.amazonaws.com to write Aurora cluster exports (Parquet) into the ledger bucket"
  assume_role_policy = data.aws_iam_policy_document.export_trust.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "export" {
  name   = "${var.name}-export"
  role   = aws_iam_role.export.id
  policy = data.aws_iam_policy_document.export.json
}

# ─── Scheduler 역할(StartExportTask 호출 주체) ───
data "aws_iam_policy_document" "scheduler_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [local.schedule_group_arn]
    }
  }
}

data "aws_iam_policy_document" "scheduler" {
  statement {
    sid       = "StartExport"
    effect    = "Allow"
    actions   = ["rds:StartExportTask", "rds:DescribeExportTasks"]
    resources = ["*"] # StartExportTask 는 리소스 수준 권한 미지원(Service Authorization Reference)
  }
  statement {
    sid       = "PassExportRole"
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.export.arn]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["rds.amazonaws.com", "export.rds.amazonaws.com"]
    }
  }
  statement {
    # 호출 주체도 내보내기 KMS 키에 grant 를 만들 수 있어야 한다(RDS 가 호출자 컨텍스트로 grant 생성)
    sid       = "ExportKmsGrant"
    effect    = "Allow"
    actions   = ["kms:CreateGrant", "kms:DescribeKey"]
    resources = [var.kms_key_arn]
  }
}

resource "aws_iam_role" "scheduler" {
  name               = "${var.name}-scheduler"
  description        = "EventBridge Scheduler -> rds:StartExportTask (daily ledger export)"
  assume_role_policy = data.aws_iam_policy_document.scheduler_trust.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "scheduler" {
  name   = "${var.name}-scheduler"
  role   = aws_iam_role.scheduler.id
  policy = data.aws_iam_policy_document.scheduler.json
}

# ─── 스케줄(유니버설 타깃) ───
resource "aws_scheduler_schedule" "ledger" {
  name        = var.name
  group_name  = "default"
  description = "Daily Aurora cluster export of ${join(", ", var.export_only)} to s3://${var.bucket_name}/${local.prefix}/ (Parquet)"
  state       = var.schedule_enabled ? "ENABLED" : "DISABLED"

  schedule_expression          = var.schedule_expression
  schedule_expression_timezone = "UTC"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = "arn:${data.aws_partition.current.partition}:scheduler:::aws-sdk:rds:startExportTask"
    role_arn = aws_iam_role.scheduler.arn

    # <aws.scheduler.execution-id> 는 Scheduler 컨텍스트 속성 — 실행 시 치환(예 d32c5kddcf5bb8c3). 식별자 규칙(문자 시작·영숫자·하이픈)을 만족.
    input = jsonencode({
      ExportTaskIdentifier = "ledger-<aws.scheduler.execution-id>"
      SourceArn            = var.cluster_arn
      S3BucketName         = aws_s3_bucket.ledger.id
      S3Prefix             = local.prefix
      IamRoleArn           = aws_iam_role.export.arn
      KmsKeyId             = var.kms_key_arn
      ExportOnly           = var.export_only
    })

    retry_policy {
      maximum_retry_attempts       = 2
      maximum_event_age_in_seconds = 3600
    }
  }

  depends_on = [aws_iam_role_policy.scheduler, aws_iam_role_policy.export, aws_s3_bucket_policy.ledger]
}

output "ledger_bucket_name" {
  value = aws_s3_bucket.ledger.id
}

output "ledger_bucket_arn" {
  value = aws_s3_bucket.ledger.arn
}

output "export_role_arn" {
  value = aws_iam_role.export.arn
}

output "schedule_arn" {
  value = aws_scheduler_schedule.ledger.arn
}

output "s3_location" {
  description = "Athena usage_logs_ledger / audit_logs_ledger LOCATION 루트"
  value       = "s3://${aws_s3_bucket.ledger.id}/${local.prefix}/"
}

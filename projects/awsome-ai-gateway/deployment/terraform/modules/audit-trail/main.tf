# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# audit-trail — 감사용 CloudTrail trail + audit S3 버킷(+ 옵션 Athena 워크그룹)
# ------------------------------------------------------------------------------
#  - trail: multi-region, 관리 이벤트(읽기·쓰기 전부), 데이터 이벤트 없음(비용·범위), 로그 파일 검증, SSE-KMS.
#    게이트웨이의 Bedrock 호출(InvokeModel*, Converse*)은 관리 이벤트로 기록되며 userIdentity 는 IRSA 역할이다 —
#    사용자 식별은 requestID ↔ usage_logs.bedrock_request_id 조인(요구 2.5).
#  - 버킷: public block 전부, SSE-KMS(bucket key), versioning(Object Lock 옵션의 전제), lifecycle(보존·Athena 결과 7일),
#    정책 = cloudtrail 쓰기(SourceArn·bucket-owner-full-control 조건) + 비 TLS 거부 + (옵션) audit-reader 읽기.
#  - 사전 체크는 모듈 밖(tests/managed/v00_preflight.sh): 계정에 trail 이 이미 있으면 두 번째 관리 이벤트 사본은 과금.
# ==============================================================================

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  trail_arn = "arn:${data.aws_partition.current.partition}:cloudtrail:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:trail/${var.name}"
  # CloudTrail 이 쓰는 객체 접두어(루트 경로 = <prefix>/AWSLogs/<account>/...)
  trail_prefix = var.s3_key_prefix == "" ? "" : "${var.s3_key_prefix}/"
}

# ─── 버킷 ───
resource "aws_s3_bucket" "audit" {
  bucket              = var.bucket_name
  force_destroy       = var.force_destroy
  object_lock_enabled = var.object_lock_days > 0

  tags = merge(var.tags, { Name = var.bucket_name })
}

resource "aws_s3_bucket_public_access_block" "audit" {
  bucket                  = aws_s3_bucket.audit.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "audit" {
  bucket = aws_s3_bucket.audit.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_versioning" "audit" {
  bucket = aws_s3_bucket.audit.id
  versioning_configuration {
    # Object Lock 은 versioning 필수. 그 외에는 Suspended 로 두어 trail 객체가 버전으로 중복 저장되지 않게 한다.
    status = var.object_lock_days > 0 ? "Enabled" : "Suspended"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "audit" {
  bucket = aws_s3_bucket.audit.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = var.kms_key_arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_object_lock_configuration" "audit" {
  count  = var.object_lock_days > 0 ? 1 : 0
  bucket = aws_s3_bucket.audit.id
  rule {
    default_retention {
      mode = "COMPLIANCE"
      days = var.object_lock_days
    }
  }
  depends_on = [aws_s3_bucket_versioning.audit]
}

resource "aws_s3_bucket_lifecycle_configuration" "audit" {
  bucket = aws_s3_bucket.audit.id

  rule {
    id     = "expire-trail"
    status = "Enabled"
    filter {
      prefix = local.trail_prefix
    }
    expiration {
      days = var.retention_days
    }
    noncurrent_version_expiration {
      noncurrent_days = 1
    }
  }

  dynamic "rule" {
    for_each = var.cloudwatch_logs_export_prefix != "" ? [1] : []
    content {
      id     = "expire-cwl-exports"
      status = "Enabled"
      filter {
        prefix = "${trimsuffix(var.cloudwatch_logs_export_prefix, "/")}/"
      }
      expiration {
        days = var.retention_days
      }
    }
  }

  rule {
    id     = "expire-athena-results"
    status = "Enabled"
    filter {
      prefix = "${var.athena_results_prefix}/"
    }
    expiration {
      days = var.athena_results_retention_days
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

  depends_on = [aws_s3_bucket_versioning.audit]
}

data "aws_iam_policy_document" "bucket" {
  statement {
    sid     = "AWSCloudTrailAclCheck"
    effect  = "Allow"
    actions = ["s3:GetBucketAcl"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    resources = [aws_s3_bucket.audit.arn]
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
  }

  statement {
    sid     = "AWSCloudTrailWrite"
    effect  = "Allow"
    actions = ["s3:PutObject"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    resources = ["${aws_s3_bucket.audit.arn}/${local.trail_prefix}AWSLogs/${data.aws_caller_identity.current.account_id}/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
  }

  # CloudWatch Logs → S3 내보내기(A10): 서비스 주체가 ACL 확인 + 접두어 아래 쓰기(bucket-owner-full-control). 같은 계정 소스만.
  dynamic "statement" {
    for_each = var.cloudwatch_logs_export_prefix != "" ? [1] : []
    content {
      sid     = "CloudWatchLogsExportAclCheck"
      effect  = "Allow"
      actions = ["s3:GetBucketAcl"]
      principals {
        type        = "Service"
        identifiers = ["logs.${data.aws_region.current.name}.amazonaws.com"]
      }
      resources = [aws_s3_bucket.audit.arn]
      condition {
        test     = "StringEquals"
        variable = "aws:SourceAccount"
        values   = [data.aws_caller_identity.current.account_id]
      }
    }
  }
  dynamic "statement" {
    for_each = var.cloudwatch_logs_export_prefix != "" ? [1] : []
    content {
      sid     = "CloudWatchLogsExportWrite"
      effect  = "Allow"
      actions = ["s3:PutObject"]
      principals {
        type        = "Service"
        identifiers = ["logs.${data.aws_region.current.name}.amazonaws.com"]
      }
      resources = ["${aws_s3_bucket.audit.arn}/${trimsuffix(var.cloudwatch_logs_export_prefix, "/")}/*"]
      condition {
        test     = "StringEquals"
        variable = "s3:x-amz-acl"
        values   = ["bucket-owner-full-control"]
      }
      condition {
        test     = "StringEquals"
        variable = "aws:SourceAccount"
        values   = [data.aws_caller_identity.current.account_id]
      }
    }
  }

  dynamic "statement" {
    for_each = var.audit_reader_role_arn != "" ? [1] : []
    content {
      sid     = "AuditReaderRead"
      effect  = "Allow"
      actions = ["s3:GetObject", "s3:ListBucket", "s3:GetBucketLocation"]
      principals {
        type        = "AWS"
        identifiers = [var.audit_reader_role_arn]
      }
      resources = [aws_s3_bucket.audit.arn, "${aws_s3_bucket.audit.arn}/*"]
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
    resources = [aws_s3_bucket.audit.arn, "${aws_s3_bucket.audit.arn}/*"]
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "audit" {
  bucket = aws_s3_bucket.audit.id
  policy = data.aws_iam_policy_document.bucket.json

  depends_on = [aws_s3_bucket_public_access_block.audit]
}

# ─── trail ───
resource "aws_cloudtrail" "audit" {
  name                          = var.name
  s3_bucket_name                = aws_s3_bucket.audit.id
  s3_key_prefix                 = var.s3_key_prefix
  is_multi_region_trail         = true
  include_global_service_events = true
  enable_log_file_validation    = true
  enable_logging                = true
  kms_key_id                    = var.kms_key_arn

  event_selector {
    read_write_type           = var.read_write_type
    include_management_events = var.include_management_events
    # 데이터 이벤트 없음 — S3/Lambda 데이터 이벤트는 범위 밖(비용). 필요하면 고객 계정에서 advanced_event_selector 로 확장.
  }

  tags = merge(var.tags, { Name = var.name })

  # 버킷 정책이 먼저 있어야 trail 생성 시 CloudTrail 의 PutObject 검증을 통과한다.
  depends_on = [aws_s3_bucket_policy.audit, aws_s3_bucket_server_side_encryption_configuration.audit]
}

# ─── Athena 워크그룹(A13, 옵션) ───
resource "aws_athena_workgroup" "audit" {
  count = var.enable_athena ? 1 : 0

  name          = var.athena_workgroup_name != "" ? var.athena_workgroup_name : "${var.name}-athena"
  state         = "ENABLED"
  force_destroy = true # 워크그룹 삭제 시 저장 쿼리까지 — 데이터(S3 결과)는 버킷 lifecycle 로 관리

  configuration {
    enforce_workgroup_configuration    = true
    publish_cloudwatch_metrics_enabled = true

    result_configuration {
      output_location = "s3://${aws_s3_bucket.audit.id}/${var.athena_results_prefix}/"
      encryption_configuration {
        encryption_option = "SSE_KMS"
        kms_key_arn       = var.kms_key_arn
      }
    }
  }

  tags = var.tags
}

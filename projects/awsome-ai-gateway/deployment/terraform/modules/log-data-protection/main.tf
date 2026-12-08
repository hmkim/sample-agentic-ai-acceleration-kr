# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# log-data-protection — CloudWatch Logs 데이터 보호 정책(A4): 조회 시 마스킹
# ------------------------------------------------------------------------------
#  - 수집 시점에 탐지 → 이후 모든 조회 경로(GetLogEvents·Insights·구독 필터·지표 필터)에서 `*****` 마스킹.
#    원문은 logs:Unmask 를 가진 주체(audit-reader 역할)만. 정책 적용 **이전** 이벤트는 소급되지 않는다.
#  - Statement[0] Audit = 지표 LogEventsWithFindings(무료)만. FindingsDestination 을 비워 둔 이유는 발견 로그 자체가
#    "어디에 PII 가 있다" 를 담기 때문(필요하면 변수로 S3/Firehose 지정).
#  - Statement[1] Deidentify MaskConfig {} = 전체 마스킹.
#  - 정책 문서 버전 2021-06-01. 커스텀 식별자는 Configuration.CustomDataIdentifier[].{Name,Regex}.
# ==============================================================================

locals {
  custom_identifiers = merge(
    var.custom_identifiers,
    var.account_regex_enabled ? { KR_ACCOUNT = "\\d{3,4}-\\d{2,4}-\\d{4,8}" } : {},
  )

  data_identifiers = concat(
    [for n in var.managed_identifiers : "arn:aws:dataprotection::aws:data-identifier/${n}"],
    keys(local.custom_identifiers),
  )

  findings_destination = merge(
    var.audit_findings_destination.cloudwatch_logs_log_group != null ? { CloudWatchLogs = { LogGroup = var.audit_findings_destination.cloudwatch_logs_log_group } } : {},
    var.audit_findings_destination.s3_bucket != null ? { S3 = { Bucket = var.audit_findings_destination.s3_bucket } } : {},
    var.audit_findings_destination.firehose_stream != null ? { Firehose = { DeliveryStream = var.audit_findings_destination.firehose_stream } } : {},
  )

  policy_document = jsonencode({
    Name        = var.policy_name
    Description = "Mask PII (managed identifiers + Korean RRN/phone regex) at every egress point; logs:Unmask holders see originals"
    Version     = "2021-06-01"
    Configuration = {
      CustomDataIdentifier = [for n, r in local.custom_identifiers : { Name = n, Regex = r }]
    }
    Statement = [
      {
        Sid            = "audit-policy"
        DataIdentifier = local.data_identifiers
        Operation      = { Audit = { FindingsDestination = local.findings_destination } }
      },
      {
        Sid            = "redact-policy"
        DataIdentifier = local.data_identifiers
        Operation      = { Deidentify = { MaskConfig = {} } }
      },
    ]
  })
}

resource "aws_cloudwatch_log_data_protection_policy" "this" {
  for_each = var.log_group_names

  log_group_name  = each.value
  policy_document = local.policy_document
}

output "protected_log_groups" {
  value = [for k, v in aws_cloudwatch_log_data_protection_policy.this : v.log_group_name]
}

output "data_identifiers" {
  value = local.data_identifiers
}

output "policy_document" {
  value = local.policy_document
}

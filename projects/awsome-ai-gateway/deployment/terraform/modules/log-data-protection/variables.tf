# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

variable "log_group_names" {
  description = "데이터 보호 정책을 붙일 로그 그룹 이름 집합(A1 앱 로그 · A3 서울 invocation 로그)."
  type        = set(string)
}

variable "policy_name" {
  type    = string
  default = "llm-gateway-pii-mask"
}

variable "managed_identifiers" {
  description = <<-EOT
    CloudWatch Logs 관리형 데이터 식별자(언어·리전 독립형만). 문서(CWL-managed-data-identifiers) 기준 이름:
    Address, AwsSecretKey, CreditCardNumber, EmailAddress, IpAddress, Name.
    PhoneNumber 는 국가 접미(-US/-GB/…)만 있고 KR 이 없다 → 한국 휴대전화는 커스텀 KR_PHONE 정규식이 담당.
    AwsSecretKey 는 게이트웨이 로그에 자격증명이 찍히는 사고를 막는 보험(요구 범위 밖이지만 비용 0).
  EOT
  type        = list(string)
  default     = ["EmailAddress", "CreditCardNumber", "Name", "Address", "IpAddress", "AwsSecretKey"]
}

variable "custom_identifiers" {
  description = "커스텀 식별자(이름 → 정규식, ≤ 200자, lookaround 없음). 기본 KR_RRN·KR_PHONE."
  type        = map(string)
  default = {
    KR_RRN   = "\\d{6}-[1-8]\\d{6}"
    KR_PHONE = "01[016789]-\\d{3,4}-\\d{4}"
  }
}

variable "account_regex_enabled" {
  description = "KR_ACCOUNT(계좌번호 후보 `\\d{3,4}-\\d{2,4}-\\d{4,8}`) 포함 여부 — 오탐 검증(V11b) 통과 뒤"
  type        = bool
  default     = false
}

variable "audit_findings_destination" {
  description = "Audit 작업의 FindingsDestination. 비우면({}) 지표(LogEventsWithFindings)만 — 발견 로그를 다른 그룹/Firehose/S3 로 보내지 않는다(그 로그 자체가 PII 위치를 담는다)."
  type = object({
    cloudwatch_logs_log_group = optional(string)
    s3_bucket                 = optional(string)
    firehose_stream           = optional(string)
  })
  default = {}
}

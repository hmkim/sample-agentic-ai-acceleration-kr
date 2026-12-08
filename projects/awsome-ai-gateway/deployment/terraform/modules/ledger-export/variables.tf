# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

variable "name" {
  description = "리소스 이름 접두어(예: llm-gateway-closed-ledger)"
  type        = string
}

variable "bucket_name" {
  description = "ledger S3 버킷 이름(전역 유일; 보통 <cluster>-ledger-<account_id>)"
  type        = string
}

variable "kms_key_arn" {
  description = "버킷 SSE-KMS + 내보내기 KmsKeyId. 키 정책에 export.rds.amazonaws.com 의 kms:CreateGrant·kms:DescribeKey 문장 필요(루트 audit-kms.tf)."
  type        = string
}

variable "cluster_arn" {
  description = "내보낼 Aurora 클러스터 ARN(start-export-task --source-arn; 라이브 클러스터 직접 내보내기 = 클론 기반, 무중단)"
  type        = string
}

variable "export_only" {
  description = "ExportOnly — database.schema.table 목록"
  type        = list(string)
  default     = ["gateway.usage.usage_logs", "gateway.audit.audit_logs"]
}

variable "s3_prefix" {
  type    = string
  default = "ledger"
}

variable "schedule_expression" {
  description = "EventBridge Scheduler cron(UTC). 기본 18:30 UTC = KST 03:30 — Aurora 백업 창(17~19 UTC) 뒤, 하루 1회."
  type        = string
  default     = "cron(30 18 * * ? *)"
}

variable "schedule_enabled" {
  type    = bool
  default = true
}

variable "retention_days" {
  description = "ledger 객체 보존(일). 파생 데이터(원본은 Aurora)라 짧게 — 고객 수집기가 일 1회 pull."
  type        = number
  default     = 7
}

variable "audit_reader_role_arn" {
  description = "버킷 읽기를 허용할 감사 조회 역할 ARN(비우면 문장 없음)"
  type        = string
  default     = ""
}

variable "collector_role_arns" {
  description = "고객 수집기 등 추가 읽기 주체 ARN 목록"
  type        = list(string)
  default     = []
}

variable "force_destroy" {
  type    = bool
  default = false
}

variable "tags" {
  type    = map(string)
  default = {}
}

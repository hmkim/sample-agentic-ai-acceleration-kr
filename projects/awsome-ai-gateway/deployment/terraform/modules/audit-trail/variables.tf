# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

variable "name" {
  description = "trail 이름. 루트가 KMS 키 정책 SourceArn 조건에 같은 이름으로 ARN 을 조립하므로 바꾸면 둘 다 바꾼다."
  type        = string
}

variable "bucket_name" {
  description = "audit S3 버킷 이름(전역 유일; 보통 <project>-<env>-audit-<account_id>)"
  type        = string
}

variable "kms_key_arn" {
  description = "trail 로그 파일·버킷 SSE-KMS 에 쓰는 CMK ARN. 키 정책에 cloudtrail.amazonaws.com GenerateDataKey*/DescribeKey 문장 필요."
  type        = string
}

variable "s3_key_prefix" {
  description = "버킷 안의 trail 접두어(객체 경로 = <prefix>/AWSLogs/<account>/CloudTrail/<region>/yyyy/MM/dd/)"
  type        = string
  default     = "cloudtrail"
}

variable "retention_days" {
  description = "trail 객체 보존(일) — lifecycle expiration"
  type        = number
  default     = 365
}

variable "object_lock_days" {
  description = "> 0 이면 버킷에 Object Lock(COMPLIANCE) 기본 보존을 켠다. ⚠️ 버킷 생성 시에만 가능(0 → N 은 버킷 재생성)."
  type        = number
  default     = 0
}

variable "force_destroy" {
  description = "버킷 destroy 시 객체까지 삭제. 감사 데이터라 기본 false(토글 OFF 롤백에서도 버킷은 남긴다)."
  type        = bool
  default     = false
}

variable "include_management_events" {
  type    = bool
  default = true
}

variable "read_write_type" {
  description = "관리 이벤트 범위: All / ReadOnly / WriteOnly. Bedrock Invoke* 호출 이벤트까지 받으려면 All."
  type        = string
  default     = "All"
  validation {
    condition     = contains(["All", "ReadOnly", "WriteOnly"], var.read_write_type)
    error_message = "read_write_type 은 All | ReadOnly | WriteOnly."
  }
}

variable "audit_reader_role_arn" {
  description = "버킷 읽기(GetObject/ListBucket)를 허용할 감사 조회 역할 ARN. 비우면 버킷 정책에 읽기 Allow 문장을 넣지 않는다(계정 IAM 정책으로만 접근)."
  type        = string
  default     = ""
}

variable "enable_athena" {
  description = "A13 Athena 워크그룹(결과 위치 = 이 버킷의 athena_results_prefix, KMS) 생성"
  type        = bool
  default     = false
}

variable "athena_workgroup_name" {
  type    = string
  default = ""
}

variable "athena_results_prefix" {
  type    = string
  default = "athena-results"
}

variable "athena_results_retention_days" {
  description = "Athena 결과 객체 보존(일)"
  type        = number
  default     = 7
}

variable "tags" {
  type    = map(string)
  default = {}
}

variable "cloudwatch_logs_export_prefix" {
  description = "비우지 않으면 CloudWatch Logs 내보내기(create-export-task) 가 이 접두어 아래에 쓸 수 있게 logs.<region>.amazonaws.com 문장을 버킷 정책에 추가(A10 V16). 예: cwl"
  type        = string
  default     = ""
}

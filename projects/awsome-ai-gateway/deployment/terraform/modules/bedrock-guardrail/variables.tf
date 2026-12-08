# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

variable "name" {
  description = "가드레일 이름(예: llm-gateway-closed-pii)"
  type        = string
}

variable "description" {
  type    = string
  default = "Sensitive-information filter (built-in PII + Korean RRN/phone regex) for the AI gateway. Processed in-Region."
}

variable "pii_action" {
  description = "내장 PII·정규식 공통 액션: ANONYMIZE(치환 `{PII유형}`) / BLOCK"
  type        = string
  default     = "ANONYMIZE"
  validation {
    condition     = contains(["ANONYMIZE", "BLOCK"], var.pii_action)
    error_message = "pii_action 은 ANONYMIZE 또는 BLOCK."
  }
}

variable "pii_entity_types" {
  description = "내장 PII 유형(Bedrock PiiEntityType). 기본 5종 — 한국 환경에 의미 없는 US_* 류는 제외."
  type        = list(string)
  default     = ["EMAIL", "PHONE", "NAME", "ADDRESS", "CREDIT_DEBIT_CARD_NUMBER"]
}

variable "regex_account_enabled" {
  description = "KR_ACCOUNT(계좌번호 후보) 정규식 포함 여부 — 오탐 검증(V11) 통과 뒤 권장"
  type        = bool
  default     = false
}

variable "regex_patterns" {
  description = "커스텀 정규식(이름 → {pattern, description}). lookaround 미지원. 기본 KR_RRN·KR_PHONE(+옵션 KR_ACCOUNT). 하이픈 필수 = 13자리 epoch ms·UUID·16자리 상수 비매치."
  type        = map(object({ pattern = string, description = string }))
  default = {
    KR_RRN   = { pattern = "\\d{6}-[1-8]\\d{6}", description = "Korean resident/foreigner registration number (hyphen required; 7th digit 1-8)" }
    KR_PHONE = { pattern = "01[016789]-\\d{3,4}-\\d{4}", description = "Korean mobile number (hyphen required)" }
  }
}

variable "regex_account_pattern" {
  type    = string
  default = "\\d{3,4}-\\d{2,4}-\\d{4,8}"
}

variable "blocked_input_messaging" {
  type    = string
  default = "요청에 민감정보가 포함되어 처리할 수 없습니다. 개인정보를 제거한 뒤 다시 시도해 주세요."
}

variable "blocked_outputs_messaging" {
  type    = string
  default = "응답에 민감정보가 포함되어 표시할 수 없습니다."
}

variable "enable_cross_region" {
  description = "⚠️ 콘텐츠 필터 Standard 티어(한국어) + 가드레일 프로파일 교차 리전 처리. hashicorp/aws >= 6.6.0 필요 — 현재 핀(5.x)에서는 precondition 으로 거부."
  type        = bool
  default     = false
}

variable "guardrail_profile_identifier" {
  type    = string
  default = "apac.guardrail.v1:0"
}

variable "version_description" {
  description = "aws_bedrock_guardrail_version 설명(예: git 커밋 해시 + 날짜). 바꾸면 새 버전이 생긴다."
  type        = string
  default     = "managed-first S0 A5 initial"
}

variable "tags" {
  type    = map(string)
  default = {}
}

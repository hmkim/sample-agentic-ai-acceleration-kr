# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# bedrock-guardrail — 민감정보 필터 가드레일(A5) + 버전
# ------------------------------------------------------------------------------
#  - 민감정보 필터(내장 PII 5종 + 한국형 정규식)는 티어 무관·리전 내 처리(Bedrock 문서 guardrails-tiers). 입력·출력 모두 평가.
#    action 하나가 입력·출력에 같이 적용된다(provider 5.x 스키마; 6.x 의 input_action/output_action 분리는 미사용).
#  - ANONYMIZE 치환 토큰은 `{EMAIL}` `{PHONE}` `{KR_RRN}` 처럼 **{유형}** 형식이다([MASKED] 아님) — 고객 문서에 명시.
#  - 콘텐츠 필터(HATE/INSULTS/… , PROMPT_ATTACK)는 **만들지 않는다**: 한국어는 Standard 티어가 필요하고 Standard 티어는 가드레일
#    프로파일을 통한 교차 리전 처리를 전제한다(요구 5.1(b)). 그 옵션은 enable_cross_region 토글 + provider >= 6.6.0 에서만:
#
#      content_policy_config {
#        dynamic "filters_config" { for_each = ["HATE","INSULTS","SEXUAL","VIOLENCE","MISCONDUCT","PROMPT_ATTACK"]
#          content { type = filters_config.value; input_strength = "MEDIUM"; output_strength = filters_config.value == "PROMPT_ATTACK" ? "NONE" : "MEDIUM" } }
#        tier_config { tier_name = "STANDARD" }
#      }
#      cross_region_config { guardrail_profile_identifier = var.guardrail_profile_identifier }   # apac.guardrail.v1:0
#
#    위 블록은 5.x 스키마에 없어 파일에 두면 validate 가 실패하므로 주석으로 둔다. 핀 상향(~> 5.70 → >= 6.6)은 별도 승인.
# ==============================================================================

locals {
  regex_patterns = merge(
    var.regex_patterns,
    var.regex_account_enabled ? { KR_ACCOUNT = { pattern = var.regex_account_pattern, description = "Korean bank account number candidate (3-4/2-4/4-8 digits, hyphen required)" } } : {},
  )
}

resource "aws_bedrock_guardrail" "this" {
  name                      = var.name
  description               = var.description
  blocked_input_messaging   = var.blocked_input_messaging
  blocked_outputs_messaging = var.blocked_outputs_messaging

  sensitive_information_policy_config {
    dynamic "pii_entities_config" {
      for_each = toset(var.pii_entity_types)
      content {
        type   = pii_entities_config.value
        action = var.pii_action
      }
    }

    dynamic "regexes_config" {
      for_each = local.regex_patterns
      content {
        name        = regexes_config.key
        pattern     = regexes_config.value.pattern
        description = regexes_config.value.description
        action      = var.pii_action
      }
    }
  }

  lifecycle {
    precondition {
      condition     = !var.enable_cross_region
      error_message = "enable_cross_region(콘텐츠 필터 Standard 티어 + 교차 리전 처리)은 hashicorp/aws >= 6.6.0 의 content_policy_config.tier_config / cross_region_config 가 필요합니다. 현재 루트 핀은 ~> 5.70 — 핀 상향은 별도 승인 뒤 modules/bedrock-guardrail/main.tf 주석의 블록을 활성화하세요."
    }
  }

  tags = merge(var.tags, { Name = var.name })
}

# 버전 고정 — gateway-proxy env(GUARDRAIL_VERSION)와 IRSA 조건키(A6)가 같은 숫자 버전을 가리킨다.
resource "aws_bedrock_guardrail_version" "this" {
  guardrail_arn = aws_bedrock_guardrail.this.guardrail_arn
  description   = var.version_description
  skip_destroy  = true # 버전은 지우지 않는다(감사 추적). 모듈 제거 시 가드레일 자체는 삭제된다.
}

# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# 폐쇄망(closed-network) 환경 전용 변수. 공통 변수는 variables.tf (dev 루트와 동일).
# ==============================================================================

variable "interface_endpoints" {
  description = "vpc 모듈에 추가 생성할 Interface Endpoint 서비스 이름"
  type        = list(string)
  default     = []
}

variable "mgmt_subnet_cidrs" {
  type    = list(string)
  default = []
}

variable "client_vpn_subnet_cidrs" {
  type    = list(string)
  default = []
}

variable "firewall_subnet_cidrs" {
  type    = list(string)
  default = []
}

variable "create_private_nat_gateway_route" {
  description = "false 면 private RT 기본 경로를 Network Firewall 모듈이 소유(P5 전환 시 false)"
  type        = bool
  default     = true
}

variable "enable_cognito" {
  description = "Cognito User Pool 생성 여부. 외부 IdP(Entra/Keycloak) 를 쓰는 환경은 false."
  type        = bool
  default     = true
}

variable "enable_jumpbox" {
  type    = bool
  default = false
}

variable "jumpbox_kubectl_version" {
  type    = string
  default = "1.35.0"
}

variable "idp_hostname" {
  description = "외부 IdP 공개 호스트명(JumpBox /etc/hosts 내부 직결 대상). 빈 문자열이면 비활성."
  type        = string
  default     = ""
}

variable "extra_fargate_namespaces" {
  type    = list(string)
  default = []
}

variable "log_bucket_name" {
  description = "ALB/NFW/Flow Log 적재 S3 버킷 이름(빈 문자열이면 생성 안 함)"
  type        = string
  default     = ""
}

variable "log_retention_days" {
  type    = number
  default = 30
}

variable "alb_controller_image_repository" {
  type    = string
  default = ""
}

variable "alb_controller_image_tag" {
  type    = string
  default = ""
}

variable "eso_image_repository" {
  type    = string
  default = ""
}

variable "eso_image_tag" {
  type    = string
  default = ""
}

variable "alb_controller_disable_waf_shield" {
  type    = bool
  default = false
}

variable "enable_client_vpn" {
  description = "AWS Client VPN 생성 여부. federated 면 IdP SAML 메타데이터 파일, certificate 면 클라이언트 CA ACM ARN 이 먼저 있어야 한다."
  type        = bool
  default     = false
}

variable "client_vpn_authentication_type" {
  description = "\"federated\"(SAML IdP) 또는 \"certificate\"(상호 인증서). 조직 IdP 를 IAM SAML provider 로 등록할 수 없는 테스트 계정은 certificate"
  type        = string
  default     = "certificate"
}

variable "client_vpn_client_root_certificate_chain_arn" {
  description = "(certificate) 클라이언트 CA 체인 ACM ARN(같은 리전, import)"
  type        = string
  default     = ""
}

variable "client_vpn_saml_metadata_path" {
  description = "IdP SAML 메타데이터 XML 파일 경로(루트 디렉터리 기준). git 에 커밋하지 않는다."
  type        = string
  default     = "idp-saml-metadata.xml"
}

variable "client_vpn_client_cidr" {
  type    = string
  default = "10.200.0.0/22"
}

variable "client_vpn_group_rules" {
  type    = list(object({ description = string, target_cidr = string, access_group_id = string }))
  default = []
}

variable "client_vpn_server_certificate_arn" {
  description = "Client VPN 서버 인증서(같은 리전 ACM)"
  type        = string
  default     = ""
}

variable "enable_network_firewall" {
  description = "Network Firewall(이그레스 도메인 허용목록) 생성 여부(P5)"
  type        = bool
  default     = false
}

variable "network_firewall_manage_default_routes" {
  description = "true 면 private RT 기본 경로·public 복귀 경로를 방화벽으로 재배선(create_private_nat_gateway_route=false 와 함께)"
  type        = bool
  default     = false
}

variable "network_firewall_allowed_domains" {
  description = "이그레스 허용 도메인 목록(TLS SNI/HTTP Host)"
  type        = list(string)
  default     = []
}

variable "enable_app_log_router" {
  description = "A1. Fargate 앱 로그 영구화 — 로그 그룹(KMS·보존) + pod execution role 정책 + aws-logging ConfigMap output. ConfigMap 적용은 JumpBox kubectl(EKS API private-only)."
  type        = bool
  default     = false
}

variable "enable_cloudtrail" {
  description = "A2. 감사용 CloudTrail trail(multi-region, 관리 이벤트) + audit S3 버킷(KMS). 계정에 trail 이 이미 있으면 두 번째 사본 과금 — 켜기 전 `aws cloudtrail describe-trails --include-shadow-trails` 확인."
  type        = bool
  default     = false
}

variable "enable_invocation_logging_seoul" {
  description = "A3. 서울(ap-northeast-2) Bedrock model-invocation logging. ⚠️ 계정×리전 스위치 — 같은 계정의 다른 서울 Bedrock 워크로드 본문도 수집된다. 3단 게이트(결정·계정 확인·기존 설정 비어 있음) 뒤에만 true."
  type        = bool
  default     = false
}

variable "enable_log_data_protection" {
  description = "A4. CloudWatch Logs 데이터 보호 정책(관리형 PII 식별자 + 한국형 정규식, 조회 시 마스킹) — A1(·A3) 로그 그룹 대상."
  type        = bool
  default     = false
}

variable "enable_guardrail" {
  description = "A5. Bedrock Guardrail(민감정보 필터: 내장 PII + KR_RRN·KR_PHONE 정규식, 서울 리전 내 처리) + 버전 + IRSA bedrock:ApplyGuardrail Allow."
  type        = bool
  default     = false
}

variable "enable_guardrail_cross_region" {
  description = "A5(b). 콘텐츠 필터 Standard 티어(한국어) — ⚠️ 가드레일 프로파일을 통한 교차 리전 처리(프롬프트가 서울 밖 APAC 리전에서 평가됨). 고객이 교차 리전 처리를 수용할 때만 true. enable_guardrail 가 true 여야 의미 있음."
  type        = bool
  default     = false
}

variable "enforce_guardrail_iam" {
  description = "A6. IRSA 게이트웨이 역할의 Invoke Allow 에 bedrock:GuardrailIdentifier 조건 + 명시 Deny 쌍. ⚠️ B1(가드레일 전달 패치) 배포 + V10 PASS 뒤에만 — 아니면 모든 Bedrock 호출이 차단된다."
  type        = bool
  default     = false
}

variable "enforce_guardrail_version" {
  description = <<-EOT
    A6 조건키에 고정할 가드레일 **버전**. 비어 있으면 모듈이 만든 aws_bedrock_guardrail_version(=1) 을 쓴다.
    G8(2026-10-15): 입력 마스킹(inputAction=ANONYMIZE) 은 provider 5.x 가 선언하지 못해 CLI update-guardrail + create-guardrail-version 으로
    **버전 2** 를 만들었고 gateway-proxy env GUARDRAIL_VERSION=2 가 그것을 쓴다. 조건키가 env 와 다르면 모든 Bedrock 호출이 차단되므로
    여기서 같은 값을 준다. provider ≥ 6.8.0 으로 올려 input_action 을 선언하면 이 변수는 비우고 모듈 버전으로 돌아간다.
  EOT
  type        = string
  default     = ""
  validation {
    condition     = var.enforce_guardrail_version == "" || can(regex("^[0-9]+$", var.enforce_guardrail_version))
    error_message = "enforce_guardrail_version 은 비어 있거나 숫자 버전이어야 한다(DRAFT 금지)."
  }
}

variable "enable_ledger_export" {
  description = "A7. 원장(usage/audit) Aurora 클러스터 → S3 Parquet 일 1회 내보내기(EventBridge Scheduler 유니버설 타깃, 코드 0)."
  type        = bool
  default     = false
}

variable "enable_data_api" {
  description = "A8. Aurora Data API(enable_http_endpoint) + audit_ro 시크릿 + audit-reader IAM 역할. rds-data VPC 엔드포인트는 tfvars interface_endpoints 에 \"rds-data\" 를 함께 추가."
  type        = bool
  default     = false
}

variable "enable_log_stream_push" {
  description = "A9. 준실시간 로그 푸시(구독 필터 → Firehose/KDS). 이번 범위에서는 **미사용(선언만)** — closed-network/docs/log-api.md 의 옵션 섹션 참고."
  type        = bool
  default     = false
}

variable "enable_poc_budget_guard" {
  description = "A12. PoC 비용 가드 — Amazon Bedrock 월 예산 + Budget Action(APPLY_IAM_POLICY: IRSA 역할에 Deny 부착). 집계 지연(하루 2~3회) 때문에 수 시간 지연 하드스톱이다."
  type        = bool
  default     = false
}

variable "enable_audit_athena" {
  description = "A13. Athena 워크그룹 + 결과 위치(audit 버킷) 및 A3 invocation 로그의 S3 전량 사본(s3_delivery_enabled). enable_cloudtrail 가 true 여야 한다(check 블록)."
  type        = bool
  default     = false
}

variable "audit_log_retention_days" {
  description = "감사 성격 로그 보존(일): 앱 로그 그룹·invocation 로그 그룹·audit/invocation 버킷 lifecycle. 국내 개인정보 안전성 확보조치 기준(접속기록 1년 이상)에 맞춘 기본 365. 기존 log_retention_days(30, ALB/NFW/Flow) 와 분리."
  type        = number
  default     = 365
  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.audit_log_retention_days)
    error_message = "audit_log_retention_days 는 CloudWatch Logs 가 허용하는 보존 값(1,3,5,7,14,30,60,90,120,150,180,365,400,545,731,1096,1827,2192,2557,2922,3288,3653) 중 하나여야 합니다."
  }
}

variable "retain_audit_data" {
  description = "토글을 다시 false 로 내릴 때 로그 그룹(skip_destroy)·버킷 데이터를 유지할지. true 면 설정만 제거되고 데이터는 남는다(설계 §11.1)."
  type        = bool
  default     = true
}

variable "app_log_namespaces" {
  description = "A1 Fluent Bit grep 허용 네임스페이스 = 로그 그룹 `/aws/eks/<cluster>/<ns>` 생성 목록. 비우면 [application_namespace]. 다른 네임스페이스(idp·kube-system·external-secrets)는 전송되지 않는다(비용·PII)."
  type        = list(string)
  default     = []
}

variable "app_log_pod_execution_role_name" {
  description = "A1 로그 쓰기 정책을 붙일 `application` Fargate 프로파일의 pod execution role 이름 — enable_app_log_router = true 면 필수. 읽기 1회로 조회해 고정한다(`aws eks describe-fargate-profile --cluster-name <cluster> --fargate-profile-name application --query fargateProfile.podExecutionRoleArn`). module.eks 출력을 참조하지 않는 이유는 app-log-router.tf 주석."
  type        = string
  default     = ""
}

variable "invocation_log_class" {
  description = "A3 서울 invocation 로그 그룹 클래스. STANDARD(기본: Live Tail·구독 옵션 유지) 또는 INFREQUENT_ACCESS(수집 단가 절감; 데이터 보호·KMS·내보내기는 IA 도 지원). 생성 뒤 변경 불가."
  type        = string
  default     = "STANDARD"
  validation {
    condition     = contains(["STANDARD", "INFREQUENT_ACCESS"], var.invocation_log_class)
    error_message = "invocation_log_class 는 STANDARD 또는 INFREQUENT_ACCESS 여야 합니다."
  }
}

variable "pii_regex_account_enabled" {
  description = "KR_ACCOUNT(계좌번호 후보 정규식)를 A4 DPP·A5 가드레일에 포함할지. 오탐 검증(V11) 통과 뒤에만 true 권장."
  type        = bool
  default     = false
}

variable "guardrail_pii_action" {
  description = "A5 가드레일 민감정보 필터(내장 PII·정규식 공통) 액션: ANONYMIZE(마스킹, `{PII유형}` 토큰으로 치환) 또는 BLOCK."
  type        = string
  default     = "ANONYMIZE"
  validation {
    condition     = contains(["ANONYMIZE", "BLOCK"], var.guardrail_pii_action)
    error_message = "guardrail_pii_action 은 ANONYMIZE 또는 BLOCK 이어야 합니다."
  }
}

variable "guardrail_profile_identifier" {
  description = "enable_guardrail_cross_region = true 일 때 cross_region_config 에 쓰는 가드레일 프로파일(APAC)."
  type        = string
  default     = "apac.guardrail.v1:0"
}

variable "audit_reader_trusted_arns" {
  description = "A8 `audit-reader` 역할(감사 조회 전용: Data API·logs:Unmask·Athena·감사 버킷 읽기)을 assume 할 수 있는 IAM 주체 ARN 목록. 테스트 환경은 tfvars eks_access_entries.deployer.principal_arn 재사용, 고객 계정은 감사 담당자 역할. enable_data_api = true 면 1개 이상 필수."
  type        = list(string)
  default     = []
}

variable "ledger_export_schedule" {
  description = "A7 내보내기 스케줄(EventBridge Scheduler cron, UTC). 기본 18:30 UTC = KST 03:30(Aurora 백업 창 뒤)."
  type        = string
  default     = "cron(30 18 * * ? *)"
}

variable "ledger_export_tables" {
  description = "A7 ExportOnly 대상(database.schema.table)."
  type        = list(string)
  default     = ["gateway.usage.usage_logs", "gateway.audit.audit_logs"]
}

variable "poc_budget_limit_usd" {
  description = "A12 Amazon Bedrock 월 예산 한도(USD)."
  type        = number
  default     = 100
}

variable "poc_budget_action_threshold_pct" {
  description = "A12 Budget Action(IAM Deny 부착) 임계(실제 비용 %, 예산 한도 기준)."
  type        = number
  default     = 100
}

variable "budget_notification_emails" {
  description = "A12 예산 알림(80%/100%)·액션 실행 알림 구독 이메일. enable_poc_budget_guard = true 면 1개 이상 필수. 개인정보 — tfvars 외 문서·커밋 메시지에 재인용하지 않는다."
  type        = list(string)
  default     = []
}

variable "cloudtrail_object_lock_days" {
  description = "A2 audit 버킷 Object Lock(COMPLIANCE) 기본 보존 일수. 0 = Object Lock 미사용. ⚠️ Object Lock 은 버킷 생성 시에만 켤 수 있어 0 → N 전환은 버킷 재생성이다."
  type        = number
  default     = 0
}

locals {
  # A1 로그 그룹/grep 대상 네임스페이스(비우면 application_namespace 하나)
  app_log_namespaces = length(var.app_log_namespaces) > 0 ? var.app_log_namespaces : [var.application_namespace]
}

variable "poc_budget_action_approval_model" {
  description = <<-EOT
    A12 Budget Action 승인 방식. AUTOMATIC = 임계값을 넘으면 즉시 게이트웨이 IRSA 역할에 Deny 정책을 붙인다.
    MANUAL = 임계값을 넘으면 승인 대기로 두고 운영자가 콘솔/CLI 에서 실행한다.
    ⚠ 예산 필터는 계정 전체 Bedrock 비용이다. 다른 Bedrock 워크로드가 있는 계정에서는 만들자마자 임계값을 넘어
       AUTOMATIC 이면 게이트웨이 호출이 전부 막힐 수 있다 — 그런 계정에서는 MANUAL 로 두거나 한도를 계정 사용량에 맞춘다.
  EOT
  type        = string
  default     = "AUTOMATIC"
  validation {
    condition     = contains(["AUTOMATIC", "MANUAL"], var.poc_budget_action_approval_model)
    error_message = "poc_budget_action_approval_model 은 AUTOMATIC 또는 MANUAL 이어야 합니다."
  }
}

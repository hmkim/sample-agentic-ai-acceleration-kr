# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

variable "project" {
  description = "프로젝트 식별자 (예: llm-gateway)"
  type        = string
}

variable "environment" {
  description = "환경 (dev | staging | prod)"
  type        = string
  validation {
    # prod 만 사이징(NAT per-AZ, 로그 보존)이 달라지고 나머지 이름은 모두 non-prod 로 취급된다.
    # 테스트 환경 이름(closed, uptest ...)을 허용하도록 패턴 검사로 완화. (리소스 이름 접미어로 쓰이므로 소문자/숫자/하이픈만)
    condition     = can(regex("^[a-z][a-z0-9-]{1,15}$", var.environment))
    error_message = "environment 는 소문자로 시작하는 2~16자의 [a-z0-9-] 이어야 합니다 (예: dev, staging, prod, closed)."
  }
}

variable "cidr" {
  description = "VPC CIDR block"
  type        = string
  default     = "10.0.0.0/16"
}

variable "azs" {
  description = "가용 영역 목록 (최소 2개, prod는 3개 권장)"
  type        = list(string)
}

variable "private_subnet_cidrs" {
  description = "워크로드용 private subnet CIDR 리스트 (Fargate Pod 배치)"
  type        = list(string)
}

variable "public_subnet_cidrs" {
  description = "ALB용 public subnet CIDR 리스트"
  type        = list(string)
}

variable "database_subnet_cidrs" {
  description = "Aurora 전용 격리 subnet CIDR 리스트"
  type        = list(string)
}

variable "elasticache_subnet_cidrs" {
  description = "ElastiCache 전용 격리 subnet CIDR 리스트"
  type        = list(string)
}

variable "aws_region" {
  description = "AWS region (VPC Endpoint 서비스명에 사용)"
  type        = string
  default     = "ap-northeast-2"
}

variable "tags" {
  description = "공통 태그"
  type        = map(string)
  default     = {}
}

# ------------------------------------------------------------------------------
# 폐쇄망(closed-network) 옵션 — 기본값은 모두 "기존 동작 유지"(dev/prod 무영향)
# ------------------------------------------------------------------------------
variable "interface_endpoints" {
  description = <<-EOT
    기본 3개(bedrock, bedrock-runtime, sts) 외에 추가로 만들 Interface VPC Endpoint 서비스 이름
    (com.amazonaws.<region>. 뒤 부분). NAT 없이 Pod/JumpBox 가 AWS API 를 쓰려면
    ecr.api, ecr.dkr, logs, secretsmanager, kms, elasticloadbalancing, ec2, ssm, ssmmessages,
    ec2messages, eks 등을 넣는다. private_dns_enabled=true 이므로 코드 변경 없이 적용된다.
  EOT
  type        = list(string)
  default     = []
}

variable "enable_s3_gateway_endpoint" {
  description = "S3 Gateway Endpoint 생성(ECR 이미지 레이어·로그 적재가 NAT 를 우회). private/database RT 에 연결."
  type        = bool
  default     = false
}

variable "endpoint_ingress_cidrs" {
  description = "VPC Endpoint SG 443 ingress 에 추가로 허용할 CIDR (예: mgmt/JumpBox 서브넷)"
  type        = list(string)
  default     = []
}

variable "create_private_nat_gateway_route" {
  description = <<-EOT
    private RT 의 0.0.0.0/0 → NAT 경로를 모듈이 만들지 여부. Network Firewall 로 이그레스를
    중앙 통제하는 환경은 false 로 두고, 방화벽 모듈이 0.0.0.0/0 → NFW endpoint 경로를 대신 만든다.
    (같은 경로를 두 리소스가 관리하면 apply 마다 서로 덮어쓰므로 반드시 한쪽만 소유해야 한다)
  EOT
  type        = bool
  default     = true
}

variable "mgmt_subnet_cidrs" {
  description = "관리(JumpBox) 서브넷 CIDR(AZ 순서). private RT 공유(NAT/NFW 이그레스 동일). 빈 리스트면 생성 안 함."
  type        = list(string)
  default     = []
}

variable "client_vpn_subnet_cidrs" {
  description = "AWS Client VPN ENI 전용 서브넷 CIDR(AZ 순서). private RT 공유. 빈 리스트면 생성 안 함."
  type        = list(string)
  default     = []
}

variable "firewall_subnet_cidrs" {
  description = "Network Firewall endpoint 전용 서브넷 CIDR(/28 권장, AZ 순서). 전용 RT: 0.0.0.0/0 → NAT. 빈 리스트면 생성 안 함."
  type        = list(string)
  default     = []
}

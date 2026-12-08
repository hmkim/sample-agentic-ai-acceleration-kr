# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

variable "project" {
  type = string
}

variable "environment" {
  type = string
}

variable "aws_region" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "subnet_id" {
  description = "JumpBox 를 둘 관리 서브넷(private, 인바운드 없음)"
  type        = string
}

variable "instance_type" {
  type    = string
  default = "t3.small"
}

variable "cluster_name" {
  description = "kubeconfig 생성용 EKS 클러스터 이름(문자열로 전달해 순환 의존 회피)"
  type        = string
}

variable "kubectl_version" {
  description = "설치할 kubectl 버전(클러스터 minor ±1 이내)"
  type        = string
  default     = "1.35.0"
}

variable "secret_arns" {
  description = "JumpBox 가 읽을 수 있는 Secrets Manager 시크릿 ARN(패턴 허용). 예: 앱 시크릿 prefix, Aurora master secret"
  type        = list(string)
  default     = []
}

variable "ssm_parameter_prefix" {
  description = "JumpBox 가 읽는 SSM Parameter 경로 prefix (예: /llm-gateway/closed)"
  type        = string
}

variable "idp_hostname" {
  description = <<-EOT
    (선택) 공개 IdP 호스트명. 지정하면 2분마다 SSM 파라미터 `<ssm_parameter_prefix>/idp_alb_dns`
    에 적힌 내부 ALB DNS 를 dig 해 /etc/hosts 의 이 호스트 항목을 갱신한다
    → JumpBox 의 자동 테스트는 공개 경로(CDN) 대신 내부 ALB 로 직결된다. 빈 문자열이면 비활성.
  EOT
  type        = string
  default     = ""
}

variable "root_volume_gb" {
  type    = number
  default = 20
}

variable "tags" {
  type    = map(string)
  default = {}
}

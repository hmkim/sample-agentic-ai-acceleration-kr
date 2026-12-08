# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

variable "project" {
  type = string
}
variable "environment" {
  type = string
}
variable "vpc_id" {
  type = string
}
variable "vpc_cidr" {
  description = "인가 규칙 대상(전체 인증 사용자 → VPC 전체)"
  type        = string
}
variable "subnet_ids" {
  description = "Client VPN ENI 를 둘 서브넷(AZ별 1개, 2개 권장)"
  type        = list(string)
}
variable "client_cidr_block" {
  description = "VPN 클라이언트 주소 풀(/22 이상, VPC CIDR 와 겹치지 않게)"
  type        = string
  default     = "10.200.0.0/22"
}
variable "server_certificate_arn" {
  description = "같은 리전 ACM 인증서 ARN(공인 인증서 가능)"
  type        = string
}
variable "authentication_type" {
  description = "\"federated\"(SAML IdP, IAM SAML provider 생성) 또는 \"certificate\"(상호 인증서 mTLS, SAML provider 없음)"
  type        = string
  default     = "certificate"
  validation {
    condition     = contains(["federated", "certificate"], var.authentication_type)
    error_message = "authentication_type must be \"federated\" or \"certificate\"."
  }
}
variable "saml_metadata_document" {
  description = "(federated) IdP SAML 메타데이터 XML 본문 (Entra: 엔터프라이즈 앱 Federation Metadata XML / Keycloak: /protocol/saml/descriptor)"
  type        = string
  default     = ""
}
variable "client_root_certificate_chain_arn" {
  description = "(certificate) 클라이언트 인증서를 서명한 CA 체인이 담긴 ACM 인증서 ARN(같은 리전, import). 보통 클라이언트 인증서+키+CA 체인을 import 한 것"
  type        = string
  default     = ""
}
variable "dns_servers" {
  description = "VPN 클라이언트에 내려줄 DNS (VPC 리졸버 = VPC CIDR +2). 사내 호스트명을 내부 ALB 로 해석"
  type        = list(string)
}
variable "transport_protocol" {
  type    = string
  default = "tcp" # 사무실 네트워크에서 UDP 443 차단 사례 대비
}
variable "session_timeout_hours" {
  type    = number
  default = 8
}
variable "log_retention_days" {
  type    = number
  default = 30
}
variable "group_authorization_rules" {
  description = <<-EOT
    (선택) 그룹 기반 인가 규칙 목록. access_group_id 는 SAML assertion 의 memberOf 속성값과 정확히 일치해야 한다
    (Entra: 그룹 ObjectID GUID, Keycloak Group Membership 매퍼: 그룹 이름). 비우면 전체 인증 사용자 규칙만 적용.
  EOT
  type = list(object({
    description     = string
    target_cidr     = string
    access_group_id = string
  }))
  default = []
}
variable "tags" {
  type    = map(string)
  default = {}
}

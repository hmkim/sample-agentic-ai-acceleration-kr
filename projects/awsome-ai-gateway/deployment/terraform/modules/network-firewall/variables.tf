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
variable "firewall_subnet_ids" {
  description = "방화벽 endpoint 서브넷(AZ당 1개). 전용 RT 0.0.0.0/0 → NAT 는 vpc 모듈이 만든다."
  type        = list(string)
}
variable "private_route_table_ids" {
  description = "기본 경로를 방화벽으로 돌릴 RT(private; mgmt/cvpn 서브넷이 공유). manage_default_routes=true 일 때만 변경"
  type        = list(string)
}
variable "public_route_table_ids" {
  description = "복귀 경로(보호 CIDR → 방화벽 endpoint)를 넣을 public RT"
  type        = list(string)
}
variable "protected_cidrs" {
  description = "방화벽 뒤에 있는 서브넷 CIDR(복귀 경로 대상). 예: private + mgmt + cvpn"
  type        = list(string)
}
variable "manage_default_routes" {
  description = <<-EOT
    true 면 private RT 0.0.0.0/0 → 방화벽 endpoint, public RT <protected_cidr> → 방화벽 endpoint 경로를 만든다.
    vpc 모듈의 create_private_nat_gateway_route 를 먼저 false 로 바꿔 NAT 경로를 제거한 뒤 켠다(같은 경로 2중 소유 방지).
  EOT
  type        = bool
  default     = false
}
variable "allowed_domains" {
  description = "이그레스 허용 도메인(TLS SNI / HTTP Host). 접두 '.' 은 하위 도메인 포함(예: .example.com)."
  type        = list(string)
}
variable "log_bucket" {
  description = "ALERT/FLOW 로그 S3 버킷(prefix nfw/). 빈 문자열이면 로깅 비활성"
  type        = string
  default     = ""
}
variable "tags" {
  type    = map(string)
  default = {}
}

# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# AWS Client VPN — 사용자 진입 경로 (고객 P2S VPN + Entra SAML 대응, R1)
# ------------------------------------------------------------------------------
# - 인증(authentication_type):
#   * "federated"   : SAML. IdP 메타데이터로 IAM SAML provider 를 만들고 endpoint 에 연결.
#                     브라우저 SAML 흐름: AWS VPN Client → IdP 로그인(MFA) → http://127.0.0.1:35001 ACS.
#                     (Entra ID 등 조직 IdP 를 쓰는 환경의 정상 구성. 계정 보안 정책이 IAM SAML provider
#                     등록을 제한하는 테스트 계정에서는 certificate 를 쓴다.)
#   * "certificate" : 상호 인증서(mTLS). 클라이언트 CA(ACM import) 로 서명된 클라이언트 인증서로 인증.
#                     IAM SAML provider 를 만들지 않는다.
# - split-tunnel: VPC 경로만 터널(인터넷은 로컬). DNS 는 VPC 리졸버 → 사내 호스트명이 내부 ALB 로 해석.
# - 인가: 전체 인증 사용자 → VPC CIDR. (선택) 그룹 규칙 memberOf(federated 만).
# ==============================================================================

locals {
  name         = "${var.project}-${var.environment}-cvpn"
  is_federated = var.authentication_type == "federated"
}

resource "aws_iam_saml_provider" "idp" {
  count                  = local.is_federated ? 1 : 0
  name                   = local.name
  saml_metadata_document = var.saml_metadata_document
  tags                   = var.tags
}

resource "aws_cloudwatch_log_group" "this" {
  name              = "/aws/clientvpn/${local.name}"
  retention_in_days = var.log_retention_days
  tags              = var.tags
}

resource "aws_cloudwatch_log_stream" "this" {
  name           = "connections"
  log_group_name = aws_cloudwatch_log_group.this.name
}

resource "aws_security_group" "this" {
  name        = local.name
  description = "Client VPN endpoint ENIs (client traffic egress into the VPC)"
  vpc_id      = var.vpc_id
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
  tags = merge(var.tags, { Name = local.name })
}

resource "aws_ec2_client_vpn_endpoint" "this" {
  description            = "${local.name} (${local.is_federated ? "SAML federated" : "mutual TLS"}, split-tunnel)"
  server_certificate_arn = var.server_certificate_arn
  client_cidr_block      = var.client_cidr_block
  split_tunnel           = true
  transport_protocol     = var.transport_protocol
  vpn_port               = 443
  session_timeout_hours  = var.session_timeout_hours
  dns_servers            = var.dns_servers
  vpc_id                 = var.vpc_id
  security_group_ids     = [aws_security_group.this.id]
  self_service_portal    = "disabled"

  dynamic "authentication_options" {
    for_each = local.is_federated ? [1] : []
    content {
      type              = "federated-authentication"
      saml_provider_arn = aws_iam_saml_provider.idp[0].arn
    }
  }

  dynamic "authentication_options" {
    for_each = local.is_federated ? [] : [1]
    content {
      type                       = "certificate-authentication"
      root_certificate_chain_arn = var.client_root_certificate_chain_arn
    }
  }

  connection_log_options {
    enabled               = true
    cloudwatch_log_group  = aws_cloudwatch_log_group.this.name
    cloudwatch_log_stream = aws_cloudwatch_log_stream.this.name
  }

  tags = merge(var.tags, { Name = local.name })
}

resource "aws_ec2_client_vpn_network_association" "this" {
  count                  = length(var.subnet_ids)
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.this.id
  subnet_id              = var.subnet_ids[count.index]
}

# 전체 인증 사용자 → VPC
resource "aws_ec2_client_vpn_authorization_rule" "all_users_vpc" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.this.id
  target_network_cidr    = var.vpc_cidr
  authorize_all_groups   = true
  description            = "all authenticated users -> VPC"
}

# (선택) 그룹 규칙 — memberOf 값 일치 (federated 전용)
resource "aws_ec2_client_vpn_authorization_rule" "groups" {
  count                  = local.is_federated ? length(var.group_authorization_rules) : 0
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.this.id
  target_network_cidr    = var.group_authorization_rules[count.index].target_cidr
  access_group_id        = var.group_authorization_rules[count.index].access_group_id
  description            = var.group_authorization_rules[count.index].description
}

# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# AWS Network Firewall — 중앙 이그레스 통제 (고객 NFW 도메인 허용목록 대응, R4)
# ------------------------------------------------------------------------------
# 경로: private/mgmt/cvpn 서브넷 RT 0.0.0.0/0 → NFW endpoint(nfw 서브넷) → nfw RT 0.0.0.0/0 → NAT → IGW
#       public RT: <보호 CIDR> → NFW endpoint (복귀 대칭)
# 정책: stateless 전부 stateful 로 전달 → 도메인 허용목록(TLS SNI / HTTP Host) pass,
#       그 외 established 흐름 drop + alert (STRICT_ORDER, aws:drop_established + aws:alert_established)
#       ※ TLS 는 SNI 가 핸드셰이크 뒤에 오므로 "핸드셰이크는 되고 이후 드롭" 이 정상 동작이다.
#       VPC 내부·VPC Endpoint·VPC DNS 트래픽은 방화벽을 지나지 않는다(로컬 라우팅).
# ==============================================================================

locals {
  name = "${var.project}-${var.environment}-nfw"
}

resource "aws_networkfirewall_rule_group" "domain_allowlist" {
  name     = "${local.name}-domain-allowlist"
  type     = "STATEFUL"
  capacity = 200
  rule_group {
    rules_source {
      rules_source_list {
        generated_rules_type = "ALLOWLIST"
        target_types         = ["TLS_SNI", "HTTP_HOST"]
        targets              = var.allowed_domains
      }
    }
    stateful_rule_options {
      rule_order = "STRICT_ORDER"
    }
  }
  tags = merge(var.tags, { Name = "${local.name}-domain-allowlist" })
}

resource "aws_networkfirewall_firewall_policy" "this" {
  name = "${local.name}-policy"
  firewall_policy {
    stateless_default_actions          = ["aws:forward_to_sfe"]
    stateless_fragment_default_actions = ["aws:forward_to_sfe"]
    stateful_engine_options {
      rule_order = "STRICT_ORDER"
    }
    # 허용목록에 없는 흐름: 드롭 + 경보(로그) — "미등록 도메인 Drop 로그" 가 고객 요건의 증거
    stateful_default_actions = ["aws:drop_established", "aws:alert_established"]
    stateful_rule_group_reference {
      priority     = 10
      resource_arn = aws_networkfirewall_rule_group.domain_allowlist.arn
    }
  }
  tags = merge(var.tags, { Name = "${local.name}-policy" })
}

resource "aws_networkfirewall_firewall" "this" {
  name                     = local.name
  firewall_policy_arn      = aws_networkfirewall_firewall_policy.this.arn
  vpc_id                   = var.vpc_id
  delete_protection        = false
  subnet_change_protection = false
  dynamic "subnet_mapping" {
    for_each = toset(var.firewall_subnet_ids)
    content {
      subnet_id = subnet_mapping.value
    }
  }
  tags = merge(var.tags, { Name = local.name })
}

resource "aws_networkfirewall_logging_configuration" "this" {
  count        = var.log_bucket != "" ? 1 : 0
  firewall_arn = aws_networkfirewall_firewall.this.arn
  logging_configuration {
    log_destination_config {
      log_destination_type = "S3"
      log_type             = "ALERT"
      log_destination = {
        bucketName = var.log_bucket
        prefix     = "nfw/alert"
      }
    }
    log_destination_config {
      log_destination_type = "S3"
      log_type             = "FLOW"
      log_destination = {
        bucketName = var.log_bucket
        prefix     = "nfw/flow"
      }
    }
  }
}

# endpoint id: AZ(서브넷) → vpce-xxxx
locals {
  endpoint_ids_by_az = {
    for s in aws_networkfirewall_firewall.this.firewall_status[0].sync_states :
    s.availability_zone => one([for a in s.attachment : a.endpoint_id])
  }
  endpoint_ids = values(local.endpoint_ids_by_az)
  # 단일 endpoint 테스트 구성: 모든 RT 가 첫 endpoint 를 쓴다(prod 은 AZ별 endpoint 로 매핑할 것)
  primary_endpoint_id = length(local.endpoint_ids) > 0 ? local.endpoint_ids[0] : null
}

# private RT 기본 경로 → 방화벽 (vpc 모듈 create_private_nat_gateway_route=false 전제)
resource "aws_route" "private_default_to_firewall" {
  count                  = var.manage_default_routes ? length(var.private_route_table_ids) : 0
  route_table_id         = var.private_route_table_ids[count.index]
  destination_cidr_block = "0.0.0.0/0"
  vpc_endpoint_id        = local.primary_endpoint_id
}

# public RT 복귀 경로: 보호 CIDR → 방화벽 (local 보다 구체적인 경로가 우선)
resource "aws_route" "public_return_to_firewall" {
  for_each = var.manage_default_routes ? {
    # 키는 RT 인덱스(정적)로 만든다. RT ID 를 키에 쓰면 VPC 와 같은 apply 에서 키가 미확정이라 plan 이 실패한다.
    for pair in setproduct(range(length(var.public_route_table_ids)), var.protected_cidrs) : "${pair[0]}|${pair[1]}" => { rt = var.public_route_table_ids[pair[0]], cidr = pair[1] }
  } : {}
  route_table_id         = each.value.rt
  destination_cidr_block = each.value.cidr
  vpc_endpoint_id        = local.primary_endpoint_id
}

output "firewall_arn" {
  value = aws_networkfirewall_firewall.this.arn
}
output "endpoint_ids_by_az" {
  value = local.endpoint_ids_by_az
}
output "rule_group_arn" {
  value = aws_networkfirewall_rule_group.domain_allowlist.arn
}

# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

output "vpc_id" {
  description = "생성된 VPC ID"
  value       = module.vpc.vpc_id
}

output "vpc_cidr" {
  description = "VPC CIDR block"
  value       = module.vpc.vpc_cidr_block
}

output "private_subnet_ids" {
  description = "워크로드용 private subnet ID 리스트 (Fargate)"
  value       = module.vpc.private_subnets
}

output "public_subnet_ids" {
  description = "Public subnet ID 리스트 (ALB)"
  value       = module.vpc.public_subnets
}

output "database_subnet_group_name" {
  description = "Aurora용 DB subnet group name"
  value       = module.vpc.database_subnet_group_name
}

output "elasticache_subnet_group_name" {
  description = "ElastiCache subnet group name"
  value       = module.vpc.elasticache_subnet_group_name
}

output "private_subnet_cidrs" {
  value = module.vpc.private_subnets_cidr_blocks
}

output "default_security_group_id" {
  value = module.vpc.default_security_group_id
}

output "nat_public_ips" {
  description = "NAT Gateway public IP 리스트 (외부 서비스 방화벽 allow-list용)"
  value       = module.vpc.nat_public_ips
}


# ── 폐쇄망 확장 출력 (해당 var 가 비어 있으면 빈 리스트) ──
output "mgmt_subnet_ids" {
  description = "관리(JumpBox) 서브넷 ID"
  value       = aws_subnet.mgmt[*].id
}

output "mgmt_subnet_cidrs" {
  value = aws_subnet.mgmt[*].cidr_block
}

output "client_vpn_subnet_ids" {
  description = "Client VPN ENI 서브넷 ID"
  value       = aws_subnet.client_vpn[*].id
}

output "firewall_subnet_ids" {
  description = "Network Firewall endpoint 서브넷 ID"
  value       = aws_subnet.firewall[*].id
}

output "firewall_route_table_ids" {
  value = aws_route_table.firewall[*].id
}

output "private_route_table_ids" {
  value = module.vpc.private_route_table_ids
}

output "public_route_table_ids" {
  value = module.vpc.public_route_table_ids
}

output "natgw_ids" {
  value = module.vpc.natgw_ids
}

output "igw_id" {
  value = module.vpc.igw_id
}

output "vpc_endpoint_security_group_id" {
  description = "Interface Endpoint 공용 SG"
  value       = aws_security_group.vpce_bedrock.id
}

output "interface_endpoint_ids" {
  value = merge(
    { bedrock = aws_vpc_endpoint.bedrock.id, bedrock-runtime = aws_vpc_endpoint.bedrock_runtime.id, sts = aws_vpc_endpoint.sts.id },
    { for k, v in aws_vpc_endpoint.extra : k => v.id },
  )
}

# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# VPC Module — terraform-aws-modules/vpc/aws wrapper
# ------------------------------------------------------------------------------
# 조직 표준(태그, Flow Log, NAT 정책)을 고정하고, dev/prod 환경 차이는 var로 주입.
# EKS Fargate에 필요한 subnet 태그를 자동 주입.
# ==============================================================================

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 5.13"

  name = "${var.project}-${var.environment}"
  cidr = var.cidr

  azs             = var.azs
  private_subnets = var.private_subnet_cidrs
  public_subnets  = var.public_subnet_cidrs
  # Aurora/ElastiCache 전용 격리 subnet (인터넷 접근 불필요)
  database_subnets    = var.database_subnet_cidrs
  elasticache_subnets = var.elasticache_subnet_cidrs

  # NAT — prod는 AZ별 분리, dev는 비용 절감 위해 단일 NAT
  enable_nat_gateway     = true
  single_nat_gateway     = var.environment != "prod"
  one_nat_gateway_per_az = var.environment == "prod"
  # 폐쇄망: Network Firewall 모듈이 private RT 의 기본 경로를 소유하면 false
  create_private_nat_gateway_route = var.create_private_nat_gateway_route

  enable_dns_hostnames = true
  enable_dns_support   = true

  # VPC Flow Log — 항상 활성화(감사/보안)
  enable_flow_log                                 = true
  create_flow_log_cloudwatch_log_group            = true
  create_flow_log_cloudwatch_iam_role             = true
  flow_log_max_aggregation_interval               = 60
  flow_log_cloudwatch_log_group_retention_in_days = var.environment == "prod" ? 90 : 30

  # EKS Fargate 전용 subnet 태그 — ALB Controller가 자동 발견
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"
    "karpenter.sh/discovery"          = "${var.project}-${var.environment}"
  }
  public_subnet_tags = {
    "kubernetes.io/role/elb" = "1"
  }

  # 별도 DB subnet group 생성 (Aurora 모듈이 사용)
  create_database_subnet_group           = true
  create_database_subnet_route_table     = true
  create_database_internet_gateway_route = false # DB는 외부 접근 불가
  create_database_nat_gateway_route      = false

  # ElastiCache subnet group
  create_elasticache_subnet_group = true

  tags = merge(var.tags, {
    Project     = var.project
    Environment = var.environment
    ManagedBy   = "terraform"
    Module      = "vpc"
  })
}

# ==============================================================================
# VPC Endpoints — Bedrock PrivateLink (NAT 미경유, VPC 내부 직접 연결)
# ------------------------------------------------------------------------------
# Pod → ENI (VPC Endpoint) → Bedrock/STS. 퍼블릭 인터넷을 경유하지 않음.
# private_dns_enabled=true: 기존 bedrock-runtime.{region}.amazonaws.com 호출이
# 코드 변경 없이 자동으로 VPC Endpoint 프라이빗 IP로 해석됨.
# ==============================================================================

resource "aws_security_group" "vpce_bedrock" {
  name_prefix = "${var.project}-${var.environment}-vpce-bedrock-"
  vpc_id      = module.vpc.vpc_id
  description = "Allow HTTPS from private subnets to Bedrock VPC Endpoint"

  ingress {
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = concat(var.private_subnet_cidrs, var.endpoint_ingress_cidrs)
    description = "HTTPS from Fargate pods (+ mgmt/JumpBox when set)"
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(var.tags, {
    Name = "${var.project}-${var.environment}-vpce-bedrock"
  })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_endpoint" "bedrock_runtime" {
  vpc_id              = module.vpc.vpc_id
  service_name        = "com.amazonaws.${var.aws_region}.bedrock-runtime"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = module.vpc.private_subnets
  security_group_ids  = [aws_security_group.vpce_bedrock.id]
  private_dns_enabled = true

  tags = merge(var.tags, {
    Name = "${var.project}-${var.environment}-vpce-bedrock-runtime"
  })
}

resource "aws_vpc_endpoint" "bedrock" {
  vpc_id              = module.vpc.vpc_id
  service_name        = "com.amazonaws.${var.aws_region}.bedrock"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = module.vpc.private_subnets
  security_group_ids  = [aws_security_group.vpce_bedrock.id]
  private_dns_enabled = true

  tags = merge(var.tags, {
    Name = "${var.project}-${var.environment}-vpce-bedrock"
  })
}

resource "aws_vpc_endpoint" "sts" {
  vpc_id              = module.vpc.vpc_id
  service_name        = "com.amazonaws.${var.aws_region}.sts"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = module.vpc.private_subnets
  security_group_ids  = [aws_security_group.vpce_bedrock.id]
  private_dns_enabled = true

  tags = merge(var.tags, {
    Name = "${var.project}-${var.environment}-vpce-sts"
  })
}


# ==============================================================================
# 폐쇄망 확장 — 추가 Interface Endpoint / S3 Gateway Endpoint / 전용 서브넷
# ------------------------------------------------------------------------------
# 모두 var 가 비어 있으면 리소스 0개 → dev/prod 기존 환경 plan 에 영향 없음.
# ==============================================================================

# 추가 Interface Endpoint (ecr.api, ecr.dkr, logs, secretsmanager, kms, elasticloadbalancing,
# ec2, ssm, ssmmessages, ec2messages, eks ...). Bedrock 용 SG 를 공유(443 from private/mgmt).
resource "aws_vpc_endpoint" "extra" {
  for_each = toset(var.interface_endpoints)

  vpc_id              = module.vpc.vpc_id
  service_name        = "com.amazonaws.${var.aws_region}.${each.value}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = module.vpc.private_subnets
  security_group_ids  = [aws_security_group.vpce_bedrock.id]
  private_dns_enabled = true

  tags = merge(var.tags, {
    Name = "${var.project}-${var.environment}-vpce-${replace(each.value, ".", "-")}"
  })
}

# S3 Gateway Endpoint — ECR 이미지 레이어(S3 백엔드)·로그 적재가 NAT 를 우회.
# private RT(mgmt/cvpn 서브넷도 공유) + database RT 에 연결. 무료.
resource "aws_vpc_endpoint" "s3" {
  count = var.enable_s3_gateway_endpoint ? 1 : 0

  vpc_id            = module.vpc.vpc_id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids = concat(
    module.vpc.private_route_table_ids,
    module.vpc.database_route_table_ids,
    aws_route_table.firewall[*].id,
  )

  tags = merge(var.tags, {
    Name = "${var.project}-${var.environment}-vpce-s3"
  })
}

# ── 관리(JumpBox) 서브넷: private RT 공유 → 이그레스 정책(NAT/NFW)이 Pod 와 동일 ──
resource "aws_subnet" "mgmt" {
  count = length(var.mgmt_subnet_cidrs)

  vpc_id                  = module.vpc.vpc_id
  cidr_block              = var.mgmt_subnet_cidrs[count.index]
  availability_zone       = var.azs[count.index]
  map_public_ip_on_launch = false

  tags = merge(var.tags, {
    Name = "${var.project}-${var.environment}-mgmt-${var.azs[count.index]}"
    Tier = "mgmt"
  })
}

resource "aws_route_table_association" "mgmt" {
  count = length(var.mgmt_subnet_cidrs)

  subnet_id      = aws_subnet.mgmt[count.index].id
  route_table_id = element(module.vpc.private_route_table_ids, count.index)
}

# ── Client VPN ENI 서브넷: private RT 공유(split-tunnel 이므로 VPC 내부 경로만 필요) ──
resource "aws_subnet" "client_vpn" {
  count = length(var.client_vpn_subnet_cidrs)

  vpc_id                  = module.vpc.vpc_id
  cidr_block              = var.client_vpn_subnet_cidrs[count.index]
  availability_zone       = var.azs[count.index]
  map_public_ip_on_launch = false

  tags = merge(var.tags, {
    Name = "${var.project}-${var.environment}-cvpn-${var.azs[count.index]}"
    Tier = "client-vpn"
  })
}

resource "aws_route_table_association" "client_vpn" {
  count = length(var.client_vpn_subnet_cidrs)

  subnet_id      = aws_subnet.client_vpn[count.index].id
  route_table_id = element(module.vpc.private_route_table_ids, count.index)
}

# ── Network Firewall endpoint 서브넷: 전용 RT, 0.0.0.0/0 → NAT(같은 AZ 또는 단일 NAT) ──
# NFW endpoint 자체와 private/public RT 재배선은 modules/network-firewall 이 담당(단계 분리).
resource "aws_subnet" "firewall" {
  count = length(var.firewall_subnet_cidrs)

  vpc_id                  = module.vpc.vpc_id
  cidr_block              = var.firewall_subnet_cidrs[count.index]
  availability_zone       = var.azs[count.index]
  map_public_ip_on_launch = false

  tags = merge(var.tags, {
    Name = "${var.project}-${var.environment}-nfw-${var.azs[count.index]}"
    Tier = "firewall"
  })
}

resource "aws_route_table" "firewall" {
  count = length(var.firewall_subnet_cidrs)

  vpc_id = module.vpc.vpc_id

  tags = merge(var.tags, {
    Name = "${var.project}-${var.environment}-nfw-rt-${var.azs[count.index]}"
  })
}

resource "aws_route" "firewall_nat" {
  count = length(var.firewall_subnet_cidrs)

  route_table_id         = aws_route_table.firewall[count.index].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = element(module.vpc.natgw_ids, count.index)
}

resource "aws_route_table_association" "firewall" {
  count = length(var.firewall_subnet_cidrs)

  subnet_id      = aws_subnet.firewall[count.index].id
  route_table_id = aws_route_table.firewall[count.index].id
}

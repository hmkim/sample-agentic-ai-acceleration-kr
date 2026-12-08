# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# llm-gateway (vanilla) — 폐쇄망(closed-network) 테스트 환경
# ------------------------------------------------------------------------------
# dev/uptest 와 같은 모듈을 쓰되, 다음을 추가한다:
#  - Interface Endpoint 13종 + S3 Gateway (Pod/JumpBox 가 NAT 없이 AWS API 사용)
#  - 관리(JumpBox)·Client VPN·Network Firewall 전용 서브넷
#  - Cognito 미생성(외부 IdP: Entra 또는 테스트용 Keycloak), Fargate profile `idp`
#  - 로그 버킷(ALB/NFW/Flow Logs → S3 → Athena)
#  - ALB Controller / ESO 이미지는 ECR 미러(사내 레지스트리 요건)
# ==============================================================================

# 다른 계정 이식성: account_id 를 동적 조회해 전역 unique 가 필요한 리소스명
# (Cognito Hosted UI 도메인 등)을 자동 생성. 신규 계정은 tfvars 수정 없이 동작.
data "aws_caller_identity" "current" {}

# 생성 가능한 EKS 버전 목록 — eks_cluster_version 이 여기 없으면 plan 단계에서 경고한다
# (존재하지 않는 minor, 또는 extended 까지 끝나 생성 불가가 된 minor 를 커밋하는 사고 방지).
data "aws_eks_cluster_versions" "available" {}

check "eks_version_creatable" {
  assert {
    condition = contains(
      [for v in data.aws_eks_cluster_versions.available.cluster_versions : v.cluster_version],
      var.eks_cluster_version
    )
    error_message = "eks_cluster_version=${var.eks_cluster_version} 은(는) 이 리전에서 생성/지원되는 버전 목록에 없습니다. `aws eks describe-cluster-versions` 를 확인하세요."
  }
}

locals {
  # Cognito 도메인 suffix 미지정("")이면 account_id 로 자동 생성(전 세계 unique 보장 —
  # 신규 계정 forgot-to-override 방지). 명시하면 그 값 사용(기존 환경 호환).
  cognito_domain_suffix = (
    var.cognito_domain_suffix != ""
    ? var.cognito_domain_suffix
    : "vanilla-auth-${data.aws_caller_identity.current.account_id}"
  )
}

module "vpc" {
  source = "../../modules/vpc"

  project                  = var.project
  environment              = var.environment
  aws_region               = var.aws_region
  cidr                     = var.vpc_cidr
  azs                      = var.azs
  private_subnet_cidrs     = var.private_subnet_cidrs
  public_subnet_cidrs      = var.public_subnet_cidrs
  database_subnet_cidrs    = var.database_subnet_cidrs
  elasticache_subnet_cidrs = var.elasticache_subnet_cidrs

  # 폐쇄망 확장
  interface_endpoints              = var.interface_endpoints
  enable_s3_gateway_endpoint       = true
  endpoint_ingress_cidrs           = var.mgmt_subnet_cidrs
  mgmt_subnet_cidrs                = var.mgmt_subnet_cidrs
  client_vpn_subnet_cidrs          = var.client_vpn_subnet_cidrs
  firewall_subnet_cidrs            = var.firewall_subnet_cidrs
  create_private_nat_gateway_route = var.create_private_nat_gateway_route

  tags = var.tags
}

locals {
  cluster_name = "${var.project}-${var.environment}"
  # JumpBox 역할을 EKS access entry(cluster-admin)에 추가. 역할 ARN 은 IAM 이름에서 조립해
  # jumpbox 모듈 ↔ eks 모듈 간 순환 의존을 피한다(jumpbox 모듈은 eks 출력을 쓰지 않는다).
  jumpbox_access_entry = var.enable_jumpbox ? {
    jumpbox = {
      principal_arn = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${local.cluster_name}-jumpbox"
      policy_associations = {
        admin = {
          policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = { type = "cluster" }
        }
      }
    }
  } : {}
}

module "eks" {
  source = "../../modules/eks-fargate"

  project     = var.project
  environment = var.environment
  # 두 값은 minor 홉마다 **함께** 움직인다. 순서/기한은 variables.tf 의
  # eks_cluster_version · eks_addon_versions 주석 참고.
  cluster_version    = var.eks_cluster_version
  addon_versions     = var.eks_addon_versions
  vpc_id             = module.vpc.vpc_id
  private_subnet_ids = module.vpc.private_subnet_ids
  # 구축 중: 운영자 /32 허용목록(고객 "사무실 IP 제한" 대응) → 최종 [] = private-only
  public_access_cidrs = var.eks_public_access_cidrs

  application_namespace    = var.application_namespace
  extra_fargate_namespaces = var.extra_fargate_namespaces
  access_entries           = merge(var.eks_access_entries, local.jumpbox_access_entry)

  tags = var.tags
}

module "irsa" {
  source = "../../modules/irsa"

  project                    = var.project
  environment                = var.environment
  oidc_provider_arn          = module.eks.oidc_provider_arn
  k8s_namespace              = var.application_namespace
  bedrock_allowed_model_arns = var.bedrock_allowed_model_arns
  cognito_user_pool_arn      = var.enable_cognito ? module.cognito[0].user_pool_arn : ""
  cowork_role_arn            = var.cowork_role_arn
  claude_code_374_role_arn   = var.claude_code_374_role_arn
  mantle_regions             = var.mantle_regions

  # 감사 대조(/admin/audit/invocation-log/*)용 Logs Insights 읽기 권한. 로깅이 꺼져 있으면
  # 빈 문자열이 와서 권한 statement 자체가 렌더되지 않는다(불필요한 권한을 남기지 않는다).
  # 관리형 우선 A3: 서울 인스턴스가 켜지면 그 로그 그룹을, 아니면 기존 us-east-2 인스턴스 값(꺼져 있으면 "").
  bedrock_invocation_log_group_arn = var.enable_invocation_logging_seoul ? module.bedrock_invocation_logging_seoul.log_group_arn : module.bedrock_invocation_logging.log_group_arn

  # 본문 로깅 sink 쓰기 권한(쓰기 전용). body_logging 이 꺼져 있으면 빈 문자열이 와서
  # statement 가 렌더되지 않는다.
  body_log_firehose_arn = module.body_logging.firehose_stream_arn
  body_log_bucket_arn   = module.body_logging.bucket_arn

  # 관리형 우선 A5/A6 — 가드레일 ApplyGuardrail Allow / Invoke 조건키 강제(+Deny). 빈 문자열 = 미사용(기존 정책 그대로).
  guardrail_arn = var.enable_guardrail ? module.bedrock_guardrail[0].guardrail_arn : ""
  required_guardrail_arn = var.enforce_guardrail_iam && var.enable_guardrail ? (
    var.enforce_guardrail_version != "" ? "${module.bedrock_guardrail[0].guardrail_arn}:${var.enforce_guardrail_version}" : module.bedrock_guardrail[0].guardrail_version_arn
  ) : ""

  tags = var.tags
}

# ─── 요청/응답 본문 로깅 sink (Firehose → S3) ───
# ⚠️ 여기 담기는 것은 **마스킹되지 않은** 프롬프트/응답 본문이다. 그래서 기본이 false 고,
#    켜도 그것만으로는 수집이 시작되지 않는다 — gateway-proxy 의 두 번째 잠금(관리자
#    런타임 토글, /monitoring 화면)이 기본 OFF 다. 즉 인프라 opt-in + 운영자 opt-in 둘 다
#    필요하고, 켜는 조작은 audit.audit_logs 에 남는다.
# ⚠️ AWS 네이티브 invocation logging(위 bedrock_invocation_logging)과 다른 것이다.
#    그쪽은 계정×리전 단위 AWS 설정이고 Mantle 트래픽을 전혀 잡지 못한다. 이 sink 는
#    게이트웨이가 직접 쓰므로 두 평면을 모두 덮는다.
module "body_logging" {
  source = "../../modules/body-logging"

  enabled     = var.enable_body_logging
  project     = var.project
  environment = var.environment

  log_retention_days = var.body_log_retention_days
  # dev 라도 false 다 — 버킷 내용물이 프롬프트 본문이므로 destroy 로 조용히 비워지게
  # 두지 않는다. 정말 필요하면 tfvars 에서 명시적으로 켠다.
  force_destroy = false

  tags = var.tags
}

# ─── Bedrock model-invocation logging (GPT-5.6 runtime plane 본문 감사) ───
# ⚠️ 이 모듈이 켜지면 us-east-2 **계정 전체** 의 Bedrock 요청/응답 본문이 수집된다.
#    provider 를 별칭으로 명시 전달하는 것이 필수다(모듈 versions.tf 의
#    configuration_aliases) — 기본 provider(서울) 상속을 문법 수준에서 막는다.
# ⚠️ default 는 false 다. dev us-east-2 는 현재 provision_bedrock_invocation_logging.py
#    가 소유하고 있으므로, 켜기 전에 variables.tf 의 import 절차를 따라야 한다.
module "bedrock_invocation_logging" {
  source = "../../modules/bedrock-invocation-logging"
  providers = {
    aws.logs = aws.bedrock_openai
  }

  enabled     = var.enable_bedrock_invocation_logging
  project     = var.project
  environment = var.environment

  log_region                = var.bedrock_invocation_log_region
  log_retention_days        = var.bedrock_invocation_log_retention_days
  large_body_retention_days = var.bedrock_invocation_log_retention_days
  # text 만 — 우리가 감사하는 것은 프롬프트/응답 텍스트이고, GPT-5.6 경로에는 image/video
  # modality 가 없어 켜면 sidecar 용량만 늘고 얻는 게 없다.
  modalities = ["text"]

  tags = var.tags
}

module "alb_controller" {
  source = "../../modules/alb-controller"

  project           = var.project
  environment       = var.environment
  cluster_name      = module.eks.cluster_name
  oidc_provider_arn = module.eks.oidc_provider_arn
  vpc_id            = module.vpc.vpc_id
  aws_region        = var.aws_region

  chart_version = var.alb_controller_chart_version

  # 폐쇄망: ECR 미러 이미지, Shield/WAF API 미호출
  image_repository   = var.alb_controller_image_repository
  image_tag          = var.alb_controller_image_tag
  disable_waf_shield = var.alb_controller_disable_waf_shield

  tags = var.tags

  # Fargate 프로파일이 ACTIVE 된 뒤에 helm_release 를 시작해야 한다.
  # 위 인자(cluster_name/oidc_provider_arn/vpc_id)는 클러스터 생성 직후 확정되므로
  # 이것만으로는 fargate_profiles·cluster_addons 에 대한 의존이 그래프에 안 잡히고,
  # terraform 이 프로파일 생성과 helm_release 를 병렬로 돌린다.
  # Fargate 는 Pod 를 만들 때 매칭되는 프로파일이 있어야 fargate-scheduler 에
  # 배정한다. 프로파일보다 먼저 생긴 Pod 는 기본 스케줄러에 배정되어, 노드가 없는
  # Fargate 전용 클러스터에서 영원히 Pending 으로 남는다(나중에 프로파일이 ACTIVE
  # 돼도 구제되지 않음) → helm timeout(900s) → atomic 으로 uninstall → apply 실패.
  # 재실행하면 프로파일이 이미 ACTIVE 라 통과하는 것이 이 문제의 증상이다.
  depends_on = [module.eks]
}

module "external_secrets" {
  source = "../../modules/external-secrets"

  project       = var.project
  environment   = var.environment
  irsa_role_arn = module.irsa.external_secrets_role_arn
  aws_region    = var.aws_region

  chart_version = var.external_secrets_chart_version
  serve_v1beta1 = var.external_secrets_serve_v1beta1

  # 폐쇄망: ECR 미러 이미지
  image_repository = var.eso_image_repository
  image_tag        = var.eso_image_tag

  tags = var.tags
  # ALB Controller 의 webhook (mutating) 이 ESO Service 생성 시 호출되므로
  # ALB Controller Helm release 완료 이후에 ESO 가 설치되어야 한다.
  # enableServiceMutatorWebhook=false 로 근본 차단했지만, 설치 순서도 명시적으로 강제.
  depends_on = [module.eks, module.alb_controller]
}

module "aurora" {
  source = "../../modules/aurora-postgresql"

  project              = var.project
  environment          = var.environment
  engine_version       = var.aurora_engine_version
  vpc_id               = module.vpc.vpc_id
  db_subnet_group_name = module.vpc.database_subnet_group_name
  private_subnet_cidrs = module.vpc.private_subnet_cidrs
  availability_zones   = var.azs
  prod_instance_class  = var.aurora_prod_instance_class

  # RDS Proxy — dev 기본 off. prod 부하 테스트 전 스모크 검증 시에만 잠깐 true.
  enable_rds_proxy         = var.enable_rds_proxy
  proxy_private_subnet_ids = module.vpc.private_subnet_ids

  # 관리형 우선 A8 — Data API(HTTP 엔드포인트). 조회 주체·시크릿은 data-api.tf.
  enable_http_endpoint = var.enable_data_api

  tags = var.tags
}

module "elasticache" {
  source = "../../modules/elasticache-valkey"

  project              = var.project
  environment          = var.environment
  vpc_id               = module.vpc.vpc_id
  subnet_group_name    = module.vpc.elasticache_subnet_group_name
  private_subnet_cidrs = module.vpc.private_subnet_cidrs
  prod_node_type       = var.elasticache_prod_node_type

  # dev 노드 수(기본 1=단일노드). 2 면 replica+failover 자동(deepdive Q50 Phase4).
  dev_num_cache_clusters = var.elasticache_dev_num_cache_clusters

  tags = var.tags
}

# ------------------------------------------------------------------------------
# Cognito User Pool (OIDC IDP)
# ------------------------------------------------------------------------------
module "cognito" {
  count  = var.enable_cognito ? 1 : 0
  source = "../../modules/cognito"

  project       = var.project
  environment   = var.environment
  aws_region    = var.aws_region
  domain_suffix = local.cognito_domain_suffix
  callback_urls = var.cognito_callback_urls
  logout_urls   = var.cognito_logout_urls
  groups        = var.cognito_groups

  tags = var.tags
}

# Application namespace 는 install-eks.sh 또는 helm install --create-namespace 가 만듭니다.
# Terraform 에서 만들면 kubernetes provider 의 API 연결 타이밍 이슈가 생길 수 있어 제외.

# ------------------------------------------------------------------------------
# AgentCore Runtime — admin-chat-agent (BI assistant, 5-agent Strands)
# ------------------------------------------------------------------------------
module "agentcore_runtime" {
  count  = var.enable_chat_agent ? 1 : 0
  source = "../../modules/agentcore-runtime"

  project            = var.project
  environment        = var.environment
  vpc_id             = module.vpc.vpc_id
  private_subnet_ids = module.vpc.private_subnet_ids

  bedrock_allowed_model_arns = var.bedrock_allowed_model_arns
  cognito_user_pool_arn      = try(module.cognito[0].user_pool_arn, "")
  cognito_issuer_url         = try(module.cognito[0].issuer_url, "")
  cognito_audiences          = try([module.cognito[0].client_id], [])

  staging_lifecycle_days = 1

  # ── BI tool Lambdas (query_db / get_schema) ──
  # query_db 는 Aurora cluster endpoint 로 직접 접속 (RDS Proxy 우회).
  # 이유: (1) admin BI 는 저빈도라 pooling 불필요, (2) proxy 는 gateway user 만
  # auth 등록돼 있어 chat_reader 는 proxy 통과 불가, (3) 공유 proxy 미변경.
  # → Lambda SG 를 cluster SG 의 5432 ingress 로 허용.
  enable_db_tools          = var.enable_chat_db_tools
  aurora_endpoint          = module.aurora.cluster_endpoint
  aurora_security_group_id = module.aurora.security_group_id
  db_name                  = "gateway"

  tags = var.tags
}


# ------------------------------------------------------------------------------
# JumpBox — SSM 전용 운영 진입점 (고객 EC2-JumpBox 대응, R10)
# ------------------------------------------------------------------------------
module "jumpbox" {
  count  = var.enable_jumpbox ? 1 : 0
  source = "../../modules/jumpbox"

  project         = var.project
  environment     = var.environment
  aws_region      = var.aws_region
  vpc_id          = module.vpc.vpc_id
  subnet_id       = module.vpc.mgmt_subnet_ids[0]
  cluster_name    = local.cluster_name
  kubectl_version = var.jumpbox_kubectl_version
  idp_hostname    = var.idp_hostname

  ssm_parameter_prefix = "/${var.project}/${var.environment}"
  # 앱 시크릿 prefix + Aurora 가 관리하는 master secret(DB keycloak 생성 시 psql 접속용)
  secret_arns = compact([
    "arn:aws:secretsmanager:${var.aws_region}:${data.aws_caller_identity.current.account_id}:secret:/${var.project}/${var.environment}/*",
    module.aurora.master_user_secret_arn,
  ])

  tags = var.tags
}

# ------------------------------------------------------------------------------
# 로그 버킷 — ALB access / Network Firewall alert·flow / VPC Flow Logs → Athena (R8)
# ------------------------------------------------------------------------------
data "aws_elb_service_account" "this" {}

resource "aws_s3_bucket" "logs" {
  count  = var.log_bucket_name != "" ? 1 : 0
  bucket = var.log_bucket_name
  # 테스트 환경: destroy 시 내용물과 함께 제거(prod 는 false 권장)
  force_destroy = true
  tags          = merge(var.tags, { Name = var.log_bucket_name })
}

resource "aws_s3_bucket_public_access_block" "logs" {
  count                   = var.log_bucket_name != "" ? 1 : 0
  bucket                  = aws_s3_bucket.logs[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "logs" {
  count  = var.log_bucket_name != "" ? 1 : 0
  bucket = aws_s3_bucket.logs[0].id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256" # ALB 액세스 로그는 SSE-S3 만 지원
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "logs" {
  count  = var.log_bucket_name != "" ? 1 : 0
  bucket = aws_s3_bucket.logs[0].id
  rule {
    id     = "expire"
    status = "Enabled"
    filter {}
    expiration {
      days = var.log_retention_days
    }
  }
}

resource "aws_s3_bucket_policy" "logs" {
  count  = var.log_bucket_name != "" ? 1 : 0
  bucket = aws_s3_bucket.logs[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # ALB 액세스 로그 (리전 ELB 서비스 계정)
        Sid       = "AlbAccessLogs"
        Effect    = "Allow"
        Principal = { AWS = data.aws_elb_service_account.this.arn }
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.logs[0].arn}/alb/*"
      },
      {
        # VPC Flow Logs / Network Firewall / CloudFront 표준 로그 v2 (delivery.logs 서비스)
        Sid       = "LogDeliveryWrite"
        Effect    = "Allow"
        Principal = { Service = "delivery.logs.amazonaws.com" }
        Action    = "s3:PutObject"
        Resource  = ["${aws_s3_bucket.logs[0].arn}/vpc-flow/*", "${aws_s3_bucket.logs[0].arn}/nfw/*", "${aws_s3_bucket.logs[0].arn}/cloudfront/*"]
        Condition = {
          StringEquals = {
            "s3:x-amz-acl"      = "bucket-owner-full-control"
            "aws:SourceAccount" = data.aws_caller_identity.current.account_id
          }
        }
      },
      {
        Sid       = "LogDeliveryAclCheck"
        Effect    = "Allow"
        Principal = { Service = "delivery.logs.amazonaws.com" }
        Action    = "s3:GetBucketAcl"
        Resource  = aws_s3_bucket.logs[0].arn
        Condition = {
          StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id }
        }
      },
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [aws_s3_bucket.logs[0].arn, "${aws_s3_bucket.logs[0].arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      }
    ]
  })
}

# VPC Flow Logs → S3 (vpc 모듈의 CloudWatch Flow Log 와 병행; Athena 집계용, parquet·hive 파티션)
resource "aws_flow_log" "s3" {
  count                    = var.log_bucket_name != "" ? 1 : 0
  vpc_id                   = module.vpc.vpc_id
  traffic_type             = "ALL"
  log_destination_type     = "s3"
  log_destination          = "${aws_s3_bucket.logs[0].arn}/vpc-flow/"
  log_format               = "$${version} $${account-id} $${interface-id} $${srcaddr} $${dstaddr} $${srcport} $${dstport} $${protocol} $${packets} $${bytes} $${start} $${end} $${action} $${log-status} $${pkt-srcaddr} $${pkt-dstaddr} $${flow-direction} $${traffic-path}"
  max_aggregation_interval = 60

  destination_options {
    file_format                = "parquet"
    hive_compatible_partitions = true
    per_hour_partition         = true
  }

  tags       = merge(var.tags, { Name = "${local.cluster_name}-flowlog-s3" })
  depends_on = [aws_s3_bucket_policy.logs]
}

# JumpBox(mgmt 서브넷) → Aurora 5432: DB 관리(테스트 IdP 용 DB/사용자 생성 등). Pod 서브넷은 aurora 모듈이 이미 허용.
resource "aws_security_group_rule" "aurora_from_mgmt" {
  count             = var.enable_jumpbox && length(var.mgmt_subnet_cidrs) > 0 ? 1 : 0
  type              = "ingress"
  description       = "PostgreSQL from mgmt/JumpBox subnet"
  from_port         = 5432
  to_port           = 5432
  protocol          = "tcp"
  cidr_blocks       = var.mgmt_subnet_cidrs
  security_group_id = module.aurora.security_group_id
}

# JumpBox(mgmt 서브넷) → EKS 프라이빗 API 엔드포인트 443. 컨트롤플레인 ENI 에 붙는 클러스터 SG 에 허용.
resource "aws_security_group_rule" "eks_api_from_mgmt" {
  count             = var.enable_jumpbox && length(var.mgmt_subnet_cidrs) > 0 ? 1 : 0
  type              = "ingress"
  description       = "EKS API from mgmt/JumpBox subnet"
  from_port         = 443
  to_port           = 443
  protocol          = "tcp"
  cidr_blocks       = var.mgmt_subnet_cidrs
  security_group_id = module.eks.cluster_security_group_id
}

# ------------------------------------------------------------------------------
# AWS Client VPN — 사용자 진입(SAML = 사내 IdP), 고객 P2S VPN 대응 (R1)
# ------------------------------------------------------------------------------
module "client_vpn" {
  count  = var.enable_client_vpn ? 1 : 0
  source = "../../modules/client-vpn"

  project                           = var.project
  environment                       = var.environment
  vpc_id                            = module.vpc.vpc_id
  vpc_cidr                          = var.vpc_cidr
  subnet_ids                        = module.vpc.client_vpn_subnet_ids
  client_cidr_block                 = var.client_vpn_client_cidr
  server_certificate_arn            = var.client_vpn_server_certificate_arn
  authentication_type               = var.client_vpn_authentication_type
  saml_metadata_document            = var.client_vpn_authentication_type == "federated" ? file("${path.root}/${var.client_vpn_saml_metadata_path}") : ""
  client_root_certificate_chain_arn = var.client_vpn_client_root_certificate_chain_arn
  dns_servers                       = [cidrhost(var.vpc_cidr, 2)]
  group_authorization_rules         = var.client_vpn_group_rules

  tags = var.tags
}

# ------------------------------------------------------------------------------
# Network Firewall — 이그레스 도메인 허용목록 (고객 NFW 대응, R4). P5 에서 활성화.
# ------------------------------------------------------------------------------
module "network_firewall" {
  count  = var.enable_network_firewall ? 1 : 0
  source = "../../modules/network-firewall"

  project                 = var.project
  environment             = var.environment
  vpc_id                  = module.vpc.vpc_id
  firewall_subnet_ids     = module.vpc.firewall_subnet_ids
  private_route_table_ids = module.vpc.private_route_table_ids
  public_route_table_ids  = module.vpc.public_route_table_ids
  protected_cidrs         = concat(var.private_subnet_cidrs, var.mgmt_subnet_cidrs, var.client_vpn_subnet_cidrs)
  manage_default_routes   = var.network_firewall_manage_default_routes
  allowed_domains         = var.network_firewall_allowed_domains
  log_bucket              = var.log_bucket_name

  tags = var.tags
}

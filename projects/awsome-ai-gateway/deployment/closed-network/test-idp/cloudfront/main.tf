# cloudfront-idp — 외부 IdP(테스트: Keycloak)의 "공개 위치" 를 재현하는 CloudFront 배포.
# Entra ID 같은 SaaS IdP 를 쓰는 실제 환경에는 이 스택이 없다. 폐쇄망 테스트에서 Pod/gateway-cli 가
# "인터넷의 IdP" 를 NFW 허용목록 경유로 호출하는 경로를 재현하기 위한 모의 장치다.
#
# 2단계 apply:
#   1) alb_arn = ""  → ALB 보안그룹만 생성 → Ingress(03-ingress.yaml) 가 그 SG 로 ALB 생성
#   2) alb_arn = <ALB ARN> → VPC origin + 배포 + Route 53 + 로그
# viewer_request_lambda_arn: (선택) 기본 동작(사람이 보는 로그인 화면·관리 콘솔)에만 붙는 viewer-request Lambda@Edge 버전 ARN.
#   기계 경로(certs/token/userinfo/logout/.well-known) 5개 동작에는 절대 붙지 않는다.
#
# ⚠ 노출 주의: 이 스택은 테스트 IdP 를 인터넷에 공개한다. 사용자 계정이 들어 있는 IdP 를 그대로 열지 말고,
#   기본 동작 앞에 반드시 자체 접근 게이트(조직 SSO 를 확인하는 viewer-request 함수, 또는 WAF IP 허용목록)를 둔다.
#   게이트를 붙인 상태로 처음 배포하고, 익명 요청이 거부되는지(302/403) 확인한 뒤에 사용자를 넣는다.
terraform {
  required_version = ">= 1.9.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.84, < 6.0"
    }
  }
  backend "s3" {
    key     = "closed/cloudfront-idp/terraform.tfstate"
    region  = "ap-northeast-2"
    encrypt = true
  }
}

provider "aws" {
  region = var.aws_region
  default_tags { tags = var.tags }
}

# CloudFront 표준 로그 v2 의 delivery 리소스는 us-east-1 에만 만들 수 있다(버킷은 어느 리전이든 가능).
provider "aws" {
  alias  = "use1"
  region = "us-east-1"
  default_tags { tags = var.tags }
}

variable "aws_region" {
  type    = string
  default = "ap-northeast-2"
}
variable "name" {
  type    = string
  default = "llm-gateway-closed-idp"
}
variable "domain_name" {
  description = "공개 IdP 호스트명 (CloudFront alias, Route 53 레코드)"
  type        = string
}
variable "hosted_zone_id" {
  type = string
}
variable "vpc_id" {
  type = string
}
variable "vpc_cidr" {
  type = string
}
variable "cloudfront_origin_facing_prefix_list_id" {
  description = "com.amazonaws.global.cloudfront.origin-facing 관리형 prefix list ID (리전별, 서울 pl-22a6434b)"
  type        = string
}
variable "acm_certificate_arn_us_east_1" {
  type = string
}
variable "alb_arn" {
  description = "Keycloak internal ALB ARN. 빈 문자열이면 CloudFront 리소스를 만들지 않는다(1단계)."
  type        = string
  default     = ""
}
variable "alb_dns_name" {
  description = "Keycloak internal ALB DNS 이름(origin domain). TLS 검증은 전달되는 Host 헤더(=var.domain_name, ALB 인증서 SAN)로 통과한다(CloudFront 502 문서: origin domain 또는 Host 헤더 중 하나가 인증서와 일치하면 됨)."
  type        = string
  default     = ""
}
variable "viewer_request_lambda_arn" {
  description = "(선택) 기본 캐시 동작의 viewer-request Lambda@Edge 버전 ARN. 빈 문자열이면 연결 없음."
  type        = string
  default     = ""
}
variable "log_bucket" {
  description = "표준 로그 v2 적재 S3 버킷 이름(빈 문자열이면 로깅 비활성)"
  type        = string
  default     = ""
}
variable "ungated_realms" {
  description = "OIDC 기계 경로(certs, token, userinfo, logout, .well-known)를 접근 게이트 없이 여는 realm 이름. 애플리케이션이 쓰는 realm 만 넣는다(master 는 넣지 않는다)."
  type        = list(string)
  default     = ["demo"]

  validation {
    condition     = !contains(var.ungated_realms, "master") && alltrue([for r in var.ungated_realms : can(regex("^[A-Za-z0-9_-]+$", r))])
    error_message = "ungated_realms 에는 master 를 넣을 수 없고, realm 이름은 영숫자·-·_ 만 쓸 수 있습니다."
  }
}

variable "tags" {
  type    = map(string)
  default = { Project = "llm-gateway-closed", ManagedBy = "terraform", Component = "cloudfront-idp" }
}

locals {
  create_cf = var.alb_arn != ""
  # AWS 관리형 정책
  cache_policy_disabled     = "4135ea2d-6df8-44a3-9df3-4b5a84be39ad" # CachingDisabled
  origin_request_all_viewer = "216adef6-5c7f-47e4-b989-5492eafa07d3" # AllViewer (Host·쿠키·쿼리 전부 전달)
  response_headers_security = "67f7725c-6f97-4210-82d7-5512b31e9d03" # SecurityHeadersPolicy
  all_methods               = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
  # 기계 경로(쿠키 없는 OIDC 호출) — 게이트 없음
  # realm 을 와일드카드로 두지 않는다. "/realms/*/..." 면 Keycloak 관리용 master realm 의 token
  # 엔드포인트까지 게이트 밖으로 나와, 관리자 계정에 대한 비밀번호 대입 시도가 인터넷에서 가능해진다.
  ungated_patterns = flatten([
    for r in var.ungated_realms : [
      "/realms/${r}/protocol/openid-connect/certs",
      "/realms/${r}/protocol/openid-connect/token*",
      "/realms/${r}/protocol/openid-connect/userinfo",
      "/realms/${r}/protocol/openid-connect/logout",
      "/realms/${r}/.well-known/*",
    ]
  ])
}

# ── 1) ALB 보안그룹: CloudFront origin-facing prefix list + VPC 내부(VPN/JumpBox/Pod) 443 ──
resource "aws_security_group" "idp_alb" {
  name        = "${var.name}-alb"
  description = "Keycloak internal ALB: 443 from CloudFront origin-facing prefix list and VPC"
  vpc_id      = var.vpc_id

  ingress {
    description     = "CloudFront VPC origin (origin-facing public IPs)"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    prefix_list_ids = [var.cloudfront_origin_facing_prefix_list_id]
  }
  ingress {
    description = "VPC internal (Client VPN, JumpBox, Pods)"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [var.vpc_cidr]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
  tags = { Name = "${var.name}-alb" }
}

# ── 2) VPC origin → internal ALB ──
resource "aws_cloudfront_vpc_origin" "idp" {
  count = local.create_cf ? 1 : 0
  vpc_origin_endpoint_config {
    name                   = var.name
    arn                    = var.alb_arn
    http_port              = 80
    https_port             = 443
    origin_protocol_policy = "https-only"
    origin_ssl_protocols {
      items    = ["TLSv1.2"]
      quantity = 1
    }
  }
}

resource "aws_cloudfront_distribution" "idp" {
  count           = local.create_cf ? 1 : 0
  enabled         = true
  comment         = "${var.name}: public location of the test IdP (customer: Entra ID is SaaS)"
  aliases         = [var.domain_name]
  price_class     = "PriceClass_200" # 한국 포함
  http_version    = "http2and3"
  is_ipv6_enabled = true

  origin {
    origin_id   = "idp-alb"
    domain_name = var.alb_dns_name # SNI 는 ALB DNS, 인증서 검증은 전달된 Host(var.domain_name) 로 통과 (AllViewer 필수)
    vpc_origin_config {
      vpc_origin_id            = aws_cloudfront_vpc_origin.idp[0].id
      origin_read_timeout      = 60 # 계정 기본 쿼터(증설 없이 60 초과 불가)
      origin_keepalive_timeout = 5
    }
  }

  # 기계 경로 5개 — 접근 게이트(viewer-request) 없음 (OIDC 사양상 쿠키 없는 호출: Pod JWKS, gateway-cli token 교환 등)
  dynamic "ordered_cache_behavior" {
    for_each = local.ungated_patterns
    content {
      path_pattern               = ordered_cache_behavior.value
      target_origin_id           = "idp-alb"
      viewer_protocol_policy     = "https-only"
      allowed_methods            = local.all_methods
      cached_methods             = ["GET", "HEAD"]
      compress                   = false
      cache_policy_id            = local.cache_policy_disabled
      origin_request_policy_id   = local.origin_request_all_viewer
      response_headers_policy_id = local.response_headers_security
    }
  }

  # 기본 동작 — 사람이 보는 면(로그인 폼·SAML·account·admin). 선택적으로 viewer-request 게이트.
  default_cache_behavior {
    target_origin_id           = "idp-alb"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = local.all_methods
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = local.cache_policy_disabled
    origin_request_policy_id   = local.origin_request_all_viewer
    response_headers_policy_id = local.response_headers_security

    dynamic "lambda_function_association" {
      for_each = var.viewer_request_lambda_arn != "" ? [var.viewer_request_lambda_arn] : []
      content {
        event_type   = "viewer-request"
        lambda_arn   = lambda_function_association.value
        include_body = false
      }
    }
  }

  restrictions {
    geo_restriction { restriction_type = "none" }
  }

  viewer_certificate {
    acm_certificate_arn      = var.acm_certificate_arn_us_east_1
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }

  tags = { Name = var.name }
}

resource "aws_route53_record" "idp_a" {
  count   = local.create_cf ? 1 : 0
  zone_id = var.hosted_zone_id
  name    = var.domain_name
  type    = "A"
  alias {
    name                   = aws_cloudfront_distribution.idp[0].domain_name
    zone_id                = aws_cloudfront_distribution.idp[0].hosted_zone_id
    evaluate_target_health = false
  }
}

resource "aws_route53_record" "idp_aaaa" {
  count   = local.create_cf ? 1 : 0
  zone_id = var.hosted_zone_id
  name    = var.domain_name
  type    = "AAAA"
  alias {
    name                   = aws_cloudfront_distribution.idp[0].domain_name
    zone_id                = aws_cloudfront_distribution.idp[0].hosted_zone_id
    evaluate_target_health = false
  }
}

# ── 3) 표준 로그 v2 → S3 (delivery 리소스는 us-east-1) ──
resource "aws_cloudwatch_log_delivery_source" "cf" {
  count        = local.create_cf && var.log_bucket != "" ? 1 : 0
  provider     = aws.use1
  name         = "${var.name}-cf"
  log_type     = "ACCESS_LOGS"
  resource_arn = aws_cloudfront_distribution.idp[0].arn
}

resource "aws_cloudwatch_log_delivery_destination" "cf_s3" {
  count         = local.create_cf && var.log_bucket != "" ? 1 : 0
  provider      = aws.use1
  name          = "${var.name}-cf-s3"
  output_format = "parquet"
  delivery_destination_configuration {
    destination_resource_arn = "arn:aws:s3:::${var.log_bucket}/cloudfront"
  }
}

resource "aws_cloudwatch_log_delivery" "cf" {
  count                    = local.create_cf && var.log_bucket != "" ? 1 : 0
  provider                 = aws.use1
  delivery_source_name     = aws_cloudwatch_log_delivery_source.cf[0].name
  delivery_destination_arn = aws_cloudwatch_log_delivery_destination.cf_s3[0].arn
  s3_delivery_configuration {
    suffix_path                 = "/{DistributionId}/{yyyy}/{MM}/{dd}/{HH}"
    enable_hive_compatible_path = false
  }
}

output "idp_alb_security_group_id" {
  value = aws_security_group.idp_alb.id
}
output "distribution_id" {
  value = try(aws_cloudfront_distribution.idp[0].id, null)
}
output "distribution_domain_name" {
  value = try(aws_cloudfront_distribution.idp[0].domain_name, null)
}
output "vpc_origin_id" {
  value = try(aws_cloudfront_vpc_origin.idp[0].id, null)
}

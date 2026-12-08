# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# JumpBox — 운영 단일 진입점 (SSM Session Manager 전용, 인바운드 0)
# ------------------------------------------------------------------------------
# - 관리 서브넷(private)에 배치, 퍼블릭 IP 없음, SG 인바운드 규칙 없음.
# - 접근은 SSM Session Manager(ssm/ssmmessages/ec2messages VPC Endpoint 경유)만.
# - kubectl/helm/psql/aws cli 로 EKS·Aurora 운영. (고객 환경의 EC2-JumpBox 대응)
# ==============================================================================

data "aws_caller_identity" "current" {}

data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

locals {
  name = "${var.project}-${var.environment}-jumpbox"
}

# ── IAM: SSM 코어 + EKS describe + ECR read + 지정 시크릿/파라미터 읽기 ──
resource "aws_iam_role" "this" {
  name = local.name
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
  tags = var.tags
}

resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.this.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "ops" {
  name = "${local.name}-ops"
  role = aws_iam_role.this.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Sid      = "EksDescribe"
        Effect   = "Allow"
        Action   = ["eks:DescribeCluster", "eks:ListClusters"]
        Resource = "*"
      },
      {
        Sid      = "EcrRead"
        Effect   = "Allow"
        Action   = ["ecr:GetAuthorizationToken", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:DescribeRepositories", "ecr:DescribeImages", "ecr:ListImages"]
        Resource = "*"
      },
      {
        Sid      = "SsmParams"
        Effect   = "Allow"
        Action   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
        Resource = "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter${var.ssm_parameter_prefix}/*"
      },
      {
        Sid      = "ElbDescribe"
        Effect   = "Allow"
        Action   = ["elasticloadbalancing:Describe*", "ec2:DescribeNetworkInterfaces"]
        Resource = "*"
      },
      {
        # Secrets Manager 가 CMK 로 암호화한 시크릿(Aurora master secret 등) 복호화 — ViaService 로 한정
        Sid      = "KmsViaSecretsManager"
        Effect   = "Allow"
        Action   = ["kms:Decrypt"]
        Resource = "*"
        Condition = {
          StringEquals = { "kms:ViaService" = "secretsmanager.${var.aws_region}.amazonaws.com" }
        }
      }
      ], length(var.secret_arns) == 0 ? [] : [{
        Sid      = "SecretsRead"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
        Resource = var.secret_arns
    }])
  })
}

resource "aws_iam_instance_profile" "this" {
  name = local.name
  role = aws_iam_role.this.name
  tags = var.tags
}

# ── SG: 인바운드 없음, 아웃바운드 전체(이그레스 정책은 서브넷 RT/NFW 가 통제) ──
resource "aws_security_group" "this" {
  name        = local.name
  description = "JumpBox - no inbound (SSM only), all outbound"
  vpc_id      = var.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(var.tags, { Name = local.name })
}

# ── user-data: 운영 도구 설치 + (선택) IdP 호스트 /etc/hosts 갱신 타이머 ──
locals {
  user_data = templatefile("${path.module}/user_data.sh.tftpl", {
    region               = var.aws_region
    cluster_name         = var.cluster_name
    kubectl_version      = var.kubectl_version
    idp_hostname         = var.idp_hostname
    ssm_parameter_prefix = var.ssm_parameter_prefix
  })
}

resource "aws_instance" "this" {
  ami                         = data.aws_ssm_parameter.al2023.value
  instance_type               = var.instance_type
  subnet_id                   = var.subnet_id
  vpc_security_group_ids      = [aws_security_group.this.id]
  iam_instance_profile        = aws_iam_instance_profile.this.name
  associate_public_ip_address = false
  user_data                   = local.user_data
  user_data_replace_on_change = true

  metadata_options {
    http_tokens                 = "required" # IMDSv2
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_gb
    encrypted             = true
    delete_on_termination = true
  }

  tags = merge(var.tags, { Name = local.name })

  lifecycle {
    ignore_changes = [ami] # AMI 갱신으로 재생성되지 않도록
  }
}

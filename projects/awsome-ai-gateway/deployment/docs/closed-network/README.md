# 폐쇄망(closed-network) 배포 가이드

인터넷으로 나가는 길을 막은 VPC 에 LLM Gateway 를 올리는 절차다. 일반 배포(`docs/eks-fargate/`)와 같은 모듈·차트를 쓰고,
아래를 더한다.

| 요건 | 구현 |
|---|---|
| 사용자는 사설 VPN 으로만 들어온다 | AWS Client VPN(split tunnel). 인증은 조직 IdP SAML(`federated`) 또는 상호 인증서(`certificate`) |
| 조직 계정으로 SSO, 역할 기반 접근 | 외부 OIDC IdP(Entra ID 등). `roles` 클레임의 `Claude_<team>` → 팀, `ClaudeAdmin` → 관리자 |
| 웹은 내부에서만, 암호화 | gateway / admin-ui / admin-api 모두 **internal ALB + HTTPS(ACM) 443**, HTTP 리스너 없음 |
| 나가는 트래픽은 도메인 허용목록 | AWS Network Firewall(TLS SNI / HTTP Host 허용목록, 나머지 drop + 로그) |
| AWS API 는 사설 경로 | Interface endpoint(ecr.api, ecr.dkr, logs, secretsmanager, kms, elasticloadbalancing, ec2, ssm, ssmmessages, ec2messages, eks, rds-data, bedrock, bedrock-runtime, sts) + S3 gateway |
| 운영 접근은 점프박스 한 곳 | SSM Session Manager 전용 EC2(인바운드 규칙 0, 공인 IP 없음) |
| EKS API 비공개 | 구축 중에만 운영자 `/32` 를 허용하고 마지막에 private-only(`eks_public_access_cidrs = []`) |
| 이미지는 사내 레지스트리 | 컨트롤러·보조 이미지를 ECR 사본으로 바꿔 쓴다(아래 2절) |
| 시크릿 중앙관리 | Secrets Manager + External Secrets Operator(엔드포인트 경유) |
| 로그를 S3 에 모아 조회 | ALB 액세스 로그, 방화벽 alert/flow, VPC Flow Logs → 로그 버킷 → Athena(`deployment/closed-network/athena/logs.sql`) |
| 감사·PII(선택) | 앱 로그 → CloudWatch Logs(Fargate 로그 라우터), CloudTrail + Athena 워크그룹, 로그 데이터 보호 정책, Bedrock 가드레일 리소스, 원장 내보내기, Data API 읽기 전용 역할, 예산 가드 |

파일:

| 경로 | 내용 |
|---|---|
| `terraform/environments/llm-gateway-closed/` | 환경 루트. 공통 변수는 `variables.tf`(dev 루트와 동일), 폐쇄망 변수는 `variables-closed.tf`, 예시 `terraform.tfvars.example` |
| `terraform/modules/{jumpbox,client-vpn,network-firewall,fargate-log-router,audit-trail,log-data-protection,bedrock-guardrail,ledger-export}` | 폐쇄망·감사 모듈 |
| `charts/llm-gateway/values-eks-fargate-closed.yaml` | 차트 값(도메인·ARN 은 `example.com` 자리표시) |
| `docs/closed-network/examples/closed-overrides.example.yaml` | 배포 자리 전용 덮어쓰기 예시(`EXTRA_VALUES_FILE`) |
| `scripts/install-eks.sh closed` | Helm 설치. 폐쇄망은 관측 스택을 기본으로 건너뛴다(`SKIP_OBSERVABILITY`) |
| `closed-network/test-idp/` | 테스트용 IdP(Keycloak) 매니페스트와 공개 위치(CloudFront) 루트. **실제 환경에는 필요 없다** |
| `closed-network/athena/logs.sql` | Athena 테이블 정의와 예시 쿼리 |
| `closed-network/checks/` | 점프박스 점검 스크립트(`smoke_from_jumpbox.sh`), 헤드리스 OIDC 로그인 도구(`kc_oidc.py`) |

---

## 1. 준비

- 도구: terraform ≥ 1.9, helm ≥ 3.14, kubectl(클러스터 minor 와 같은 버전), aws cli v2, jq, crane.
- Terraform state 버킷·락 테이블(`scripts/bootstrap-tfstate.sh`).
- ACM 인증서: 서비스 3개 호스트를 덮는 인증서 1개(예: `*.example.com`). Client VPN 서버 인증서. `certificate` 방식이면 클라이언트 루트 CA 도 ACM 에 import.
- 앱 이미지 7종을 ECR `llm-gateway/<service>` 에 올려 둔다(`docs/eks-fargate/04-helm-install.md` 1절).
- Secrets Manager `/llm-gateway/closed/app`, `/llm-gateway/closed/db`(`password`, `notification_worker_password`) 를 만든다(`docs/eks-fargate/03-secrets.md`). `/llm-gateway/closed/redis` 는 Terraform 이 만든 Valkey 토큰을 apply 뒤에 복사한다(4절).

## 2. 이미지 사본(사내 레지스트리)

Pod 는 인터넷 레지스트리에 닿지 못한다. 차트·모듈이 쓰는 외부 이미지를 먼저 ECR 로 복사한다. 태그는 chart 버전에서 읽는다.

```bash
helm repo add eks https://aws.github.io/eks-charts
helm repo add external-secrets https://charts.external-secrets.io
helm template x eks/aws-load-balancer-controller --version 3.5.0 --set clusterName=x | grep image:
helm template x external-secrets/external-secrets --version 2.11.0 --set webhook.create=false --set certController.create=false | grep image:
```

| 원본 | ECR 사본(예) | 쓰는 곳 |
|---|---|---|
| `public.ecr.aws/eks/aws-load-balancer-controller:v3.5.0` | `llm-gateway/mirror/aws-load-balancer-controller:v3.5.0` | tfvars `alb_controller_image_*` |
| `ghcr.io/external-secrets/external-secrets:v2.11.0` | `llm-gateway/mirror/external-secrets:v2.11.0` | tfvars `eso_image_*`(chart 2.x 는 controller 1개) |
| `docker.io/bitnami/kubectl@sha256:b29d8c1665b70817259ceecaea16ab27aab6368b48daf485d19436c809067492` | `llm-gateway/mirror/kubectl@sha256:b29d8c16…` | values `migration.waitForSecret.image` |
| `docker.io/otel/opentelemetry-collector-contrib:0.113.0` | `llm-gateway/mirror/opentelemetry-collector-contrib:0.113.0` | values `observability.otel.sidecarImage`(sidecar 모드일 때만) |

```bash
REG=123456789012.dkr.ecr.ap-northeast-2.amazonaws.com
aws ecr create-repository --repository-name llm-gateway/mirror/aws-load-balancer-controller --image-tag-mutability IMMUTABLE --image-scanning-configuration scanOnPush=true
aws ecr get-login-password --region ap-northeast-2 | crane auth login "$REG" --username AWS --password-stdin
crane copy public.ecr.aws/eks/aws-load-balancer-controller:v3.5.0 "$REG/llm-gateway/mirror/aws-load-balancer-controller:v3.5.0"
crane digest public.ecr.aws/eks/aws-load-balancer-controller:v3.5.0
crane digest "$REG/llm-gateway/mirror/aws-load-balancer-controller:v3.5.0"   # 두 digest 가 같아야 한다
```

관측 스택(kube-prometheus-stack, prometheus-adapter, otel-collector)은 외부 이미지를 여럿 당기므로 폐쇄망 기본값은 **설치하지 않음**이다.
values 가 HPA 를 끄고 replica 를 고정한다. 앱은 OTLP 수집기가 없다는 로그(`Failed to export traces …`)를 남기지만 동작에는 영향이 없다.
수집기를 쓰려면 이미지 사본을 만든 뒤 `SKIP_OBSERVABILITY=false` 로 설치한다.

## 3. Terraform — 단계별로 켠다

`terraform.tfvars.example` 을 `terraform.tfvars` 로 복사해 값을 채운다. 한 번에 다 켜지 말고 아래 순서로 apply 한다.

| 단계 | tfvars | 확인 |
|---|---|---|
| ① 기반 | `create_private_nat_gateway_route = true`, `enable_client_vpn = false`, `enable_network_firewall = false`, `eks_public_access_cidrs = ["<운영자 IP>/32"]` | ALB Controller·ESO Pod 가 ECR 사본으로 Running, 점프박스 SSM Online, 점프박스에서 `kubectl get nodes` |
| ② VPN·방화벽 생성 | `enable_client_vpn = true`, `enable_network_firewall = true` | Client VPN `available`, 방화벽 `READY / IN_SYNC` |
| ③ 경로 전환 | `create_private_nat_gateway_route = false`, `network_firewall_manage_default_routes = true` | private RT `0.0.0.0/0 → 방화벽 endpoint`, 허용 도메인만 통과 |
| ④ private-only | `eks_public_access_cidrs = []` | 바깥에서 `kubectl` 실패, 점프박스에서 성공 |

주의:

- ③ 은 첫 apply 가 `RouteAlreadyExists` 로 실패할 수 있다(같은 목적지 경로를 지우고 만드는 순서 경쟁). 다시 plan → apply 하면 된다. 그 사이 수십 초 동안 이그레스가 끊긴다.
- ④ 뒤에는 바깥에서 `terraform plan` 이 helm/kubernetes provider 때문에 클러스터에 닿지 못한다. 다시 바꿀 때는 운영자 `/32` 를 잠시 넣거나 VPC 안(점프박스·CI)에서 돌린다.
- 방화벽 허용목록 변경은 반영까지 1~2분 걸린다.
- 예산 가드(`enable_poc_budget_guard`)의 예산은 **계정 전체 Bedrock 비용**을 본다. 다른 Bedrock 워크로드가 있는 계정이면 만들자마자 한도를 넘어 Budget Action 이 실행된다. 그 경우 `poc_budget_action_approval_model = "MANUAL"` 로 두거나 한도를 계정 사용량에 맞춘다(AUTOMATIC 이면 게이트웨이 IRSA 역할에 Deny 가 붙어 Bedrock 호출이 전부 막힌다).
- 이전 배포에서 남긴 로그 그룹·감사 버킷·KMS 키를 다시 쓰려면 Terraform `import` 블록으로 첫 apply 에 함께 가져온다. 이 루트는 provider 설정이 클러스터 출력에 의존해 빈 state 에서 `terraform import` CLI 가 동작하지 않는다.

apply 뒤:

```bash
cd terraform/environments/llm-gateway-closed
aws eks update-kubeconfig --name llm-gateway-closed --alias llm-gateway-closed
# ClusterSecretStore (install-eks.sh 도 만든다)
kubectl get clustersecretstore aws-secrets-manager
# Redis AUTH 토큰을 앱 시크릿 경로로 복사 (값은 출력하지 않는다)
REDIS_ARN=$(terraform output -raw elasticache_auth_token_secret_arn)
aws secretsmanager put-secret-value --secret-id /llm-gateway/closed/redis \
  --secret-string "$(aws secretsmanager get-secret-value --secret-id "$REDIS_ARN" --query SecretString --output text | jq -Rc '{password: .}')"
# 앱 로그 라우터(enable_app_log_router = true 일 때) — 앱 설치 전에 적용
terraform output -raw aws_logging_configmap_yaml | kubectl apply -f -
```

## 4. 앱 설치

배포 자리 전용 파일(호스트, 인증서 ARN, IdP 주소, 이미지 태그)을 만든다: `examples/closed-overrides.example.yaml` 참고.

```bash
EXTRA_VALUES_FILE=/path/to/closed-overrides.yaml ./scripts/install-eks.sh closed
```

`install-eks.sh` 가 terraform output 에서 DB·Redis 주소, IRSA 역할, 이 클러스터의 RDS 마스터 시크릿(`database.external.masterPasswordRemoteKey`)을 넣는다.
설치 뒤 ALB 주소로 DNS 를 맞춘다(예: 사설 zone 또는 공개 zone 의 CNAME — ALB 가 internal 이라 사설 IP 로만 풀린다).

IdP 설정(Entra ID 기준):

| 항목 | 값 |
|---|---|
| 앱 등록 | public client(PKCE). 리디렉션: CLI loopback(`http://localhost:8090/callback`), 콘솔 `https://<admin host>/api/auth/callback` |
| App roles | `Claude_<team>` 또는 `Claude_<dept>_<team>`, 관리자 `ClaudeAdmin`. 관리자도 팀 역할이 하나 있어야 프로비저닝된다 |
| values | `adminApi.oidc.issuerUrl`, `adminApi.oidc.audience`, `adminApi.oidc.groupsClaim: roles`, `adminApi.oidc.adminUiClientId` = `adminUi.env.OIDC_CLIENT_ID` |
| 콘솔 SSO | `adminUiClientId` 를 채우면 admin-api 가 issuer JWKS 로 콘솔 토큰을 검증한다. DB `auth.admin_jwt_configs` 에 공개키를 넣을 필요가 없고 키 회전도 따라간다 |
| refresh token | CLI 는 `offline_access` 를 요청해야 refresh token 을 받는다 |
| 방화벽 | Pod 가 쓰는 IdP 호스트(Entra: `login.microsoftonline.com`)를 허용목록에 넣는다 |

첫 로그인 뒤 할 일: OIDC 로 자동 생성된 팀은 예산이 0 이라 첫 호출이 `429 team_budget_exceeded` 다. 관리자가 팀 예산을 정한다(콘솔 Budgets, 또는 `PUT /admin/budgets/team/<team_id>`).

## 5. 점검

점프박스에서(`aws ssm start-session --target <instance id>`):

```bash
GW_HOST=gw.example.com API_HOST=api.example.com ADMIN_HOST=admin.example.com \
ISSUER=https://login.microsoftonline.com/<tenant>/v2.0 CLIENT_ID=<client id> \
TOKEN_OK=<팀 역할 사용자 id_token> TOKEN_NOROLE=<역할 없는 사용자 id_token> TOKEN_ADMIN=<관리자 id_token> \
  ./closed-network/checks/smoke_from_jumpbox.sh
```

이그레스(점프박스): 허용 도메인은 응답, 그 외(예: `https://example.com`)는 timeout. 방화벽 alert 로그와 VPC Flow Logs 는 `athena/logs.sql` 의 테이블로 조회한다.
Bedrock 호출은 `bedrock-runtime` interface endpoint 로 가므로 방화벽 로그에 나타나지 않아야 한다.

IdP 장애 시 영향: 이미 받은 가상 키는 계속 동작하고, 새 로그인(교환)만 `503 IDP_UNAVAILABLE` 이다.

## 6. 테스트용 IdP (선택)

조직 IdP 없이 검증할 때만 쓴다. Keycloak 을 같은 클러스터 `idp` 네임스페이스에 올리고, Pod 가 "인터넷의 IdP" 를 방화벽 허용목록 경유로 호출하는 경로를 재현하려고 CloudFront 로 공개 위치를 만든다.

- `closed-network/test-idp/keycloak/`: 네임스페이스·ExternalSecret(`external-secrets.io/v1`)·Deployment·internal ALB Ingress, realm 템플릿(사용자 비밀번호·TOTP 는 Secrets Manager 에서 ESO 가 채운다).
- `closed-network/test-idp/cloudfront/main.tf`: CloudFront + VPC origin. 기계 경로(certs/token/userinfo/logout/.well-known)는 게이트 없이, 나머지(로그인 화면·관리 콘솔)는 viewer-request 게이트 뒤에 둔다.
- **사용자 계정이 있는 IdP 를 인터넷에 그대로 열지 않는다.** 자체 접근 게이트(조직 SSO 를 확인하는 viewer-request 함수 또는 WAF IP 허용목록)를 붙인 상태로 처음 배포하고, 익명 요청이 302/403 으로 거부되는 것을 확인한 뒤에 사용자를 넣는다.
- realm import 사용자에게는 `default-roles-<realm>` 과 `offline_access` 를 명시해야 한다(import 는 기본 역할을 자동으로 주지 않는다). 클라이언트는 `use.refresh.tokens=true` 여야 offline token 도 나온다.

## 7. 알려진 한계

- 예산 가드는 Cost Explorer 집계 지연 때문에 수 시간 늦게 동작한다.
- 로그 데이터 보호 정책의 `LogEventsWithFindings` 지표는 마스킹보다 늦게(수십 분 이상) 반영될 수 있다.
- Client VPN 뒤의 ALB 는 VPN 클라이언트 IP 가 아니라 VPN ENI IP 를 본다. 사용자 추적은 Client VPN 연결 로그와 시각으로 대조한다.
- 가드레일을 호출에 붙이는 기능(gateway `GUARDRAIL_*`)과 IAM 강제(`enforce_guardrail_iam`)는 앱 코드 변경이 필요하다. 이 문서 기준 코드에서는 꺼 둔다.

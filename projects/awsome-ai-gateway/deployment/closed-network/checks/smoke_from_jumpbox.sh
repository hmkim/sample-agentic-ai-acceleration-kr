#!/bin/bash
# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.
# ==============================================================================
# smoke_from_jumpbox.sh — 폐쇄망 배포 직후 점검(점프박스에서 실행). 비밀값·토큰·가상 키는 출력하지 않는다.
#
#   GW_HOST=gw.example.com API_HOST=api.example.com ADMIN_HOST=admin.example.com \
#   ISSUER=https://idp.example.com/realms/demo CLIENT_ID=llm-gateway \
#   USER_SECRET_ID=/llm-gateway/closed/keycloak-users USER_OK=dev1 USER_NOROLE=norole1 USER_ADMIN=admin1 \
#   MODEL=claude-haiku-4-5-20251001 ./smoke_from_jumpbox.sh
#
# 사용자 로그인은 kc_oidc.py(같은 디렉터리, Keycloak 계열 HTML 폼 + TOTP)로 한다. 다른 IdP 는 각자 방법으로
# id_token 을 얻어 TOKEN_OK / TOKEN_NOROLE / TOKEN_ADMIN 환경변수로 넘기면 로그인 단계를 건너뛴다.
# USER_SECRET_ID 의 시크릿은 키 pw_<user>, otp_<user> 를 가진 JSON 이다(테스트 IdP 전용).
# 점프박스에 PyPI 가 없으면 uv 캐시를 미리 채우고 UV_FLAGS=--offline 으로 돌린다.
#
# 기대값: health 200 ×3 · http:80 응답 없음 · dev 로그인 401/503 · 미인증 콘솔 307 · 교환 200 · /v1/messages 200
#         (새 팀은 예산이 0 이라 429 team_budget_exceeded 가 날 수 있다 → 관리자가 팀 예산을 정한 뒤 다시 확인)
#         · 스트리밍 200 · 역할 없는 사용자 교환 403 · 관리자 /admin/me 200 · 비관리자 /admin/* 403 · 익명 401
# ==============================================================================
set -u
: "${GW_HOST:?}" "${API_HOST:?}" "${ADMIN_HOST:?}" "${ISSUER:?}"
CLIENT_ID=${CLIENT_ID:-llm-gateway}; MODEL=${MODEL:-claude-haiku-4-5-20251001}; UV_FLAGS=${UV_FLAGS:-}
GW=https://$GW_HOST; API=https://$API_HOST; ADM=https://$ADMIN_HOST
DIR=$(cd "$(dirname "$0")" && pwd); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

token() { # <user> -> id_token on stdout
  local u=$1 var=$2
  if [ -n "${!var:-}" ]; then printf '%s' "${!var}"; return; fi
  local S; S=$(aws secretsmanager get-secret-value --secret-id "$USER_SECRET_ID" --query SecretString --output text)
  KC_PW=$(echo "$S" | jq -r ".pw_$u") KC_OTP=$(echo "$S" | jq -r ".otp_$u") \
    uv run $UV_FLAGS --quiet --python 3.12 --with requests "$DIR/kc_oidc.py" --issuer "$ISSUER" --client-id "$CLIENT_ID" \
      --user "$u${USER_DOMAIN:-@example.com}" --out "$T/$u.json" >/dev/null 2>&1
  jq -r .id_token "$T/$u.json"
}
exch() { curl -sS -o "$T/ex.json" -w '%{http_code}' -X POST "$API/v1/auth/exchange" -H "Authorization: Bearer $1" -H 'Content-Type: application/json' -d '{"device_name":"smoke"}'; }

echo "== health"
for u in "$GW/health" "$API/health" "$ADM/api/health"; do printf '%-50s %s\n' "$u" "$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "$u")"; done
echo "http:80 $(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "http://$GW_HOST/health" 2>/dev/null || true) (응답 없음 = 000 기대)"
echo "== dev 로그인 꺼짐"
echo "gw /internal/test/issue-key $(curl -sS -o /dev/null -w '%{http_code}' -X POST "$GW/internal/test/issue-key")"
echo "admin-ui /api/auth/dev-login $(curl -sS -o /dev/null -w '%{http_code}' "$ADM/api/auth/dev-login")"
echo "== 미인증 콘솔"
curl -sS -o /dev/null -w "GET / %{http_code} -> %{redirect_url}\n" "$ADM/"
echo "== 교환 → 가상 키 → /v1/messages"
OK=$(token "${USER_OK:-dev1}" TOKEN_OK)
echo "exchange $(exch "$OK")"; VK=$(jq -r .virtual_key "$T/ex.json")
B="{\"model\":\"$MODEL\",\"max_tokens\":10,\"messages\":[{\"role\":\"user\",\"content\":\"Reply with: ok\"}]}"
echo "messages $(curl -sS -o "$T/m.json" -w '%{http_code}' --max-time 60 -X POST "$GW/v1/messages" -H "Authorization: Bearer $VK" -H 'anthropic-version: 2023-06-01' -H 'Content-Type: application/json' -d "$B") $(jq -c '.error.code // .content[0].text' "$T/m.json" 2>/dev/null)"
SB="${B%\}},\"stream\":true}"
echo "stream $(curl -sS -N -o "$T/s.txt" -w '%{http_code}' --max-time 60 -X POST "$GW/v1/messages" -H "Authorization: Bearer $VK" -H 'anthropic-version: 2023-06-01' -H 'Content-Type: application/json' -d "$SB") message_stop=$(grep -c 'event: message_stop' "$T/s.txt")"
echo "== 역할 없는 사용자"
NR=$(token "${USER_NOROLE:-norole1}" TOKEN_NOROLE); echo "exchange $(exch "$NR") $(jq -c '.error.message' "$T/ex.json" 2>/dev/null)"
echo "== 관리 API"
AD=$(token "${USER_ADMIN:-admin1}" TOKEN_ADMIN); echo "admin exchange(프로비저닝) $(exch "$AD")"
echo "admin /admin/me $(curl -sS -o "$T/me.json" -w '%{http_code}' "$API/admin/me" -H "Authorization: Bearer $AD") role=$(jq -r .role "$T/me.json" 2>/dev/null)"
echo "non-admin /admin/users/teams $(curl -sS -o /dev/null -w '%{http_code}' "$API/admin/users/teams" -H "Authorization: Bearer $OK")"
echo "anonymous /admin/users $(curl -sS -o /dev/null -w '%{http_code}' "$API/admin/users")"

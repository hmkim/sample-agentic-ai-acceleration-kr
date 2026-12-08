# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

"""B2 — 로그인(OIDC JWT → VK 교환) 이벤트 로그 `oidc.exchange`.

검증 항목(로그인 이벤트 요건):
  - 성공(ok)·거부(denied: invalid_token / missing_claim / no_matching_team_group / user_deactivated)·IdP 장애(error: idp_unavailable)
    3종 결과가 같은 이벤트명으로 기록되고 result/reason/sso_subject/email/client/ip/request_id 필드를 가진다.
  - 토큰 문자열·VK 는 어떤 로그 필드에도 들어가지 않는다.
  - 출발지 IP 는 X-Forwarded-For 의 마지막 값(ALB 가 덧붙인 값), 헤더가 없으면 request.client.host.
"""
from __future__ import annotations

from datetime import datetime, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock

import pytest
import structlog
from structlog.testing import capture_logs

from app.core.oidc_verifier import OIDCConfigError, OIDCVerifyError
from app.routers import auth_oidc
from app.services import oidc_service as svc_mod
from app.services.oidc_service import OIDCAuthError, OIDCNotProvisionableError, OIDCService

TOKEN = "eyJhbGciOiJSUzI1NiJ9.SECRET-TOKEN-BODY.signature"
VK = "vk-live-SECRET-VIRTUAL-KEY-0123456789abcdef"


def _settings(**over):
    base = dict(
        OIDC_USER_ID_CLAIM="sub", OIDC_EMAIL_CLAIM="email", OIDC_NAME_CLAIM="name", OIDC_GROUPS_CLAIM="groups",
        OIDC_REQUIRED_GROUP="", OIDC_REJECT_UNMATCHED_GROUPS=True, DEFAULT_TEAM_ID="00000000-0000-0000-0000-000000000001",
        OIDC_VK_TTL_HOURS=24,
    )
    base.update(over)
    return SimpleNamespace(**base)


def _service(claims=None, verify_exc=None):
    verifier = MagicMock()
    if verify_exc is not None:
        verifier.verify_async = AsyncMock(side_effect=verify_exc)
    else:
        verifier.verify_async = AsyncMock(return_value=claims or {})
    return OIDCService(
        verifier=verifier, key_service=MagicMock(), user_team_service=MagicMock(), http_client=MagicMock(),
    )


def _exchange_events(logs):
    return [e for e in logs if e.get("event") == "oidc.exchange"]


def _assert_no_secrets(logs):
    blob = repr(logs)
    assert "SECRET-TOKEN-BODY" not in blob and TOKEN not in blob
    assert "SECRET-VIRTUAL-KEY" not in blob and VK not in blob


COMMON = dict(redis=None, token=TOKEN, device_name="claude-code", ip_address="203.0.113.10", request_id="req-1")


@pytest.mark.asyncio
async def test_denied_invalid_token(monkeypatch):
    monkeypatch.setattr(svc_mod, "get_settings", lambda: _settings())
    service = _service(verify_exc=OIDCVerifyError("signature mismatch"))
    with capture_logs() as logs:
        with pytest.raises(OIDCAuthError):
            await service.exchange_jwt_for_vk(MagicMock(), **COMMON)
    ev = _exchange_events(logs)
    assert len(ev) == 1
    assert ev[0]["result"] == "denied" and ev[0]["reason"] == "invalid_token"
    assert ev[0]["sso_subject"] is None and ev[0]["client"] == "claude-code"
    assert ev[0]["ip"] == "203.0.113.10" and ev[0]["request_id"] == "req-1"
    _assert_no_secrets(logs)


@pytest.mark.asyncio
async def test_denied_missing_claim(monkeypatch):
    monkeypatch.setattr(svc_mod, "get_settings", lambda: _settings())
    service = _service(claims={"email": "user@example.com"})  # sub 없음
    with capture_logs() as logs:
        with pytest.raises(OIDCAuthError):
            await service.exchange_jwt_for_vk(MagicMock(), **COMMON)
    ev = _exchange_events(logs)
    assert len(ev) == 1 and ev[0]["result"] == "denied" and ev[0]["reason"] == "missing_claim"
    assert ev[0]["email"] == "user@example.com"
    _assert_no_secrets(logs)


@pytest.mark.asyncio
async def test_denied_no_matching_team_group(monkeypatch):
    monkeypatch.setattr(svc_mod, "get_settings", lambda: _settings())
    service = _service(claims={"sub": "sub-123", "email": "user@example.com", "groups": ["unrelated"]})
    service._resolve_team = AsyncMock(side_effect=OIDCNotProvisionableError("no_matching_team_group"))
    with capture_logs() as logs:
        with pytest.raises(OIDCNotProvisionableError):
            await service.exchange_jwt_for_vk(MagicMock(), **COMMON)
    ev = _exchange_events(logs)
    assert len(ev) == 1 and ev[0]["result"] == "denied" and ev[0]["reason"] == "no_matching_team_group"
    assert ev[0]["sso_subject"] == "sub-123" and ev[0]["email"] == "user@example.com"
    _assert_no_secrets(logs)


@pytest.mark.asyncio
async def test_denied_user_deactivated(monkeypatch):
    monkeypatch.setattr(svc_mod, "get_settings", lambda: _settings())
    service = _service(claims={"sub": "sub-123", "email": "user@example.com", "groups": []})
    service._resolve_team = AsyncMock(return_value="team-1")
    service._derive_role = MagicMock(return_value="member")
    user = SimpleNamespace(id="u1", email="user@example.com", role="member", team_id="team-1", is_active=False)
    service._upsert_user = AsyncMock(return_value=(user, True, False))
    with capture_logs() as logs:
        with pytest.raises(OIDCNotProvisionableError):
            await service.exchange_jwt_for_vk(MagicMock(), **COMMON)
    ev = _exchange_events(logs)
    assert len(ev) == 1 and ev[0]["result"] == "denied" and ev[0]["reason"] == "user_deactivated"
    _assert_no_secrets(logs)


@pytest.mark.asyncio
async def test_ok_logs_identity_without_vk(monkeypatch):
    monkeypatch.setattr(svc_mod, "get_settings", lambda: _settings())
    service = _service(claims={"sub": "sub-123", "email": "user@example.com", "name": "User", "groups": ["dept:team"]})
    service._resolve_team = AsyncMock(return_value="team-1")
    service._derive_role = MagicMock(return_value="member")
    user = SimpleNamespace(id="u1", email="user@example.com", role="member", team_id="team-1", is_active=True)
    service._upsert_user = AsyncMock(return_value=(user, False, False))
    key_result = SimpleNamespace(virtual_key=VK, expires_at=datetime(2026, 10, 16, tzinfo=timezone.utc))
    service._key_service.issue_key = AsyncMock(return_value=key_result)
    monkeypatch.setattr(svc_mod, "BudgetRepository", lambda session: SimpleNamespace(get_first_active_config=AsyncMock(return_value=None)))
    monkeypatch.setattr(svc_mod, "CurrentUser", lambda **kw: SimpleNamespace(**kw))
    with capture_logs() as logs:
        resp = await service.exchange_jwt_for_vk(MagicMock(), **COMMON)
    assert resp.virtual_key == VK
    ev = _exchange_events(logs)
    assert len(ev) == 1 and ev[0]["result"] == "ok" and ev[0]["reason"] is None
    assert ev[0]["sso_subject"] == "sub-123" and ev[0]["email"] == "user@example.com" and ev[0]["client"] == "claude-code"
    _assert_no_secrets(logs)


class _Headers(dict):
    """Starlette Headers 처럼 대소문자 무시 조회."""

    def get(self, key, default=None):
        return super().get(key.lower(), default)


def _request(headers: dict, client_host: str | None = "192.0.2.5"):
    req = MagicMock()
    req.headers = _Headers({k.lower(): v for k, v in headers.items()})
    req.client = SimpleNamespace(host=client_host) if client_host else None
    return req


def test_client_ip_prefers_last_xff_value():
    req = _request({"X-Forwarded-For": "203.0.113.77, 198.51.100.2"})
    assert auth_oidc._client_ip(req) == "198.51.100.2"


def test_client_ip_single_xff_value():
    assert auth_oidc._client_ip(_request({"X-Forwarded-For": "203.0.113.10"})) == "203.0.113.10"


def test_client_ip_falls_back_to_peer():
    assert auth_oidc._client_ip(_request({})) == "192.0.2.5"
    assert auth_oidc._client_ip(_request({}, client_host=None)) == "0.0.0.0"


@pytest.mark.asyncio
async def test_error_idp_unavailable_logged_by_router():
    svc = MagicMock()
    svc.exchange_jwt_for_vk = AsyncMock(side_effect=OIDCConfigError("jwks unreachable"))
    req = _request({"Authorization": f"Bearer {TOKEN}", "X-Forwarded-For": "198.51.100.2", "x-request-id": "req-9"})
    req.app = SimpleNamespace(state=SimpleNamespace(oidc_service=svc, redis=None))
    body = SimpleNamespace(device_name="codex", sso_session_expires_at=None)
    with capture_logs() as logs:
        with pytest.raises(Exception) as exc:
            await auth_oidc.exchange_oidc_jwt(req, body, session=MagicMock())
    assert exc.value.status_code == 503
    ev = _exchange_events(logs)
    assert len(ev) == 1 and ev[0]["result"] == "error" and ev[0]["reason"] == "idp_unavailable"
    assert ev[0]["ip"] == "198.51.100.2" and ev[0]["client"] == "codex" and ev[0]["request_id"] == "req-9"
    _assert_no_secrets(logs)

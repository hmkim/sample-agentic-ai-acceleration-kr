# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

"""POST /webhooks/git 의 GitHub 서명(X-Hub-Signature-256) 검증.

실제 앱(``app.main.app``)을 lifespan 없이 TestClient 로 호출한다 — 그래서 401/503 이
앱 공통 에러 형식(``_http_exception_envelope``)으로 나가는지까지 같이 본다.
시크릿은 ``get_settings`` 를 갈아끼워 주입하고, 값은 테스트용 더미다.
"""
from __future__ import annotations

import hashlib
import hmac
import json
from unittest.mock import AsyncMock, MagicMock

import pytest
from fastapi.testclient import TestClient
from pydantic import SecretStr

from app.core.db import get_db_session
from app.routers import productivity

SECRET = "test-webhook-secret-not-real"
PUSH_BODY = {
    "ref": "refs/heads/main",
    "repository": {"full_name": "example-org/example-repo"},
    "commits": [{"author": {"email": "dev@example.com"}}],
}


def _sign(body: bytes, secret: str = SECRET) -> str:
    return "sha256=" + hmac.new(secret.encode(), body, hashlib.sha256).hexdigest()


@pytest.fixture
def db():
    session = MagicMock()
    result = MagicMock()
    result.scalar_one_or_none.return_value = None
    session.execute = AsyncMock(return_value=result)
    session.commit = AsyncMock()
    session.add = MagicMock()
    return session


@pytest.fixture
def make_client(monkeypatch, db):
    from app.main import app

    def _make(secret: str):
        settings = MagicMock()
        settings.GIT_WEBHOOK_SECRET = SecretStr(secret)
        monkeypatch.setattr(productivity, "get_settings", lambda: settings)
        app.dependency_overrides[get_db_session] = lambda: db
        return TestClient(app)

    yield _make
    app.dependency_overrides.pop(get_db_session, None)


def _post(client, body: bytes, signature: str | None, event: str = "push"):
    headers = {"X-GitHub-Event": event, "Content-Type": "application/json"}
    if signature is not None:
        headers["X-Hub-Signature-256"] = signature
    return client.post("/webhooks/git", content=body, headers=headers)


def test_valid_signature_records_event(make_client, db):
    body = json.dumps(PUSH_BODY).encode()
    resp = _post(make_client(SECRET), body, _sign(body))
    assert resp.status_code == 200
    assert resp.json() == {"status": "ok", "recorded": 1}
    db.add.assert_called_once()
    db.commit.assert_awaited_once()


def test_wrong_signature_is_401_and_writes_nothing(make_client, db):
    body = json.dumps(PUSH_BODY).encode()
    resp = _post(make_client(SECRET), body, _sign(body, secret="another-secret"))
    assert resp.status_code == 401
    assert resp.json()["error"]["type"] == "unauthorized"
    db.add.assert_not_called()
    db.commit.assert_not_awaited()


def test_missing_signature_header_is_401(make_client, db):
    body = json.dumps(PUSH_BODY).encode()
    resp = _post(make_client(SECRET), body, None)
    assert resp.status_code == 401
    db.add.assert_not_called()


def test_signature_without_sha256_prefix_is_401(make_client):
    body = json.dumps(PUSH_BODY).encode()
    bare_hex = _sign(body).removeprefix("sha256=")
    assert _post(make_client(SECRET), body, bare_hex).status_code == 401


def test_secret_not_configured_rejects_even_a_valid_looking_request(make_client, db):
    body = json.dumps(PUSH_BODY).encode()
    # 빈 시크릿으로 계산한 "유효해 보이는" 서명도 통과하면 안 된다.
    resp = _post(make_client(""), body, _sign(body, secret=""))
    assert resp.status_code == 503
    assert resp.json()["error"]["type"] == "service_unavailable"
    db.add.assert_not_called()


def test_secret_not_configured_rejects_unsigned_request(make_client):
    body = json.dumps(PUSH_BODY).encode()
    assert _post(make_client(""), body, None).status_code == 503


def test_body_tampered_after_signing_is_401(make_client, db):
    body = json.dumps(PUSH_BODY).encode()
    signature = _sign(body)
    tampered = json.dumps({**PUSH_BODY, "ref": "refs/heads/evil"}).encode()
    resp = _post(make_client(SECRET), tampered, signature)
    assert resp.status_code == 401
    db.add.assert_not_called()


def test_signature_is_over_raw_bytes_not_reserialized_json(make_client):
    # 공백·키 순서가 다른 원문: 파싱 후 재직렬화한 값으로 서명하면 일치하지 않아야 한다.
    raw = b'{ "ref":"refs/heads/main",  "commits": [] }'
    reserialized = json.dumps(json.loads(raw)).encode()
    assert _post(make_client(SECRET), raw, _sign(reserialized)).status_code == 401
    assert _post(make_client(SECRET), raw, _sign(raw)).status_code == 200


def test_non_utf8_body_with_valid_signature_is_400(make_client, db):
    body = b"\xff\xfe\x00not-json"
    resp = _post(make_client(SECRET), body, _sign(body))
    assert resp.status_code == 400
    db.add.assert_not_called()


def test_non_utf8_body_with_bad_signature_is_401_not_400(make_client):
    """서명 검증이 파싱보다 먼저다 — 서명 없는 호출자에게 파싱 오류를 알려주지 않는다."""
    assert _post(make_client(SECRET), b"\xff\xfe", "sha256=00").status_code == 401


def test_invalid_json_with_valid_signature_is_400(make_client):
    body = b"{not json"
    assert _post(make_client(SECRET), body, _sign(body)).status_code == 400


def test_json_array_with_valid_signature_is_400(make_client):
    body = b"[1, 2, 3]"
    assert _post(make_client(SECRET), body, _sign(body)).status_code == 400


def test_unhandled_event_type_keeps_response_shape(make_client):
    body = json.dumps({"zen": "x"}).encode()
    resp = _post(make_client(SECRET), body, _sign(body), event="ping")
    assert resp.status_code == 200
    assert resp.json() == {"status": "ignored", "event": "ping"}

# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

"""고정 PEM 검증기(``JWTVerifier``)가 at_hash 를 가진 IdP id_token 을 받는다.

admin-ui 는 OIDC 콜백의 id_token 을 ``admin_jwt`` 쿠키로 보낸다. id_token 은 ``at_hash`` 를 싣고,
jose 의 기본값은 access_token 없이는 그런 토큰을 거부한다. 서명·issuer·audience·만료 검증은 유지돼야 한다.
"""
from __future__ import annotations

import time

import pytest
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from jose import JWTError, jwt

from app.core.auth import JWTVerifier

ISSUER = "https://idp.example.com"
AUDIENCE = "admin-ui-client"


def _pem_pair() -> tuple[str, str]:
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    private = key.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()
    ).decode()
    public = key.public_key().public_bytes(
        serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo
    ).decode()
    return private, public


def _verifier(public_pem: str) -> JWTVerifier:
    v = JWTVerifier()
    v.load_configs([{"id": "k1", "public_key_pem": public_pem, "issuer": ISSUER, "audience": AUDIENCE, "algorithm": "RS256"}])
    return v


def _token(private_pem: str, **over) -> str:
    now = int(time.time())
    claims = {"sub": "idp-subject", "iss": ISSUER, "aud": AUDIENCE, "iat": now, "exp": now + 300, "at_hash": "abc123"}
    claims.update(over)
    return jwt.encode(claims, private_pem, algorithm="RS256", headers={"kid": "k1"})


def test_id_token_with_at_hash_is_accepted():
    private, public = _pem_pair()
    payload = _verifier(public).verify(_token(private))
    assert payload["sub"] == "idp-subject"


def test_expired_token_still_rejected():
    private, public = _pem_pair()
    with pytest.raises(JWTError):
        _verifier(public).verify(_token(private, exp=int(time.time()) - 10))


def test_wrong_audience_still_rejected():
    private, public = _pem_pair()
    with pytest.raises(JWTError):
        _verifier(public).verify(_token(private, aud="someone-else"))


def test_wrong_issuer_still_rejected():
    private, public = _pem_pair()
    with pytest.raises(JWTError):
        _verifier(public).verify(_token(private, iss="https://evil.example.com"))


def test_bad_signature_still_rejected():
    private, _ = _pem_pair()
    _, other_public = _pem_pair()
    with pytest.raises(JWTError):
        _verifier(other_public).verify(_token(private))

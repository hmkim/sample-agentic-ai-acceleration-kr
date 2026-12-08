# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

"""``adminApi.gitWebhook`` — GIT_WEBHOOK_SECRET 이 admin-api 에만, 켰을 때만, Secret 참조로 닿는지.

  1. 기본값(꺼짐)이면 env 를 렌더하지 않는다 — 이 기능을 안 쓰는 설치의 파드 스펙이 그대로다.
  2. 켜면 admin-api 컨테이너에 secretKeyRef 로만 들어간다(평문 value 없음). gateway-proxy 에는 안 간다.

⚠ ``helm`` 바이너리를 쓴다. 없으면 skip 하되 CI 에서는 실패시킨다.
"""

from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path

import pytest

yaml = pytest.importorskip("yaml", reason="pyyaml 이 필요하다(렌더 결과 파싱)")

CHART = Path(__file__).resolve().parents[1]
ENV_NAME = "GIT_WEBHOOK_SECRET"


def _helm() -> str:
    exe = shutil.which("helm")
    if exe is None:
        if os.environ.get("CI"):
            raise AssertionError("CI 인데 helm 이 없다 — git webhook 시크릿 렌더가 검증되지 않는다.")
        pytest.skip("helm 바이너리가 없다")
    return exe


def _container_envs(*args: str) -> dict[str, list[dict]]:
    proc = subprocess.run([_helm(), "template", "gw-test", str(CHART), *args], capture_output=True, text=True)
    assert proc.returncode == 0, f"helm template 실패:\n{proc.stderr[-2000:]}"
    out: dict[str, list[dict]] = {}
    for doc in yaml.safe_load_all(proc.stdout):
        if not doc or doc.get("kind") != "Deployment":
            continue
        for c in doc["spec"]["template"]["spec"]["containers"]:
            out[doc["metadata"]["name"]] = c.get("env", [])
    return out


def test_disabled_by_default_renders_no_env():
    for name, env in _container_envs().items():
        assert ENV_NAME not in [e["name"] for e in env], name


def test_enabled_injects_secret_ref_into_admin_api_only():
    envs = _container_envs("--set", "adminApi.gitWebhook.enabled=true")
    holders = {n: [e for e in env if e["name"] == ENV_NAME] for n, env in envs.items()}
    with_env = {n: v for n, v in holders.items() if v}
    assert len(with_env) == 1 and "admin-api" in next(iter(with_env)), with_env.keys()
    entry = next(iter(with_env.values()))[0]
    assert "value" not in entry
    ref = entry["valueFrom"]["secretKeyRef"]
    assert ref == {"name": "llm-gateway-app", "key": "git_webhook_secret"}

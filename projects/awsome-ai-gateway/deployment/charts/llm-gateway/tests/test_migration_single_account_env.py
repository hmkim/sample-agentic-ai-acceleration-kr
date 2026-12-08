# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

"""``migration.singleAccount`` — ROUTING_SINGLE_ACCOUNT 가 켰을 때만 migration Job 에 닿는지.

  1. 기본값(false)이면 env 를 렌더하지 않는다 — 멀티계정 배포의 Job 스펙이 그대로다.
  2. true 면 migration 컨테이너에 ROUTING_SINGLE_ACCOUNT="true" 가 들어간다.
  3. run_migration.sh 는 그 값이 "true" 일 때만 routing_profiles 를 고치고, alembic 뒤에 실행한다
     (0009/0022 가 역할을 넣은 **다음**이어야 한다).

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
RUNNER = CHART.parents[2] / "db" / "run_migration.sh"
ENV_NAME = "ROUTING_SINGLE_ACCOUNT"


def _helm() -> str:
    exe = shutil.which("helm")
    if exe is None:
        if os.environ.get("CI"):
            raise AssertionError("CI 인데 helm 이 없다 — migration.singleAccount 렌더가 검증되지 않는다.")
        pytest.skip("helm 바이너리가 없다")
    return exe


def _migration_env(*args: str) -> dict[str, str | None]:
    proc = subprocess.run([_helm(), "template", "gw-test", str(CHART), *args], capture_output=True, text=True)
    assert proc.returncode == 0, f"helm template 실패:\n{proc.stderr[-2000:]}"
    for doc in yaml.safe_load_all(proc.stdout):
        if not doc or doc.get("kind") != "Job":
            continue
        for c in doc["spec"]["template"]["spec"]["containers"]:
            if c["name"] == "migration":
                return {e["name"]: e.get("value") for e in c.get("env", [])}
    raise AssertionError("migration Job 을 찾지 못했다")


def test_default_does_not_render_the_env() -> None:
    assert ENV_NAME not in _migration_env()


def test_enabled_renders_true() -> None:
    assert _migration_env("--set", "migration.singleAccount=true")[ENV_NAME] == "true"


def test_closed_network_values_enable_it() -> None:
    env = _migration_env("-f", str(CHART / "values-eks-fargate-closed.yaml"))
    assert env.get(ENV_NAME) == "true"


def test_runner_is_opt_in_and_runs_after_alembic() -> None:
    text = RUNNER.read_text(encoding="utf-8")
    guard = 'if [ "${ROUTING_SINGLE_ACCOUNT:-false}" = "true" ]; then'
    assert guard in text
    assert text.index("alembic upgrade head") < text.index(guard)
    update = text[text.index(guard):]
    assert "UPDATE model.routing_profiles SET account_role_arn = NULL, external_id = NULL" in update
    # alias 별 대상 계정은 운영자가 넣은 값이라 건드리지 않는다.
    assert "UPDATE model.model_aliases" not in update

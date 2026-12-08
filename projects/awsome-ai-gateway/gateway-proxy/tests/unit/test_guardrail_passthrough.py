# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

"""B1 — Bedrock Guardrail passthrough (providers/guardrail_passthrough.py + bedrock_adapter.py 연결).

requirements 14.1~14.6:
  - GUARDRAIL_ID 비어 있음 → 호출 바디·kwargs 가 기존과 **바이트 동일**.
  - latest_user: 마지막 user 메시지의 문자열/text 블록만 태그, tool_result·image·system·assistant 불변, suffix 요청별 무작위.
  - 4개 호출부(invoke_model / converse / invoke_model_with_response_stream / converse_stream)에 guardrail 파라미터 전달.
  - streamProcessingMode 는 스트림 경로에만.
  - trace: 응답에서 제거되고 로그 요약에 match 원문 없음.
  - fail_mode closed = 오류 그대로(상태 매핑), open = 가드레일 오류일 때만 가드레일 없이 1회 재시도.
"""
from __future__ import annotations

import io
import json
from unittest.mock import MagicMock

import pytest
from botocore.exceptions import ClientError
from structlog.testing import capture_logs

from app.providers import guardrail_passthrough as gr
from app.providers.bedrock_adapter import BedrockAdapter

GID, GVER = "abcd1234efgh", "3"
SUFFIX = "0123456789abcdef"


def _cfg(**over) -> gr.GuardrailConfig:
    base = dict(id=GID, version=GVER, mode="latest_user", stream_mode="sync", fail_mode="closed", trace="disabled")
    base.update(over)
    return gr.GuardrailConfig(**base)


OFF = gr.GuardrailConfig()

BODY = {
    "anthropic_version": "bedrock-2023-05-31",
    "max_tokens": 64,
    "system": "You are a careful assistant. 010-0000-0000 in system must not be tagged.",
    "messages": [
        {"role": "user", "content": "first turn text"},
        {"role": "assistant", "content": [{"type": "text", "text": "assistant text"}]},
        {"role": "user", "content": [
            {"type": "tool_result", "tool_use_id": "t1", "content": "tool output 900101-1234567"},
            {"type": "text", "text": "내 전화는 010-1234-5678"},
            {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "AAAA"}},
        ]},
    ],
}


def _bytes(doc: dict) -> bytes:
    return json.dumps(doc, ensure_ascii=False).encode()


# ─── 1. 비활성 = 바이트 동일 ───

def test_disabled_returns_identical_bytes_and_no_kwargs():
    raw = _bytes(BODY)
    assert gr.wrap_latest_user_text(raw, OFF, stream=False) is raw
    assert gr.wrap_latest_user_text(raw, OFF, stream=True) is raw
    assert OFF.invoke_kwargs() == {} and OFF.converse_kwargs(stream=True) == {}
    req = {"messages": [{"role": "user", "content": [{"text": "hi"}]}]}
    assert gr.wrap_latest_user_guard_content(dict(req), OFF) == req


def test_partial_config_is_disabled():
    assert not gr.GuardrailConfig(id=GID, version="").enabled
    assert not gr.GuardrailConfig(id="", version=GVER).enabled


# ─── 2. latest_user 태그 규칙 ───

def test_tags_only_latest_user_text_blocks():
    out = json.loads(gr.wrap_latest_user_text(_bytes(BODY), _cfg(), stream=False, suffix=SUFFIX))
    tag_open = f"<amazon-bedrock-guardrails-guardContent_{SUFFIX}>"
    msgs = out["messages"]
    assert msgs[0]["content"] == "first turn text"  # 이전 user 턴 불변
    assert msgs[1]["content"][0]["text"] == "assistant text"  # assistant 불변
    last = msgs[2]["content"]
    assert last[0]["type"] == "tool_result" and "guardContent" not in json.dumps(last[0])  # tool_result 불변
    assert last[1]["text"] == f"{tag_open}내 전화는 010-1234-5678</amazon-bedrock-guardrails-guardContent_{SUFFIX}>"
    assert last[2] == BODY["messages"][2]["content"][2]  # image 불변
    assert tag_open not in out["system"]
    assert out["amazon-bedrock-guardrailConfig"] == {"tagSuffix": SUFFIX}
    assert "streamProcessingMode" not in out["amazon-bedrock-guardrailConfig"]


def test_string_content_is_tagged():
    body = {"messages": [{"role": "user", "content": "plain 주민번호 900101-1234567"}]}
    out = json.loads(gr.wrap_latest_user_text(_bytes(body), _cfg(), stream=False, suffix=SUFFIX))
    assert out["messages"][0]["content"].startswith(f"<amazon-bedrock-guardrails-guardContent_{SUFFIX}>")
    assert out["messages"][0]["content"].endswith(f"</amazon-bedrock-guardrails-guardContent_{SUFFIX}>")


def test_tool_result_only_turn_gets_config_without_tag():
    body = {"messages": [{"role": "user", "content": "q"}, {"role": "assistant", "content": "a"},
                         {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t", "content": "x"}]}]}
    out = json.loads(gr.wrap_latest_user_text(_bytes(body), _cfg(), stream=True, suffix=SUFFIX))
    assert "guardContent" not in json.dumps(out["messages"])
    assert out["amazon-bedrock-guardrailConfig"] == {"streamProcessingMode": "sync"}  # 태그 없음, 스트림 모드만


def test_full_mode_has_no_tags():
    out = json.loads(gr.wrap_latest_user_text(_bytes(BODY), _cfg(mode="full"), stream=True))
    assert "guardContent" not in json.dumps(out["messages"])
    assert out["amazon-bedrock-guardrailConfig"] == {"streamProcessingMode": "sync"}
    out2 = json.loads(gr.wrap_latest_user_text(_bytes(BODY), _cfg(mode="full"), stream=False))
    assert "amazon-bedrock-guardrailConfig" not in out2


def test_suffix_is_random_per_request():
    a = json.loads(gr.wrap_latest_user_text(_bytes(BODY), _cfg(), stream=False))["amazon-bedrock-guardrailConfig"]["tagSuffix"]
    b = json.loads(gr.wrap_latest_user_text(_bytes(BODY), _cfg(), stream=False))["amazon-bedrock-guardrailConfig"]["tagSuffix"]
    assert a != b and len(a) == 16 and a.isalnum()


def test_non_messages_body_untouched():
    raw = b'{"inputText": "titan style"}'
    assert json.loads(gr.wrap_latest_user_text(raw, _cfg(), stream=False)) == {"inputText": "titan style"}
    assert gr.wrap_latest_user_text(b"not json", _cfg(), stream=False) == b"not json"


def test_converse_guard_content_wraps_latest_user_text_only():
    req = {"messages": [
        {"role": "user", "content": [{"text": "old"}]},
        {"role": "assistant", "content": [{"text": "a"}]},
        {"role": "user", "content": [{"toolResult": {"toolUseId": "t", "content": [{"text": "r"}]}}, {"text": "새 질문"}]},
    ]}
    out = gr.wrap_latest_user_guard_content(json.loads(json.dumps(req)), _cfg())
    assert out["messages"][0]["content"] == [{"text": "old"}]
    assert "toolResult" in out["messages"][2]["content"][0]
    assert out["messages"][2]["content"][1] == {"guardContent": {"text": {"text": "새 질문"}}}


# ─── 3. kwargs ───

def test_invoke_and_converse_kwargs():
    c = _cfg(trace="enabled")
    assert c.invoke_kwargs() == {"guardrailIdentifier": GID, "guardrailVersion": GVER, "trace": "ENABLED"}  # InvokeModel enum is uppercase
    assert c.converse_kwargs(stream=False) == {"guardrailConfig": {"guardrailIdentifier": GID, "guardrailVersion": GVER, "trace": "enabled"}}
    assert c.converse_kwargs(stream=True)["guardrailConfig"]["streamProcessingMode"] == "sync"


# ─── 4. 어댑터 연결(boto3 stub) ───

class _Stub:
    def __init__(self, error: ClientError | None = None, fail_times: int = 0):
        self.calls: list[tuple[str, dict]] = []
        self._error = error
        self._fail_times = fail_times

    def _maybe_fail(self):
        if self._error is not None and self._fail_times > 0:
            self._fail_times -= 1
            raise self._error

    def invoke_model(self, **kw):
        self.calls.append(("invoke_model", kw)); self._maybe_fail()
        return {"body": io.BytesIO(json.dumps({"content": [{"type": "text", "text": "ok"}], "usage": {"input_tokens": 1, "output_tokens": 1},
                                                 "amazon-bedrock-guardrailAction": "INTERVENED",
                                                 "amazon-bedrock-trace": {"guardrail": {"inputAssessment": {GID: {"sensitiveInformationPolicy": {"piiEntities": [{"type": "PHONE", "match": "010-1234-5678", "action": "ANONYMIZED"}], "regexes": [{"name": "KR_RRN", "match": "900101-1234567", "action": "ANONYMIZED"}]}}}}}}).encode()),
                "ResponseMetadata": {"RequestId": "req-abc"}}

    def converse(self, **kw):
        self.calls.append(("converse", kw)); self._maybe_fail()
        return {"output": {"message": {"role": "assistant", "content": [{"text": "ok"}]}}, "usage": {"inputTokens": 1, "outputTokens": 1},
                "trace": {"guardrail": {}}, "ResponseMetadata": {"RequestId": "req-c"}}

    def invoke_model_with_response_stream(self, **kw):
        self.calls.append(("invoke_model_with_response_stream", kw)); self._maybe_fail()
        return {"body": iter(()), "ResponseMetadata": {"RequestId": "req-s"}}

    def converse_stream(self, **kw):
        self.calls.append(("converse_stream", kw)); self._maybe_fail()
        return {"stream": iter(()), "ResponseMetadata": {"RequestId": "req-cs"}}


def _client_error(code: str, msg: str) -> ClientError:
    return ClientError({"Error": {"Code": code, "Message": msg}}, "InvokeModel")


@pytest.mark.asyncio
async def test_adapter_disabled_sends_identical_body_and_no_guardrail_kwargs():
    stub = _Stub()
    adapter = BedrockAdapter(stub, guardrail=OFF)
    raw = _bytes(BODY)
    status, body, headers, usage = await adapter.invoke(raw, "model-x")
    name, kw = stub.calls[0]
    assert kw["body"] is raw and "guardrailIdentifier" not in kw and status == 200
    assert headers == {"x-amzn-requestid": "req-abc"}


@pytest.mark.asyncio
async def test_adapter_invoke_passes_guardrail_and_scrubs_trace():
    stub = _Stub()
    adapter = BedrockAdapter(stub, guardrail=_cfg(trace="enabled"))
    with capture_logs() as logs:
        status, body, headers, usage = await adapter.invoke(_bytes(BODY), "model-x")
    name, kw = stub.calls[0]
    assert kw["guardrailIdentifier"] == GID and kw["guardrailVersion"] == GVER and kw["trace"] == "ENABLED"
    sent = json.loads(kw["body"])
    assert "tagSuffix" in sent["amazon-bedrock-guardrailConfig"] and "streamProcessingMode" not in sent["amazon-bedrock-guardrailConfig"]
    out = json.loads(body)
    assert "amazon-bedrock-trace" not in out and "amazon-bedrock-guardrailAction" not in out  # 클라이언트 응답에서 제거
    assert status == 200 and usage.input_tokens == 1
    ev = [e for e in logs if e.get("event") == "guardrail.assessment"]
    assert len(ev) == 1 and ev[0]["action"] == "INTERVENED"
    blob = json.dumps(ev[0], default=str)
    assert "010-1234-5678" not in blob and "900101-1234567" not in blob  # match 원문 없음
    assert ev[0]["inputAssessment.sensitiveInformation"] == {"PHONE": 1, "KR_RRN": 1}


@pytest.mark.asyncio
async def test_adapter_invoke_stream_sets_stream_mode_and_kwargs():
    stub = _Stub()
    adapter = BedrockAdapter(stub, guardrail=_cfg(stream_mode="async"))
    status, gen, headers, rid = await adapter.invoke_stream(_bytes(BODY), "model-x")
    name, kw = stub.calls[0]
    assert name == "invoke_model_with_response_stream" and kw["guardrailIdentifier"] == GID and kw["trace"] == "DISABLED"
    assert json.loads(kw["body"])["amazon-bedrock-guardrailConfig"]["streamProcessingMode"] == "async"
    assert status == 200 and rid == "req-s"


@pytest.mark.asyncio
async def test_adapter_converse_paths_pass_guardrail_config():
    stub = _Stub()
    adapter = BedrockAdapter(stub, guardrail=_cfg())
    req = _bytes({"messages": [{"role": "user", "content": [{"text": "q"}]}], "inferenceConfig": {"maxTokens": 5}})
    status, body, headers, usage = await adapter.invoke(req, "model-x", path_suffix="converse")
    name, kw = stub.calls[0]
    assert kw["guardrailConfig"] == {"guardrailIdentifier": GID, "guardrailVersion": GVER, "trace": "disabled"}
    assert kw["messages"][0]["content"] == [{"guardContent": {"text": {"text": "q"}}}]
    assert status == 200
    status, gen, headers, rid = await adapter.invoke_stream(req, "model-x", path_suffix="converse-stream")
    name, kw = stub.calls[1]
    assert name == "converse_stream" and kw["guardrailConfig"]["streamProcessingMode"] == "sync"


@pytest.mark.asyncio
async def test_fail_closed_returns_mapped_error_without_retry():
    err = _client_error("ValidationException", "Guardrail version 3 not found")
    stub = _Stub(error=err, fail_times=5)
    adapter = BedrockAdapter(stub, guardrail=_cfg(fail_mode="closed"))
    with capture_logs() as logs:
        status, body, headers, usage = await adapter.invoke(_bytes(BODY), "model-x")
    assert status == 400 and len(stub.calls) == 1
    assert json.loads(body)["error"]["type"] == "provider_error"
    assert any(e.get("event") == "guardrail.error" for e in logs)


@pytest.mark.asyncio
async def test_fail_open_retries_once_without_guardrail_for_guardrail_errors_only():
    err = _client_error("ValidationException", "The guardrail could not be applied")
    stub = _Stub(error=err, fail_times=1)
    adapter = BedrockAdapter(stub, guardrail=_cfg(fail_mode="open"))
    raw = _bytes(BODY)
    with capture_logs() as logs:
        status, body, headers, usage = await adapter.invoke(raw, "model-x")
    assert status == 200 and len(stub.calls) == 2
    first, second = stub.calls
    assert "guardrailIdentifier" in first[1] and "guardrailIdentifier" not in second[1] and second[1]["body"] is raw
    assert any(e.get("event") == "guardrail.fail_open" for e in logs)
    # 가드레일과 무관한 오류(스로틀)는 open 이어도 재시도하지 않는다
    stub2 = _Stub(error=_client_error("ThrottlingException", "Too many requests"), fail_times=5)
    adapter2 = BedrockAdapter(stub2, guardrail=_cfg(fail_mode="open"))
    status, body, headers, usage = await adapter2.invoke(raw, "model-x")
    assert status == 429 and len(stub2.calls) == 1


def test_from_settings_reads_env_names():
    s = MagicMock()
    s.guardrail_id, s.guardrail_version, s.guardrail_mode = GID, GVER, "full"
    s.guardrail_stream_mode, s.guardrail_fail_mode, s.guardrail_trace = "async", "open", "enabled"
    c = gr.GuardrailConfig.from_settings(s)
    assert c.enabled and c.mode == "full" and c.stream_mode == "async" and c.fail_mode == "open" and c.trace == "enabled"
    # 잘못된 값은 안전한 기본으로
    s.guardrail_mode, s.guardrail_fail_mode = "weird", "weird"
    c2 = gr.GuardrailConfig.from_settings(s)
    assert c2.mode == "latest_user" and c2.fail_mode == "closed"


def test_trace_enum_casing_matches_each_api():
    """botocore 모델: InvokeModel.trace = ENABLED|DISABLED|ENABLED_FULL(대문자), Converse guardrailConfig.trace = 소문자.
    소문자를 InvokeModel 에 보내면 ValidationException(400) — 2026-10-15 B1 롤아웃에서 실측된 회귀."""
    for t, up in (("disabled", "DISABLED"), ("enabled", "ENABLED"), ("enabled_full", "ENABLED_FULL")):
        c = _cfg(trace=t)
        assert c.invoke_kwargs()["trace"] == up
        assert c.converse_kwargs(stream=False)["guardrailConfig"]["trace"] == t
        assert c.converse_kwargs(stream=True)["guardrailConfig"]["trace"] == t


def test_guardrail_kwargs_validate_against_botocore_service_model():
    """스텁 클라이언트는 열거값 오류를 못 잡는다 — 실제 bedrock-runtime 서비스 모델의 ParamValidator 로 4개 호출 모양을 검증."""
    import botocore.session
    from botocore.validate import validate_parameters

    model = botocore.session.get_session().get_service_model("bedrock-runtime")
    for t in ("disabled", "enabled", "enabled_full"):
        c = _cfg(trace=t)
        for op in ("InvokeModel", "InvokeModelWithResponseStream"):
            params = {"modelId": "m", "body": b"{}", **c.invoke_kwargs()}
            validate_parameters(params, model.operation_model(op).input_shape)  # raises ParamValidationError on a bad enum
        for op, stream in (("Converse", False), ("ConverseStream", True)):
            params = {"modelId": "m", "messages": [{"role": "user", "content": [{"text": "hi"}]}], **c.converse_kwargs(stream=stream)}
            validate_parameters(params, model.operation_model(op).input_shape)


@pytest.mark.asyncio
async def test_adapter_invoke_strips_guardrail_action_even_when_trace_disabled():
    """실측(2026-10-15): trace=disabled 여도 응답에 amazon-bedrock-guardrailAction 이 붙어 클라이언트에 노출됐다."""
    stub = _Stub()
    adapter = BedrockAdapter(stub, guardrail=_cfg(trace="disabled"))
    status, body, headers, usage = await adapter.invoke(_bytes(BODY), "model-x")
    out = json.loads(body)
    assert status == 200 and out["content"][0]["text"] == "ok"
    assert "amazon-bedrock-guardrailAction" not in out and "amazon-bedrock-trace" not in out


@pytest.mark.asyncio
async def test_adapter_invoke_stream_strips_guardrail_keys_from_last_chunk_and_keeps_metrics():
    last = {"type": "message_stop", "amazon-bedrock-invocationMetrics": {"inputTokenCount": 14, "outputTokenCount": 4},
            "amazon-bedrock-guardrailAction": "NONE",
            "amazon-bedrock-trace": {"guardrail": {"inputAssessment": {GID: {"sensitiveInformationPolicy": {"piiEntities": [{"type": "PHONE", "match": "010-1234-5678", "action": "ANONYMIZED"}]}}}}}}
    events = [{"chunk": {"bytes": json.dumps({"type": "content_block_delta", "delta": {"type": "text_delta", "text": "ok"}}).encode()}},
              {"chunk": {"bytes": json.dumps(last).encode()}}]

    class _S(_Stub):
        def invoke_model_with_response_stream(self, **kw):
            self.calls.append(("invoke_model_with_response_stream", kw)); return {"body": iter(events), "ResponseMetadata": {"RequestId": "req-s"}}

    adapter = BedrockAdapter(_S(), guardrail=_cfg(trace="enabled"))
    with capture_logs() as logs:
        status, gen, headers, rid = await adapter.invoke_stream(_bytes(BODY), "model-x")
        chunks = [json.loads(c) async for c in gen]
    assert chunks[0]["delta"]["text"] == "ok"
    assert "amazon-bedrock-guardrailAction" not in chunks[1] and "amazon-bedrock-trace" not in chunks[1]
    assert chunks[1]["amazon-bedrock-invocationMetrics"]["outputTokenCount"] == 4  # 과금 집계용 키는 유지
    blob = json.dumps([e for e in logs if e.get("event") == "guardrail.assessment"], default=str)
    assert "010-1234-5678" not in blob and "PHONE" in blob


@pytest.mark.asyncio
async def test_adapter_invoke_stream_disabled_passes_chunks_byte_identical():
    raw = json.dumps({"type": "message_stop", "amazon-bedrock-guardrailAction": "NONE"}).encode()  # 비활성이면 손대지 않는다

    class _S(_Stub):
        def invoke_model_with_response_stream(self, **kw):
            self.calls.append(("x", kw)); return {"body": iter([{"chunk": {"bytes": raw}}]), "ResponseMetadata": {"RequestId": "r"}}

    adapter = BedrockAdapter(_S(), guardrail=OFF)
    status, gen, headers, rid = await adapter.invoke_stream(_bytes(BODY), "model-x")
    assert [c async for c in gen] == [raw]


# ─── 5. CountTokens 는 가드레일을 싣지 않는다 / alias 계정 경로도 동일하게 적용 ───

@pytest.mark.asyncio
async def test_count_tokens_never_carries_guardrail():
    class _C(_Stub):
        def count_tokens(self, **kw):
            self.calls.append(("count_tokens", kw))
            return {"inputTokens": 7}

    stub = _C()
    adapter = BedrockAdapter(stub, guardrail=_cfg(trace="enabled"))
    raw = _bytes(BODY)
    status, n = await adapter.count_tokens(raw, "model-x")
    assert (status, n) == (200, 7)
    name, kw = stub.calls[0]
    assert name == "count_tokens"
    assert not any(k.lower().startswith("guardrail") or k == "trace" for k in kw)
    assert kw["input"]["invokeModel"]["body"] is raw  # 태그/guardrailConfig 가 섞이지 않는다


@pytest.mark.asyncio
async def test_account_path_also_gets_guardrail():
    from types import SimpleNamespace

    acct_stub = _Stub()

    class _Provider:
        async def get_account_client(self, account, region):
            return acct_stub

    adapter = BedrockAdapter(
        _Stub(), account_clients=_Provider(), account_region="us-east-1", guardrail=_cfg()
    )
    account = SimpleNamespace(role_arn="arn:aws:iam::123456789012:role/example")
    status, body, headers, usage = await adapter.invoke(_bytes(BODY), "model-x", account=account)
    name, kw = acct_stub.calls[0]
    assert status == 200 and kw["guardrailIdentifier"] == GID and kw["trace"] == "DISABLED"
    assert b"amazon-bedrock-guardrailAction" not in body

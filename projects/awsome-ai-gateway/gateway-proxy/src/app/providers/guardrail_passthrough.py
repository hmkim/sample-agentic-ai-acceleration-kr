# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

"""Bedrock Guardrail passthrough (B1) — gateway-proxy 가 Bedrock-native 호출에 가드레일을 **붙여서** 보낸다.

왜 여기인가: 가드레일은 호출 파라미터(``guardrailIdentifier``/``guardrailVersion``)로만 적용된다 — 계정이나 IAM 쪽에
"항상 켜기" 스위치가 없다(IAM 조건키 ``bedrock:GuardrailIdentifier`` 는 *강제* 만 할 수 있고 *적용* 은 못 한다). 기존
어댑터는 이 파라미터를 전혀 보내지 않았으므로(grep 0건) 가드레일 리소스가 있어도 트래픽에는 적용되지 않았다.

설정은 env(``Settings.guardrail_*``) 6개. ``guardrail_id`` 가 비어 있으면 이 모듈의 모든 함수는 **입력을 그대로 돌려준다**
(바이트 동일, kwargs 없음) — 기존 동작과의 차이가 0 임을 단위 테스트가 못 박는다.

평가 범위(기본 ``latest_user``): 요청 전체가 아니라 **마지막 user 메시지의 text 블록만** 가드레일 태그
(``<amazon-bedrock-guardrails-guardContent_{suffix}>…</…>``)로 감싼다. 코딩 에이전트 요청은 수십~수백 KB 의 시스템 프롬프트·
tool_result 를 반복 전송하므로 전문 평가는 요청당 80~400 텍스트 유닛(≈$0.1~0.4)이 되고, 태그 모드는 1~3 유닛이다.
``tagSuffix`` 는 요청마다 무작위(16 hex) — 고정 접미어는 프롬프트 인젝션으로 태그를 흉내 내 평가 범위를 조작할 수 있다.

출력(모델 응답)은 태그와 무관하게 전문이 평가된다(Bedrock 동작). 스트리밍은 ``streamProcessingMode`` 로 ``sync``(마스킹 보장) /
``async`` 를 고른다. trace 는 기본 비활성 — 개입 건수는 CloudWatch ``AWS/Bedrock/Guardrails`` 지표로 본다(관리형, 코드 0).
"""
from __future__ import annotations

import json
import secrets
from typing import Any

import structlog

logger = structlog.get_logger(__name__)

_TAG_OPEN = "<amazon-bedrock-guardrails-guardContent_{s}>"
_TAG_CLOSE = "</amazon-bedrock-guardrails-guardContent_{s}>"
_TRACE_KEYS = ("amazon-bedrock-trace", "amazon-bedrock-guardrailAction")


class GuardrailConfig:
    """Settings 에서 읽은 가드레일 설정. ``enabled`` 가 False 면 어댑터는 아무것도 바꾸지 않는다."""

    __slots__ = ("id", "version", "mode", "stream_mode", "fail_mode", "trace")

    def __init__(
        self,
        id: str = "",
        version: str = "",
        mode: str = "latest_user",
        stream_mode: str = "sync",
        fail_mode: str = "closed",
        trace: str = "disabled",
    ) -> None:
        self.id = (id or "").strip()
        self.version = (version or "").strip()
        self.mode = mode if mode in ("latest_user", "full") else "latest_user"
        self.stream_mode = stream_mode if stream_mode in ("sync", "async") else "sync"
        self.fail_mode = fail_mode if fail_mode in ("closed", "open") else "closed"
        self.trace = trace if trace in ("disabled", "enabled", "enabled_full") else "disabled"

    @classmethod
    def from_settings(cls, settings: Any) -> "GuardrailConfig":
        return cls(
            id=getattr(settings, "guardrail_id", "") or "",
            version=getattr(settings, "guardrail_version", "") or "",
            mode=getattr(settings, "guardrail_mode", "latest_user") or "latest_user",
            stream_mode=getattr(settings, "guardrail_stream_mode", "sync") or "sync",
            fail_mode=getattr(settings, "guardrail_fail_mode", "closed") or "closed",
            trace=getattr(settings, "guardrail_trace", "disabled") or "disabled",
        )

    @property
    def enabled(self) -> bool:
        return bool(self.id and self.version)

    def invoke_kwargs(self) -> dict[str, str]:
        """InvokeModel / InvokeModelWithResponseStream 추가 파라미터. 비활성이면 ``{}``.

        주의: InvokeModel 계열의 ``trace`` 열거값은 **대문자**(``ENABLED|DISABLED|ENABLED_FULL``)이고
        Converse 계열의 ``guardrailConfig.trace`` 는 **소문자**다(botocore 서비스 모델 기준). 소문자를
        InvokeModel 에 보내면 ValidationException(400) 이 난다.
        """
        if not self.enabled:
            return {}
        return {"guardrailIdentifier": self.id, "guardrailVersion": self.version, "trace": _trace_value(self.trace).upper()}

    def converse_kwargs(self, *, stream: bool) -> dict[str, Any]:
        """Converse / ConverseStream 의 ``guardrailConfig``. 비활성이면 ``{}``."""
        if not self.enabled:
            return {}
        cfg: dict[str, Any] = {"guardrailIdentifier": self.id, "guardrailVersion": self.version, "trace": _trace_value(self.trace)}
        if stream:
            cfg["streamProcessingMode"] = self.stream_mode
        return {"guardrailConfig": cfg}


def _trace_value(trace: str) -> str:
    return {"disabled": "disabled", "enabled": "enabled", "enabled_full": "enabled_full"}.get(trace, "disabled")


def new_suffix() -> str:
    """요청마다 새 tagSuffix(16자 hex; Bedrock 제한 1~20 영숫자)."""
    return secrets.token_hex(8)


def _tag(text: str, suffix: str) -> str:
    return f"{_TAG_OPEN.format(s=suffix)}{text}{_TAG_CLOSE.format(s=suffix)}"


def wrap_latest_user_text(body: bytes, cfg: GuardrailConfig, *, stream: bool, suffix: str | None = None) -> bytes:
    """InvokeModel 바디(Anthropic Messages JSON)에 가드레일 범위 태그 + ``amazon-bedrock-guardrailConfig`` 를 넣는다.

    - 비활성(``cfg.enabled`` False) → ``body`` 그대로(바이트 동일).
    - ``mode == full`` → 태그 없이 ``amazon-bedrock-guardrailConfig`` 만(스트림이면 ``streamProcessingMode``). 전문 평가.
    - ``mode == latest_user`` → 마지막 ``role == user`` 메시지의 문자열 content 또는 ``type == text`` 블록만 태그. ``tool_result``·
      ``image``·``document`` 블록·system·assistant 메시지는 건드리지 않는다. 태그할 텍스트가 하나도 없으면(예: tool_result 만 있는
      턴) 태그 없이 guardrailConfig 만 보낸다 — 그 턴은 입력 평가가 0 유닛, 출력은 여전히 평가된다.
    - JSON 이 아니거나 ``messages`` 가 없는 바디(Titan 등 다른 스키마)는 그대로 둔다(가드레일은 kwargs 로만 적용).
    """
    if not cfg.enabled:
        return body
    try:
        doc = json.loads(body)
    except Exception:
        return body
    if not isinstance(doc, dict):
        return body

    gcfg: dict[str, Any] = {}
    if cfg.mode == "latest_user":
        s = suffix or new_suffix()
        if _tag_latest_user_message(doc.get("messages"), s):
            gcfg["tagSuffix"] = s
    if stream:
        gcfg["streamProcessingMode"] = cfg.stream_mode
    if gcfg:
        doc["amazon-bedrock-guardrailConfig"] = gcfg
    return json.dumps(doc, ensure_ascii=False).encode()


def _tag_latest_user_message(messages: Any, suffix: str) -> bool:
    """마지막 user 메시지의 텍스트를 태그. 태그한 블록이 있으면 True."""
    if not isinstance(messages, list):
        return False
    for m in reversed(messages):
        if not isinstance(m, dict) or m.get("role") != "user":
            continue
        content = m.get("content")
        if isinstance(content, str):
            if content.strip():
                m["content"] = _tag(content, suffix)
                return True
            return False
        if isinstance(content, list):
            tagged = False
            for block in content:
                if isinstance(block, dict) and block.get("type") == "text" and isinstance(block.get("text"), str) and block["text"].strip():
                    block["text"] = _tag(block["text"], suffix)
                    tagged = True
            return tagged
        return False
    return False


def wrap_latest_user_guard_content(parsed_req: dict, cfg: GuardrailConfig) -> dict:
    """Converse 요청(dict)의 마지막 user 메시지 text 블록을 ``{"guardContent": {"text": {"text": …}}}`` 로 바꾼다(``latest_user`` 모드).

    Converse 는 태그 대신 guardContent 블록으로 범위를 지정한다(Bedrock 문서). ``full`` 모드·비활성이면 입력 그대로.
    """
    if not cfg.enabled or cfg.mode != "latest_user":
        return parsed_req
    messages = parsed_req.get("messages")
    if not isinstance(messages, list):
        return parsed_req
    for m in reversed(messages):
        if not isinstance(m, dict) or m.get("role") != "user":
            continue
        content = m.get("content")
        if isinstance(content, list):
            new_blocks = []
            for block in content:
                if isinstance(block, dict) and isinstance(block.get("text"), str) and set(block.keys()) == {"text"} and block["text"].strip():
                    new_blocks.append({"guardContent": {"text": {"text": block["text"]}}})
                else:
                    new_blocks.append(block)
            m["content"] = new_blocks
        break
    return parsed_req


def has_guardrail_keys(parsed_response: Any) -> bool:
    """응답(dict)에 가드레일 키(``amazon-bedrock-guardrailAction`` / ``amazon-bedrock-trace``)가 있는가."""
    return isinstance(parsed_response, dict) and any(k in parsed_response for k in _TRACE_KEYS)


def scrub_trace(parsed_response: dict, *, request_id: str | None = None) -> dict:
    """비스트림 응답에서 가드레일 키를 제거하고 요약(정책별 건수·유형만, ``match`` 원문 없음)을 로그로 남긴다.

    ``amazon-bedrock-guardrailAction`` 은 trace 설정과 무관하게 가드레일이 적용된 모든 응답에 붙는다(실측 2026-10-15:
    trace=disabled 에서도 ``"amazon-bedrock-guardrailAction": "NONE"`` 이 클라이언트 응답에 그대로 노출). 따라서
    가드레일이 켜져 있으면 trace 값과 무관하게 항상 호출한다. 키가 없으면 입력 그대로. 원문 PII 를 담는 ``match`` 는
    절대 로그하지 않는다.
    """
    if not isinstance(parsed_response, dict) or not any(k in parsed_response for k in _TRACE_KEYS):
        return parsed_response
    action = parsed_response.pop("amazon-bedrock-guardrailAction", None)
    trace = parsed_response.pop("amazon-bedrock-trace", None)
    logger.info("guardrail.assessment", request_id=request_id, action=action, **summarize_trace(trace))
    return parsed_response


def scrub_stream_chunk(chunk: bytes, *, request_id: str | None = None) -> bytes:
    """스트림 청크(InvokeModelWithResponseStream 의 ``chunk.bytes``)에서 가드레일 키를 제거한다.

    가드레일 적용 시 마지막 ``message_stop`` 청크에 ``amazon-bedrock-guardrailAction``(+ trace ON 이면
    ``amazon-bedrock-trace``)이 ``amazon-bedrock-invocationMetrics`` 와 함께 실려 온다. invocationMetrics 는 과금 집계
    (services/streaming.py)가 쓰므로 남기고 가드레일 키만 뺀다. JSON 이 아니거나 키가 없으면 바이트 그대로 반환.
    """
    if not chunk or b"amazon-bedrock-guardrailAction" not in chunk and b"amazon-bedrock-trace" not in chunk:
        return chunk
    try:
        data = json.loads(chunk)
    except (ValueError, TypeError):
        return chunk
    if not isinstance(data, dict) or not any(k in data for k in _TRACE_KEYS):
        return chunk
    return json.dumps(scrub_trace(data, request_id=request_id), ensure_ascii=False).encode()


def summarize_trace(trace: Any) -> dict[str, Any]:
    """trace → {policy: {type: count}} 요약. PII 원문(``match``)·텍스트는 포함하지 않는다."""
    out: dict[str, Any] = {}
    try:
        guardrail = (trace or {}).get("guardrail", {})
        for side in ("inputAssessment", "outputAssessments"):
            assessments = guardrail.get(side, {})
            items = assessments.values() if isinstance(assessments, dict) else assessments
            for assessment_group in items:
                for assessment in assessment_group if isinstance(assessment_group, list) else [assessment_group]:
                    if not isinstance(assessment, dict):
                        continue
                    pii = assessment.get("sensitiveInformationPolicy", {})
                    counts: dict[str, int] = {}
                    for e in pii.get("piiEntities", []) or []:
                        counts[str(e.get("type"))] = counts.get(str(e.get("type")), 0) + 1
                    for r in pii.get("regexes", []) or []:
                        counts[str(r.get("name"))] = counts.get(str(r.get("name")), 0) + 1
                    if counts:
                        out[f"{side}.sensitiveInformation"] = counts
    except Exception:  # 요약 실패가 요청을 깨면 안 된다
        return {"trace_summary_error": True}
    return out


def is_guardrail_error(error_message: str) -> bool:
    """fail_mode == open 재시도 대상인지: 메시지에 guardrail 이 언급된 ClientError 만(모델/권한 오류는 그대로 반환)."""
    return "guardrail" in (error_message or "").lower()

"""Provider failover: quota/outage on one model must never surface to the user."""

import json

import httpx
import pytest
import pytest_asyncio

from app.providers import gemini as gemini_mod
from app.providers import openai as openai_mod
from app.providers.base import ModelProvider, ProviderUnavailable, classify_status
from app.services import agent as agent_mod
from app.services import failover
from app.services.action_bus import bus


# ------------------------------------------------------------------ fakes


class Fake(ModelProvider):
    """Scripted provider. `steps` items: list of str / call dicts, or an Exception to raise."""

    supports_tools = True

    def __init__(self, name, steps=(), chat_text="hi", chat_fail=None):
        self.name = name
        self.steps = list(steps)
        self.calls = 0
        self.systems: list[str] = []
        self.chat_text = chat_text
        self.chat_fail = chat_fail
        self.chat_calls = 0

    def configured(self):
        return True

    async def stream_chat(self, messages):
        self.chat_calls += 1
        if self.chat_fail:
            raise self.chat_fail
        yield self.chat_text

    async def stream_turn(self, system, messages, tools, scratch):
        self.calls += 1
        self.systems.append(system)
        step = self.steps.pop(0)
        if isinstance(step, Exception):
            raise step
        for item in step:
            yield ("text", item) if isinstance(item, str) else ("call", item)
        yield "raw", step

    def record_round(self, scratch, raw, calls, results):
        scratch.append({"calls": calls})


QUOTA = ProviderUnavailable("gemini", "quota or rate limit reached", 3600)


def call(name, **args):
    return {"name": name, "args": args, "id": None}


@pytest_asyncio.fixture
async def session(tmp_path, monkeypatch):
    from sqlalchemy.ext.asyncio import AsyncSession, async_sessionmaker

    from app.core.config import get_settings
    from app.db.session import get_engine, init_db, reset_engine

    monkeypatch.setenv("DATABASE_URL", f"sqlite+aiosqlite:///{tmp_path}/f.db")
    get_settings.cache_clear()
    reset_engine()
    await init_db()
    maker = async_sessionmaker(get_engine(), class_=AsyncSession, expire_on_commit=False)
    async with maker() as s:
        yield s


async def run(chain, monkeypatch, session, text="hi", phone=None):
    monkeypatch.setattr(agent_mod, "build_chain", lambda name=None: chain)
    events = []
    async for ev, data in agent_mod.run_turn([], text, session=session, device_id="d"):
        events.append((ev, json.loads(data)))
        if ev == "action.proposed" and phone and events[-1][1].get("await_result"):
            a = events[-1][1]
            ok, res = phone(a)
            bus.resolve(a["action_id"], "d", ok, res)
    return events


def texts(events):
    return "".join(d["delta"] for e, d in events if e == "message.delta")


def completed(events):
    return [d for e, d in events if e == "message.completed"][-1]["provider"]


# ------------------------------------------------------------------ classification


def test_classify_quota_variants():
    daily = classify_status(
        "gemini", 429, '{"error":{"message":"Quota exceeded for metric ... PerDay ..."}}'
    )
    assert daily.cooldown == 3600
    per_min = classify_status(
        "gemini", 429, '{"details":[{"retryDelay":"34s"}], "status":"RESOURCE_EXHAUSTED"}'
    )
    assert 34 <= per_min.cooldown <= 40
    assert classify_status("openai", 429, "", "20").cooldown == 22
    assert classify_status("openai", 429, '{"error":{"code":"insufficient_quota"}}').cooldown == 3600
    assert classify_status("openai", 401).cooldown == 900
    assert classify_status("gemini", 503).cooldown == 30
    # reasons are user-safe/short and never echo the response body
    assert "quota" in daily.reason and "PerDay" not in daily.reason


# ------------------------------------------------------------------ chain + breaker


@pytest.mark.asyncio
async def test_quota_on_primary_is_invisible_and_secondary_answers(session, monkeypatch):
    a = Fake("gemini", [QUOTA])
    b = Fake("openai", [["Sure, here you go."]])
    events = await run([a, b], monkeypatch, session)
    assert texts(events) == "Sure, here you go."
    assert not [e for e, _ in events if e == "error"]
    assert completed(events) == "openai"
    assert failover.is_down("gemini") and not failover.is_down("openai")


def test_benched_provider_is_skipped_then_comes_back(monkeypatch):
    monkeypatch.setenv("GEMINI_API_KEY", "g" * 20)
    monkeypatch.setenv("OPENAI_API_KEY", "o" * 20)
    monkeypatch.setenv("MODEL_PROVIDER", "gemini")
    monkeypatch.setenv("MODEL_FALLBACK_PROVIDER", "openai")
    from app.core.config import get_settings

    get_settings.cache_clear()
    clock = {"t": 1000.0}
    monkeypatch.setattr(failover, "_now", lambda: clock["t"])

    names = [p.name for p in failover.build_chain()]
    assert names[0] == "gemini"
    sib = "gemini:gemini-3.1-flash-lite"  # fastest sibling goes first
    # sibling Gemini models (separate quotas) are tried before switching vendor
    assert names.index(sib) < names.index("openai")

    failover.mark_down("gemini", 600, "quota")
    names = [p.name for p in failover.build_chain()]
    assert names[0] == sib and "gemini" not in names  # skipped instantly, no retry
    clock["t"] += 601
    assert [p.name for p in failover.build_chain()][0] == "gemini"  # recovered on its own


def test_each_gemini_model_has_its_own_cooldown(monkeypatch):
    monkeypatch.setenv("GEMINI_API_KEY", "g" * 20)
    from app.core.config import get_settings

    get_settings.cache_clear()
    main = failover._make("gemini")
    sib = failover._make("gemini:gemini-3.1-flash-lite")
    assert main.name != sib.name and main.model != sib.model
    failover.mark_down(main.name, 300, "daily quota")
    assert failover.is_down("gemini") and not failover.is_down("gemini:gemini-3.1-flash-lite")


def test_explicit_mock_never_calls_cloud(monkeypatch):
    monkeypatch.setenv("MODEL_PROVIDER", "mock")
    monkeypatch.setenv("GEMINI_API_KEY", "g" * 20)
    from app.core.config import get_settings

    get_settings.cache_clear()
    assert [p.name for p in failover.build_chain()] == ["mock"]


def test_model_chain_setting_orders_providers(monkeypatch):
    monkeypatch.setenv("MODEL_PROVIDER", "openai")
    monkeypatch.setenv("MODEL_FALLBACK_PROVIDER", "")
    monkeypatch.setenv("MODEL_CHAIN", "ollama,gemini")
    from app.core.config import get_settings

    get_settings.cache_clear()
    names = failover.candidate_names()
    assert names[:3] == ["openai", "ollama", "gemini"]
    # then Gemini's sibling models, then the remaining vendors fast-first
    assert [n for n in names[3:] if not n.startswith("gemini:")] == ["groq", "cloudflare"]


@pytest.mark.asyncio
async def test_second_turn_does_not_retry_a_benched_provider(session, monkeypatch):
    a = Fake("gemini", [QUOTA])
    b = Fake("openai", [["one"], ["two"]])
    await run([a, b], monkeypatch, session)
    # turn 2: build_chain (real one) would now exclude gemini; emulate that
    events = await run([b], monkeypatch, session)
    assert texts(events) == "two" and a.calls == 1


# ------------------------------------------------------------------ mid-task failover


@pytest.mark.asyncio
async def test_provider_dies_mid_task_next_one_continues_from_progress(session, monkeypatch):
    a = Fake("gemini", [
        [call("find_contact", query="Ravi")],        # step 1 works
        QUOTA,                                       # step 2: quota hit
    ])
    b = Fake("openai", [
        [call("call_phone", phone="+91 98765 43210")],
        ["Calling Ravi now."],
    ])

    def phone(act):
        if act["type"] == "find_contact":
            return True, '[{"name":"Ravi Kumar","phones":["+91 98765 43210"]}]'
        return True, "calling"

    events = await run([a, b], monkeypatch, session, text="call ravi", phone=phone)
    types = [d["type"] for e, d in events if e == "action.proposed"]
    assert types == ["find_contact", "call_phone"]  # no repeated lookup
    assert "Calling Ravi now." in texts(events)
    assert not [e for e, _ in events if e == "error"]
    # the new provider was told what had already happened
    assert "PROGRESS SO FAR" in b.systems[0] and "Ravi Kumar" in b.systems[0]
    assert completed(events) == "openai"


@pytest.mark.asyncio
async def test_failure_after_partial_text_tells_next_provider_not_to_repeat(session, monkeypatch):
    class Dies(Fake):
        async def stream_turn(self, system, messages, tools, scratch):
            yield "text", "Let me check that for "
            raise QUOTA

    b = Fake("openai", [["you right away."]])
    await run([Dies("gemini"), b], monkeypatch, session)
    assert "Let me check that for" in b.systems[0]


@pytest.mark.asyncio
async def test_empty_first_answer_triggers_failover(session, monkeypatch):
    a = Fake("gemini", [[]])  # silent/blocked response
    b = Fake("openai", [["Hello!"]])
    events = await run([a, b], monkeypatch, session)
    assert texts(events) == "Hello!" and failover.is_down("gemini")


@pytest.mark.asyncio
async def test_unexpected_exceptions_also_fail_over(session, monkeypatch):
    a = Fake("gemini", [httpx.ConnectError("boom")])
    b = Fake("openai", [["still here"]])
    events = await run([a, b], monkeypatch, session)
    assert texts(events) == "still here"


# ------------------------------------------------------------------ everything down


@pytest.mark.asyncio
async def test_all_down_basic_command_still_works_offline(session, monkeypatch):
    chain = [Fake("gemini", [QUOTA]), Fake("openai", [QUOTA])]
    events = await run(chain, monkeypatch, session, text="open youtube")
    acts = [d for e, d in events if e == "action.proposed"]
    assert acts and acts[0]["type"] == "open_app"
    out = texts(events)
    assert "offline" in out.lower()
    assert not [e for e, _ in events if e == "error"]
    for bad in ("quota", "429", "gemini", "openai", "billing"):
        assert bad not in out.lower()
    assert completed(events) == "offline"


@pytest.mark.asyncio
async def test_all_down_chat_gets_friendly_message_not_an_error(session, monkeypatch):
    chain = [Fake("gemini", [QUOTA]), Fake("openai", [QUOTA])]
    events = await run(chain, monkeypatch, session, text="what is the capital of france")
    assert "try again" in texts(events).lower()
    assert not [e for e, _ in events if e == "error"]


@pytest.mark.asyncio
async def test_all_down_mid_task_says_so_plainly(session, monkeypatch):
    a = Fake("gemini", [[call("battery_status")], QUOTA])
    b = Fake("openai", [QUOTA])
    events = await run([a, b], monkeypatch, session, phone=lambda act: (True, '{"percent":80}'))
    out = texts(events)
    assert "couldn't finish" in out and "quota" not in out.lower()
    # the already-executed action is NOT re-proposed through the offline planner
    assert len([1 for e, _ in events if e == "action.proposed"]) == 1


@pytest.mark.asyncio
async def test_no_providers_at_all_goes_offline(session, monkeypatch):
    events = await run([], monkeypatch, session, text="search for goa trip")
    acts = [d for e, d in events if e == "action.proposed"]
    assert acts[0]["type"] == "web_search"


@pytest.mark.asyncio
async def test_legacy_chat_fails_over_between_chat_models(session, monkeypatch):
    class Chat(Fake):
        supports_tools = False

    a = Chat("ollama", chat_fail=ProviderUnavailable("ollama", "down", 30))
    b = Chat("openai", chat_text="from openai")
    events = await run([a, b], monkeypatch, session, text="tell me a joke")
    assert texts(events) == "from openai" and failover.is_down("ollama")


# ------------------------------------------------------------------ real providers vs HTTP


def _patch_client(monkeypatch, module, handler):
    real = httpx.AsyncClient
    monkeypatch.setattr(
        module.httpx, "AsyncClient",
        lambda **kw: real(transport=httpx.MockTransport(handler), **kw),
    )


def _sse(*chunks):
    return ("".join(f"data: {json.dumps(c)}\n\n" for c in chunks) + "data: [DONE]\n\n").encode()


@pytest.mark.asyncio
async def test_openai_tool_call_stream_assembled_and_recorded(monkeypatch):
    monkeypatch.setenv("OPENAI_API_KEY", "o" * 20)
    from app.core.config import get_settings

    get_settings.cache_clear()
    seen = {}

    def handler(request):
        seen["body"] = json.loads(request.content)
        return httpx.Response(200, content=_sse(
            {"choices": [{"delta": {"content": "On it. "}}]},
            {"choices": [{"delta": {"tool_calls": [
                {"index": 0, "id": "call_1", "function": {"name": "find_con", "arguments": ""}}]}}]},
            {"choices": [{"delta": {"tool_calls": [
                {"index": 0, "function": {"name": "tact", "arguments": '{"query":'}}]}}]},
            {"choices": [{"delta": {"tool_calls": [
                {"index": 0, "function": {"arguments": '"Ravi"}'}}]}}]},
        ))

    _patch_client(monkeypatch, openai_mod, handler)
    p = openai_mod.OpenAIProvider()
    scratch: list = []
    decls = [{"name": "find_contact", "description": "d"}]
    out = [x async for x in p.stream_turn("sys", [{"role": "user", "content": "call ravi"}], decls, scratch)]
    assert ("text", "On it. ") in out
    calls = [v for k, v in out if k == "call"]
    assert calls == [{"name": "find_contact", "args": {"query": "Ravi"}, "id": "call_1"}]
    raw = [v for k, v in out if k == "raw"][0]
    # tool declared with a valid (empty) parameter schema
    assert seen["body"]["tools"][0]["function"]["parameters"] == {"type": "object", "properties": {}}

    p.record_round(scratch, raw, calls, ['{"ok":true}'])
    assert scratch[0]["role"] == "assistant" and scratch[0]["tool_calls"][0]["id"] == "call_1"
    assert json.loads(scratch[0]["tool_calls"][0]["function"]["arguments"]) == {"query": "Ravi"}
    assert scratch[1] == {"role": "tool", "tool_call_id": "call_1", "content": '{"ok":true}'}


@pytest.mark.asyncio
async def test_openai_quota_response_becomes_provider_unavailable(monkeypatch):
    monkeypatch.setenv("OPENAI_API_KEY", "o" * 20)
    from app.core.config import get_settings

    get_settings.cache_clear()
    _patch_client(monkeypatch, openai_mod, lambda r: httpx.Response(
        429, json={"error": {"code": "insufficient_quota", "message": "You exceeded your current quota"}}
    ))
    p = openai_mod.OpenAIProvider()
    with pytest.raises(ProviderUnavailable) as ei:
        [x async for x in p.stream_turn("s", [{"role": "user", "content": "x"}], [], [])]
    assert ei.value.cooldown == 3600 and "quota" in ei.value.reason


@pytest.mark.asyncio
async def test_gemini_free_tier_429_is_classified_with_retry_delay(monkeypatch):
    monkeypatch.setenv("GEMINI_API_KEY", "g" * 20)
    from app.core.config import get_settings

    get_settings.cache_clear()
    _patch_client(monkeypatch, gemini_mod, lambda r: httpx.Response(429, json={
        "error": {"code": 429, "status": "RESOURCE_EXHAUSTED",
                  "message": "You exceeded your current quota",
                  "details": [{"retryDelay": "25s"}]}}))
    p = gemini_mod.GeminiProvider()
    with pytest.raises(ProviderUnavailable) as ei:
        [x async for x in p.stream_turn("s", [{"role": "user", "content": "x"}], [], [])]
    assert 25 <= ei.value.cooldown <= 30
    with pytest.raises(ProviderUnavailable):
        [x async for x in p.stream_chat([{"role": "user", "content": "x"}])]
    with pytest.raises(ProviderUnavailable):
        await p.transcribe(b"abc", "audio/wav")


# ------------------------------------------------------------------ speech


@pytest.mark.asyncio
async def test_stt_falls_back_to_openai_then_to_plain_error(monkeypatch):
    from app.services import speech

    monkeypatch.setenv("GEMINI_API_KEY", "g" * 20)
    monkeypatch.setenv("OPENAI_API_KEY", "o" * 20)
    monkeypatch.setenv("MODEL_PROVIDER", "gemini")
    from app.core.config import get_settings

    get_settings.cache_clear()

    async def gem_fail(self, audio, mime):
        raise QUOTA

    async def oai_ok(self, audio, mime):
        return "open youtube"

    monkeypatch.setattr(gemini_mod.GeminiProvider, "transcribe", gem_fail)
    monkeypatch.setattr(openai_mod.OpenAIProvider, "transcribe", oai_ok)
    assert await speech.transcribe_audio(b"1234", "audio/wav") == "open youtube"
    assert failover.is_down("gemini")

    async def oai_fail(self, audio, mime):
        raise ProviderUnavailable("openai", "quota or rate limit reached", 60)

    monkeypatch.setattr(openai_mod.OpenAIProvider, "transcribe", oai_fail)
    failover.reset()
    with pytest.raises(speech.SpeechUnavailable) as ei:
        await speech.transcribe_audio(b"1234", "audio/wav")
    msg = str(ei.value).lower()
    assert "try again" in msg and "quota" not in msg and "gemini" not in msg


def test_groq_and_cloudflare_are_tried_before_openai(monkeypatch):
    monkeypatch.setenv("MODEL_PROVIDER", "gemini")
    monkeypatch.setenv("MODEL_FALLBACK_PROVIDER", "")
    monkeypatch.setenv("MODEL_CHAIN", "")
    from app.core.config import get_settings

    get_settings.cache_clear()
    names = failover.candidate_names()
    assert names.index("groq") < names.index("cloudflare") < names.index("openai")
    assert names.index("openai") < names.index("ollama")


def test_cloudflare_needs_account_id_and_token(monkeypatch):
    from app.core.config import get_settings
    from app.providers.cloudflare import CloudflareProvider

    monkeypatch.setenv("CLOUDFLARE_API_TOKEN", "t" * 30)
    monkeypatch.setenv("CLOUDFLARE_ACCOUNT_ID", "")
    get_settings.cache_clear()
    assert not CloudflareProvider().configured()
    monkeypatch.setenv("CLOUDFLARE_ACCOUNT_ID", "a" * 32)
    get_settings.cache_clear()
    p = CloudflareProvider()
    assert p.configured()
    assert p._chat_url() == (
        "https://api.cloudflare.com/client/v4/accounts/" + "a" * 32 + "/ai/v1/chat/completions"
    )
    assert p._stt() is None


def test_groq_uses_its_own_key_and_endpoint(monkeypatch):
    from app.core.config import get_settings
    from app.providers.groq import GroqProvider

    monkeypatch.setenv("GROQ_API_KEY", "")
    get_settings.cache_clear()
    assert not GroqProvider().configured()
    monkeypatch.setenv("GROQ_API_KEY", "gsk_" + "x" * 30)
    get_settings.cache_clear()
    g = GroqProvider()
    assert g.configured() and g.name == "groq"
    assert "api.groq.com" in g._chat_url() and g._stt()[1] == "whisper-large-v3-turbo"
    assert g._headers()["Authorization"].startswith("Bearer gsk_")


def test_gemini_thinking_level_is_low_by_default_and_can_be_disabled(monkeypatch):
    from app.core.config import get_settings
    from app.providers.gemini import _gen_config

    monkeypatch.delenv("GEMINI_THINKING_LEVEL", raising=False)
    get_settings.cache_clear()
    assert _gen_config() == {"thinkingConfig": {"thinkingLevel": "low"}}
    monkeypatch.setenv("GEMINI_THINKING_LEVEL", "")
    get_settings.cache_clear()
    assert _gen_config() is None

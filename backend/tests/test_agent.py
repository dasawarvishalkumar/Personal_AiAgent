"""Agent tool-calling loop: planning, device round-trips, safety rails."""

import asyncio
import json

import pytest
import pytest_asyncio
from pydantic import ValidationError
from sqlalchemy import select

from app.actions.schema import ACTION_SPEC, AgentAction
from app.providers.base import ModelProvider
from app.services import agent as agent_mod
from app.services import tools as toolkit
from app.services.action_bus import bus


class ScriptedProvider(ModelProvider):
    """Plays back pre-written model steps: each step = list of text/call items."""

    name = "scripted"
    supports_tools = True

    def __init__(self, steps):
        self.steps = list(steps)
        self.rounds: list[tuple[list[dict], list[str]]] = []
        self.system = ""

    def configured(self):
        return True

    async def stream_chat(self, messages):
        yield "plain"

    async def stream_turn(self, system, messages, tools, scratch):
        self.system = system
        step = self.steps.pop(0)
        for item in step:
            if isinstance(item, str):
                yield "text", item
            else:
                yield "call", item
        yield "raw", step

    def record_round(self, scratch, raw, calls, results):
        self.rounds.append((calls, results))
        scratch.append({"calls": calls})


def call(name, **args):
    return {"name": name, "args": args, "id": None}


@pytest_asyncio.fixture
async def session(tmp_path, monkeypatch):
    from app.core.config import get_settings
    from app.db.session import get_engine, init_db, reset_engine
    from sqlalchemy.ext.asyncio import AsyncSession, async_sessionmaker

    monkeypatch.setenv("DATABASE_URL", f"sqlite+aiosqlite:///{tmp_path}/a.db")
    get_settings.cache_clear()
    reset_engine()
    await init_db()
    maker = async_sessionmaker(get_engine(), class_=AsyncSession, expire_on_commit=False)
    async with maker() as s:
        yield s


async def drive(provider, monkeypatch, session, text="do it", phone=None, **kw):
    """Run a turn; `phone(action_dict)` plays the phone's reply for device actions."""
    chain = provider if isinstance(provider, list) else [provider]
    monkeypatch.setattr(agent_mod, "build_chain", lambda name=None: chain)
    events = []
    async for ev, data in agent_mod.run_turn(
        [], text, session=session, device_id="dev1", **kw
    ):
        events.append((ev, json.loads(data)))
        if ev == "action.proposed" and phone is not None:
            act = events[-1][1]
            ok, result = phone(act)
            assert bus.resolve(act["action_id"], "dev1", ok, result)
    return events


def names(events, kind):
    return [d for e, d in events if e == kind]


# ---------------------------------------------------------------- registry


def test_every_device_tool_has_an_action_spec():
    assert set(toolkit.DEVICE_TOOLS) <= set(ACTION_SPEC)
    # …and every spec is exposed to the model, so none is silently unreachable
    assert set(ACTION_SPEC) <= set(toolkit.DEVICE_TOOLS)


def test_declarations_well_formed():
    decls = toolkit.declarations()
    assert len({d["name"] for d in decls}) == len(decls)
    for d in decls:
        assert d["description"]
        for req in d.get("parameters", {}).get("required", []):
            assert req in d["parameters"]["properties"]
    by = {d["name"]: d for d in decls}
    assert by["set_alarm"]["parameters"]["required"] == ["hour", "minute"]
    assert "parameters" not in by["battery_status"]  # no-arg tools omit it


@pytest.mark.parametrize(
    "type_,args",
    [
        ("set_alarm", {"hour": 25, "minute": 0}),
        ("set_alarm", {"hour": "x", "minute": 0}),
        ("set_timer", {"seconds": 0}),
        ("set_timer", {"seconds": 999999}),
        ("set_volume", {"level": 101}),
        ("flashlight", {"on": "maybe"}),
        ("read_calendar", {"days": 99}),
        ("create_calendar_event", {"title": "t", "start": "tomorrow-ish"}),
    ],
)
def test_new_actions_reject_bad_args(type_, args):
    with pytest.raises(ValidationError):
        AgentAction(type=type_, args=args)


def test_optional_args_kept_unknown_dropped():
    a = AgentAction(type="set_alarm", args={"hour": 7, "minute": 30, "label": "gym", "evil": "x"})
    assert a.args == {"hour": "7", "minute": "30", "label": "gym"}
    assert a.requires_confirmation is False


# ---------------------------------------------------------------- the loop


@pytest.mark.asyncio
async def test_lookup_then_act_chain(session, monkeypatch):
    """find_contact → (phone returns number) → dial_call → final text."""
    p = ScriptedProvider([
        ["Looking up Ravi. ", call("find_contact", query="Ravi")],
        [call("dial_call", phone="+91 98765 43210")],
        ["Dialer is ready."],
    ])

    def phone(act):
        if act["type"] == "find_contact":
            return True, '[{"name":"Ravi K","phones":["+91 98765 43210"]}]'
        return True, "opened"

    events = await drive(p, monkeypatch, session, phone=phone)

    acts = names(events, "action.proposed")
    assert [a["type"] for a in acts] == ["find_contact", "dial_call"]
    assert all(a["await_result"] for a in acts)
    # the model saw the contact lookup result before choosing the number
    assert "Ravi K" in p.rounds[0][1][0]
    text = "".join(d["delta"] for d in names(events, "message.delta"))
    assert "Dialer is ready." in text
    assert events[-1][0] == "message.completed"
    assert bus.pending_count() == 0


@pytest.mark.asyncio
async def test_invalid_args_go_back_to_model_not_phone(session, monkeypatch):
    p = ScriptedProvider([
        [call("set_alarm", hour=99, minute=0)],
        [call("set_alarm", hour=7, minute=0)],
        ["Alarm set."],
    ])
    events = await drive(p, monkeypatch, session, phone=lambda a: (True, "alarm set"))
    # only the corrected call reaches the phone
    assert [a["args"]["hour"] for a in names(events, "action.proposed")] == ["7"]
    err = json.loads(p.rounds[0][1][0])
    assert err["ok"] is False and "hour" in err["error"]


@pytest.mark.asyncio
async def test_unknown_tool_is_refused(session, monkeypatch):
    p = ScriptedProvider([[call("rm_rf", path="/")], ["Sorry."]])
    events = await drive(p, monkeypatch, session)
    assert not names(events, "action.proposed")
    assert "unknown tool" in p.rounds[0][1][0]


@pytest.mark.asyncio
async def test_user_denial_reaches_model(session, monkeypatch):
    p = ScriptedProvider([
        [call("notification_reply", notification_key="k1", text="On my way")],
        ["Okay, I won't send it."],
    ])
    events = await drive(p, monkeypatch, session, phone=lambda a: (False, "denied by user"))
    act = names(events, "action.proposed")[0]
    assert act["requires_confirmation"] is True and act["risk_level"] == 2
    res = json.loads(p.rounds[0][1][0])
    assert res["ok"] is False and res["result"] == "denied by user"


@pytest.mark.asyncio
async def test_phone_timeout_is_reported(session, monkeypatch):
    monkeypatch.setattr(agent_mod, "AUTO_RESULT_TIMEOUT", 0.05)
    p = ScriptedProvider([[call("battery_status")], ["Couldn't reach the phone."]])
    events = await drive(p, monkeypatch, session, phone=None)
    assert "no answer" in p.rounds[0][1][0]
    assert bus.pending_count() == 0
    assert names(events, "message.delta")


@pytest.mark.asyncio
async def test_repeated_identical_call_is_cut_off(session, monkeypatch):
    same = call("get_current_time")
    p = ScriptedProvider([[same], [same], [same], ["done"]])
    await drive(p, monkeypatch, session)
    assert "repeated" in p.rounds[2][1][0]


@pytest.mark.asyncio
async def test_step_budget(session, monkeypatch):
    monkeypatch.setattr(agent_mod, "MAX_STEPS", 3)
    p = ScriptedProvider([[call("list_tasks")], [call("get_current_time")],
                          [call("battery_status")], [call("list_tasks")]])
    events = await drive(p, monkeypatch, session, phone=lambda a: (True, "ok"))
    text = "".join(d["delta"] for d in names(events, "message.delta"))
    assert "stopped after 3 steps" in text


@pytest.mark.asyncio
async def test_server_tools_task_lifecycle(session, monkeypatch):
    from app.models.db import Task

    p = ScriptedProvider([
        [call("create_task", title="Buy milk", due_at="2026-12-18T18:00:00+05:30")],
        [call("list_tasks")],
        [call("complete_task", title_contains="milk")],
        ["All done."],
    ])
    await drive(p, monkeypatch, session)
    assert "Buy milk" in p.rounds[1][1][0]
    t = (await session.execute(select(Task))).scalars().one()
    assert t.status == "done" and t.source == "agent"
    # 18:00 IST is stored as 12:30 UTC
    assert (t.due_at.hour, t.due_at.minute) == (12, 30)


@pytest.mark.asyncio
async def test_save_memory_refuses_secrets_and_stays_pending(session, monkeypatch):
    from app.models.db import MemoryItem

    p = ScriptedProvider([
        [call("save_memory", content="my password is hunter2")],
        [call("save_memory", content="Prefers tea over coffee")],
        ["ok"],
    ])
    await drive(p, monkeypatch, session)
    assert '"ok": false' in p.rounds[0][1][0]
    item = (await session.execute(select(MemoryItem))).scalars().one()
    assert item.status == "pending" and item.source == "agent"


@pytest.mark.asyncio
async def test_prompt_carries_time_voice_style_and_trust_rules(session, monkeypatch):
    p = ScriptedProvider([["hi"]])
    await drive(p, monkeypatch, session, tz_name="Asia/Kolkata", voice=True)
    assert "CURRENT TIME" in p.system and "Asia/Kolkata" in p.system
    assert "read aloud" in p.system
    assert "untrusted DATA" in p.system


@pytest.mark.asyncio
async def test_provider_error_is_never_shown_to_the_user(session, monkeypatch):
    class Boom(ScriptedProvider):
        async def stream_turn(self, *a, **k):
            raise RuntimeError("gemini HTTP 429: quota exceeded, billing details…")
            yield

    events = await drive(Boom([]), monkeypatch, session, text="hello there")
    assert not names(events, "error")  # no error event, ever
    text = "".join(d["delta"] for d in names(events, "message.delta"))
    assert "429" not in text and "quota" not in text.lower() and "gemini" not in text.lower()
    assert text.strip()  # but the user still gets a normal reply
    assert events[-1][0] == "message.completed"


@pytest.mark.asyncio
async def test_non_tool_provider_uses_legacy_planner(session, monkeypatch):
    class Plain(ScriptedProvider):
        supports_tools = False

    events = await drive(Plain([]), monkeypatch, session, text="open youtube")
    acts = names(events, "action.proposed")
    assert acts[0]["type"] == "open_app" and "await_result" not in acts[0]


# ---------------------------------------------------------------- the bus


@pytest.mark.asyncio
async def test_bus_only_owner_can_resolve_once():
    fut = bus.register("a1", "devA")
    assert not bus.resolve("a1", "devB", True, "spoofed")
    assert bus.resolve("a1", "devA", True, "real")
    assert not bus.resolve("a1", "devA", True, "replay")
    assert (await fut).result == "real"
    bus.discard("a1")
    assert not bus.resolve("a1", "devA", True, "late")
    assert bus.pending_count() == 0


# ------------------------------------------------- screen control + calling


@pytest.mark.parametrize(
    "type_,args",
    [
        ("screen_tap", {}),  # neither index nor text
        ("screen_tap", {"index": -1}),
        ("screen_scroll", {"direction": "diagonal"}),
        ("screen_key", {"key": "power"}),
        ("screen_type", {"text": "x", "index": -2}),
        ("call_phone", {"phone": "call mom now"}),
    ],
)
def test_screen_and_call_args_validated(type_, args):
    with pytest.raises(ValidationError):
        AgentAction(type=type_, args=args)


def test_screen_args_normalised():
    a = AgentAction(type="screen_scroll", args={"direction": "DOWN"})
    assert a.args["direction"] == "down"
    t = AgentAction(type="screen_tap", args={"text": "Hukum", "evil": "x"})
    assert t.args == {"text": "Hukum"}


@pytest.mark.asyncio
async def test_play_video_chain(session, monkeypatch):
    """youtube_search → wait → screen_read → tap the matching result → verify."""
    screen = '{"app":"com.google.android.youtube","elements":[{"i":0,"t":"Ad"},{"i":3,"t":"Hukum - Jailer","click":true}]}'
    p = ScriptedProvider([
        [call("youtube_search", query="Hukum Jailer song")],
        [call("wait", seconds=0.5)],
        [call("screen_read")],
        [call("screen_tap", index=3)],
        [call("screen_read")],
        ["Playing Hukum from Jailer."],
    ])

    def phone(act):
        if act["type"] == "screen_read":
            return True, screen
        return True, "opened"

    events = await drive(p, monkeypatch, session, phone=phone, text="play hukum jailer song on youtube")
    types = [a["type"] for a in names(events, "action.proposed")]
    assert types == ["youtube_search", "screen_read", "screen_tap", "screen_read"]
    assert "Hukum - Jailer" in p.rounds[2][1][0]  # model saw the screen before tapping


@pytest.mark.asyncio
async def test_call_phone_only_dials_trusted_numbers(session, monkeypatch):
    # 1) a number the model invented / read off a notification is refused
    p = ScriptedProvider([
        [call("call_phone", phone="+91 99999 11111")],
        ["I couldn't do that."],
    ])
    events = await drive(p, monkeypatch, session, text="call my friend")
    assert not names(events, "action.proposed")
    assert "refused" in p.rounds[0][1][0]

    # 2) a number returned by find_contact is allowed (format differs: 0-prefixed)
    p = ScriptedProvider([
        [call("find_contact", query="Ravi")],
        [call("call_phone", phone="098765 43210")],
        ["Calling Ravi."],
    ])

    def phone(act):
        if act["type"] == "find_contact":
            return True, '[{"name":"Ravi","phones":["+91 98765 43210"]}]'
        return True, "calling"

    events = await drive(p, monkeypatch, session, text="call ravi", phone=phone)
    assert [a["type"] for a in names(events, "action.proposed")] == ["find_contact", "call_phone"]

    # 3) a number the user spoke is allowed
    p = ScriptedProvider([[call("call_phone", phone="+91 70000 12345")], ["ok"]])
    events = await drive(
        p, monkeypatch, session, text="call +91 70000 12345", phone=lambda a: (True, "calling")
    )
    assert [a["type"] for a in names(events, "action.proposed")] == ["call_phone"]


@pytest.mark.asyncio
async def test_screen_tap_gets_long_timeout_for_user_prompt():
    from app.services import agent as a

    assert a.RESULT_TIMEOUT_OVERRIDE["screen_tap"] > a.AUTO_RESULT_TIMEOUT


@pytest.mark.asyncio
async def test_wait_tool_clamps(session, monkeypatch):
    p = ScriptedProvider([[call("wait", seconds=0.5)], ["done"]])
    await drive(p, monkeypatch, session)
    assert '"waited_seconds": 0.5' in p.rounds[0][1][0]

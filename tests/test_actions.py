import pytest
from pydantic import ValidationError

from app.actions.schema import AgentAction, RiskTier
from app.services.planner import plan_actions


def test_rejects_unknown_action_type():
    with pytest.raises(ValidationError):
        AgentAction(type="delete_all_files", args={})


def test_missing_args_rejected():
    with pytest.raises(ValidationError):
        AgentAction(type="compose_email", args={"to": "a@b.com"})


def test_unknown_args_stripped_and_defaults_applied():
    a = AgentAction(
        type="web_search", args={"query": "cats", "evil": "rm -rf /"}
    )
    assert "evil" not in a.args
    assert a.risk_level == RiskTier.READ_ONLY


def test_actions_have_id_and_expiry():
    a = AgentAction(type="web_search", args={"query": "x"})
    assert a.action_id and not a.is_expired()
    b = AgentAction(type="web_search", args={"query": "x"}, expires_at=1.0)
    assert b.is_expired()


def test_open_url_rejects_non_http_schemes():
    for bad in ["javascript:alert(1)", "file:///etc/passwd", "tel:123"]:
        with pytest.raises(ValidationError):
            AgentAction(type="open_url", args={"url": bad})
    ok = AgentAction(type="open_url", args={"url": "https://a.b/c"})
    assert ok.args["url"] == "https://a.b/c"


def test_dial_call_rejects_bad_numbers():
    with pytest.raises(ValidationError):
        AgentAction(type="dial_call", args={"phone": "call mom <script>"})
    assert AgentAction(
        type="dial_call", args={"phone": "+91 98765 43210"}
    ).args["phone"] == "+91 98765 43210"


def test_compose_email_validates_recipient():
    with pytest.raises(ValidationError):
        AgentAction(
            type="compose_email",
            args={"to": "not-an-email", "subject": "s", "body": "b"},
        )


def test_actions_that_send_directly_require_confirmation():
    for type_, args in [
        ("notification_reply", {"notification_key": "k", "text": "hi"}),
        ("reject_call_sms", {"message": "busy"}),
    ]:
        a = AgentAction(type=type_, args=args)
        assert a.requires_confirmation is True
        assert a.risk_level == RiskTier.EXTERNAL_COMMS


def test_drafts_are_tier2_but_only_prefill():
    """Drafting opens a composer; the Send itself is gated on the phone."""
    a = AgentAction(
        type="compose_email",
        args={"to": "a@b.com", "subject": "s", "body": "b"},
    )
    assert a.risk_level == RiskTier.EXTERNAL_COMMS
    assert a.requires_confirmation is False


@pytest.mark.parametrize(
    "text,atype",
    [
        ("search for flights to goa", "web_search"),
        ("google best laptops 2026", "web_search"),
        ("play despacito", "youtube_search"),
        ("play lofi beats on youtube", "youtube_search"),
        ("call +91 98765 43210", "dial_call"),
        ("reject the call saying I'm busy", "reject_call_sms"),
        ("whatsapp +919876543210 say hello", "open_whatsapp_chat"),
        ("open instagram", "open_app"),
        ("open youtube", "open_app"),
        ("open chrome", "open_app"),
        ("open maps", "open_app"),
        ("launch spotify", "open_app"),
        ("open https://example.com", "open_url"),
        ("remind me to call mom", "create_reminder"),
    ],
)
def test_planner_intents(text, atype):
    actions = plan_actions(text)
    assert actions, f"no action for: {text}"
    assert actions[0].type == atype


def test_planner_email_full():
    actions = plan_actions(
        "send mail to boss@corp.com subject leave request body I need Friday off"
    )
    assert actions[0].type == "compose_email"
    assert actions[0].args["to"] == "boss@corp.com"
    assert "leave request" in actions[0].args["subject"]


def test_open_app_uses_known_package():
    a = plan_actions("open youtube")[0]
    assert a.args["package"] == "com.google.android.youtube"
    a = plan_actions("open whatsapp")[0]
    assert a.args["package"] == "com.whatsapp"


def test_plain_question_no_action():
    assert plan_actions("what is the capital of france") == []


@pytest.mark.parametrize(
    "text",
    ["call Ravi", "call mom", "dial my boss", "send mail to not-an-email subject x",
     "open app ???", "whatsapp hello", "play", "search"],
)
def test_planner_never_raises_on_odd_input(text):
    """Offline fallback path: a name instead of a number must be 'no action', not a crash."""
    assert isinstance(plan_actions(text), list)


def test_open_app_by_name_and_find_app_are_valid_tools():
    from app.services.tools import declarations

    a = AgentAction(type="open_app_by_name", args={"name": "Swiggy", "junk": 1})
    assert a.args == {"name": "Swiggy"} and a.risk_level == int(RiskTier.READ_ONLY)
    assert AgentAction(type="find_app", args={"query": "bank"}).args == {"query": "bank"}
    with pytest.raises(ValidationError):
        AgentAction(type="open_app_by_name", args={})
    names = {d["name"] for d in declarations()}
    assert {"open_app_by_name", "find_app"} <= names


def test_camera_and_instagram_dm_actions():
    a = AgentAction(type="open_camera", args={"front": "true", "x": 1})
    assert a.args == {"front": "true"}
    assert AgentAction(type="open_camera", args={}).args == {}
    d = AgentAction(type="open_instagram_dm", args={"username": " @some.user_1 "})
    assert d.args["username"] == "some.user_1"
    for bad in ("a b", "x/y", "", "@" + "a" * 40):
        with pytest.raises(ValidationError):
            AgentAction(type="open_instagram_dm", args={"username": bad})


def test_find_apps_for_and_camera_mode_and_fresh():
    from app.services.tools import declarations

    assert AgentAction(type="find_apps_for", args={"category": "food", "x": 1}).args == {"category": "food"}
    with pytest.raises(ValidationError):
        AgentAction(type="find_apps_for", args={})
    assert AgentAction(type="open_camera", args={"mode": "video", "front": "false"}).args == {
        "mode": "video", "front": "false"}
    assert AgentAction(type="open_app_by_name", args={"name": "Swiggy", "fresh": "true"}).args == {
        "name": "Swiggy", "fresh": "true"}
    assert "find_apps_for" in {d["name"] for d in declarations()}

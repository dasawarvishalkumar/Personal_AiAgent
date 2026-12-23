import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient

from app.main import app


@pytest_asyncio.fixture
async def client(tmp_path, monkeypatch):
    from app.core.config import get_settings
    from app.db.session import init_db, reset_engine

    monkeypatch.setenv("DATABASE_URL", f"sqlite+aiosqlite:///{tmp_path}/t.db")
    monkeypatch.setenv("MODEL_PROVIDER", "mock")
    monkeypatch.setenv("GEMINI_API_KEY", "")
    monkeypatch.setenv("OPENAI_API_KEY", "")
    monkeypatch.setenv("LAN_AUTO_PAIR", "false")
    get_settings.cache_clear()
    reset_engine()
    await init_db()
    async with AsyncClient(
        transport=ASGITransport(app=app), base_url="http://t"
    ) as c:
        yield c


async def _pair(client: AsyncClient) -> str:
    """Mint a code (loopback) and exchange it for a device token."""
    code = (await client.post("/api/v1/auth/pairing-code")).json()["code"]
    res = await client.post(
        "/api/v1/auth/pair", json={"code": code, "device_name": "test-phone"}
    )
    assert res.status_code == 200, res.text
    return res.json()["device_token"]


@pytest_asyncio.fixture
async def authed(client):
    token = await _pair(client)
    client.headers["Authorization"] = f"Bearer {token}"
    return client


@pytest.mark.asyncio
async def test_health(client):
    r = await client.get("/health")
    assert r.status_code == 200 and r.json()["status"] == "ok"


@pytest.mark.asyncio
async def test_providers_listed(authed):
    r = await authed.get("/api/v1/providers")
    names = {p["name"] for p in r.json()}
    assert {"gemini", "openai", "ollama", "mock"} <= names


@pytest.mark.asyncio
async def test_chat_streams_and_persists(authed):
    conv = (await authed.post("/api/v1/conversations")).json()
    r = await authed.post(
        f"/api/v1/conversations/{conv['id']}/messages",
        json={"content": "hello vyuan"},
    )
    assert r.status_code == 200
    assert "event: message.delta" in r.text
    assert "event: message.completed" in r.text

    msgs = (
        await authed.get(f"/api/v1/conversations/{conv['id']}/messages")
    ).json()
    assert [m["role"] for m in msgs] == ["user", "assistant"]


@pytest.mark.asyncio
async def test_search_command_emits_action(authed):
    conv = (await authed.post("/api/v1/conversations")).json()
    r = await authed.post(
        f"/api/v1/conversations/{conv['id']}/messages",
        json={"content": "search for best biryani near me"},
    )
    assert "event: action.proposed" in r.text
    assert "web_search" in r.text


@pytest.mark.asyncio
async def test_stt_endpoint(authed):
    r = await authed.post(
        "/api/v1/stt",
        files={"file": ("voice.wav", b"RIFFfakeaudio", "audio/wav")},
    )
    assert r.status_code == 200
    assert "mock transcript" in r.json()["text"]


@pytest.mark.asyncio
async def test_stt_rejects_empty(authed):
    r = await authed.post(
        "/api/v1/stt",
        files={"file": ("v.wav", b"", "audio/wav")},
    )
    assert r.status_code == 400


@pytest.mark.asyncio
async def test_missing_conversation_404(authed):
    r = await authed.post(
        "/api/v1/conversations/nope/messages", json={"content": "hi"}
    )
    assert r.status_code == 404


@pytest.mark.asyncio
async def test_action_result_endpoint(authed, client):
    from app.services.action_bus import bus

    # unauthenticated callers can't touch it
    anon = AsyncClient(transport=ASGITransport(app=app), base_url="http://t")
    r = await anon.post("/api/v1/actions/x/result", json={"ok": True, "result": "hi"})
    assert r.status_code == 401
    await anon.aclose()

    # unknown action id
    r = await authed.post("/api/v1/actions/nope/result", json={"ok": True, "result": ""})
    assert r.status_code == 404

    # an action owned by a different device can't be resolved by this one
    bus.register("other-dev-action", "some-other-device")
    r = await authed.post("/api/v1/actions/other-dev-action/result", json={"ok": True, "result": "x"})
    assert r.status_code == 404
    bus.discard("other-dev-action")

    # happy path resolves once; replay is refused
    fut = bus.register("mine", None)
    r = await authed.post("/api/v1/actions/mine/result", json={"ok": True, "result": "opened"})
    assert r.status_code == 200
    assert (await fut).result == "opened"
    r = await authed.post("/api/v1/actions/mine/result", json={"ok": True, "result": "again"})
    assert r.status_code == 404
    bus.discard("mine")


@pytest.mark.asyncio
async def test_lan_pair_disabled_by_default(client):
    r = await client.post("/api/v1/auth/pair-lan", json={"device_name": "p"})
    assert r.status_code == 403
    assert (await client.get("/health")).json()["lan_pair"] is False


@pytest.mark.asyncio
async def test_lan_pair_when_enabled(client, monkeypatch):
    from app.core import config

    monkeypatch.setenv("LAN_AUTO_PAIR", "true")
    config.get_settings.cache_clear()
    try:
        r = await client.post("/api/v1/auth/pair-lan", json={"device_name": "p"})
        assert r.status_code == 200
        token = r.json()["device_token"]
        ok = await client.get(
            "/api/v1/conversations", headers={"Authorization": f"Bearer {token}"}
        )
        assert ok.status_code in (200, 405)
    finally:
        monkeypatch.setenv("LAN_AUTO_PAIR", "false")
        config.get_settings.cache_clear()


def test_clean_transcript_drops_noise():
    from app.services.speech import clean_transcript

    assert clean_transcript("[background noise]") == ""
    assert clean_transcript("(music) hmm") == ""
    assert clean_transcript("Thank you.") == ""
    assert clean_transcript("  send a message to  Raj ") == "send a message to Raj"
    assert clean_transcript("okay") == "okay"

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
    get_settings.cache_clear()
    reset_engine()
    await init_db()
    async with AsyncClient(
        transport=ASGITransport(app=app), base_url="http://t"
    ) as c:
        yield c


async def _authed(client: AsyncClient) -> dict:
    code = (await client.post("/api/v1/auth/pairing-code")).json()["code"]
    t = (
        await client.post("/api/v1/auth/pair", json={"code": code})
    ).json()["device_token"]
    return {"Authorization": f"Bearer {t}"}


@pytest.mark.asyncio
async def test_memory_proposal_via_chat(client):
    h = await _authed(client)
    conv = (await client.post("/api/v1/conversations", headers=h)).json()
    r = await client.post(
        f"/api/v1/conversations/{conv['id']}/messages",
        headers=h,
        json={"content": "remember that my favorite color is teal"},
    )
    assert "event: memory.proposed" in r.text

    pending = (
        await client.get("/api/v1/memories?status=pending", headers=h)
    ).json()
    assert len(pending) == 1
    assert "teal" in pending[0]["content"]

    # approve it
    r = await client.patch(
        f"/api/v1/memories/{pending[0]['id']}",
        headers=h,
        json={"status": "approved"},
    )
    assert r.status_code == 200 and r.json()["status"] == "approved"


@pytest.mark.asyncio
async def test_sensitive_memory_rejected(client):
    h = await _authed(client)
    conv = (await client.post("/api/v1/conversations", headers=h)).json()
    for text in [
        "remember that my password is hunter2",
        "remember my card number 4111111111111111",
        "remember my api key is sk-abc123",
    ]:
        r = await client.post(
            f"/api/v1/conversations/{conv['id']}/messages",
            headers=h,
            json={"content": text},
        )
        assert "memory.rejected" in r.text, text

    all_mem = (await client.get("/api/v1/memories", headers=h)).json()
    assert all_mem == []


@pytest.mark.asyncio
async def test_forget_deletes_memory(client):
    h = await _authed(client)
    # manual add (approved immediately)
    m = (
        await client.post(
            "/api/v1/memories", headers=h,
            json={"content": "my cat is named Luna"},
        )
    ).json()
    conv = (await client.post("/api/v1/conversations", headers=h)).json()
    r = await client.post(
        f"/api/v1/conversations/{conv['id']}/messages",
        headers=h,
        json={"content": "forget my cat is named Luna"},
    )
    assert '"count": 1' in r.text
    assert (
        await client.get(f"/api/v1/memories", headers=h)
    ).json() == []


@pytest.mark.asyncio
async def test_manual_crud_and_export(client):
    h = await _authed(client)
    m = (
        await client.post(
            "/api/v1/memories", headers=h,
            json={"content": "works night shifts", "kind": "fact"},
        )
    ).json()
    assert m["status"] == "approved"

    r = await client.patch(
        f"/api/v1/memories/{m['id']}", headers=h,
        json={"content": "works day shifts"},
    )
    assert r.json()["content"] == "works day shifts"

    exp = (
        await client.post("/api/v1/memories/export", headers=h)
    ).json()
    assert len(exp["memories"]) == 1

    r = await client.delete(f"/api/v1/memories/{m['id']}", headers=h)
    assert r.status_code == 200
    assert (await client.get("/api/v1/memories", headers=h)).json() == []


@pytest.mark.asyncio
async def test_cannot_inject_sensitive_via_api(client):
    h = await _authed(client)
    r = await client.post(
        "/api/v1/memories", headers=h,
        json={"content": "my password is hunter2"},
    )
    assert r.status_code == 422


@pytest.mark.asyncio
async def test_memories_require_auth(client):
    assert (await client.get("/api/v1/memories")).status_code == 401

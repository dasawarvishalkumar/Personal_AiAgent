import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient

from app.main import app


@pytest_asyncio.fixture
async def client(tmp_path, monkeypatch):
    from app.core.config import get_settings
    from app.db.session import init_db, reset_engine

    monkeypatch.setenv("DATABASE_URL", f"sqlite+aiosqlite:///{tmp_path}/t.db")
    monkeypatch.setenv("GEMINI_API_KEY", "")
    monkeypatch.setenv("OPENAI_API_KEY", "")
    monkeypatch.setenv("MODEL_PROVIDER", "mock")
    get_settings.cache_clear()
    reset_engine()
    await init_db()
    async with AsyncClient(
        transport=ASGITransport(app=app), base_url="http://t"
    ) as c:
        yield c


async def _authed(client):
    code = (await client.post("/api/v1/auth/pairing-code")).json()["code"]
    t = (
        await client.post("/api/v1/auth/pair", json={"code": code})
    ).json()["device_token"]
    return {"Authorization": f"Bearer {t}"}


@pytest.mark.asyncio
async def test_task_crud(client):
    h = await _authed(client)
    t = (
        await client.post(
            "/api/v1/tasks", headers=h,
            json={"title": "call mom", "due_at": "2026-12-20T18:00:00+00:00"},
        )
    ).json()
    assert t["status"] == "open" and t["due_at"].startswith("2026-12-20")

    listed = (await client.get("/api/v1/tasks?status=open", headers=h)).json()
    assert len(listed) == 1

    done = (
        await client.patch(
            f"/api/v1/tasks/{t['id']}", headers=h, json={"status": "done"}
        )
    ).json()
    assert done["status"] == "done"
    assert (
        await client.get("/api/v1/tasks?status=open", headers=h)
    ).json() == []

    r = await client.delete(f"/api/v1/tasks/{t['id']}", headers=h)
    assert r.status_code == 200


@pytest.mark.asyncio
async def test_bad_due_at_rejected(client):
    h = await _authed(client)
    r = await client.post(
        "/api/v1/tasks", headers=h, json={"title": "x", "due_at": "not-a-date"}
    )
    assert r.status_code == 400


@pytest.mark.asyncio
async def test_tasks_require_auth(client):
    assert (await client.get("/api/v1/tasks")).status_code == 401


@pytest.mark.asyncio
async def test_reminder_intent_parses_due(client):
    h = await _authed(client)
    conv = (await client.post("/api/v1/conversations", headers=h)).json()
    r = await client.post(
        f"/api/v1/conversations/{conv['id']}/messages",
        headers=h,
        json={"content": "remind me to pay rent tomorrow at 6pm"},
    )
    assert "create_reminder" in r.text
    assert '"due_at"' in r.text and "pay rent" in r.text

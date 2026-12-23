import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient

from app.main import app
from app.security.ratelimit import pair_lockout, rate_limiter


@pytest_asyncio.fixture
async def client(tmp_path, monkeypatch):
    from app.core.config import get_settings
    from app.db.session import init_db, reset_engine

    monkeypatch.setenv("DATABASE_URL", f"sqlite+aiosqlite:///{tmp_path}/t.db")
    monkeypatch.setenv("GEMINI_API_KEY", "")
    monkeypatch.setenv("OPENAI_API_KEY", "")
    get_settings.cache_clear()
    reset_engine()
    await init_db()
    # reset limiter/lockout state between tests
    rate_limiter._hits.clear()
    pair_lockout._fails.clear()
    async with AsyncClient(
        transport=ASGITransport(app=app), base_url="http://t"
    ) as c:
        yield c


async def _pair(client: AsyncClient) -> str:
    code = (await client.post("/api/v1/auth/pairing-code")).json()["code"]
    r = await client.post("/api/v1/auth/pair", json={"code": code})
    return r.json()["device_token"]


@pytest.mark.asyncio
async def test_pair_endpoint_rate_limited(client):
    for _ in range(10):
        await client.post("/api/v1/auth/pair", json={"code": "999999"})
    r = await client.post("/api/v1/auth/pair", json={"code": "999999"})
    assert r.status_code == 429
    assert "retry_after" in r.json()


@pytest.mark.asyncio
async def test_pair_lockout_after_failures(client):
    # MAX_FAILS=5 failed attempts triggers a timed lockout
    for _ in range(5):
        await client.post("/api/v1/auth/pair", json={"code": "111111"})
    r = await client.post("/api/v1/auth/pair", json={"code": "111111"})
    assert r.status_code == 429
    assert "retry" in r.json()["detail"]


@pytest.mark.asyncio
async def test_oversized_body_rejected(client):
    r = await client.post(
        "/api/v1/auth/pair",
        content=b"x" * (13 * 1024 * 1024),
        headers={"content-type": "application/json"},
    )
    assert r.status_code == 413


@pytest.mark.asyncio
async def test_security_headers_present(client):
    r = await client.get("/health")
    assert r.headers["X-Content-Type-Options"] == "nosniff"
    assert r.headers["Cache-Control"] == "no-store"
    assert r.headers["X-Frame-Options"] == "DENY"


@pytest.mark.asyncio
async def test_audit_trail_records_auth_events(client):
    token = await _pair(client)
    h = {"Authorization": f"Bearer {token}"}
    r = await client.get("/api/v1/auth/audit", headers=h)
    assert r.status_code == 200
    types = {e["event_type"] for e in r.json()}
    assert "device_paired" in types
    assert "pairing_code_minted" in types

    await client.post("/api/v1/auth/revoke", headers=h)
    r = await client.get(
        "/api/v1/auth/audit",
        headers=h,  # revoked token -> 401; audit is protected
    )
    assert r.status_code == 401


@pytest.mark.asyncio
async def test_audit_records_failed_pair(client):
    await client.post("/api/v1/auth/pair", json={"code": "000000"})
    token = await _pair(client)
    r = await client.get(
        "/api/v1/auth/audit", headers={"Authorization": f"Bearer {token}"}
    )
    types = [e["event_type"] for e in r.json()]
    assert "pair_failed" in types


@pytest.mark.asyncio
async def test_action_proposals_audited(client):
    token = await _pair(client)
    h = {"Authorization": f"Bearer {token}"}
    conv = (
        await client.post("/api/v1/conversations", headers=h)
    ).json()
    await client.post(
        f"/api/v1/conversations/{conv['id']}/messages",
        headers=h,
        json={"content": "search for something"},
    )
    r = await client.get("/api/v1/auth/audit", headers=h)
    proposed = [
        e for e in r.json() if e["event_type"] == "action_proposed"
    ]
    assert proposed and "web_search" in proposed[0]["detail"]


def test_http_client_logs_cannot_leak_api_keys():
    """httpx INFO logs print the URL (Gemini key is in the query string)."""
    import logging

    import app.main  # noqa: F401  (configures logging on import)

    assert logging.getLogger("httpx").getEffectiveLevel() >= logging.WARNING

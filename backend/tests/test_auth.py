import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient

from app.main import app


@pytest_asyncio.fixture
async def client(tmp_path, monkeypatch):
    from app.core.config import get_settings
    from app.db.session import init_db, reset_engine

    monkeypatch.setenv("DATABASE_URL", f"sqlite+aiosqlite:///{tmp_path}/t.db")
    get_settings.cache_clear()
    reset_engine()
    await init_db()
    async with AsyncClient(
        transport=ASGITransport(app=app), base_url="http://t"
    ) as c:
        yield c


async def _mint_and_pair(client: AsyncClient) -> str:
    code = (await client.post("/api/v1/auth/pairing-code")).json()["code"]
    r = await client.post(
        "/api/v1/auth/pair", json={"code": code, "device_name": "phone"}
    )
    return r.json()["device_token"]


@pytest.mark.asyncio
async def test_unauthenticated_requests_rejected(client):
    for method, path in [
        ("GET", "/api/v1/providers"),
        ("GET", "/api/v1/conversations"),
        ("POST", "/api/v1/conversations"),
    ]:
        r = await client.request(method, path)
        assert r.status_code == 401, f"{method} {path} should require auth"


@pytest.mark.asyncio
async def test_pairing_code_is_single_use(client):
    code = (await client.post("/api/v1/auth/pairing-code")).json()["code"]
    r1 = await client.post("/api/v1/auth/pair", json={"code": code})
    r2 = await client.post("/api/v1/auth/pair", json={"code": code})
    assert r1.status_code == 200
    assert r2.status_code == 401


@pytest.mark.asyncio
async def test_wrong_code_rejected(client):
    r = await client.post("/api/v1/auth/pair", json={"code": "000000"})
    assert r.status_code == 401


@pytest.mark.asyncio
async def test_paired_device_can_call_api(client):
    token = await _mint_and_pair(client)
    r = await client.get(
        "/api/v1/conversations", headers={"Authorization": f"Bearer {token}"}
    )
    assert r.status_code == 200


@pytest.mark.asyncio
async def test_revoked_device_loses_access(client):
    token = await _mint_and_pair(client)
    h = {"Authorization": f"Bearer {token}"}
    assert (await client.post("/api/v1/auth/revoke", headers=h)).status_code == 200
    r = await client.get("/api/v1/conversations", headers=h)
    assert r.status_code == 401


@pytest.mark.asyncio
async def test_refresh_rotates_token(client):
    token = await _mint_and_pair(client)
    h = {"Authorization": f"Bearer {token}"}
    new = (await client.post("/api/v1/auth/refresh", headers=h)).json()
    assert new["device_token"] != token
    # old token now dead, new token works
    assert (
        await client.get("/api/v1/conversations", headers=h)
    ).status_code == 401
    assert (
        await client.get(
            "/api/v1/conversations",
            headers={"Authorization": f"Bearer {new['device_token']}"},
        )
    ).status_code == 200


@pytest.mark.asyncio
async def test_devices_listed(client):
    token = await _mint_and_pair(client)
    r = await client.get(
        "/api/v1/auth/devices", headers={"Authorization": f"Bearer {token}"}
    )
    assert r.status_code == 200
    assert r.json()[0]["name"] == "phone"
    assert r.json()[0]["revoked"] is False


ADMIN = "a-long-random-admin-key-123456"


@pytest.mark.asyncio
async def test_admin_pairing_disabled_without_key(client):
    r = await client.post(
        "/api/v1/auth/admin-pairing-code", headers={"X-Admin-Key": ADMIN}
    )
    assert r.status_code == 403


@pytest.mark.asyncio
async def test_admin_pairing_mints_working_code(client, monkeypatch):
    from app.core.config import get_settings

    monkeypatch.setattr(get_settings(), "admin_key", ADMIN)
    r = await client.post(
        "/api/v1/auth/admin-pairing-code", headers={"X-Admin-Key": ADMIN}
    )
    assert r.status_code == 200
    paired = await client.post(
        "/api/v1/auth/pair", json={"code": r.json()["code"], "device_name": "phone"}
    )
    assert paired.status_code == 200


@pytest.mark.asyncio
async def test_admin_pairing_wrong_key_rejected_and_locks(client, monkeypatch):
    from app.api.auth import ADMIN_LOCK_ID
    from app.core.config import get_settings
    from app.security.ratelimit import pair_lockout

    monkeypatch.setattr(get_settings(), "admin_key", ADMIN)
    try:
        for _ in range(5):
            r = await client.post(
                "/api/v1/auth/admin-pairing-code", headers={"X-Admin-Key": "wrong"}
            )
            assert r.status_code == 401
        r = await client.post(
            "/api/v1/auth/admin-pairing-code", headers={"X-Admin-Key": ADMIN}
        )
        assert r.status_code == 429
    finally:
        pair_lockout.reset(ADMIN_LOCK_ID)

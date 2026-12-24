import hmac
import ipaddress
import logging

from fastapi import APIRouter, Depends, Header, HTTPException, Request
from pydantic import BaseModel, Field
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.config import get_settings
from app.db.session import get_session
from app.models.db import AuditEvent, Device
from app.security.ratelimit import pair_lockout
from app.services import auth as auth_svc

log = logging.getLogger("vyuan.auth")

router = APIRouter(prefix="/api/v1/auth")

LOCALHOST = {"127.0.0.1", "::1", "localhost"}
ADMIN_KEY_MIN_LEN = 24
ADMIN_LOCK_ID = "admin-key"


async def require_device(
    request: Request, session: AsyncSession = Depends(get_session)
) -> Device:
    token = request.headers.get("authorization", "").removeprefix("Bearer ").strip()
    device = await auth_svc.authenticate(session, token)
    if device is None:
        raise HTTPException(401, "missing or invalid device token")
    return device


class PairIn(BaseModel):
    code: str = Field(min_length=4, max_length=12)
    device_name: str = Field(default="phone", max_length=120)


@router.post("/pairing-code")
async def pairing_code(
    request: Request, session: AsyncSession = Depends(get_session)
) -> dict:
    """Mint a one-time pairing code. Loopback only — the owner runs this on the Mac."""
    if request.client and request.client.host not in LOCALHOST:
        raise HTTPException(403, "pairing codes can only be minted from this machine")
    code, ttl = await auth_svc.mint_pairing_code(session)
    await auth_svc.audit(session, "pairing_code_minted")
    await session.commit()
    log.info("Pairing code minted (expires in %ss): %s", ttl, code)
    return {"code": code, "expires_in_seconds": ttl}


@router.post("/admin-pairing-code")
async def admin_pairing_code(
    session: AsyncSession = Depends(get_session),
    x_admin_key: str = Header(default=""),
) -> dict:
    """Mint a one-time pairing code on a hosted server, using ADMIN_KEY.

    For deployments where there is no localhost to run /pairing-code from.
    Disabled unless ADMIN_KEY (>= 24 chars) is set. Failed attempts share one
    global lockout, because behind a proxy every caller has the proxy's IP.
    """
    key = get_settings().admin_key
    if len(key) < ADMIN_KEY_MIN_LEN:
        raise HTTPException(403, "admin pairing is disabled")
    if locked := pair_lockout.locked_for(ADMIN_LOCK_ID):
        raise HTTPException(429, f"too many failed attempts — retry in {locked}s")
    if not hmac.compare_digest(x_admin_key.encode(), key.encode()):
        pair_lockout.record_failure(ADMIN_LOCK_ID)
        await auth_svc.audit(session, "admin_pairing_denied")
        await session.commit()
        raise HTTPException(401, "invalid admin key")
    pair_lockout.reset(ADMIN_LOCK_ID)
    code, ttl = await auth_svc.mint_pairing_code(session)
    await auth_svc.audit(session, "pairing_code_minted_admin")
    await session.commit()
    log.info("Pairing code minted via admin key (expires in %ss)", ttl)
    return {"code": code, "expires_in_seconds": ttl}


@router.post("/pair")
async def pair(
    body: PairIn,
    request: Request,
    session: AsyncSession = Depends(get_session),
) -> dict:
    ip = request.client.host if request.client else "unknown"
    if locked := pair_lockout.locked_for(ip):
        raise HTTPException(
            429, f"too many failed attempts — retry in {locked}s"
        )
    result = await auth_svc.pair_device(session, body.code, body.device_name)
    if result is None:
        pair_lockout.record_failure(ip)
        await auth_svc.audit(session, "pair_failed", detail={"ip": ip})
        await session.commit()
        raise HTTPException(401, "invalid or expired pairing code")
    pair_lockout.reset(ip)
    await auth_svc.audit(
        session, "device_paired", device_id=result["device_id"],
        detail={"name": body.device_name},
    )
    await session.commit()
    return result


class PairLanIn(BaseModel):
    device_name: str = Field(default="phone", max_length=120)


@router.post("/pair-lan")
async def pair_lan(
    body: PairLanIn,
    request: Request,
    session: AsyncSession = Depends(get_session),
) -> dict:
    """Code-free pairing for a phone on the owner's own private network.

    Off unless LAN_AUTO_PAIR=true. Only private/loopback client addresses are
    accepted, attempts are rate-limited, and every pairing is audit-logged.
    """
    from app.core.config import get_settings

    if not get_settings().lan_auto_pair:
        raise HTTPException(403, "automatic pairing is disabled — use a pairing code")
    ip = request.client.host if request.client else "unknown"
    try:
        private = ipaddress.ip_address(ip).is_private
    except ValueError:
        private = False
    if not private:
        raise HTTPException(403, "automatic pairing is only available on the local network")
    if locked := pair_lockout.locked_for(ip):
        raise HTTPException(429, f"too many attempts — retry in {locked}s")
    pair_lockout.record_failure(ip)  # counts every call: caps a flood at a few devices
    result = await auth_svc.create_device(session, body.device_name)
    await auth_svc.audit(
        session, "device_paired_lan", device_id=result["device_id"],
        detail={"name": body.device_name, "ip": ip},
    )
    await session.commit()
    log.info("Phone paired over LAN from %s", ip)
    return result


@router.post("/refresh")
async def refresh(
    device: Device = Depends(require_device),
    session: AsyncSession = Depends(get_session),
) -> dict:
    # re-load in this session — require_device used its own
    d = await session.get(Device, device.id)
    assert d is not None
    new_token = await auth_svc.rotate_token(session, d)
    await auth_svc.audit(session, "token_rotated", device_id=d.id)
    await session.commit()
    return {"device_id": d.id, "device_token": new_token}


@router.post("/revoke")
async def revoke(
    device: Device = Depends(require_device),
    session: AsyncSession = Depends(get_session),
) -> dict:
    d = await session.get(Device, device.id)
    assert d is not None
    await auth_svc.revoke(session, d)
    await auth_svc.audit(session, "device_revoked", device_id=d.id)
    await session.commit()
    return {"revoked": d.id}


@router.get("/devices")
async def devices(
    _: Device = Depends(require_device),
    session: AsyncSession = Depends(get_session),
) -> list[dict]:
    res = await session.execute(select(Device).order_by(Device.created_at.desc()))
    return [
        {
            "id": d.id,
            "name": d.name,
            "created_at": d.created_at.isoformat(),
            "last_seen_at": d.last_seen_at.isoformat() if d.last_seen_at else None,
            "expires_at": d.expires_at.isoformat() if d.expires_at else None,
            "revoked": d.revoked_at is not None,
        }
        for d in res.scalars()
    ]


@router.get("/audit")
async def audit_log(
    _: Device = Depends(require_device),
    session: AsyncSession = Depends(get_session),
    limit: int = 100,
) -> list[dict]:
    """Owner-visible security/activity trail — newest first."""
    res = await session.execute(
        select(AuditEvent)
        .order_by(AuditEvent.ts.desc())
        .limit(min(limit, 500))
    )
    return [
        {
            "id": e.id,
            "ts": e.ts.isoformat(),
            "event_type": e.event_type,
            "device_id": e.device_id,
            "detail": e.detail,
        }
        for e in res.scalars()
    ]

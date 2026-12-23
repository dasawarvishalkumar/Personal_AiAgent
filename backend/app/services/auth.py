"""Device pairing + token auth.

Flow: owner mints a one-time 6-digit code from a localhost-only endpoint,
enters it on the phone -> phone receives a revocable device token.
Tokens are stored hashed (sha256); refresh rotates them.
"""

import hashlib
import secrets
from datetime import datetime, timedelta, timezone

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.config import get_settings
from app.models.db import Device, PairingCode


def _hash(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()


def _now() -> datetime:
    return datetime.now(timezone.utc)


TOKEN_TTL_DAYS = 90  # rotate via /api/v1/auth/refresh before expiry


async def audit(
    session: AsyncSession,
    event_type: str,
    device_id: str | None = None,
    detail: dict | None = None,
) -> None:
    import json as _json

    from app.models.db import AuditEvent

    session.add(
        AuditEvent(
            event_type=event_type,
            device_id=device_id,
            detail=_json.dumps(detail or {}),
        )
    )


async def mint_pairing_code(session: AsyncSession) -> tuple[str, int]:
    """Returns (plain_code, ttl_seconds). Only callable from localhost."""
    ttl = get_settings().pairing_code_ttl_seconds
    code = f"{secrets.randbelow(1_000_000):06d}"
    session.add(
        PairingCode(
            code_hash=_hash(code),
            expires_at=_now() + timedelta(seconds=ttl),
        )
    )
    await session.commit()
    return code, ttl


async def pair_device(
    session: AsyncSession, code: str, device_name: str
) -> dict | None:
    """Exchange a one-time code for a device token. None if invalid/expired."""
    res = await session.execute(
        select(PairingCode).where(
            PairingCode.code_hash == _hash(code.strip()),
            PairingCode.used_at.is_(None),
            PairingCode.expires_at > _now(),
        )
    )
    row = res.scalar_one_or_none()
    if row is None:
        return None
    row.used_at = _now()
    return await create_device(session, device_name)


async def create_device(session: AsyncSession, device_name: str) -> dict:
    """Mint a device + token (after the caller has authorised pairing)."""
    token = secrets.token_urlsafe(32)
    device = Device(
        name=device_name[:120] or "phone",
        token_hash=_hash(token),
        expires_at=_now() + timedelta(days=TOKEN_TTL_DAYS),
    )
    session.add(device)
    await session.commit()
    return {"device_id": device.id, "device_token": f"{device.id}.{token}"}


async def authenticate(session: AsyncSession, token: str) -> Device | None:
    if "." not in token:
        return None
    _, secret = token.split(".", 1)
    res = await session.execute(
        select(Device).where(
            Device.token_hash == _hash(secret),
            Device.revoked_at.is_(None),
        )
    )
    device = res.scalar_one_or_none()
    if device is None:
        return None
    exp = device.expires_at
    # SQLite returns naive datetimes — normalize before comparing
    if exp is not None and exp.tzinfo is None:
        exp = exp.replace(tzinfo=timezone.utc)
    if exp is not None and exp <= _now():
        return None  # expired — must re-pair or refresh
    device.last_seen_at = _now()
    await session.commit()
    return device


async def rotate_token(session: AsyncSession, device: Device) -> str:
    """Issue a fresh token; the old one stops working immediately."""
    token = secrets.token_urlsafe(32)
    device.token_hash = _hash(token)
    device.expires_at = _now() + timedelta(days=TOKEN_TTL_DAYS)
    await session.commit()
    return f"{device.id}.{token}"


async def revoke(session: AsyncSession, device: Device) -> None:
    device.revoked_at = _now()
    await session.commit()

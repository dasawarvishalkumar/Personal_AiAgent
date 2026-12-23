"""User-controlled memory.

Candidates are *proposed* (never silently trusted); the user approves,
edits, disables, deletes, or exports them. Sensitive content is refused.
"""

import re

from sqlalchemy import func, select
from sqlalchemy.ext.asyncio import AsyncSession

from app.models.db import MemoryItem

# Never store credentials/secrets — blueprint §9.2
_SENSITIVE = re.compile(
    r"\b(password|passwd|pwd|api[\s_-]?key|secret|token|otp|one[\s-]?time[\s-]?code"
    r"|cvv|card[\s_-]?number|ssn|pin\s*code|private[\s_-]?key|seed[\s_-]?phrase"
    r"|\b\d{13,19}\b"  # card-like digit runs
    r")\b",
    re.I,
)

_REMEMBER = re.compile(
    r"\bremember\b\s*(?:that\s+|this\s*[:,]?\s*|please\s+)?(.+)$", re.I | re.S
)
_FORGET = re.compile(r"\b(?:forget|delete|remove)\b\s+(?:that\s+|the\s+)?(?:memory\s+(?:that|of)\s+)?(.+)$", re.I)
_FACTISH = re.compile(r"\bmy\s+(\w+)\s+(?:is|are)\s+(.+)$", re.I)


def is_sensitive(text: str) -> bool:
    return bool(_SENSITIVE.search(text))


def extract_candidate(text: str) -> str | None:
    """Return a memory worth proposing, or None."""
    t = text.strip()
    if m := _REMEMBER.search(t):
        cand = m.group(1).strip().strip('"').strip()
        return cand or None
    if m := _FACTISH.search(t):
        cand = f"my {m.group(1)} is {m.group(2)}".strip()
        if len(cand) > 4:
            return cand
    return None


def extract_forget(text: str) -> str | None:
    if m := _FORGET.search(text.strip()):
        frag = m.group(1).strip().strip('".').strip()
        return frag or None
    return None


async def propose(session: AsyncSession, content: str, source: str = "chat") -> MemoryItem:
    item = MemoryItem(content=content[:1000], status="pending", source=source)
    session.add(item)
    return item


async def approved_facts(session: AsyncSession, limit: int = 50) -> list[str]:
    res = await session.execute(
        select(MemoryItem.content)
        .where(MemoryItem.status == "approved")
        .order_by(MemoryItem.updated_at.desc())
        .limit(limit)
    )
    return list(res.scalars())


async def find_and_delete(
    session: AsyncSession, fragment: str
) -> int:
    """Delete approved/pending memories containing the fragment. Returns count."""
    res = await session.execute(
        select(MemoryItem).where(
            MemoryItem.status != "disabled",
            func.lower(MemoryItem.content).contains(fragment.lower()),
        )
    )
    items = list(res.scalars())
    for it in items:
        await session.delete(it)
    return len(items)

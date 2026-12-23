import json

from fastapi import APIRouter, Depends, File, HTTPException, UploadFile
from fastapi.responses import StreamingResponse
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession
from sqlalchemy.orm import selectinload

from app.api.auth import require_device
from app.db.session import get_session
from datetime import datetime

from app.models.db import Conversation, MemoryItem, Message, Task
from app.providers.router import list_providers
from app.schemas.api import ActionResultIn, ConversationOut, MessageIn, MessageOut
from app.services import memory as mem
from app.services.agent import run_turn
from app.services.action_bus import bus
from app.services.auth import audit
from app.services.speech import transcribe_audio

router = APIRouter()  # unauthenticated
protected = APIRouter(dependencies=[Depends(require_device)])


@router.get("/health")
async def health() -> dict:
    from app.core.config import get_settings

    return {"status": "ok", "app": "vyuan", "lan_pair": get_settings().lan_auto_pair}


@protected.get("/api/v1/feed")
async def home_feed(lat: float | None = None, lon: float | None = None) -> dict:
    """Weather for the phone's location + live news (AI and top stories)."""
    from app.services.feed import build_feed

    if lat is not None and not -90 <= lat <= 90:
        raise HTTPException(status_code=422, detail="bad latitude")
    if lon is not None and not -180 <= lon <= 180:
        raise HTTPException(status_code=422, detail="bad longitude")
    return await build_feed(lat, lon)


@protected.get("/api/v1/providers")
async def providers() -> list[dict]:
    return list_providers()


@protected.post("/api/v1/conversations", response_model=ConversationOut)
async def create_conversation(
    session: AsyncSession = Depends(get_session),
) -> Conversation:
    conv = Conversation()
    session.add(conv)
    await session.commit()
    return conv


@protected.get("/api/v1/conversations", response_model=list[ConversationOut])
async def list_conversations(
    session: AsyncSession = Depends(get_session),
) -> list[Conversation]:
    res = await session.execute(
        select(Conversation).order_by(Conversation.updated_at.desc())
    )
    return list(res.scalars())


@protected.get(
    "/api/v1/conversations/{cid}/messages", response_model=list[MessageOut]
)
async def get_messages(
    cid: str, session: AsyncSession = Depends(get_session)
) -> list[Message]:
    res = await session.execute(
        select(Conversation)
        .options(selectinload(Conversation.messages))
        .where(Conversation.id == cid)
    )
    conv = res.scalar_one_or_none()
    if conv is None:
        raise HTTPException(404, "conversation not found")
    return conv.messages


@protected.post("/api/v1/stt")
async def stt(
    file: UploadFile = File(...),
    device=Depends(require_device),
    session: AsyncSession = Depends(get_session),
) -> dict:
    audio = await file.read()
    try:
        text = await transcribe_audio(audio, file.content_type or "audio/wav")
    except ValueError as e:
        raise HTTPException(400, str(e))
    except RuntimeError as e:
        raise HTTPException(503, str(e))
    await audit(
        session, "stt_transcribed", device_id=device.id,
        detail={"bytes": len(audio)},
    )
    await session.commit()
    return {"text": text}


# ---------- memories ----------


def _mem_out(m: MemoryItem) -> dict:
    return {
        "id": m.id,
        "content": m.content,
        "kind": m.kind,
        "status": m.status,
        "source": m.source,
        "created_at": m.created_at.isoformat(),
        "updated_at": m.updated_at.isoformat() if m.updated_at else None,
    }


@protected.get("/api/v1/memories")
async def list_memories(
    session: AsyncSession = Depends(get_session),
    status: str = "all",
) -> list[dict]:
    q = select(MemoryItem).order_by(MemoryItem.updated_at.desc())
    if status in ("pending", "approved", "disabled"):
        q = q.where(MemoryItem.status == status)
    res = await session.execute(q)
    return [_mem_out(m) for m in res.scalars()]


@protected.post("/api/v1/memories", status_code=201)
async def create_memory(
    body: dict,
    device=Depends(require_device),
    session: AsyncSession = Depends(get_session),
) -> dict:
    content = str(body.get("content", "")).strip()
    if not content:
        raise HTTPException(400, "content required")
    if mem.is_sensitive(content):
        raise HTTPException(422, "refusing to store sensitive content")
    # manual adds are implicitly approved — the user typed it themselves
    item = MemoryItem(
        content=content[:1000],
        kind=str(body.get("kind", "fact"))[:32],
        status="approved",
        source="manual",
    )
    session.add(item)
    await audit(session, "memory_created", device_id=device.id)
    await session.commit()
    return _mem_out(item)


@protected.patch("/api/v1/memories/{mid}")
async def update_memory(
    mid: str,
    body: dict,
    device=Depends(require_device),
    session: AsyncSession = Depends(get_session),
) -> dict:
    item = await session.get(MemoryItem, mid)
    if item is None:
        raise HTTPException(404, "memory not found")
    if "status" in body:
        if body["status"] not in ("pending", "approved", "disabled"):
            raise HTTPException(400, "bad status")
        item.status = body["status"]
    if "content" in body:
        content = str(body["content"]).strip()
        if mem.is_sensitive(content):
            raise HTTPException(422, "refusing to store sensitive content")
        item.content = content[:1000]
    if "kind" in body:
        item.kind = str(body["kind"])[:32]
    await audit(
        session, "memory_updated", device_id=device.id,
        detail={"status": item.status},
    )
    await session.commit()
    return _mem_out(item)


@protected.delete("/api/v1/memories/{mid}")
async def delete_memory(
    mid: str,
    device=Depends(require_device),
    session: AsyncSession = Depends(get_session),
) -> dict:
    item = await session.get(MemoryItem, mid)
    if item is None:
        raise HTTPException(404, "memory not found")
    await session.delete(item)
    await audit(session, "memory_deleted", device_id=device.id)
    await session.commit()
    return {"deleted": mid}


# ---------- tasks ----------


def _task_out(t: Task) -> dict:
    return {
        "id": t.id,
        "title": t.title,
        "due_at": t.due_at.isoformat() if t.due_at else None,
        "status": t.status,
        "source": t.source,
        "created_at": t.created_at.isoformat(),
    }


@protected.get("/api/v1/tasks")
async def list_tasks(
    session: AsyncSession = Depends(get_session), status: str = "all"
) -> list[dict]:
    q = select(Task).order_by(Task.due_at.is_(None), Task.due_at)
    if status in ("open", "done"):
        q = q.where(Task.status == status)
    res = await session.execute(q)
    return [_task_out(t) for t in res.scalars()]


@protected.post("/api/v1/tasks", status_code=201)
async def create_task(
    body: dict,
    device=Depends(require_device),
    session: AsyncSession = Depends(get_session),
) -> dict:
    title = str(body.get("title", "")).strip()
    if not title:
        raise HTTPException(400, "title required")
    due = None
    if raw := body.get("due_at"):
        try:
            due = datetime.fromisoformat(str(raw).replace("Z", "+00:00"))
        except ValueError:
            raise HTTPException(400, "due_at must be ISO-8601")
    task = Task(title=title[:500], due_at=due, source=str(body.get("source", "manual"))[:32])
    session.add(task)
    await audit(session, "task_created", device_id=device.id)
    await session.commit()
    return _task_out(task)


@protected.patch("/api/v1/tasks/{tid}")
async def update_task(
    tid: str,
    body: dict,
    device=Depends(require_device),
    session: AsyncSession = Depends(get_session),
) -> dict:
    task = await session.get(Task, tid)
    if task is None:
        raise HTTPException(404, "task not found")
    if "status" in body:
        if body["status"] not in ("open", "done"):
            raise HTTPException(400, "bad status")
        task.status = body["status"]
    if "title" in body:
        task.title = str(body["title"]).strip()[:500]
    if "due_at" in body:
        raw = body["due_at"]
        task.due_at = (
            datetime.fromisoformat(str(raw).replace("Z", "+00:00"))
            if raw else None
        )
    await audit(
        session, "task_updated", device_id=device.id,
        detail={"status": task.status},
    )
    await session.commit()
    return _task_out(task)


@protected.delete("/api/v1/tasks/{tid}")
async def delete_task(
    tid: str,
    device=Depends(require_device),
    session: AsyncSession = Depends(get_session),
) -> dict:
    task = await session.get(Task, tid)
    if task is None:
        raise HTTPException(404, "task not found")
    await session.delete(task)
    await audit(session, "task_deleted", device_id=device.id)
    await session.commit()
    return {"deleted": tid}


@protected.post("/api/v1/actions/{action_id}/result")
async def action_result(
    action_id: str,
    body: ActionResultIn,
    device=Depends(require_device),
    session: AsyncSession = Depends(get_session),
) -> dict:
    """The phone reports what happened when it ran (or the user denied) an action."""
    if not bus.resolve(action_id, device.id, body.ok, body.result):
        raise HTTPException(404, "no pending action with that id")
    await audit(
        session, "action_result", device_id=device.id,
        detail={"action_id": action_id, "ok": body.ok},
    )
    await session.commit()
    return {"accepted": True}


@protected.post("/api/v1/memories/export")
async def export_memories(
    session: AsyncSession = Depends(get_session),
) -> dict:
    res = await session.execute(
        select(MemoryItem).order_by(MemoryItem.created_at)
    )
    return {"memories": [_mem_out(m) for m in res.scalars()]}


@protected.post("/api/v1/conversations/{cid}/messages")
async def post_message(
    cid: str,
    body: MessageIn,
    device=Depends(require_device),
    session: AsyncSession = Depends(get_session),
) -> StreamingResponse:
    res = await session.execute(
        select(Conversation)
        .options(selectinload(Conversation.messages))
        .where(Conversation.id == cid)
    )
    conv = res.scalar_one_or_none()
    if conv is None:
        raise HTTPException(404, "conversation not found")

    session.add(Message(conversation_id=cid, role="user", content=body.content))
    await session.commit()

    history = [
        {"role": m.role, "content": m.content}
        for m in conv.messages[-20:]
    ]

    async def stream():
        reply = []
        async for event, data in run_turn(
            history, body.content, body.provider, session=session,
            device_id=device.id, tz_name=body.timezone, voice=body.voice,
        ):
            if event == "message.delta":
                reply.append(json.loads(data)["delta"])
            elif event == "action.proposed":
                act = json.loads(data)
                await audit(
                    session, "action_proposed", device_id=device.id,
                    detail={"type": act["type"], "action_id": act["action_id"],
                            "risk": act["risk_level"]},
                )
                # Release SQLite's write lock before the agent waits on the phone:
                # the phone's result POST needs to write too.
                await session.commit()
            elif event == "memory.proposed":
                await audit(
                    session, "memory_proposed", device_id=device.id,
                    detail={"id": json.loads(data)["id"]},
                )
            yield f"event: {event}\ndata: {data}\n\n"
        session.add(
            Message(conversation_id=cid, role="assistant", content="".join(reply))
        )
        await session.commit()
        await session.close()

    return StreamingResponse(stream(), media_type="text/event-stream")

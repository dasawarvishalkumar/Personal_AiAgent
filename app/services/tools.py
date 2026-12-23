"""Tool registry for the agent loop.

Two kinds of tools:
  * device tools — typed AgentActions the *phone* executes (validated by
    AgentAction; tier>=2 ones need on-device user confirmation).
  * server tools — run here against the DB (tasks, memory, clock).

`declarations()` renders both as function declarations for the model.
The model never executes anything itself: it asks, we validate, then run.
"""

from __future__ import annotations

import json
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Any
from zoneinfo import ZoneInfo

from sqlalchemy import func, select
from sqlalchemy.ext.asyncio import AsyncSession

from app.models.db import Task
from app.services import memory as mem

# (type, description) per parameter
_S = "string"
_I = "integer"
_B = "boolean"

# --- device tools: name -> (description, {param: (type, description)}) -------
DEVICE_TOOLS: dict[str, tuple[str, dict[str, tuple[str, str]]]] = {
    "web_search": (
        "Open a Google search for a query in the browser.",
        {"query": (_S, "Search query")},
    ),
    "youtube_search": (
        "Open YouTube search results (cannot autoplay a specific video).",
        {"query": (_S, "What to search/play on YouTube")},
    ),
    "open_url": (
        "Open an http(s) URL in the browser.",
        {"url": (_S, "Full URL starting with http:// or https://")},
    ),
    "open_app": (
        "Launch an installed app by Android package name, e.g. com.whatsapp, "
        "com.google.android.apps.maps, com.spotify.music, com.android.chrome.",
        {"package": (_S, "Android package name")},
    ),
    "open_camera": (
        "Open the phone's camera app (photo mode). Then use screen_read / screen_tap "
        "to switch cameras and press the shutter.",
        {"front": (_S, "'true' to ask for the front (selfie) camera"),
         "mode": (_S, "'video' to open the camera in video mode (default photo)")},
    ),
    "open_instagram_dm": (
        "Open the Instagram app on a direct-message chat with @username (the exact "
        "handle, no spaces). Nothing is sent: then screen_read, screen_type the "
        "message into the message box and screen_tap Send.",
        {"username": (_S, "Instagram handle, with or without @")},
    ),
    "find_app": (
        "List installed apps whose name matches a query (returns name + package). "
        "Use when unsure which app the user means.",
        {"query": (_S, "App name or part of it, e.g. 'zomato', 'bank', 'photos'")},
    ),
    "find_apps_for": (
        "Find which INSTALLED apps can do a kind of job, when the user did not name an "
        "app (\"order biryani\", \"book a cab\", \"buy shoes\", \"play a song\"). "
        "category: food, grocery, shopping, cab, travel, movies, music, video, payments, "
        "social, maps. Returns the matching installed apps.",
        {"category": (_S, "food | grocery | shopping | cab | travel | movies | music | video | payments | social | maps")},
    ),
    "open_app_by_name": (
        "Open an installed app by the name the user says (fuzzy-matched against "
        "ALL apps on the phone). Prefer this over guessing a package name. After it "
        "opens, continue with screen_read / screen_tap / screen_type to do the task "
        "inside the app.",
        {"name": (_S, "App name as the user said it, e.g. 'Swiggy', 'Google Pay', 'Notes'"),
         "fresh": (_S, "'true' to restart the app on its home screen instead of where it was left")},
    ),
    "compose_email": (
        "Open the mail app with a fully drafted email. The user reviews and taps send.",
        {"to": (_S, "Recipient email"), "subject": (_S, "Subject"), "body": (_S, "Body text")},
    ),
    "open_whatsapp_chat": (
        "Open a WhatsApp chat with a number and a prefilled message. User taps send.",
        {"phone": (_S, "Phone number with country code"), "text": (_S, "Message text")},
    ),
    "send_sms": (
        "Open the SMS composer with a prefilled message. User taps send.",
        {"phone": (_S, "Phone number"), "text": (_S, "Message text")},
    ),
    "dial_call": (
        "Open the dialer with a number ready to call. Use find_contact first "
        "when the user names a person.",
        {"phone": (_S, "Phone number")},
    ),
    "notification_reply": (
        "Reply inline to a captured notification (e.g. WhatsApp). "
        "Get the key from read_notifications.",
        {"notification_key": (_S, "Key from read_notifications"), "text": (_S, "Reply text")},
    ),
    "reject_call_sms": (
        "Reject the next incoming call and text the caller a message.",
        {"message": (_S, "SMS text")},
    ),
    "create_reminder": (
        "Schedule a reminder notification on the phone.",
        {"title": (_S, "What to be reminded of"),
         "due_at": (_S, "ISO-8601 time WITH timezone offset, e.g. 2026-12-18T18:00:00+05:30")},
    ),
    "find_contact": (
        "Look up a person in the phone's contacts by name. Returns names and "
        "phone numbers. ALWAYS use this before calling/messaging a named person.",
        {"query": (_S, "Name or part of a name")},
    ),
    "read_calendar": (
        "Read upcoming calendar events from the phone.",
        {"days": (_I, "How many days ahead, 1-30 (default 1)")},
    ),
    "read_notifications": (
        "Read recently captured notifications (sender, text, reply key). "
        "Requires notification access to be granted.",
        {},
    ),
    "battery_status": ("Get battery level and charging state.", {}),
    "navigate": (
        "Start turn-by-turn navigation to a place in Google Maps.",
        {"destination": (_S, "Address or place name")},
    ),
    "set_alarm": (
        "Set an alarm in the clock app (24-hour time, local to the phone).",
        {"hour": (_I, "0-23"), "minute": (_I, "0-59"), "label": (_S, "Optional label")},
    ),
    "set_timer": (
        "Start a countdown timer.",
        {"seconds": (_I, "Duration in seconds, 1-86400"), "label": (_S, "Optional label")},
    ),
    "flashlight": ("Turn the flashlight on or off.", {"on": (_B, "true to turn on")}),
    "set_volume": (
        "Set media volume as a percentage.",
        {"level": (_I, "0-100")},
    ),
    "copy_to_clipboard": ("Copy text to the clipboard.", {"text": (_S, "Text to copy")}),
    "call_phone": (
        "Place a phone call RIGHT NOW (no dialer step). Use for 'call X'. The number "
        "must come from find_contact or from digits the user spoke.",
        {"phone": (_S, "Phone number")},
    ),
    "screen_read": (
        "Read what is currently on the phone screen (any app): a numbered list of "
        "visible elements with their text/description and whether they are "
        "tappable/editable/scrollable. Call this after opening an app or after "
        "every tap that changes the screen, then act on the indexes it returns.",
        {},
    ),
    "screen_tap": (
        "Tap an element on screen. Prefer 'index' from the latest screen_read "
        "(indexes change every time the screen changes); 'text' taps the first "
        "element whose text/description contains it. Risky buttons (Send, Pay, "
        "Delete, Buy…) make the phone ask the user first.",
        {"index": (_I, "Element index from the latest screen_read"),
         "text": (_S, "Visible text or description to tap, if no index")},
    ),
    "screen_type": (
        "Type text into a text field (the focused one, or 'index' from screen_read). "
        "Replaces the field's content. Never works on password fields.",
        {"text": (_S, "Text to enter"),
         "index": (_I, "Editable element index (optional)")},
    ),
    "screen_scroll": (
        "Scroll the current screen to reveal more elements.",
        {"direction": (_S, "up, down, left or right")},
    ),
    "screen_key": (
        "Press a system key: back, home, recents, notifications, or enter "
        "(submit the focused text field, e.g. run a search).",
        {"key": (_S, "back | home | recents | notifications | enter")},
    ),
    "create_calendar_event": (
        "Open the calendar with a prefilled event. User taps save.",
        {"title": (_S, "Event title"),
         "start": (_S, "ISO-8601 start WITH timezone offset"),
         "end": (_S, "ISO-8601 end (optional)"),
         "location": (_S, "Optional location"),
         "description": (_S, "Optional notes")},
    ),
}

# --- server tools ------------------------------------------------------------


@dataclass
class ToolContext:
    session: AsyncSession
    device_id: str | None
    tz: ZoneInfo


Handler = Callable[[ToolContext, dict[str, Any]], Awaitable[Any]]


@dataclass
class ServerTool:
    description: str
    params: dict[str, tuple[str, str]]
    required: tuple[str, ...]
    handler: Handler


def _parse_dt(raw: str | None, tz: ZoneInfo) -> datetime | None:
    if not raw:
        return None
    dt = datetime.fromisoformat(str(raw).replace("Z", "+00:00"))
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=tz)
    return dt.astimezone(timezone.utc)


async def _get_time(ctx: ToolContext, args: dict) -> Any:
    now = datetime.now(ctx.tz)
    return {"now": now.isoformat(), "weekday": now.strftime("%A"), "timezone": str(ctx.tz)}


async def _create_task(ctx: ToolContext, args: dict) -> Any:
    title = str(args.get("title", "")).strip()
    if not title:
        return {"error": "title required"}
    try:
        due = _parse_dt(args.get("due_at"), ctx.tz)
    except ValueError:
        return {"error": "due_at must be ISO-8601"}
    task = Task(title=title[:500], due_at=due, source="agent")
    ctx.session.add(task)
    await ctx.session.flush()
    return {"created": task.title, "id": task.id, "due_at": due.isoformat() if due else None}


async def _list_tasks(ctx: ToolContext, args: dict) -> Any:
    res = await ctx.session.execute(
        select(Task).where(Task.status == "open").order_by(Task.due_at.is_(None), Task.due_at).limit(50)
    )
    return {
        "open_tasks": [
            {"id": t.id, "title": t.title, "due_at": t.due_at.isoformat() if t.due_at else None}
            for t in res.scalars()
        ]
    }


async def _complete_task(ctx: ToolContext, args: dict) -> Any:
    frag = str(args.get("title_contains", "")).strip().lower()
    if not frag:
        return {"error": "title_contains required"}
    res = await ctx.session.execute(
        select(Task).where(Task.status == "open", func.lower(Task.title).contains(frag))
    )
    tasks = list(res.scalars())
    if not tasks:
        return {"error": f"no open task matches '{frag}'"}
    if len(tasks) > 1:
        return {"error": "ambiguous — several tasks match", "matches": [t.title for t in tasks[:5]]}
    tasks[0].status = "done"
    return {"completed": tasks[0].title}


async def _save_memory(ctx: ToolContext, args: dict) -> Any:
    content = str(args.get("content", "")).strip()
    if not content:
        return {"error": "content required"}
    if mem.is_sensitive(content):
        return {"error": "refused: looks like a secret/credential; never stored"}
    item = await mem.propose(ctx.session, content, source="agent")
    await ctx.session.flush()
    return {"proposed": item.content, "note": "saved as PENDING — the user must approve it in the Memory tab"}


async def _wait(ctx: ToolContext, args: dict) -> Any:
    import asyncio

    try:
        secs = float(args.get("seconds", 1))
    except (TypeError, ValueError):
        return {"error": "seconds must be a number"}
    secs = max(0.5, min(secs, 10.0))
    await asyncio.sleep(secs)
    return {"waited_seconds": secs}


SERVER_TOOLS: dict[str, ServerTool] = {
    "wait": ServerTool(
        "Pause 0.5-10 seconds so a screen/app can finish loading before screen_read.",
        {"seconds": (_I, "Seconds to wait, 0.5-10")},
        ("seconds",), _wait,
    ),
    "get_current_time": ServerTool("Get the current local date, time and weekday.", {}, (), _get_time),
    "create_task": ServerTool(
        "Add an item to the user's to-do list (no notification; use create_reminder for alerts).",
        {"title": (_S, "Task title"), "due_at": (_S, "Optional ISO-8601 due time")},
        ("title",), _create_task,
    ),
    "list_tasks": ServerTool("List the user's open to-do items.", {}, (), _list_tasks),
    "complete_task": ServerTool(
        "Mark an open task done by a fragment of its title.",
        {"title_contains": (_S, "Part of the task title")},
        ("title_contains",), _complete_task,
    ),
    "save_memory": ServerTool(
        "Propose a durable fact about the user to remember. Needs the user's approval. "
        "Never for secrets.",
        {"content": (_S, "The fact, phrased as a short statement")},
        ("content",), _save_memory,
    ),
}


def _schema(params: dict[str, tuple[str, str]], required: tuple[str, ...] | set[str]) -> dict:
    return {
        "type": "object",
        "properties": {k: {"type": t, "description": d} for k, (t, d) in params.items()},
        "required": sorted(required),
    }


def declarations() -> list[dict]:
    """Function declarations for the model (device + server tools)."""
    from app.actions.schema import ACTION_SPEC

    out: list[dict] = []
    for name, (desc, params) in DEVICE_TOOLS.items():
        required = ACTION_SPEC[name][0]
        decl: dict = {"name": name, "description": desc}
        if params:
            decl["parameters"] = _schema(params, required)
        out.append(decl)
    for name, t in SERVER_TOOLS.items():
        decl = {"name": name, "description": t.description}
        if t.params:
            decl["parameters"] = _schema(t.params, t.required)
        out.append(decl)
    return out


def compact(result: Any, limit: int = 7000) -> str:
    """Tool output as bounded text for the model."""
    text = result if isinstance(result, str) else json.dumps(result, ensure_ascii=False)
    return text if len(text) <= limit else text[:limit] + "…[truncated]"

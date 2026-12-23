"""Deterministic intent parser for device actions (MVP).

Maps commands like "search for X", "play X on youtube", "send mail to a@b.com
subject S body B", "whatsapp +1.. say hi", "call +1..", "reject the call saying
busy" into validated AgentActions. Replaced by LangGraph tool-calling later —
kept deterministic now so every device action is testable and auditable.
"""

import re
from datetime import datetime, timedelta, timezone
from urllib.parse import quote

from pydantic import ValidationError

from app.actions.schema import AgentAction


def _parse_due(tl: str) -> str:
    """Extract a due time -> ISO-8601 UTC. '' when none found."""
    now = datetime.now(timezone.utc)

    if m := re.search(r"\bin\s+(\d+)\s+(minute|hour|day|week)s?", tl):
        n, unit = int(m.group(1)), m.group(2)
        delta = {
            "minute": timedelta(minutes=n),
            "hour": timedelta(hours=n),
            "day": timedelta(days=n),
            "week": timedelta(weeks=n),
        }[unit]
        return (now + delta).isoformat()

    # clock time: "at 6pm", "at 18:30", "6:30 pm"
    clock = None
    if m := re.search(r"\bat\s+(\d{1,2})(?::(\d{2}))?\s*(am|pm)?\b", tl):
        h, mi, ap = int(m.group(1)), int(m.group(2) or 0), m.group(3)
        if ap == "pm" and h < 12:
            h += 12
        elif ap == "am" and h == 12:
            h = 0
        if h < 24:
            clock = (h, mi)

    base = now
    if "tomorrow" in tl:
        base = now + timedelta(days=1)
        if clock is None:
            clock = (9, 0)
    elif any(w in tl for w in ("evening", "tonight")):
        clock = clock or (18, 0)
    elif "afternoon" in tl:
        clock = clock or (14, 0)
    elif "morning" in tl:
        clock = clock or (9, 0)
    elif "night" in tl:
        clock = clock or (21, 0)

    if clock is None:
        return ""
    due = base.replace(hour=clock[0], minute=clock[1], second=0, microsecond=0)
    if due <= now:
        due += timedelta(days=1)  # time already passed today -> tomorrow
    return due.isoformat()

_EMAIL_RE = re.compile(r"[\w.+-]+@[\w-]+\.[\w.]+")
_PHONE_RE = re.compile(r"\+?[\d][\d\s()-]{6,}\d")

# "open <name>" -> launchable package. Extensible; falls back to web/deep-link
# on the phone when the package isn't installed.
_APPS = {
    "youtube": "com.google.android.youtube",
    "chrome": "com.android.chrome",
    "google": "com.android.chrome",
    "gmail": "com.google.android.gm",
    "mail": "com.google.android.gm",
    "maps": "com.google.android.apps.maps",
    "whatsapp": "com.whatsapp",
    "instagram": "com.instagram.android",
    "spotify": "com.spotify.music",
    "settings": "com.android.settings",
    "playstore": "com.android.vending",
    "play store": "com.android.vending",
    "camera": "com.google.android.GoogleCamera",
    "photos": "com.google.android.apps.photos",
    "gallery": "com.google.android.apps.photos",
    "files": "com.google.android.documentsui",
    "calendar": "com.google.android.calendar",
    "clock": "com.google.android.deskclock",
    "calculator": "com.google.android.calculator",
    "messages": "com.google.android.apps.messaging",
    "phone": "com.google.android.dialer",
    "dialer": "com.google.android.dialer",
    "contacts": "com.android.contacts",
    "telegram": "org.telegram.messenger",
    "facebook": "com.facebook.katana",
    "twitter": "com.twitter.android",
    "x": "com.twitter.android",
    "linkedin": "com.linkedin.android",
    "netflix": "com.netflix.mediaclient",
    "prime video": "com.amazon.avod.thirdpartyclient",
    "uber": "com.ubercab",
    "paytm": "net.one97.paytm",
    "gpay": "com.google.android.apps.nbu.paisa.user",
    "google pay": "com.google.android.apps.nbu.paisa.user",
}


def _tail(text: str, *verbs: str) -> str:
    m = re.search(r"(?:%s)\s+(?:for\s+|about\s+)?(.+)$" % "|".join(verbs), text, re.I)
    return m.group(1).strip() if m else ""


def _plan(text: str) -> list[AgentAction]:
    t = text.strip()
    tl = t.lower()
    actions: list[AgentAction] = []

    # --- reminders (check first: "remind me to call mom" is a reminder) ---
    if m := re.search(r"\bremind\b(?:er)?\s+(?:me\s+)?(?:to\s+|about\s+)?(.+)$", tl):
        title = re.sub(
            r"\s+(?:in\s+\d+\s+(?:minute|hour|day|week)s?|at\s+\d{1,2}(?::\d{2})?\s*(?:am|pm)?|"
            r"tomorrow|tonight|evening|afternoon|morning|night)\b.*$",
            "", m.group(1), flags=re.I,
        ).strip() or m.group(1).strip()
        actions.append(AgentAction(
            type="create_reminder",
            args={"title": title, "due_at": _parse_due(tl)},
        ))
        return actions

    # --- calls -----------------------------------------------------------
    if re.search(r"\breject\b.*\bcall", tl):
        msg = _tail(t, "saying", "with message", "message") or "Can't talk now, will call back."
        actions.append(AgentAction(type="reject_call_sms", args={"message": msg}))
        return actions

    if m := re.search(r"\b(?:call|dial|phone)\s+(.+)$", tl):
        target = m.group(1).strip()
        phone = _PHONE_RE.search(target)
        actions.append(AgentAction(
            type="dial_call",
            args={"phone": phone.group(0).strip() if phone else target},
        ))
        return actions

    # --- email -----------------------------------------------------------
    if re.search(r"\b(?:send|compose|write)\b.*\b(?:mail|email)\b", tl):
        to = _EMAIL_RE.search(t)
        subject = _tail(t, "subject") or ""
        body = _tail(t, "body", "message", "saying") or ""
        if to:
            actions.append(AgentAction(
                type="compose_email",
                args={"to": to.group(0), "subject": subject, "body": body},
            ))
            return actions

    # --- whatsapp --------------------------------------------------------
    if m := re.search(r"\bwhatsapp\b", tl):
        phone = _PHONE_RE.search(t)
        msg = _tail(t, "saying", "message", "say", "text") or ""
        if phone:
            digits = re.sub(r"[^\d+]", "", phone.group(0))
            actions.append(AgentAction(
                type="open_whatsapp_chat",
                args={"phone": digits, "text": msg},
            ))
        else:
            actions.append(AgentAction(type="open_app", args={"package": "com.whatsapp"}))
        return actions

    if m := re.search(r"\binstagram\b", tl):
        actions.append(AgentAction(type="open_app", args={"package": "com.instagram.android"}))
        return actions

    # --- open <app> --------------------------------------------------------
    if m := re.search(r"\b(?:open|launch|start)\s+(\w[\w\s-]{0,30}?)\s*$", tl):
        name = m.group(1).strip()
        pkg = _APPS.get(name) or _APPS.get(name.replace(" ", ""))
        if pkg:
            actions.append(AgentAction(type="open_app", args={"package": pkg}))
            return actions
    if m := re.search(r"\bopen\s+app\s+(\S+)", tl):
        actions.append(AgentAction(
            type="open_app", args={"package": m.group(1).strip()}
        ))
        return actions

    # --- youtube / media -------------------------------------------------
    if m := re.search(r"\bplay\b\s+(.+?)(?:\s+on\s+youtube)?$", tl):
        actions.append(AgentAction(
            type="youtube_search", args={"query": m.group(1).strip()}
        ))
        return actions
    if m := re.search(r"\byoutube\b\s*(?:for|search)?\s*(.+)$", tl):
        if m.group(1):
            actions.append(AgentAction(
                type="youtube_search", args={"query": m.group(1).strip()}
            ))
            return actions
        actions.append(AgentAction(
            type="open_app", args={"package": _APPS["youtube"]}
        ))
        return actions

    # --- web search ------------------------------------------------------
    if m := re.search(r"\b(?:search|google|look\s*up|browse)\b\s*(?:for\s+|on\s+google\s+for\s+|google\s+for\s+)?(.+)$", tl):
        q = m.group(1).strip()
        if q and q.lower() not in ("google", "chrome"):
            actions.append(AgentAction(type="web_search", args={"query": q}))
        else:
            actions.append(AgentAction(type="open_app", args={"package": "com.android.chrome"}))
        return actions

    if m := re.search(r"\bopen\s+(https?://\S+|www\.\S+)", tl):
        url = m.group(1)
        if not url.startswith("http"):
            url = "https://" + url
        actions.append(AgentAction(type="open_url", args={"url": url}))
        return actions

    # --- sms -------------------------------------------------------------
    if re.search(r"\b(?:send|text)\b.*\b(?:sms|message)\b", tl):
        phone = _PHONE_RE.search(t)
        msg = _tail(t, "saying", "that") or ""
        if phone:
            actions.append(AgentAction(
                type="send_sms",
                args={"phone": re.sub(r"[^\d+]", "", phone.group(0)), "text": msg},
            ))
            return actions

    return actions


def plan_actions(text: str) -> list[AgentAction]:
    """Safe entry point: the planner is the last-resort path when no AI is
    reachable, so it must never raise (e.g. "call Ravi" has no phone number
    to validate — that is simply "no offline action")."""
    try:
        return _plan(text)
    except (ValidationError, ValueError):
        return []


def search_url(query: str) -> str:
    return "https://www.google.com/search?q=" + quote(query)

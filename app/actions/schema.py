"""Typed device-action contract.

The backend emits AgentAction payloads; the Flutter/Android layer validates and
executes them via intents/services. Risk tiers follow the blueprint:
0 read-only/local, 1 reversible, 2 external comms (confirm), 3 destructive, 4 financial.

Every action carries a unique id + expiry so a captured payload can't be
replayed later. Arguments are re-validated server-side — the LLM's output is
never trusted.
"""

import re
import time
import uuid
from datetime import datetime
from enum import IntEnum
from typing import Any
from urllib.parse import urlparse

from pydantic import BaseModel, Field, field_validator


class RiskTier(IntEnum):
    READ_ONLY = 0
    REVERSIBLE = 1
    EXTERNAL_COMMS = 2
    DESTRUCTIVE = 3
    FINANCIAL = 4


ACTION_TTL_SECONDS = 120

# action type -> (required arg keys, risk tier, needs user confirmation on device)
ACTION_SPEC: dict[str, tuple[set[str], RiskTier, bool]] = {
    "web_search": ({"query"}, RiskTier.READ_ONLY, False),
    "youtube_search": ({"query"}, RiskTier.READ_ONLY, False),
    "open_url": ({"url"}, RiskTier.READ_ONLY, False),
    "open_app": ({"package"}, RiskTier.READ_ONLY, False),
    # Drafting only opens a pre-filled composer — nothing leaves the phone yet.
    # The actual Send is gated natively on the phone (accessibility executor
    # asks the user before tapping Send/Pay/Delete…), or by the user's own tap.
    "compose_email": ({"to", "subject", "body"}, RiskTier.EXTERNAL_COMMS, False),
    "open_whatsapp_chat": ({"phone", "text"}, RiskTier.EXTERNAL_COMMS, False),
    "notification_reply": ({"notification_key", "text"}, RiskTier.EXTERNAL_COMMS, True),
    "dial_call": ({"phone"}, RiskTier.READ_ONLY, False),
    "reject_call_sms": ({"message"}, RiskTier.EXTERNAL_COMMS, True),
    "send_sms": ({"phone", "text"}, RiskTier.EXTERNAL_COMMS, False),
    "create_reminder": ({"title", "due_at"}, RiskTier.REVERSIBLE, False),
    # --- data / device tools: the phone runs them and reports the result back
    # so the agent can use it in its next step. -----------------------------
    "find_contact": ({"query"}, RiskTier.READ_ONLY, False),
    "read_calendar": (set(), RiskTier.READ_ONLY, False),
    "read_notifications": (set(), RiskTier.READ_ONLY, False),
    "battery_status": (set(), RiskTier.READ_ONLY, False),
    "navigate": ({"destination"}, RiskTier.READ_ONLY, False),
    "set_alarm": ({"hour", "minute"}, RiskTier.REVERSIBLE, False),
    "set_timer": ({"seconds"}, RiskTier.REVERSIBLE, False),
    "flashlight": ({"on"}, RiskTier.REVERSIBLE, False),
    "set_volume": ({"level"}, RiskTier.REVERSIBLE, False),
    "copy_to_clipboard": ({"text"}, RiskTier.REVERSIBLE, False),
    "create_calendar_event": ({"title", "start"}, RiskTier.REVERSIBLE, False),
    # --- screen control (Android AccessibilityService). Risky taps — Send,
    # Pay, Delete, Buy… — are confirmed by the user on the phone at tap time,
    # against the real on-screen label, not the model's description of it.
    # Find / launch ANY installed app by its name ("Zomato", "PhonePe"...) —
    # resolved on the phone against the real list of installed apps.
    "open_camera": (set(), RiskTier.READ_ONLY, False),
    # Opens an Instagram DM thread with @username (ig.me link), nothing is sent.
    "open_instagram_dm": ({"username"}, RiskTier.EXTERNAL_COMMS, False),
    "find_app": ({"query"}, RiskTier.READ_ONLY, False),
    "find_apps_for": ({"category"}, RiskTier.READ_ONLY, False),
    "open_app_by_name": ({"name"}, RiskTier.READ_ONLY, False),
    "screen_read": (set(), RiskTier.READ_ONLY, False),
    "screen_tap": (set(), RiskTier.REVERSIBLE, False),
    "screen_type": ({"text"}, RiskTier.REVERSIBLE, False),
    "screen_scroll": ({"direction"}, RiskTier.REVERSIBLE, False),
    "screen_key": ({"key"}, RiskTier.REVERSIBLE, False),
    # Places the call immediately (CALL_PHONE). Risk 2, but no dialog: the user
    # asked for it by name, and the agent loop only allows numbers that came
    # from the user's own words or a contacts lookup (see agent._trusted_number).
    "call_phone": ({"phone"}, RiskTier.EXTERNAL_COMMS, False),
}

# Optional args per action. Anything not required or listed here is dropped.
OPTIONAL_ARGS: dict[str, set[str]] = {
    "read_calendar": {"days"},
    "set_alarm": {"label"},
    "set_timer": {"label"},
    "create_calendar_event": {"end", "location", "description"},
    "open_camera": {"front", "mode"},
    "open_app_by_name": {"fresh"},
    "screen_tap": {"index", "text"},
    "screen_type": {"index"},
}

SCREEN_DIRECTIONS = {"up", "down", "left", "right"}
SCREEN_KEYS = {"back", "home", "recents", "enter", "notifications"}

_EMAIL_RE = re.compile(r"^[\w.+-]+@[\w-]+\.[\w.]+$")
_PHONE_RE = re.compile(r"^\+?[\d\s()-]{5,20}$")
_IG_USER_RE = re.compile(r"^[A-Za-z0-9._]{1,30}$")
_PACKAGE_RE = re.compile(r"^[A-Za-z][\w]*(\.[\w]+)+$")


def _validate_args(action_type: str, args: dict[str, Any]) -> None:
    """Reject malformed or dangerous argument values."""
    if action_type == "open_url":
        scheme = urlparse(str(args["url"])).scheme.lower()
        if scheme not in ("http", "https"):
            raise ValueError("open_url only allows http/https URLs")
    if action_type == "compose_email":
        if not _EMAIL_RE.match(str(args["to"])):
            raise ValueError("compose_email: invalid recipient")
    if action_type == "screen_tap":
        if not ("index" in args or str(args.get("text", "")).strip()):
            raise ValueError("screen_tap needs 'index' (from screen_read) or 'text'")
        if "index" in args and _int(args, "index") < 0:
            raise ValueError("screen_tap: index must be >= 0")
    if action_type == "screen_type" and "index" in args and _int(args, "index") < 0:
        raise ValueError("screen_type: index must be >= 0")
    if action_type == "screen_scroll":
        if str(args["direction"]).lower() not in SCREEN_DIRECTIONS:
            raise ValueError("screen_scroll: direction must be up/down/left/right")
        args["direction"] = str(args["direction"]).lower()
    if action_type == "screen_key":
        if str(args["key"]).lower() not in SCREEN_KEYS:
            raise ValueError(f"screen_key: key must be one of {sorted(SCREEN_KEYS)}")
        args["key"] = str(args["key"]).lower()
    if action_type in ("dial_call", "send_sms", "call_phone"):
        if not _PHONE_RE.match(str(args["phone"]).strip()):
            raise ValueError(f"{action_type}: invalid phone number")
    if action_type == "open_whatsapp_chat":
        digits = re.sub(r"[^\d]", "", str(args["phone"]))
        if not 7 <= len(digits) <= 15:
            raise ValueError("open_whatsapp_chat: invalid phone number")
    if action_type == "open_instagram_dm":
        args["username"] = str(args["username"]).strip().lstrip("@")
        if not _IG_USER_RE.match(args["username"]):
            raise ValueError("open_instagram_dm: invalid Instagram username")
    if action_type == "open_app":
        if not _PACKAGE_RE.match(str(args["package"])):
            raise ValueError("open_app: not a package name")
    if action_type == "set_alarm":
        h, m = _int(args, "hour"), _int(args, "minute")
        if not (0 <= h <= 23 and 0 <= m <= 59):
            raise ValueError("set_alarm: hour must be 0-23 and minute 0-59")
    if action_type == "set_timer":
        if not 1 <= _int(args, "seconds") <= 86_400:
            raise ValueError("set_timer: seconds must be 1-86400")
    if action_type == "set_volume":
        if not 0 <= _int(args, "level") <= 100:
            raise ValueError("set_volume: level must be 0-100")
    if action_type == "flashlight":
        if str(args["on"]).strip().lower() not in _BOOL_WORDS:
            raise ValueError("flashlight: 'on' must be true or false")
    if action_type == "read_calendar" and "days" in args:
        if not 1 <= _int(args, "days") <= 30:
            raise ValueError("read_calendar: days must be 1-30")
    if action_type == "create_calendar_event":
        for k in ("start", "end"):
            if k in args:
                try:
                    datetime.fromisoformat(str(args[k]).replace("Z", "+00:00"))
                except ValueError:
                    raise ValueError(f"create_calendar_event: {k} must be ISO-8601")


_BOOL_WORDS = {"true", "false", "on", "off", "1", "0", "yes", "no"}


def _int(args: dict[str, Any], key: str) -> int:
    try:
        return int(float(str(args[key]).strip()))
    except (ValueError, TypeError):
        raise ValueError(f"{key} must be a number")


class AgentAction(BaseModel):
    type: str
    args: dict[str, Any] = Field(default_factory=dict)
    label: str = ""
    risk_level: int = 0
    requires_confirmation: bool = False
    action_id: str = Field(default_factory=lambda: str(uuid.uuid4()))
    expires_at: float = 0.0

    @field_validator("type")
    @classmethod
    def known_type(cls, v: str) -> str:
        if v not in ACTION_SPEC:
            raise ValueError(f"unknown action type: {v}")
        return v

    def model_post_init(self, __context) -> None:
        required, tier, confirm = ACTION_SPEC[self.type]
        missing = required - set(self.args)
        if missing:
            raise ValueError(f"{self.type}: missing args {sorted(missing)}")
        # only declared args allowed — never pass model-invented keys through
        allowed = required | OPTIONAL_ARGS.get(self.type, set())
        self.args = {
            k: str(v) for k, v in self.args.items()
            if k in allowed and v is not None
        }
        _validate_args(self.type, self.args)
        self.risk_level = int(tier)
        self.requires_confirmation = confirm
        if not self.expires_at:
            self.expires_at = time.time() + ACTION_TTL_SECONDS
        if not self.label:
            self.label = f"{self.type}: " + ", ".join(
                f"{k}={v}" for k, v in self.args.items()
            )

    def is_expired(self) -> bool:
        return time.time() > self.expires_at

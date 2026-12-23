import re
from abc import ABC, abstractmethod
from collections.abc import AsyncIterator

import httpx

# A stuck model must be abandoned quickly so failover is not felt by the user:
# connect fast, and no more than 30 s of silence between streamed chunks.
_TURN_TIMEOUT = httpx.Timeout(15.0, connect=6.0)  # a model that hangs is skipped quickly


class ProviderUnavailable(Exception):
    """A model provider can't serve requests right now (quota, outage, bad key…).

    Never shown to the user: the failover layer catches it, benches the provider
    for `cooldown` seconds, and carries on with the next one.
    """

    def __init__(self, provider: str, reason: str, cooldown: float = 60.0):
        super().__init__(f"{provider}: {reason}")
        self.provider = provider
        self.reason = reason
        self.cooldown = cooldown


_RETRY_DELAY = re.compile(r'"retrydelay"\s*:\s*"(\d+(?:\.\d+)?)s"', re.I)


def classify_status(
    provider: str, status: int, body: str = "", retry_after: str | None = None
) -> ProviderUnavailable:
    """Turn a failed HTTP response into a ProviderUnavailable with a sane cooldown."""
    low = body.lower()
    nospace = low.replace(" ", "")
    if (
        status == 429
        or "resource_exhausted" in low
        or "quota" in low
        or "rate limit" in low
        or "insufficient_quota" in low
    ):
        if "perday" in nospace or "per day" in low or "daily" in low or "insufficient_quota" in low:
            cooldown = 3600.0  # daily/billing limit: re-probe hourly
        else:
            cooldown = 60.0
            m = _RETRY_DELAY.search(body)
            if m:
                cooldown = float(m.group(1)) + 2
            elif retry_after and retry_after.replace(".", "", 1).isdigit():
                cooldown = float(retry_after) + 2
        reason = "quota or rate limit reached"
    elif status in (401, 403):
        cooldown, reason = 900.0, "credentials rejected"
    elif status == 404:
        cooldown, reason = 900.0, "model not found"
    elif status >= 500 or status == 408:
        cooldown, reason = 30.0, f"server error (HTTP {status})"
    else:
        cooldown, reason = 120.0, f"request rejected (HTTP {status})"
    return ProviderUnavailable(provider, reason, max(10.0, min(cooldown, 3600.0)))


class ChatMessage(dict):
    """{role: 'user'|'assistant'|'system', content: str}"""


class ModelProvider(ABC):
    name: str = "abstract"
    supports_streaming: bool = True
    is_local: bool = False
    supports_tools: bool = False

    @abstractmethod
    def configured(self) -> bool:
        """True when required credentials/endpoints exist."""

    @abstractmethod
    async def stream_chat(self, messages: list[dict]) -> AsyncIterator[str]:
        """Yield assistant text deltas."""
        yield ""  # pragma: no cover

    # ---- optional: tool-calling agent turns -------------------------------
    # `scratch` is an opaque, provider-native list the agent loop threads
    # through successive rounds of one user turn.

    async def stream_turn(
        self, system: str, messages: list[dict], tools: list[dict], scratch: list
    ) -> AsyncIterator[tuple[str, object]]:
        """Yield ("text", str) deltas, ("call", {name, args, id}) tool requests,
        then one ("raw", obj) with the provider-native model turn."""
        raise NotImplementedError
        yield  # pragma: no cover

    def record_round(
        self, scratch: list, raw: object, calls: list[dict], results: list[str]
    ) -> None:
        """Append the model's tool calls + our results to `scratch`."""
        raise NotImplementedError

"""Provider failover: keep the assistant working when a model is unavailable.

A provider that hits its free-tier/daily limit, has an outage, a bad key or a
network problem is *benched* for a cooldown (circuit breaker) and the next one
in the chain takes over — silently. Later turns skip a benched provider
instantly (no wasted round-trips) and it is retried automatically when its
cooldown ends, so the preferred model comes back on its own.

Failures are logged server-side; they are never sent to the phone.
"""

import logging
import time

import httpx

from app.core.config import get_settings
from app.providers.base import ModelProvider, ProviderUnavailable
from app.providers.cloudflare import CloudflareProvider
from app.providers.gemini import GeminiProvider
from app.providers.groq import GroqProvider
from app.providers.mock import MockProvider
from app.providers.ollama import OllamaProvider
from app.providers.openai import OpenAIProvider

log = logging.getLogger("vyuan.failover")

_REGISTRY: dict[str, type[ModelProvider]] = {
    "gemini": GeminiProvider,
    "groq": GroqProvider,
    "cloudflare": CloudflareProvider,
    "openai": OpenAIProvider,
    "ollama": OllamaProvider,
}

# provider name -> monotonic time until which it is benched
_down_until: dict[str, float] = {}


def _now() -> float:
    return time.monotonic()


def mark_down(name: str, seconds: float, reason: str) -> None:
    _down_until[name] = _now() + seconds
    log.warning("provider %s benched for %.0fs: %s", name, seconds, reason)


def is_down(name: str) -> bool:
    until = _down_until.get(name)
    if until is None:
        return False
    if _now() >= until:
        _down_until.pop(name, None)  # cooldown over → eligible again
        log.info("provider %s is eligible again", name)
        return False
    return True


def down_status() -> dict[str, float]:
    """Seconds remaining per benched provider (diagnostics)."""
    return {n: round(u - _now()) for n, u in _down_until.items() if u > _now()}


def reset() -> None:
    _down_until.clear()


def report(provider: ModelProvider, exc: BaseException) -> None:
    """Record why `provider` failed and bench it. Never raises."""
    if isinstance(exc, ProviderUnavailable):
        mark_down(provider.name, exc.cooldown, exc.reason)
    elif isinstance(exc, httpx.TimeoutException):
        mark_down(provider.name, 20, "timed out")
    elif isinstance(exc, httpx.HTTPError):
        mark_down(provider.name, 20, f"network error ({type(exc).__name__})")
    else:
        mark_down(provider.name, 30, f"{type(exc).__name__}: {str(exc)[:120]}")


def _make(name: str) -> ModelProvider | None:
    """"gemini" | "openai" | "ollama" | "gemini:<model>" -> instance."""
    if name.startswith("gemini:"):
        return GeminiProvider(name.split(":", 1)[1])
    cls = _REGISTRY.get(name)
    return cls() if cls else None


def candidate_names(primary: str | None = None) -> list[str]:
    """Preference order: requested/primary, configured fallback, MODEL_CHAIN,
    then every remaining real provider, fast ones first
    (Gemini, Groq, Cloudflare, then OpenAI, then local Ollama). "gemini" expands
    to the main Gemini model followed by its sibling models (separate quotas),
    so a sibling is tried before switching vendor."""
    s = get_settings()
    siblings = [
        f"gemini:{m.strip()}" for m in s.gemini_fallback_models.split(",")
        if m.strip() and m.strip() != s.gemini_model
    ]
    order: list[str] = []

    def add(n: str) -> None:
        if n and n not in order:
            order.append(n)

    for n in [
        primary or s.model_provider,
        s.model_fallback_provider,
        *[x.strip() for x in s.model_chain.split(",")],
        "gemini", "groq", "cloudflare", "openai", "ollama",
    ]:
        if n == "gemini":
            add("gemini")
            for sib in siblings:
                add(sib)
        elif n in _REGISTRY or n.startswith("gemini:"):
            add(n)
    return order


def build_chain(primary: str | None = None) -> list[ModelProvider]:
    """Providers to try for this request, best first, skipping unconfigured and
    currently-benched ones. Empty list = go offline.

    An explicit `mock` (tests / dev) means exactly that — no cloud calls."""
    if (primary or get_settings().model_provider) == "mock":
        return [MockProvider()]
    chain: list[ModelProvider] = []
    for n in candidate_names(primary):
        inst = _make(n)
        if inst is not None and inst.configured() and not is_down(inst.name):
            chain.append(inst)
    return chain

"""Speech-to-text with failover.

Gemini transcribes audio on the existing key; if it is unavailable (quota,
outage) OpenAI Whisper takes over. With neither available the caller gets a
plain "try again" error — never a provider message. Mock returns a fixed
transcript for tests/offline dev.
"""

import logging
import re

from app.core.config import get_settings

from app.providers.gemini import GeminiProvider
from app.providers.groq import GroqProvider
from app.providers.openai import OpenAIProvider
from app.services import failover
from app.services.failover import report as report_failure

log = logging.getLogger("vyuan.speech")

_MAX_AUDIO_BYTES = 10 * 1024 * 1024


class SpeechUnavailable(RuntimeError):
    """No speech provider could transcribe right now (message is user-safe)."""


def _speech_chain():
    """Gemini models (separate quotas) first, then Groq Whisper (fast), then OpenAI."""
    s = get_settings()
    models = [s.gemini_model, *[m.strip() for m in s.gemini_fallback_models.split(",") if m.strip()]]
    seen: list[str] = []
    out = []
    for m in models:
        if m not in seen:
            seen.append(m)
            out.append(GeminiProvider(m))
    return [*out, GroqProvider(), OpenAIProvider()]


# What speech models "hear" in noise / silence (Whisper especially hallucinates these).
_NOISE_PHRASES = {
    "thank you", "thank you.", "thanks for watching", "thanks for watching!",
    "you", "uh", "um", "hmm", "mm", "ah", "huh", "the", "bye", "bye.",
    "thank you for watching", "subtitles by the amara.org community",
}


def clean_transcript(text: str) -> str:
    """Drop annotations like "[music]" / "(noise)" and noise hallucinations → ''."""
    t = re.sub(r"[\[\(][^\]\)]{0,40}[\]\)]", " ", text or "")
    t = re.sub(r"\s+", " ", t).strip()
    if t.lower().strip(" .!?,") in {p.strip(" .!?,") for p in _NOISE_PHRASES}:
        return ""
    return t


async def transcribe_audio(audio: bytes, mime_type: str) -> str:
    return clean_transcript(await _transcribe(audio, mime_type))


async def _transcribe(audio: bytes, mime_type: str) -> str:
    if not audio:
        raise ValueError("empty audio")
    if len(audio) > _MAX_AUDIO_BYTES:
        raise ValueError("audio too large (max 10 MB)")

    if get_settings().model_provider == "mock" and not (
        GeminiProvider().configured()
        or GroqProvider().configured()
        or OpenAIProvider().configured()
    ):
        return "mock transcript: hello vyuan"

    # STT uses whichever speech-capable provider is up, even if chat runs on
    # another (hybrid: ollama chat + cloud ears).
    for provider in _speech_chain():
        if not provider.configured() or failover.is_down(provider.name):
            continue
        try:
            return await provider.transcribe(audio, mime_type)
        except Exception as exc:
            report_failure(provider, exc)
    raise SpeechUnavailable("speech recognition is busy right now — please try again in a moment")

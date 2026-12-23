from app.core.config import get_settings
from app.providers.openai import OpenAIProvider


class GroqProvider(OpenAIProvider):
    """Groq: very fast open models (Llama etc.) behind an OpenAI-compatible API,
    with tool calling and Whisper speech-to-text."""

    name = "groq"

    def _key(self) -> str:
        return get_settings().groq_api_key

    def _model(self) -> str:
        return get_settings().groq_model

    def _chat_url(self) -> str:
        return "https://api.groq.com/openai/v1/chat/completions"

    def _stt(self):
        return (
            "https://api.groq.com/openai/v1/audio/transcriptions",
            get_settings().groq_stt_model,
        )

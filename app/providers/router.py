from app.core.config import get_settings
from app.providers.base import ModelProvider
from app.providers.cloudflare import CloudflareProvider
from app.providers.gemini import GeminiProvider
from app.providers.groq import GroqProvider
from app.providers.mock import MockProvider
from app.providers.ollama import OllamaProvider
from app.providers.openai import OpenAIProvider

_PROVIDERS: dict[str, type[ModelProvider]] = {
    "gemini": GeminiProvider,
    "groq": GroqProvider,
    "cloudflare": CloudflareProvider,
    "openai": OpenAIProvider,
    "ollama": OllamaProvider,
    "mock": MockProvider,
}


def list_providers() -> list[dict]:
    return [
        {
            "name": p.name,
            "configured": p().configured(),
            "is_local": p.is_local,
        }
        for p in _PROVIDERS.values()
    ]


def get_provider(name: str | None = None) -> ModelProvider:
    s = get_settings()
    wanted = name or s.model_provider
    provider = _PROVIDERS.get(wanted, MockProvider)()
    if provider.configured():
        return provider
    # fall back: configured fallback provider, else mock
    if fb := _PROVIDERS.get(s.model_fallback_provider or ""):
        inst = fb()
        if inst.configured():
            return inst
    return MockProvider()

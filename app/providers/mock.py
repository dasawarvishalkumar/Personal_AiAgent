from collections.abc import AsyncIterator

from app.providers.base import ModelProvider


class MockProvider(ModelProvider):
    name = "mock"

    def configured(self) -> bool:
        return True

    async def stream_chat(self, messages: list[dict]) -> AsyncIterator[str]:
        last = messages[-1]["content"] if messages else ""
        text = (
            "I'm vyuan (mock mode). You said: " + last[:200]
            + ". Configure a real provider (gemini/openai/ollama) for full answers."
        )
        for word in text.split(" "):
            yield word + " "

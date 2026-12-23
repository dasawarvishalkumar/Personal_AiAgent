import json
from collections.abc import AsyncIterator

import httpx

from app.core.config import get_settings
from app.providers.base import ModelProvider


class OllamaProvider(ModelProvider):
    name = "ollama"
    is_local = True

    def configured(self) -> bool:
        return bool(get_settings().ollama_base_url)

    async def stream_chat(self, messages: list[dict]) -> AsyncIterator[str]:
        s = get_settings()
        async with httpx.AsyncClient(timeout=120) as client:
            async with client.stream(
                "POST",
                f"{s.ollama_base_url}/api/chat",
                json={
                    "model": s.ollama_model,
                    "stream": True,
                    "messages": [
                        {"role": m["role"], "content": m["content"]}
                        for m in messages
                    ],
                },
            ) as resp:
                resp.raise_for_status()
                async for line in resp.aiter_lines():
                    if not line.strip():
                        continue
                    try:
                        chunk = json.loads(line)
                        if delta := chunk.get("message", {}).get("content"):
                            yield delta
                        if chunk.get("done"):
                            break
                    except json.JSONDecodeError:
                        continue

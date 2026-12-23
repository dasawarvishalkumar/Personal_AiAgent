import json
from collections.abc import AsyncIterator

import httpx

from app.core.config import get_settings
from app.providers.base import _TURN_TIMEOUT, ModelProvider, classify_status

_BASE = "https://generativelanguage.googleapis.com/v1beta/models"


def _gen_config() -> dict | None:
    """Low 'thinking' effort: agent steps are short tool decisions, and deep
    reasoning before each one adds seconds. Empty setting = model default."""
    lvl = get_settings().gemini_thinking_level.strip()
    return {"thinkingConfig": {"thinkingLevel": lvl}} if lvl else None


class GeminiProvider(ModelProvider):
    name = "gemini"
    supports_tools = True

    def __init__(self, model: str | None = None):
        s = get_settings()
        self.model = model or s.gemini_model
        # distinct name per model so each gets its own failover cooldown
        self.name = "gemini" if self.model == s.gemini_model else f"gemini:{self.model}"

    def configured(self) -> bool:
        s = get_settings()
        k = s.gemini_api_key
        return bool(k) and not k.startswith(("CHANGE_ME", "PASTE_"))

    async def transcribe(self, audio: bytes, mime_type: str) -> str:
        """Speech-to-text via Gemini's multimodal input. Free on the same key."""
        import base64

        s = get_settings()
        payload = {
            "contents": [
                {
                    "parts": [
                        {
                            "inline_data": {
                                "mime_type": mime_type,
                                "data": base64.b64encode(audio).decode(),
                            }
                        },
                        {
                            "text": (
                                "Transcribe the clearly spoken words in this audio "
                                "verbatim, in the spoken language. Output only the "
                                "transcript, nothing else. Ignore background noise, "
                                "music, TV, other distant voices and non-speech "
                                "sounds. If there is no clear human speech directed "
                                "at the microphone, output nothing at all."
                            )
                        },
                    ]
                }
            ]
        }
        url = f"{_BASE}/{self.model}:generateContent"
        async with httpx.AsyncClient(timeout=60) as client:
            resp = await client.post(url, params={"key": s.gemini_api_key}, json=payload)
            if resp.status_code >= 400:
                raise classify_status(
                    "gemini", resp.status_code, resp.text[:2000], resp.headers.get("retry-after")
                )
            data = resp.json()
        parts = (
            data.get("candidates", [{}])[0].get("content", {}).get("parts", [])
        )
        return "".join(p.get("text", "") for p in parts).strip()

    @staticmethod
    def _contents(messages: list[dict]) -> list[dict]:
        return [
            {"role": "model" if m["role"] == "assistant" else "user",
             "parts": [{"text": m["content"]}]}
            for m in messages if m["role"] != "system"
        ]

    async def stream_turn(self, system, messages, tools, scratch):
        """One model step with function calling. Text streams as it arrives;
        function calls are collected. The raw model parts are returned so the
        next round can echo them back untouched (Gemini 3 requires its
        thought signatures to be passed back with function calls)."""
        s = get_settings()
        payload: dict = {"contents": self._contents(messages) + scratch}
        if system:
            payload["system_instruction"] = {"parts": [{"text": system}]}
        if tools:
            payload["tools"] = [{"function_declarations": tools}]
        url = f"{_BASE}/{self.model}:streamGenerateContent"
        if cfg := _gen_config():
            payload["generationConfig"] = cfg
        raw_parts: list[dict] = []
        async with httpx.AsyncClient(timeout=_TURN_TIMEOUT) as client:
            for attempt in (0, 1):
                async with client.stream(
                    "POST", url, params={"key": s.gemini_api_key, "alt": "sse"}, json=payload
                ) as resp:
                    if resp.status_code >= 400:
                        body = (await resp.aread()).decode(errors="replace")[:2000]
                        if (
                            attempt == 0 and resp.status_code == 400
                            and "generationConfig" in payload and "think" in body.lower()
                        ):
                            payload.pop("generationConfig")  # this model has no such knob
                            continue
                        raise classify_status(
                            "gemini", resp.status_code, body, resp.headers.get("retry-after")
                        )
                    async for line in resp.aiter_lines():
                        if not line.startswith("data:"):
                            continue
                        data = line[5:].strip()
                        if not data or data == "[DONE]":
                            continue
                        try:
                            chunk = json.loads(data)
                        except json.JSONDecodeError:
                            continue
                        cand = (chunk.get("candidates") or [{}])[0]
                        for part in (cand.get("content") or {}).get("parts", []):
                            raw_parts.append(part)
                            if part.get("thought"):
                                continue
                            if text := part.get("text"):
                                yield "text", text
                            if fc := part.get("functionCall"):
                                yield "call", {
                                    "name": fc.get("name", ""),
                                    "args": fc.get("args") or {},
                                    "id": fc.get("id"),
                                }
                    break
        yield "raw", raw_parts

    def record_round(self, scratch, raw, calls, results):
        scratch.append({"role": "model", "parts": raw})
        responses = []
        for call, result in zip(calls, results):
            fr: dict = {"name": call["name"], "response": {"result": result}}
            if call.get("id"):
                fr["id"] = call["id"]
            responses.append({"functionResponse": fr})
        scratch.append({"role": "user", "parts": responses})

    async def stream_chat(self, messages: list[dict]) -> AsyncIterator[str]:
        s = get_settings()
        system = "\n".join(m["content"] for m in messages if m["role"] == "system")
        contents = self._contents(messages)
        payload: dict = {"contents": contents}
        if system:
            payload["system_instruction"] = {"parts": [{"text": system}]}

        url = f"{_BASE}/{self.model}:streamGenerateContent"
        async with httpx.AsyncClient(timeout=_TURN_TIMEOUT) as client:
            async with client.stream(
                "POST", url,
                params={"key": s.gemini_api_key, "alt": "sse"},
                json=payload,
            ) as resp:
                if resp.status_code >= 400:
                    body = (await resp.aread()).decode(errors="replace")[:2000]
                    raise classify_status(
                        "gemini", resp.status_code, body, resp.headers.get("retry-after")
                    )
                async for line in resp.aiter_lines():
                    if not line.startswith("data:"):
                        continue
                    data = line[5:].strip()
                    if not data or data == "[DONE]":
                        continue
                    try:
                        chunk = json.loads(data)
                        for part in (
                            chunk.get("candidates", [{}])[0]
                            .get("content", {}).get("parts", [])
                        ):
                            if text := part.get("text"):
                                yield text
                    except (json.JSONDecodeError, IndexError, KeyError):
                        continue

import json
from collections.abc import AsyncIterator

import httpx

from app.core.config import get_settings
from app.providers.base import (
    _TURN_TIMEOUT,
    ModelProvider,
    ProviderUnavailable,
    classify_status,
)

def _placeholder(k: str) -> bool:
    return not k or k.startswith(("CHANGE_ME", "PASTE_"))


class OpenAIProvider(ModelProvider):
    """OpenAI Chat Completions. Groq and Cloudflare Workers AI speak the same
    wire format, so they subclass this and only override the hooks below."""

    name = "openai"
    supports_tools = True

    # ---- hooks -----------------------------------------------------------
    def _key(self) -> str:
        return get_settings().openai_api_key

    def _model(self) -> str:
        return get_settings().openai_model

    def _chat_url(self) -> str:
        return "https://api.openai.com/v1/chat/completions"

    def _stt(self) -> tuple[str, str] | None:
        """(url, model) for Whisper speech-to-text, or None if unsupported."""
        return (
            "https://api.openai.com/v1/audio/transcriptions",
            get_settings().openai_stt_model,
        )

    def _headers(self) -> dict:
        return {"Authorization": f"Bearer {self._key()}"}

    # ---- shared ----------------------------------------------------------
    def configured(self) -> bool:
        return not _placeholder(self._key())

    async def _check(self, resp: httpx.Response) -> None:
        if resp.status_code >= 400:
            body = (await resp.aread()).decode(errors="replace")[:2000]
            raise classify_status(
                self.name, resp.status_code, body, resp.headers.get("retry-after")
            )

    async def transcribe(self, audio: bytes, mime_type: str) -> str:
        """Speech-to-text fallback when Gemini is unavailable."""
        stt = self._stt()
        if stt is None:
            raise ProviderUnavailable(self.name, "no speech support", 3600.0)
        url, model = stt
        async with httpx.AsyncClient(timeout=60) as client:
            resp = await client.post(
                url,
                headers=self._headers(),
                files={"file": ("voice.wav", audio, mime_type or "audio/wav")},
                data={"model": model},
            )
        if resp.status_code >= 400:
            raise classify_status(
                self.name, resp.status_code, resp.text[:2000], resp.headers.get("retry-after")
            )
        return str(resp.json().get("text", "")).strip()

    # ------------------------------------------------------------ plain chat

    async def stream_chat(self, messages: list[dict]) -> AsyncIterator[str]:
        async with httpx.AsyncClient(timeout=_TURN_TIMEOUT) as client:
            async with client.stream(
                "POST",
                self._chat_url(),
                headers=self._headers(),
                json={
                    "model": self._model(),
                    "stream": True,
                    "messages": [
                        {"role": m["role"], "content": m["content"]}
                        for m in messages
                    ],
                },
            ) as resp:
                await self._check(resp)
                async for line in resp.aiter_lines():
                    if not line.startswith("data:"):
                        continue
                    data = line[5:].strip()
                    if data == "[DONE]":
                        break
                    try:
                        chunk = json.loads(data)
                        delta = (
                            chunk.get("choices", [{}])[0]
                            .get("delta", {}).get("content")
                        )
                        if delta:
                            yield delta
                    except (json.JSONDecodeError, IndexError, KeyError):
                        continue

    # ------------------------------------------------------- tool-calling turn

    @staticmethod
    def _tools(decls: list[dict]) -> list[dict]:
        return [
            {
                "type": "function",
                "function": {
                    "name": d["name"],
                    "description": d["description"],
                    "parameters": d.get("parameters")
                    or {"type": "object", "properties": {}},
                },
            }
            for d in decls
        ]

    async def stream_turn(self, system, messages, tools, scratch):
        """One model step with function calling (Chat Completions, streamed).
        Text is yielded as it arrives; tool calls are assembled from fragments."""
        msgs = [{"role": "system", "content": system}] if system else []
        msgs += [
            {"role": m["role"], "content": m["content"]}
            for m in messages if m["role"] != "system"
        ]
        msgs += scratch
        payload: dict = {"model": self._model(), "stream": True, "messages": msgs}
        if tools:
            payload["tools"] = self._tools(tools)

        text_parts: list[str] = []
        acc: dict[int, dict] = {}
        async with httpx.AsyncClient(timeout=_TURN_TIMEOUT) as client:
            async with client.stream(
                "POST", self._chat_url(),
                headers=self._headers(),
                json=payload,
            ) as resp:
                await self._check(resp)
                async for line in resp.aiter_lines():
                    if not line.startswith("data:"):
                        continue
                    data = line[5:].strip()
                    if data == "[DONE]":
                        break
                    try:
                        delta = (json.loads(data).get("choices") or [{}])[0].get("delta") or {}
                    except json.JSONDecodeError:
                        continue
                    if content := delta.get("content"):
                        text_parts.append(content)
                        yield "text", content
                    for tc in delta.get("tool_calls") or []:
                        slot = acc.setdefault(
                            tc.get("index", 0), {"id": "", "name": "", "args": ""}
                        )
                        if tc.get("id"):
                            slot["id"] = tc["id"]
                        fn = tc.get("function") or {}
                        if fn.get("name"):
                            slot["name"] += fn["name"]
                        if fn.get("arguments"):
                            slot["args"] += fn["arguments"]

        for i in sorted(acc):
            slot = acc[i]
            try:
                args = json.loads(slot["args"]) if slot["args"].strip() else {}
            except json.JSONDecodeError:
                args = {}
            if not isinstance(args, dict):
                args = {}
            yield "call", {"name": slot["name"], "args": args, "id": slot["id"] or f"call_{i}"}
        yield "raw", {"text": "".join(text_parts)}

    def record_round(self, scratch, raw, calls, results):
        text = raw.get("text") if isinstance(raw, dict) else ""
        scratch.append({
            "role": "assistant",
            "content": text or "",
            "tool_calls": [
                {
                    "id": c["id"],
                    "type": "function",
                    "function": {"name": c["name"], "arguments": json.dumps(c["args"])},
                }
                for c in calls
            ],
        })
        for c, result in zip(calls, results):
            scratch.append({"role": "tool", "tool_call_id": c["id"], "content": result})

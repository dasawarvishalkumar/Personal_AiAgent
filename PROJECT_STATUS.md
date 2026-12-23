# vyuan — Project Status

**Product:** vyuan — personal AI voice assistant & agent (formerly "MitraVeda AI" in the blueprint).
**Owner's intent:** ChatGPT-style personal assistant on Android that chats, speaks, and executes
phone-level tasks (calls, messages, mail, search, YouTube) through legitimate Android APIs.

## Environment (inspected 2026-12-17)

| Tool | Status |
|---|---|
| macOS | 27.2.1, Apple Silicon (arm64), **8 GB RAM** |
| Flutter | 3.41.6 stable, Dart 3.11.4 |
| Python | 3.13 (homebrew) — `backend/.venv` rebuilt on it 2026-12-17; 3.14 is not installed |
| Java | 17.0.16 (Android builds OK) |
| uv | NOT installed — using `venv` + `pip` instead |
| Docker | NOT installed — PostgreSQL unavailable; **SQLite used for MVP** |
| Ollama | NOT installed — local model support is coded but inactive until installed |
| Xcode | CLI tools present |

## Chosen providers (per owner)

1. **Gemini** — primary cloud model (`GEMINI_API_KEY` placeholder, owner supplies key).
2. **OpenAI** — cloud fallback (`OPENAI_API_KEY` placeholder).
3. **Ollama** — local/private lane; inactive until Ollama is installed. 8 GB RAM → use ~3B models.
4. **mock** — deterministic provider for tests and offline dev.

## Milestone progress

- [x] Repo docs, decisions, platform-limitation analysis
- [x] Milestone 1 — backend skeleton (FastAPI, /health, provider router, SQLite, action contract)
- [x] Milestone 1 — Flutter shell (Riverpod, go_router, chat screen, API client)
- [x] Android device-action layer (permissions, MethodChannel, intents, call screening, notification listener)
- [x] Milestone 2 — device pairing (one-time codes), bearer auth, token rotate/revoke, pair screen, retry/error states
- [x] Gemini live — `gemini-3-flash-preview` verified streaming end-to-end (key in backend/.env)
- [x] Milestone 4 (partial) — voice: push-to-talk record → Gemini STT → editable transcript;
      TTS read-aloud per message + optional auto-speak; mic foreground service
- [x] Security pass — rate limits, pairing lockout, audit log, action expiry/replay
      protection, arg validation, token TTL, body cap, security headers
- [x] Milestone 3 — user-controlled memory: propose→approve→inject, sensitive guard,
      Memory screen (pending/saved, edit, delete, export), forget by voice/text
- [x] Milestone 5 — tasks & reminders: tasks table + CRUD API, due-time parsing
      ("in 30 min", "at 6pm", "tomorrow", "evening"), on-device scheduling via
      flutter_local_notifications (inexact alarm), backend mirror, Tasks screen
- [x] Voice assistant UX — "hey vyuan" in-app wake phrase (speech_to_text loop),
      voice auto-send, auto-execution of tier-1 actions, assistant-app launch
      (long-press home), app-name→package open_app intents
- [x] **Agent upgrade (2026-12-17)** — Gemini function-calling loop replaces the regex planner for
      tool-capable providers: plan → call tool → see result → continue (max 8 steps). 22 tools:
      11 original device actions + contacts lookup, calendar read, notification read (OTP-redacted),
      battery, navigate, alarm, timer, flashlight, volume, clipboard, calendar-event; server tools for
      tasks (create/list/complete), memory (propose-only) and clock. Phone reports every result back
      (`POST /api/v1/actions/{id}/result`), user denials included. Regex planner kept as the
      offline/mock/OpenAI/Ollama fallback. Verified live against Gemini (contact lookup → dial chain).
- [x] **Voice upgrade (2026-12-17)** — silence detection (auto-stop after you pause, adaptive noise
      floor), replies spoken sentence-by-sentence while streaming, tap-to-interrupt (barge-in),
      markdown/URL/emoji stripping for TTS, Hindi voice switch for Devanagari text, follow-up
      listening after each spoken reply (conversation mode, foreground only), spoken-style replies
      in voice mode, live agent status ("Checking contacts…"), confirmation dialog for tier>=2 actions.
- [x] **Voice fixes (2026-12-18, D20)** — auto end-of-speech via on-device recognizer, live transcript,
      wake-word command assembly fix, hands-free default on + background mic service, accessibility onboarding,
      API key no longer written to logs.
- [x] **Failover (2026-12-18, D21)** — quota/outage on one model is invisible: Gemini → Gemini sibling models →
      OpenAI → offline. 122 backend tests. Verified live: main Gemini model 429 → sibling model finished the full
      YouTube task with no error shown.
- [ ] Milestone 4 (rest) — streaming STT; interrupt playback; Porcupine for
      background wake word (vision declined by owner)
- [ ] Milestone 6 — LangGraph approvals/audit (the in-house loop in services/agent.py covers the core need)
- [x] **Screen-control executor (2026-12-17, D19)** — AccessibilityService: screen_read/tap/type/scroll/key,
      call_phone, native Allow/Cancel overlay for risky taps, Stop pill + FGS notification, app blocklist.
      Live-tested with Gemini + simulated YouTube: picked the real song over an ad/Short/jukebox and verified.
      **Not yet run on a real phone.**
- [ ] Later — real telephony via Twilio/Vapi (owner decision)

## Run commands

Backend:
```bash
cd backend && source .venv/bin/activate && uvicorn app.main:app --reload --port 8000
```
Tests:
```bash
cd backend && .venv/bin/python -m pytest -q      # 93 passing
```
App:
```bash
cd vyuan_agent && flutter run   # Android device/emulator on same Wi-Fi
```

## Known blockers for full vision

- Answering a cellular call with AI audio: impossible for a third-party app (Android hard limit).
- Auto-playing a specific YouTube result: no public intent; app opens search results.
- Auto-sending WhatsApp/Instagram messages: no public API; inline-notification reply is the closest legal path.
- Real inbound/outbound phone calls with the agent: needs telephony service (Twilio/Vapi) — deferred phase.

## Known limits of the agent loop

- Launching another app (dialer, WhatsApp, Maps) backgrounds vyuan; the agent is told to do that last.
  If the SSE stream drops while backgrounded, the final spoken summary may be lost.
- Contacts / calendar / notification text are sent to the cloud model (Gemini) to answer you.
  OTP-like digits in notifications are redacted on-device first.
- Only Gemini does tool-calling today; OpenAI/Ollama run the regex planner.
- Flutter tests: `cd vyuan_agent && flutter test` (8 passing); `flutter analyze` clean; debug APK builds.
- Not yet verified on a physical device: the new Kotlin executors and the VAD thresholds need a
  real-phone pass (mic levels vary by handset).

- **Gemini quota:** each agent step is one API request; a UI task (open → search → read → tap → verify)
  is roughly 5–10. Free-tier keys hit HTTP 429 quickly (it happened during testing). Use a billed key
  or switch `GEMINI_MODEL` to a higher-limit model. The agent degrades to a spoken error, not a crash.

- **Provider status right now (checked 2026-12-18):** `gemini-3-flash-preview` free daily quota exhausted (429);
  OpenAI key returns `insufficient_quota` (no credit on that account) — add billing/credit to use it as a fallback.
  Sibling Gemini models (3.6-flash, 3.1-flash-lite, 3.5-flash-lite) still answer and now take over automatically.
- Optional `.env`: `MODEL_CHAIN=...`, `GEMINI_FALLBACK_MODELS=model1,model2`. For a true offline brain install Ollama.

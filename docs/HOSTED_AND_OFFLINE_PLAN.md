# Hosted backend + offline mode — plan to discuss

**Status:** parked on purpose (decided 2026-12-18). Pick this up directly; the
questions at the bottom are the only things left to decide.

## The goal

vyuan should keep working when:

1. the **laptop is off** or the phone is **not on the home Wi-Fi**, and
2. the phone has **no internet at all**.

Two separate pieces, built in this order:

| Piece | What it gives | Needs internet? |
|---|---|---|
| **A. Hosted backend** (Render / similar) | Phone works anywhere, laptop can be off | Yes (phone → server → model API) |
| **B. Offline mode** (on-device models) | Basic commands work with no connection at all | No |

## Where things stand today

Everything "smart" runs on the laptop (`backend/`, FastAPI, `0.0.0.0:8000`):

- Understanding the command + planning tool calls (the agent loop in `app/services/agent.py`)
- Calling the LLM (Gemini; Groq / Cloudflare / OpenAI as failover) — over the internet
- Speech-to-text for the watch / speaker-mode mic (`app/services/speech.py`)
- Weather + news feed, memory, tasks, SQLite database

The phone only executes the steps (Kotlin `DeviceActions`, accessibility service).

**Already works offline on the phone:** "hey buddy" detection (Vosk, on-device),
and the incoming-call prompt *only* when using the phone's own mic and the
Android offline speech pack is installed.

**Fails offline / off-LAN:** every task. Voice from the watch (needs backend STT).

## Piece A — hosted backend

### Host choice
- **Vercel: not a good fit.** Serverless functions time out, don't keep an SSE
  stream open for long, have no persistent disk (SQLite), and the agent keeps
  in-memory state (ActionBus: phone results waiting for the agent). 
- **Render / Railway / Fly.io: fits.** A normal long-running web service.
  Render free tier sleeps after ~15 min idle (first request is slow, ~30–60 s);
  a small paid instance (~$7/mo) stays awake. Decide if the cold start is OK.

### What must change before deploying
1. **Database:** SQLite file → managed Postgres (`DATABASE_URL` already supports
   `postgresql+asyncpg://`). Free-tier disks are wiped on redeploy.
2. **Secrets:** API keys (Gemini, Groq, Cloudflare, OpenAI) go in the host's
   environment settings, never in the repo. The `.env` currently holds real
   keys — rotate them before anything is pushed to a git remote.
3. **Pairing / security (important):**
   - `LAN_AUTO_PAIR` must be **false** on a public server (it trusts "private
     network" callers; on a public host that is meaningless and unsafe).
   - Pairing codes are minted from `127.0.0.1` only. On a host there is no
     localhost → need an owner-only way to mint a code (admin secret in an env
     var + a CLI/endpoint, or a one-time pairing link).
   - HTTPS is mandatory (the host gives it). Phone currently allows plain HTTP;
     tighten once hosted.
   - Rate limits / lockout are in-memory → fine for one instance, not several.
4. **Single instance only** at first (in-memory ActionBus, rate limiter, circuit
   breaker). Scaling out needs Redis for those.
5. **App side:** a "Backend URL" that survives (LAN discovery stays as the home
   fallback). Prefer: try hosted URL first, then LAN.
6. **Phone ↔ backend latency:** each agent step is a round trip to the server;
   pick a region close to India (Singapore / Mumbai if offered).

### Alternative that keeps the laptop
Tailscale (private VPN) → phone reaches the laptop anywhere. Cheap, quick, but
laptop must be on. Fine as a stop-gap.

## Piece B — offline mode (phone has no internet)

Realistic target: **a hybrid.** Online → hosted agent (smart). Offline → a small
on-device layer that handles common commands. Full "any task" intelligence
offline on this phone is not realistic (see hardware).

### Hardware reality
Galaxy M31 (Exynos 9611, 6 GB RAM, Android 12). A small LLM (1–2 B parameters,
4-bit) runs at only a few tokens/second here and uses most of the free RAM.
Usable for short commands, not long reasoning or multi-step planning.
(Gemini Nano / AICore is not available on this phone.)

### Building blocks
1. **Offline speech-to-text:** 
   - Phone mic: Android on-device recognizer + downloaded offline language pack
     (Google speech services → offline languages). Zero code, just setup.
   - Watch / speaker-mode mic (our own recorder): needs an on-device STT —
     Vosk (already in the app; larger English-India model for better accuracy)
     or whisper.cpp (better, heavier).
2. **Rule-based command layer (cheap, fast, no model):** parse the common
   commands directly into existing device actions — open app, call a contact,
   send a WhatsApp/SMS, camera/selfie, flashlight, volume, alarm/timer, play
   music in an app, answer/reject call. Covers most daily use and works in
   milliseconds.
3. **Small on-device LLM (optional, later):** llama.cpp / MLC with Qwen2.5-1.5B or
   Gemma-2B class model, constrained to emit the same tool-call JSON as the
   backend, for commands the rules don't match. 
4. **Offline TTS:** Google TTS with the Indian-English voice downloaded.

### What stays online-only
Weather, news, web questions, anything needing live data; long multi-step agent
tasks; high-accuracy transcription of mixed languages.

### Routing logic
`reachable hosted backend?` → yes: use it. No → rules → (small LLM) → otherwise
say "I need internet for that".

## Suggested order
1. Rotate keys; deploy backend to Render + Postgres; new admin pairing; HTTPS.
2. App: hosted-URL-first connection logic.
3. Offline STT for the watch/speaker mic path (Vosk India model).
4. Rule-based offline command layer (biggest offline win, lowest effort).
5. Evaluate an on-device LLM only if rules aren't enough.

## Questions to settle when we resume
- Render paid (always awake) vs free (sleeps, slow first request)?
- Region (Singapore vs Mumbai) and budget?
- Which offline commands matter most (list the top ~10 you use daily)?
- OK to say "needs internet" for open-ended questions while offline?
- Keep LAN auto-pair for home use, or move fully to code-based pairing?
- Do we want data (memory/tasks) to live on the server only, or also cached on the phone?

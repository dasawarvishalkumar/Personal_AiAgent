# vyuan — Personal AI Voice Agent for Android

vyuan is a personal AI assistant that **chats, speaks and acts on your phone**. Say "hey vyuan" or
type a request, and an AI agent plans the steps, calls tools, and carries out real phone tasks
(calls, messages, alarms, navigation, search, reminders) through standard Android APIs.

It has two parts:

| Part | Folder | Stack |
|---|---|---|
| Mobile app (frontend) | `vyuan_agent/` | Flutter, Riverpod, go_router, Kotlin (Android services) |
| AI agent API (backend) | `backend/` | Python, FastAPI, SQLAlchemy, SQLite |

> **Safety principle:** the AI model only *proposes* actions. The backend validates and risk-tags
> every action, and the phone executes it, asking the user first for anything sensitive.

## What it can do

- **Chat and voice:** streaming replies, push-to-talk, a "hey vyuan" wake phrase, spoken replies
  sentence by sentence, interruption by tapping, and Hindi voice switching for Devanagari text.
- **Agent loop:** the model plans, calls a tool, reads the result and continues, for up to 8 steps.
- **22 tools:**
  - Device tools: dial a call, send an SMS, find a contact, read the calendar, create a calendar
    event, read notifications (OTP-redacted), set an alarm or timer, navigate, open an app or URL,
    compose an email, open a WhatsApp chat, flashlight, volume, clipboard, battery status.
  - Server tools: tasks (create, list, complete), memory (propose only) and clock.
- **User-controlled memory:** the agent *proposes* a memory, you approve it, and only then is it
  used. You can edit, delete or export memories, or ask it to forget by voice or text.
- **Tasks and reminders:** natural due times ("in 30 min", "at 6pm", "tomorrow evening") with
  on-device notifications.
- **Model failover:** Gemini first, with OpenAI, Groq, Cloudflare, Ollama (local) or a mock provider
  as fallbacks.

## Architecture

```
          ANDROID APP (Flutter + Kotlin)
  Chat | Voice | Device actions | Memory | Tasks
                     |
           HTTPS / HTTP + SSE (streaming)
                     |
            FastAPI backend (backend/)
   auth | conversations | agent loop | tools | actions
                     |
        +------------+-------------+
        |            |             |
  Model router   Action        SQLite
  Gemini | OpenAI  registry     (SQLAlchemy)
  Groq | Ollama    (typed +
  Cloudflare|mock   risk-tiered)
```

**Request flow**

1. The user speaks or types a request in the app.
2. The backend runs the agent loop with the chosen model and the tool list.
3. Server tools (tasks, memory, clock) run on the backend. Device tools are sent to the phone as
   typed `AgentAction` events over SSE.
4. The phone checks its policy, asks the user to confirm risky actions, executes the action through
   Android intents and services, and reports the result back with
   `POST /api/v1/actions/{id}/result`.
5. The agent reads the result and continues, or replies.

**Risk tiers:** 0 read-only, 1 reversible, 2 external communication (needs confirmation),
3 destructive, 4 financial.

## Security

- Device pairing with one-time codes, bearer tokens with a limited lifetime, and token revoke and refresh.
- Rate limits, pairing lockout, an audit log, and a request body size cap.
- Actions carry a unique id and expiry, so a captured action cannot be replayed.
- Action arguments are re-validated on the server, so the model's output is never trusted.
- Notification text is OTP-redacted before it reaches the model.
- Secrets live in `.env`, which is never committed. API keys are kept out of logs.

## Tech stack

- **App:** Flutter 3, Dart, Riverpod, go_router, dio, `speech_to_text`, `flutter_tts`, `record`,
  `flutter_local_notifications`, `flutter_secure_storage`, plus native Kotlin services (accessibility,
  call screening, notification listener, wake word, foreground services).
- **Backend:** Python 3.13, FastAPI, Uvicorn, SQLAlchemy (async) with SQLite, Pydantic, httpx.
- **AI:** Google Gemini (function calling), with OpenAI, Groq, Cloudflare Workers AI and Ollama as alternatives.

## Setup

### Prerequisites

- Flutter SDK (stable) and Android Studio or Android SDK, Java 17
- Python 3.13
- A Gemini API key (free tier works). You can also run with `MODEL_PROVIDER=mock` and no key.

### 1. Run the backend

```bash
cd backend
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt

cp .env.example .env        # then edit .env: set GEMINI_API_KEY and a long random AUTH_SECRET
uvicorn app.main:app --host 0.0.0.0 --port 8000
```

Check it: open `http://127.0.0.1:8000/health`.

Run the tests: `pytest`

### 2. Run the app

```bash
cd vyuan_agent
flutter pub get
flutter run
```

- On the **Android emulator** the app reaches the backend at `http://10.0.2.2:8000` by default.
- On a **physical phone**, open Settings in the app and set the backend URL to your computer's LAN
  address, for example `http://192.168.x.x:8000`. Phone and computer must be on the same Wi-Fi.
- Pair the phone with the backend using the pairing code, then grant the permissions the app asks for.

### Environment variables (backend)

| Variable | Purpose |
|---|---|
| `MODEL_PROVIDER` | `gemini`, `openai`, `groq`, `cloudflare`, `ollama` or `mock` |
| `MODEL_FALLBACK_PROVIDER` | Provider to use if the main one fails |
| `GEMINI_API_KEY` / `OPENAI_API_KEY` | Provider keys (never commit real values) |
| `AUTH_SECRET` | Long random string used to sign tokens |
| `DATABASE_URL` | SQLite by default; Postgres is supported through an async URL |
| `API_HOST` / `API_PORT` | Bind address and port |

See `backend/.env.example` for the full list.

## Deploying the backend

The backend is a standard FastAPI app. On Render, Railway or Google Cloud Run:

- **Build command:** `pip install -r requirements.txt`
- **Start command:** `uvicorn app.main:app --host 0.0.0.0 --port $PORT`
- Set the environment variables above in the platform's settings panel.
- SQLite data can be lost when a host restarts. Use a hosted Postgres database for anything lasting.

Then enter the public HTTPS URL as the backend URL in the app's Settings.

## API overview

All routes except `/health` and pairing require a bearer token.

| Method | Route | Purpose |
|---|---|---|
| GET | `/health` | Health check |
| POST | `/api/v1/auth/pairing-code`, `/pair`, `/refresh`, `/revoke` | Device pairing and tokens |
| GET | `/api/v1/providers` | Available model providers |
| POST/GET | `/api/v1/conversations` | Create and list conversations |
| POST | `/api/v1/conversations/{id}/messages` | Send a message and stream the agent's reply (SSE) |
| POST | `/api/v1/stt` | Speech to text |
| POST | `/api/v1/actions/{id}/result` | Phone reports a device action result |
| GET/POST/PATCH/DELETE | `/api/v1/memories` | User-controlled memory |
| GET/POST/PATCH/DELETE | `/api/v1/tasks` | Tasks and reminders |
| GET | `/api/v1/feed` | Home feed |

## Project structure

```
backend/
  app/
    api/         routes and auth
    services/    agent loop, tools, memory, planner, failover
    providers/   Gemini, OpenAI, Groq, Cloudflare, Ollama, mock
    actions/     typed action contract and risk tiers
    security/    middleware and rate limiting
  tests/
vyuan_agent/
  lib/
    core/        API client, auth, voice, wake word, reminders
    features/    chat, memory, tasks, settings, pairing
    app/         router and UI
  android/       Kotlin services for device actions
docs/            architecture, platform limits, hosting plan
```

## Limitations

- Android only. iOS does not allow this kind of device control.
- Some actions open the system screen and need the user to tap, because Android does not allow
  silent control for them.
- The app talks to a backend you run yourself, so it needs a reachable server.

## Demo and screenshots

- Demo video: _add link_
- Screenshots: _add images to `docs/screenshots/` and link them here_

## Author

Built solo by **dasawarvishalkumar**: Flutter app, Android services, FastAPI backend and the AI agent workflow.

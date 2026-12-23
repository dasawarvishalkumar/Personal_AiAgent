# vyuan — Architecture

```
            ANDROID (vyuan_agent, Flutter)
   Chat | Voice PTT | Device Actions | Memory | Tasks
                    |
        HTTP + SSE (same Wi-Fi / tunnel)
                    |
            FastAPI backend (backend/)
   /health | /conversations | /chat stream | /actions
                    |
        +-----------+-----------+-----------+
        |           |           |           |
   Model Router   Action      SQLite     (later:
   gemini|openai| Registry   (SQLAlch.)  LangGraph,
   ollama|mock    (typed)                pgvector, Gmail)
        |
   Android executes typed actions via MethodChannel:
   Intents / CallScreening / NotificationListener
```

## Key boundary

The LLM **proposes**, the backend **validates & risk-tags**, the **phone executes** after the
policy check (and user confirmation for tier ≥2). The model never runs intents directly.

## Action contract (v1)

Backend streams `AgentAction` objects inside SSE events `action.proposed`:

```json
{ "type": "web_search", "args": {"query": "..."},
  "risk_level": 0, "requires_confirmation": false, "label": "Search Google for ..." }
```

Agent loop: model ⇄ tools (see DECISIONS D17). Device tools additionally carry `await_result: true`;
the phone answers with `POST /api/v1/actions/{action_id}/result {ok, result}`. Other SSE events:
`agent.step {tool,state}`, `message.delta`, `memory.*`, `error`.

Types: `web_search`, `youtube_search`, `open_url`, `open_app`, `compose_email`,
`open_whatsapp_chat`, `dial_call`, `reject_call_sms`, `notification_reply`,
`create_reminder`, `send_sms`, `find_contact`, `read_calendar`, `read_notifications`,
`battery_status`, `navigate`, `set_alarm`, `set_timer`, `flashlight`, `set_volume`,
`copy_to_clipboard`, `create_calendar_event`. App acknowledges each via `action.completed`.

## Layout

```
AI_Agent/
├── backend/            FastAPI + SQLAlchemy + provider router
│   └── app/{api,core,db,models,providers,actions,services}
├── vyuan_agent/        Flutter app
│   ├── lib/{app,core,features}
│   └── android/.../vyuan/  Kotlin: channel, services, permissions
└── docs/
```

## Providers

`ModelProvider` interface → `gemini` (primary), `openai` (fallback), `ollama` (local, pending install), `mock` (tests). Selection via `MODEL_PROVIDER` env or per-request `provider` field; private content stays local when `privacy_mode=local`.

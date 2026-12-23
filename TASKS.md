# TASKS — vyuan

## Now (Milestone 1/2)
- [x] Docs: status, decisions, platform limitations, architecture
- [x] Backend skeleton: FastAPI, config, health, provider router (gemini/openai/ollama/mock)
- [x] SQLite persistence + conversation/message models
- [x] Streaming chat endpoint (SSE) emitting text deltas + `agent_actions`
- [x] AgentAction schema + server-side validation + risk tiers
- [x] Flutter shell: Riverpod, go_router, chat screen, streaming client
- [x] Android: all legitimate permissions declared/requested
- [x] Android: MethodChannel executing device actions (search/mailto/wa.me/youtube/dial/open-app)
- [x] CallScreeningService (detect/reject/reject+SMS) + NotificationListenerService (inline reply)
- [x] Backend pytest suite green (81 passing, Python 3.13 venv)
- [x] flutter analyze clean; debug APK builds (device run still to do)
- [x] Device pairing (one-time code) + bearer token auth + rotate/revoke
- [x] Pair screen + secure token storage + retry/error states
- [x] Gemini wired and verified (gemini-3-flash-preview)
- [x] Voice MVP: push-to-talk → /api/v1/stt (Gemini) → editable transcript;
      TTS read-aloud + auto-speak toggle; mic foreground service

## Next
- [x] Wake word: "hey vyuan" in-app listening (speech_to_text loop) + ASSIST
      intent for system-assistant gesture; Porcupine needed for background wake
- [x] Automation UX: voice auto-send, auto-execute tier-1 actions, voice-turn auto-speak
- [ ] TLS/VPN access mode for use outside home Wi-Fi (Tailscale or Caddy+domain)
- [ ] Approval replay store on device (executed action_id dedup)
- ~~Vision: camera/gallery → Gemini image understanding~~ (owner: no image scanning)
- [ ] Voice upgrade: streaming STT, interrupt TTS playback, VAD
- [x] Memory: propose/approve/edit/delete/export; sensitive-content guard;
      approved facts injected into system prompt
- [ ] Runtime permission UX (denial states, rationale screens)
- [ ] Notification-access onboarding flow (system settings deep link)
- [x] Tasks/reminders: CRUD API + due-time parsing + flutter_local_notifications
      (inexact alarm, coreLibraryDesugaring enabled) + Tasks screen + backend mirror
- [ ] Foreground voice service (mic type, visible indicator)

## Later
- [ ] LangGraph graph w/ checkpoints + approval cards
- [ ] Gmail/Calendar OAuth adapters
- [ ] RAG on uploaded docs (embedding provider abstraction)
- [ ] Ollama install + 3B model benchmark on 8 GB RAM
- [ ] Real telephony phase (Twilio/Vapi) — owner decision
- [ ] iOS build pass

## Agent/voice upgrade follow-ups
- [ ] On-device test pass: contacts/calendar/alarm/flashlight/volume executors; tune VAD thresholds
- [ ] Voice yes/no for confirmation dialogs (currently tap)
- [ ] Gemini Live (bidirectional audio) for sub-second voice
- [ ] Tool-calling for OpenAI/Ollama providers
- [ ] Web-grounded answers (search tool) for factual questions
- [x] Accessibility-service executor (D19) — device test pending
- [ ] Real-phone pass: enable accessibility, run 'play X on YouTube', 'call <contact>', 'send WhatsApp'
- [ ] Retry/backoff on Gemini 429/503; batch/parallel tool calls to cut request count
- [ ] Background wake word (Porcupine) so "hey vyuan" works with another app in front
- [ ] Cloud/VPN backend so the agent works away from home Wi-Fi
- [ ] Hosted backend (Render) + offline mode (on-device STT / rules / small model) — plan in docs/HOSTED_AND_OFFLINE_PLAN.md (parked)

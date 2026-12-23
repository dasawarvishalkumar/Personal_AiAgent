# DECISIONS — vyuan

### D1. Product renamed MitraVeda → vyuan (2026-12-17)
Owner renamed the assistant. App label, package-visible strings, system prompt, and docs use "vyuan".
Kept blueprint structure otherwise.

### D2. SQLite instead of PostgreSQL for MVP (2026-12-17)
Docker is not installed on the owner machine, so the blueprint's PostgreSQL+pgvector stack can't run.
MVP uses SQLAlchemy + aiosqlite on a local file (`vyuan.db`). The repository layer is kept behind
async SQLAlchemy so a Postgres switch is a URL change. Vector search (pgvector) deferred — RAG will
use a portable embedding store when reached.

### D3. venv+pip instead of uv (2026-12-17)
`uv` not installed; used stdlib `venv` + pinned `requirements.txt`. Revisit if owner installs uv.

### D4. Provider order: Gemini primary, OpenAI fallback, Ollama local, mock for tests (2026-12-17)
Per owner. `CLOUD_LLM_PROVIDER=gemini`. Ollama remains first-class for private/local routing once installed.

### D5. Agent actions execute on the phone, never in the backend (2026-12-17)
The LLM/backend emits **typed action payloads** (`AgentAction` schema: `web_search`, `compose_email`,
`open_whatsapp_chat`, `youtube_search`, `dial_call`, `reject_call_sms`, `notification_reply`, `open_app`,
`create_reminder`, `open_url`). The Flutter app's Android layer validates and executes them via intents/
services. Backend never holds device capabilities — it only proposes actions. Every action has
`risk_level` + `requires_confirmation` per the blueprint's tier model.

### D6. Call handling = CallScreeningService, not call answering (2026-12-17)
Third-party apps cannot answer cellular calls or inject audio into them. Implemented: incoming-call
screening (shows caller to agent), reject, and reject+SMS. "Pick up and talk for me" is documented as
a platform limitation; the future path is a real telephony number (Twilio/Vapi) in a later phase.

### D7. Message replies = NotificationListenerService + RemoteInput (2026-12-17)
Replying inside WhatsApp's notification inline-reply is the only legal automation path (same mechanism
auto-reply apps use). User must explicitly grant notification access in system settings; feature is
opt-in. Apps without inline reply (e.g. Instagram DMs) fall back to opening a pre-filled chat deep link.

### D8. Email = mailto compose intent first; Gmail API later (2026-12-17)
`mailto:` opens the mail app fully composed (user taps send — a human-in-the-loop approval).
True silent send requires Gmail OAuth (blueprint Phase 2).

### D9. No accessibility service, no hidden recording, no always-listening (2026-12-17) — accessibility part SUPERSEDED by D19
Per blueprint rule 12 and Play policy. Voice capture is user-invoked with a visible indicator.
Foreground service (mic type) only while a voice session is active.

### D10. Device auth = one-time pairing codes + revocable opaque tokens (2026-12-17)
`POST /api/v1/auth/pairing-code` (loopback-only) mints a 6-digit, single-use, 5-min code.
Phone exchanges it at `/pair` for `device_id.secret` stored sha256-hashed server-side.
`/refresh` rotates (old token dies instantly); `/revoke` kills access. App stores the token
in Keychain/Keystore via flutter_secure_storage (SharedPreferences fallback off-device).
JWT/refresh-expiry hardening can come later — single-user scope keeps opaque tokens adequate.

### D11. Default Gemini model = gemini-3-flash-preview (2026-12-17)
`gemini-2.0-flash` is retired (404). Live-listed the owner's key — chose the newest flash.
Stable alternative: `gemini-2.5-flash` in backend/.env if preview limits hit.

### D12. permission_handler pinned to ^11.3.1 (2026-12-17)
v13 resolves permission_handler_android 14.1.1, whose Gradle script uses a `kotlin {}`
block without applying the Kotlin plugin — broken build. v11 pulls android plugin 12.1.0 (works).

### D14. Security layers added (2026-12-17)
- In-memory sliding-window rate limits per IP+route (pair 10/min, stt 30/min, default 240/min).
- PairLockout: 5 failed codes → exponential lock (60s→doubling).
- `audit_events` table: pairing/refresh/revoke/STT/action-proposal trail at GET /api/v1/auth/audit.
- AgentAction gains action_id + expires_at (120s) — replayed/captured proposals are refused on-device.
- Arg validation: open_url http/https only, email regex, phone pattern, package-name pattern.
- Device tokens get 90-day expiry (rotate via /refresh); SQLite naive-datetime normalization.
- Global 12MB body cap; nosniff/no-store/frame-deny headers; no-TLS startup warning for non-loopback binds.

### D15. No vision/image input; reminders scheduled on-device (2026-12-17)
Owner declined camera/image scanning — vision milestone dropped.
Reminders (M5): `flutter_local_notifications` v20 schedules **inexact** alarms on-device
(no SCHEDULE_EXACT_ALARM / USE_EXACT_ALARM restricted perms); backend `tasks` table is a
mirror so open tasks appear in the Tasks screen and in the agent's system-prompt context.
Plugin requires `isCoreLibraryDesugaringEnabled = true` + `desugar_jdk_libs:2.1.5` in
app/build.gradle.kts. `create_reminder` actions execute on-device then mirror to backend.

### D16. Wake phrase = in-app speech_to_text loop; tier-1 actions auto-execute (2026-12-17)
"hey vyuan" is implemented with `speech_to_text` in a restart loop, foreground-only
(Android reserves DSP hotword for the default assistant). Phonetic variants of "vyuan"
are matched by regex; bare wake word arms a 10 s command window, wake+command in one
phrase sends directly. Picovoice Porcupine is the documented upgrade path for
background/locked-screen wake. Voice transcripts auto-send (Settings can revert to
edit-first). Tier-1 actions (open_app, web_search, youtube_search, reminders, dial)
auto-execute on proposal; tier-2 (email/WhatsApp/SMS) still needs Review — deliberate
human-in-the-loop per blueprint. MainActivity now handles ASSIST intent so vyuan can
be set as the default assistant app.

### D13. Package name kept `com.example.vyuan_agent` for now (2026-12-17)
Renaming the applicationId is mechanical; deferred until release signing setup.


### D17. Agent = bounded tool-calling loop; phone results round-trip over the SSE session (2026-12-17)
`services/agent.py` runs Gemini function calling: model → tool → result → model, ≤8 steps.
Device tools are still the typed `AgentAction`s (D5): the backend validates, emits `action.proposed`
with `await_result`, and *waits* on an in-memory `ActionBus` future until the phone POSTs
`/api/v1/actions/{id}/result` (owner-device only, single-use). Tier>=2 actions always require an
on-device confirmation dialog (180 s wait); the user's "no" is reported back so the model adapts.
Guards enforced in code: tool whitelist, per-tool arg validation (errors go back to the model to
self-correct), identical-call cutoff, step budget, tool output framed as untrusted data.
Raw Gemini parts are echoed back unchanged (Gemini 3 requires thought signatures). The stream's DB
session commits before waiting so SQLite's write lock is free for the result POST.
The regex planner remains for providers without tool support (offline mode).

### D18. Voice: VAD + streaming TTS + follow-up listening, all foreground (2026-12-17)
Still no hidden/background listening (D9). Silence detection uses the recorder's amplitude stream
with a noise floor calibrated per recording. Replies are spoken per sentence as they stream. After a
spoken voice-turn reply the mic re-opens for a follow-up (6 s no-speech timeout) only while the app is
resumed. Notification text read by the agent is OTP-redacted before leaving the phone.

### D19. Accessibility-service screen control, owner-approved, with native guard rails (2026-12-17)
Owner asked for true agentic behaviour (open YouTube *and play* the song; call a contact; finish tasks
inside other apps). Intents cannot do that, so vyuan now ships `VyuanAccessibilityService` for personal,
sideloaded use (not Play-distributable as is). Tools: screen_read / screen_tap / screen_type /
screen_scroll / screen_key (+ server-side `wait`) and `call_phone` (Telecom placeCall, needs CALL_PHONE).
Guard rails are enforced ON THE PHONE against what is really on screen, not by the prompt:
 - blocklist: banking/UPI/wallet/password-manager/permission-dialog/package-installer apps and vyuan
   itself are never read or operated; password fields are never read or typed into;
 - taps on Send/Pay/Buy/Delete/Submit/Subscribe/Confirm/Install… show a native Allow/Cancel card drawn
   as an accessibility overlay (the model can't see or tap it); 60 s timeout = deny;
 - a visible "vyuan: … Stop" pill + foreground-service notification with Stop; Stop sets a global flag
   so every further action is refused and the Dart stream is cancelled;
 - `call_phone` only dials numbers the user spoke or `find_contact` returned (last-10-digit match),
   so screen/notification text can't smuggle in a number;
 - drafting (compose_email / open_whatsapp_chat / send_sms) no longer asks first — nothing leaves the
   phone until the Send tap, which is the gated step. Step budget raised 8 → 24 for UI tasks.
Android 13+ may show "restricted setting" for sideloaded installs: App info → ⋮ → Allow restricted settings.

### D20. Voice capture: Android recognizer first, "hey vyuan" on by default, background-capable (2026-12-18)
Owner reported the recorder never auto-stopped. Level-based VAD was unreliable across handsets, so the
default capture is now `speech_to_text` (`WakeService.captureOnce`): the recognizer's own end-of-speech
detection (~1.5 s pause), live partial transcript, instant text, no upload. Record + Gemini STT remains
as a fallback/setting, with a floor- and speech-relative VAD. Wake handling no longer sends on the first
partial transcript (it used to send "open" for "hey vyuan open youtube"): it waits for the final result or
1.5 s of quiet; a bare "hey vyuan" says "Yes?" then captures the command. Hands-free defaults ON and holds a
visible mic foreground service (notification has Turn off) so it keeps listening with another app in front;
the mic service is reference-counted between the wake loop and push-to-talk. Activities are launched through
the accessibility service when present, which is exempt from Android's background-start block.
Follow-up listening after a reply stays foreground-only (a song playing in another app must not be
transcribed as commands). Accessibility onboarding: dialog on launch, banner while off, auto-refresh on resume,
and an on-demand prompt when the agent hits a screen tool with the service off.
Also: httpx request logging is capped at WARNING because Gemini's API key is in the URL query string.

### D21. Silent provider failover with circuit breaker; Gemini sibling models; OpenAI tool-calling (2026-12-18)
Owner: quota/limit errors must never reach the user; the assistant must keep working.
`services/failover.py` builds a per-request chain — main Gemini model → Gemini sibling models
(`GEMINI_FALLBACK_MODELS`; quotas are per model, so a sibling usually still has quota) → OpenAI → Ollama
(if reachable) → offline responder (deterministic planner: open apps, searches, calls by number, reminders).
Providers raise `ProviderUnavailable` (429/quota, 5xx, 401/403, 404, timeouts, network, empty first answer);
the failing provider is benched for a cooldown from the response (daily quota 1 h, `retryDelay`/`Retry-After`
honoured, 5xx 30 s, bad key/model 15 min) so later turns skip it instantly, and it returns automatically.
Mid-task failure: the next provider gets a PROGRESS SO FAR note (tool calls + results, and any text already
spoken) because provider-native history (e.g. Gemini thought signatures) can't transfer. OpenAI now supports
streamed function calling so a failover keeps the full agent. STT: Gemini models → OpenAI Whisper → plain
"try again". No `error` SSE event is emitted for provider trouble any more; when every AI is down the user gets a
plain sentence, never provider/quota text. Timeouts: 8 s connect / 30 s between chunks so a hung model is
abandoned fast. The regex planner is now exception-safe ("call Ravi" with no number crashed the offline path).

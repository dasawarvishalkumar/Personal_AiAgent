# Platform Limitations — vyuan

What Android does and does not allow a third-party assistant app to do, and what vyuan does instead.

## Phone calls

| Requested | Reality | Implemented |
|---|---|---|
| "Pick up the call" | Only the **default dialer** can answer; AI audio can't be injected into a cellular call. | `VyuanCallScreeningService` sees the incoming call + caller, can reject it. |
| "Reject with custom message" | Possible: call-screening role + `SEND_SMS`/`respondViaSms`. | Reject + send custom SMS to the caller. |
| Agent makes real phone calls | Device can only **open the dialer pre-dialed**; a human taps call. True AI voice calls need Twilio/Vapi (phone number in the cloud). | `dial_call` opens dialer. Telephony phase deferred. |

## Messaging apps (WhatsApp / Instagram)

| Requested | Reality | Implemented |
|---|---|---|
| Read incoming messages | Only via **NotificationListenerService** (user must explicitly grant "notification access" in Settings). No API reads WhatsApp's DB. | `VyuanNotificationListener` captures sender + text + reply action. |
| Reply to a message | Only via the notification's **inline reply (RemoteInput)** — works on WhatsApp; most Instagram DM notifications don't expose one. | `notification_reply` action sends via RemoteInput. |
| Open chat with a person | `wa.me/<number>?text=…` deep link; Instagram has no public deep link for compose. | `open_whatsapp_chat` opens pre-filled chat (human taps send). |

## Email

| Requested | Reality | Implemented |
|---|---|---|
| "Send mail to X with subject/body" | `mailto:` intent composes fully; **a human must tap send**. Silent send needs Gmail API + OAuth consent. | `compose_email` pre-fills; Gmail API adapter planned (Phase 2). |

## Web & media

| Requested | Reality | Implemented |
|---|---|---|
| Search Google/Chrome | `ACTION_VIEW`/`ACTION_WEB_SEARCH` intent. | `web_search` opens the query. |
| "Play song X on YouTube" | `youtube.com/results?search_query=…` opens results. **No intent can force autoplay** of a specific video; user taps. Same for other apps. | `youtube_search`. |

## Always-on / background

| Requested | Reality | Implemented |
|---|---|---|
| Always listening ("hey vyuan") | Mic from background is blocked (Android 14+). A **mic-type foreground service** may run only while the app was recently in foreground; true DSP hotwords are reserved for the default assistant. | Implemented: (a) in-app wake phrase — `speech_to_text` restart loop spots "hey vyuan" while the app is open (toggle in app bar/Settings); (b) vyuan registers as an **assistant app** (`ACTION_ASSIST`) — long-press home / corner swipe opens vyuan and starts listening immediately. Background wake word would need Picovoice Porcupine (free tier, custom keyword trained in their console) running inside the mic foreground service. |
| Background work (reminders) | `WorkManager` + `RECEIVE_BOOT_COMPLETED` to reschedule. | Boot receiver + local notifications. |
| "Take every permission" | Many are declared+requested (mic, camera, contacts, calendar, notifications, call log, SMS for reject-reply, location optional). No API grants keyboard injection into other apps; accessibility abuse is policy-banned. | All legitimate permissions in manifest + runtime requests. |

## iOS (secondary)

Everything above is stricter: no notification listener, no call screening equivalent for third parties,
no background mic. iOS version will use Shortcuts/share-sheet/user-invoked flows.

## Privacy note

Notification/call-log access is sensitive. The listener runs **only after explicit opt-in**, posts its
own persistent notification while active, can be revoked in Settings, and sends data only to the
owner's own backend.

## Screen control (added 2026-12-17, see DECISIONS D19)

| Requested | Reality | Implemented |
|---|---|---|
| "Open YouTube and play X" | No intent can pick a video. An AccessibilityService can read the results screen and tap the right one. | `youtube_search` → `screen_read` → `screen_tap` → verify. |
| "Call <contact>" | `ACTION_DIAL` only pre-fills. `CALL_PHONE` + `TelecomManager.placeCall` dials at once. | `find_contact` → `call_phone`. |
| "Send a WhatsApp/SMS/email" | Draft via deep link, then tap Send via screen control — with a native Allow prompt. | Gated Send tap. |
| Banking / UPI / passwords / permission dialogs | Deliberately off limits. | Package blocklist + password-field refusal. |
| Works while another app is in front | Needs a visible foreground service; background mic/activity starts are restricted. | `VyuanAgentService` + Stop pill. |
| Locked screen / secure windows (FLAG_SECURE) | Not readable or operable. | Reports an error; the agent tells you. |

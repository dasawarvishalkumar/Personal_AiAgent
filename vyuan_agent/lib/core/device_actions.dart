import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import 'reminders.dart';

/// Mirrors backend/app/actions/schema.py — typed actions the phone executes.
class AgentAction {
  AgentAction({
    required this.type,
    required this.args,
    required this.label,
    required this.riskLevel,
    required this.requiresConfirmation,
    this.actionId = '',
    this.expiresAt = 0,
    this.awaitResult = false,
  });

  factory AgentAction.fromJson(Map<String, dynamic> j) => AgentAction(
        type: j['type'] as String,
        args: Map<String, dynamic>.from(j['args'] as Map),
        label: j['label'] as String? ?? '',
        riskLevel: j['risk_level'] as int? ?? 0,
        requiresConfirmation: j['requires_confirmation'] as bool? ?? false,
        actionId: j['action_id'] as String? ?? '',
        expiresAt: (j['expires_at'] as num?)?.toDouble() ?? 0,
        awaitResult: j['await_result'] as bool? ?? false,
      );

  final String type;
  final Map<String, dynamic> args;
  final String label;
  final int riskLevel;
  final bool requiresConfirmation;
  final String actionId;
  final double expiresAt;

  /// True when the agent is paused waiting for this action's outcome — the
  /// phone must report back (success, failure, or user denial).
  final bool awaitResult;

  /// Filled after the phone executes the action (auto or manual).
  String? result;

  String _a(String k) => args[k]?.toString() ?? '';

  /// Short human description for cards and the confirmation dialog.
  String get summary => switch (type) {
        'compose_email' => 'Email ${_a('to')}',
        'send_sms' => 'Text ${_a('phone')}',
        'open_whatsapp_chat' => 'WhatsApp ${_a('phone')}',
        'notification_reply' => 'Reply to a notification',
        'reject_call_sms' => 'Reject the next call and text the caller',
        'dial_call' => 'Dial ${_a('phone')}',
        'call_phone' => 'Calling ${_a('phone')}',
        'screen_read' => 'Looking at the screen',
        'screen_tap' => _a('index').isNotEmpty
            ? 'Tap element ${_a('index')}'
            : 'Tap "${_a('text')}"',
        'screen_type' => 'Type "${_a('text')}"',
        'screen_scroll' => 'Scroll ${_a('direction')}',
        'screen_key' => 'Press ${_a('key')}',
        'set_alarm' =>
          'Alarm at ${_a('hour').padLeft(2, '0')}:${_a('minute').padLeft(2, '0')}',
        'set_timer' => 'Timer for ${_a('seconds')}s',
        'find_contact' => 'Find "${_a('query')}" in contacts',
        'read_calendar' => 'Read your calendar',
        'read_notifications' => 'Read recent notifications',
        'navigate' => 'Navigate to ${_a('destination')}',
        'web_search' => 'Search: ${_a('query')}',
        'youtube_search' => 'YouTube: ${_a('query')}',
        'create_reminder' => 'Remind: ${_a('title')}',
        'create_calendar_event' => 'Event: ${_a('title')}',
        _ => label,
      };

  /// The content the user is about to send, shown in the confirmation dialog.
  String get details => switch (type) {
        'compose_email' => 'Subject: ${_a('subject')}\n\n${_a('body')}',
        'send_sms' || 'open_whatsapp_chat' => _a('text'),
        'notification_reply' => _a('text'),
        'reject_call_sms' => _a('message'),
        _ => '',
      };

  /// Server-issued actions expire — a captured payload can't be replayed.
  bool get isExpired =>
      expiresAt > 0 &&
      DateTime.now().millisecondsSinceEpoch / 1000 > expiresAt;
}

/// What happened when an action ran. [text] is what the agent (and user) see.
class ActionOutcome {
  const ActionOutcome(this.ok, this.text);
  final bool ok;
  final String text;
}

/// Bridge to Kotlin device-action executor.
class DeviceActions {
  static const _ch = MethodChannel('vyuan/device');

  /// Called when a screen action fails because the accessibility service is
  /// off — the UI should offer to open Android's Accessibility settings.
  static void Function()? onNeedAccessibility;

  /// Called when the user hits Stop (notification action or on-screen pill).
  static void Function()? onAgentStop;

  /// The app was asked to act as the assistant while already running.
  static void Function()? onAssistPing;

  /// Screen turned on (true) / off (false) — the wake listener follows it.
  static void Function(bool on)? onScreenState;

  static Future<bool> screenOn() async {
    try {
      return await _ch.invokeMethod<bool>('screenOn') ?? true;
    } catch (_) {
      return true;
    }
  }

  static bool _handlerSet = false;
  static void _ensureHandler() {
    if (_handlerSet) return;
    _handlerSet = true;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'agentStop') onAgentStop?.call();
      if (call.method == 'handsFreeOff') onHandsFreeOff?.call();
      if (call.method == 'wakeDetected') onWakeDetected?.call();
      if (call.method == 'bubbleTap') onBubbleTap?.call();
      if (call.method == 'assistPing') onAssistPing?.call();
      if (call.method == 'incomingCall') {
        final a = Map<String, dynamic>.from(call.arguments as Map);
        onIncomingCall?.call(
            a['number']?.toString() ?? '', a['name']?.toString());
      }
      if (call.method == 'callState') {
        final a = Map<String, dynamic>.from(call.arguments as Map);
        onCallState?.call(a['state']?.toString() ?? '');
      }
      if (call.method == 'screenState') onScreenState?.call(call.arguments == 'on');
      if (call.method == 'wakeFailed') {
        onWakeFailed?.call(call.arguments?.toString() ?? 'unknown');
      }
      return null;
    });
  }

  /// Start/stop the foreground service + kill switch for one agent task.
  static Future<void> agentRun(bool active) async {
    _ensureHandler();
    try {
      await _ch.invokeMethod('agentRun', {'active': active});
    } catch (_) {}
  }

  /// Show (or clear, with null) the "vyuan: …  Stop" pill over other apps.
  static Future<void> agentStatus(String? text) async {
    try {
      await _ch.invokeMethod('agentStatus', {'text': text});
    } catch (_) {}
  }

  /// Said/shown when a task needs the phone unlocked (set by the chat screen).
  static void Function()? onNeedUnlock;

  /// Actions that work with the screen locked. Everything else taps or opens
  /// something and needs the phone unlocked first.
  static const _worksLocked = {
    'create_reminder', 'find_contact', 'read_calendar', 'read_notifications',
    'battery_status', 'copy_to_clipboard', 'flashlight', 'set_volume',
    'reject_call_sms', 'notification_reply', 'set_alarm', 'set_timer',
  };

  /// Steps vyuan's window back so the app the user was in is in front again.
  static Future<void> moveToBack() async {
    try {
      await _ch.invokeMethod('moveToBack');
    } catch (_) {}
  }

  static Future<bool> isLocked() async {
    try {
      return await _ch.invokeMethod<bool>('isLocked') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool>? _unlocking;

  /// Shows the system fingerprint/PIN prompt over the lock screen and resolves
  /// true once the user has unlocked. Concurrent callers share one prompt.
  static Future<bool> ensureUnlocked() {
    return _unlocking ??= () async {
      if (!await isLocked()) return true;
      onNeedUnlock?.call();
      try {
        return await _ch.invokeMethod<bool>('requestUnlock') ?? false;
      } catch (_) {
        return false;
      }
    }()
        .whenComplete(() => _unlocking = null);
  }

  /// Where the user grants Do Not Disturb access (needed to silence a ringing call).
  static Future<void> openDndSettings() async {
    try {
      await _ch.invokeMethod('openDndSettings');
    } catch (_) {}
  }

  static Future<void> openAccessibilitySettings() async {
    try {
      await _ch.invokeMethod('openAccessibilitySettings');
    } catch (_) {}
  }

  /// Native failures are prefixed with this marker (see DeviceActions.kt).
  static const _errPrefix = 'ERR:';

  /// Runtime permission an action needs before it can work.
  static const _needs = <String, Permission>{
    'find_contact': Permission.contacts,
    'read_calendar': Permission.calendarFullAccess,
    'call_phone': Permission.phone,
  };

  /// Executes an action natively. Returns a human-readable result string.
  static Future<String> execute(AgentAction a) async =>
      (await perform(a)).text;

  /// Like [execute] but with a success flag, so the agent can react to failure.
  static Future<ActionOutcome> perform(AgentAction a) async {
    if (a.isExpired) {
      return const ActionOutcome(false, 'action expired — ask vyuan again');
    }
    _ensureHandler();
    // reminders are handled in Dart: local notification + backend mirror
    if (a.type == 'create_reminder') {
      final title = a.args['title']?.toString() ?? 'reminder';
      final raw = a.args['due_at']?.toString() ?? '';
      final due = raw.isEmpty ? null : DateTime.tryParse(raw);
      try {
        return ActionOutcome(true, await ReminderService.schedule(title, due));
      } catch (e) {
        return ActionOutcome(false, 'reminder failed: $e');
      }
    }
    final perm = _needs[a.type];
    if (perm != null && !await perm.isGranted) {
      if (!(await perm.request()).isGranted) {
        return ActionOutcome(
          false,
          '${a.type}: permission denied by the user',
        );
      }
    }
    if (!_worksLocked.contains(a.type) && !await ensureUnlocked()) {
      return const ActionOutcome(
          false, 'the phone is locked — it must be unlocked to do this');
    }
    try {
      final res = await _ch.invokeMethod<String>('execute', {
        'type': a.type,
        'args': a.args,
      });
      final text = res ?? 'done';
      if (text.startsWith(_errPrefix)) {
        final msg = text.substring(_errPrefix.length);
        if (msg.startsWith('accessibility is not enabled')) {
          onNeedAccessibility?.call();
        }
        return ActionOutcome(false, msg);
      }
      return ActionOutcome(true, text);
    } on PlatformException catch (e) {
      return ActionOutcome(false, 'failed: ${e.message}');
    } on MissingPluginException {
      return const ActionOutcome(false, 'unsupported on this platform');
    }
  }

  /// Ask Android which sensitive access vyuan currently holds.
  static Future<Map<String, bool>> accessStatus() async {
    try {
      final res = await _ch.invokeMethod<Map>('accessStatus');
      return (res ?? {}).map((k, v) => MapEntry('$k', v == true));
    } catch (_) {
      return {};
    }
  }

  /// Open the system screen where the user grants notification access.
  static Future<void> openNotificationAccessSettings() async {
    try {
      await _ch.invokeMethod('openNotificationAccessSettings');
    } catch (_) {}
  }

  /// True once if the app was launched via the system assistant gesture
  /// (long-press home / corner swipe). Consumed on read.
  static Future<bool> consumeAssistLaunch() async =>
      await consumeAssistKind() != null;

  /// "assist" (home gesture), "voice_command" (Bluetooth headset / watch voice
  /// button), or null when the app wasn't launched as the assistant.
  static Future<String?> consumeAssistKind() async {
    try {
      return await _ch.invokeMethod<String>('assistRequested');
    } catch (_) {
      return null;
    }
  }

  static int _voiceHolds = 0;

  /// Native offline wake-word spotter (WakeWordEngine.kt) heard "hey buddy".
  /// It stops itself on a hit, so the mic is free for the command capture.
  static void Function()? onWakeDetected;
  static void Function(String reason)? onWakeFailed;

  /// Approximate position (for local weather), or null if unavailable / not allowed.
  static Future<({double lat, double lon})?> lastLocation() async {
    try {
      final r = await _ch.invokeMethod<Map>('lastLocation');
      if (r == null) return null;
      return (
        lat: (r['lat'] as num).toDouble(),
        lon: (r['lon'] as num).toDouble()
      );
    } catch (_) {
      return null;
    }
  }

  /// The floating vyuan button was tapped.
  static void Function()? onBubbleTap;

  /// Show/hide the floating button. Returns false if accessibility is off
  /// (the button is drawn by the accessibility service).
  static Future<bool> bubbleVisible(bool visible) async {
    _ensureHandler();
    try {
      return await _ch.invokeMethod<bool>('bubbleVisible', {'visible': visible}) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 'idle' | 'listening' | 'working' — changes the button's colour/animation.
  /// Live mic level (0..1) for the orb in the top pill.
  static void orbLevel(double level) {
    _ch.invokeMethod('orbLevel', {'level': level}).catchError((_) {});
  }

  static Future<void> bubbleState(String state) async {
    try {
      await _ch.invokeMethod('bubbleState', {'state': state});
    } catch (_) {}
  }

  /// A call started ringing (number may be empty if call-log permission is off).
  static void Function(String number, String? name)? onIncomingCall;

  /// 'offhook' (answered) or 'idle' (ended / rejected / missed).
  static void Function(String state)? onCallState;

  /// Make sure the native→Dart handler is installed (calls can arrive before
  /// any other action has run).
  static void listenForCalls() => _ensureHandler();

  /// action: 'answer' | 'reject' | 'sms'. Returns the native result string;
  /// failures start with "ERR:".
  static Future<String> callControl(String action,
      {String number = '', String text = '', bool speaker = false}) async {
    try {
      return await _ch.invokeMethod<String>('callControl', {
            'action': action,
            'number': number,
            'text': text,
            'speaker': speaker,
          }) ??
          'ERR:no result';
    } catch (e) {
      return 'ERR:$e';
    }
  }

  static Future<void> wakeStart() async {
    _ensureHandler();
    await _ch.invokeMethod('wakeStart');
  }

  /// 'bluetooth' → bring up the watch/headset audio link (waits until ready);
  /// 'release' → tear it down so the watch's voice button keeps working.
  static Future<bool> audioRoute(String kind) async {
    try {
      return await _ch.invokeMethod<bool>('audioRoute', {'kind': kind}) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Which microphone path the native listener is using (phone|speaker|external).
  static Future<String> micActive() async {
    try {
      return await _ch.invokeMethod<String>('micActive') ?? 'phone';
    } catch (_) {
      return 'phone';
    }
  }

  /// Records every available mic path for [ms] each and reports the level it
  /// heard: [{key,label,peak,rms,ok}]. Stops the wake listener while it runs.
  static Future<List<Map<String, dynamic>>> micProbe({int ms = 1800}) async {
    try {
      final r = await _ch.invokeMethod<List<dynamic>>('micProbe', {'ms': ms});
      return (r ?? const [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  static Future<void> wakeStop() async {
    try {
      await _ch.invokeMethod('wakeStop');
    } catch (_) {}
  }

  /// Called when the user taps Stop on the "listening" notification.
  static void Function()? onHandsFreeOff;

  /// Hold/release the mic foreground service. Reference-counted: the wake
  /// loop and a push-to-talk recording can overlap without cutting each
  /// other's service off.
  static Future<void> voiceSession(bool active) async {
    _ensureHandler();
    if (active) {
      _voiceHolds++;
      if (_voiceHolds != 1) return;
    } else {
      if (_voiceHolds > 0) _voiceHolds--;
      if (_voiceHolds != 0) return;
    }
    try {
      await _ch.invokeMethod('voiceSession', {'active': active});
    } catch (_) {}
  }

  /// Recent captured notifications (sender/text) from the listener.
  static Future<List<Map<String, dynamic>>> recentNotifications() async {
    try {
      final res = await _ch.invokeMethod<List>('recentNotifications');
      return (res ?? [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
    } catch (_) {
      return [];
    }
  }
}

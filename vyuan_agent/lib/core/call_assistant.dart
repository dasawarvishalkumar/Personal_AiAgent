import 'dart:async';

import 'api_client.dart';
import 'package:permission_handler/permission_handler.dart';

import 'device_actions.dart';
import 'voice.dart';
import 'wake.dart';

/// Voice handling of an incoming call.
///
/// When a call starts ringing vyuan says who is calling and asks whether to
/// answer, reject, or reject with a message; then it does what you say.
/// Everything is decided locally (no AI round-trip) so it is instant and works
/// without internet.
class CallAssistant {
  static const defaultReply =
      "Sorry, I can't pick up right now. I'll call you back soon.";

  static bool _active = false;
  static bool _cancelled = false;
  static bool _inCall = false;

  static void init() {
    DeviceActions.onIncomingCall = _onIncoming;
    DeviceActions.onCallState = _onState;
    DeviceActions.listenForCalls();
  }

  // ------------------------------------------------------------ call state

  static void _onState(String state) {
    if (state == 'offhook') {
      _inCall = true;
      _abortPrompt();
      WakeService.pause(); // the call owns the microphone now
    } else if (state == 'idle') {
      _inCall = false;
      _abortPrompt();
      WakeService.resume();
    }
  }

  static void _abortPrompt() {
    if (!_active) return;
    _cancelled = true;
    VoiceService.stopSpeaking();
    WakeService.cancelCapture();
    VoiceService.cancel(); // also stops a recorder-based listen (alt mic)
  }

  // ------------------------------------------------------------ the prompt

  static Future<void> _onIncoming(String number, String? name) async {
    if (_active || _inCall) return;
    _active = true;
    _cancelled = false;
    WakeService.beginFlow(); // nothing may restart the wake listener mid-call-prompt
    await WakeService.pause();
    DeviceActions.voiceSession(true); // visible mic + lets us record in background
    try {
      final who = (name != null && name.isNotEmpty && name != 'null')
          ? name
          : (number.isEmpty ? 'an unknown number' : _spoken(number));
      await _say('$who is calling. Answer, answer on speaker, reject, '
          'reject with a message, or keep silent?');

      for (var attempt = 0; attempt < 2 && !_cancelled; attempt++) {
        final heard = await _listen();
        if (_cancelled) return;
        final intent = parse(heard ?? '');
        if (intent == CallIntent.answer || intent == CallIntent.answerSpeaker) {
          await _answer(speaker: intent == CallIntent.answerSpeaker);
          return;
        }
        if (intent == CallIntent.silence) {
          await _silence();
          return;
        }
        if (intent == CallIntent.reject) {
          await _reject(number);
          return;
        }
        if (intent == CallIntent.rejectWithMessage) {
          await _rejectWithMessage(number);
          return;
        }
        if (attempt == 0) {
          await _say('Sorry, I didn\'t get that. Answer, answer on speaker, '
              'reject, or keep silent?');
        }
      }
    } finally {
      _active = false;
      DeviceActions.voiceSession(false);
      WakeService.endFlow(resume: !_inCall);
    }
  }

  static Future<void> _silence() async {
    final r = await DeviceActions.callControl('silence');
    if (r.startsWith('ERR:')) {
      await _say('To silence calls I need Do Not Disturb access. '
          'Opening the setting — turn it on for vyuan.');
      await DeviceActions.openDndSettings();
    }
  }

  static Future<void> _answer({bool speaker = false}) async {
    final r = await DeviceActions.callControl('answer', speaker: speaker);
    if (r.startsWith('ERR:')) {
      await _needPermission(r);
      return;
    }
    _inCall = true; // keep the wake word paused for the whole call
  }

  static Future<void> _reject(String number) async {
    final r = await DeviceActions.callControl('reject');
    if (r.startsWith('ERR:')) {
      await _needPermission(r);
    }
  }

  static Future<void> _rejectWithMessage(String number) async {
    await _say('What message should I send? Or say default.');
    final heard = (await _listen())?.trim() ?? '';
    if (_cancelled) return;
    final useDefault = heard.isEmpty || _isDefault(heard);
    final text = useDefault ? defaultReply : heard;

    final r = await DeviceActions.callControl('reject');
    if (r.startsWith('ERR:')) {
      await _needPermission(r);
      return;
    }
    if (number.isEmpty) {
      await _say("I rejected the call, but couldn't read the number to text it.");
      return;
    }
    final s = await DeviceActions.callControl('sms', number: number, text: text);
    await _say(s.startsWith('ERR:')
        ? "I rejected the call, but couldn't send the message."
        : 'Rejected, and message sent.');
  }

  static Future<void> _needPermission(String err) async {
    if (err.contains('permission')) {
      await _say('I need permission to manage calls. Please allow it.');
      await Permission.phone.request();
      await Permission.sms.request();
    } else {
      await _say("I couldn't do that.");
    }
  }

  // ------------------------------------------------------------ helpers

  static Future<String?> _listen() async {
    // The system recognizer can only hear the phone's own mic. When another
    // mic is in use (speaker-mode / headset), record + transcribe instead.
    if (await VoiceService.useAltMic()) return _listenRecorded();
    return WakeService.captureOnce(
      noSpeech: const Duration(seconds: 7),
      pause: const Duration(milliseconds: 1000),
    );
  }

  static Future<String?> _listenRecorded() async {
    final done = Completer<bool>();
    final prev = VoiceService.onAutoStop;
    VoiceService.onAutoStop = (heard) {
      if (!done.isCompleted) done.complete(heard);
    };
    try {
      if (!await VoiceService.startRecording(
          noSpeechTimeout: const Duration(seconds: 7))) {
        return null;
      }
      final heard =
          await done.future.timeout(const Duration(seconds: 40), onTimeout: () => false);
      if (!heard || _cancelled) {
        await VoiceService.cancel();
        return '';
      }
      final file = await VoiceService.stopRecording();
      if (file == null) return '';
      final text = await ApiClient().transcribe(file);
      file.delete().ignore();
      return text;
    } catch (_) {
      await VoiceService.cancel();
      return '';
    } finally {
      VoiceService.onAutoStop = prev;
    }
  }

  static Future<void> _say(String text) async {
    if (_cancelled) return;
    await VoiceService.speakAndWait(text);
  }

  /// "+91 98765 43210" → "9 8 7 6 5 4 3 2 1 0" so it is read digit by digit.
  static String _spoken(String number) {
    final d = number.replaceAll(RegExp(r'\D'), '');
    final tail = d.length > 10 ? d.substring(d.length - 10) : d;
    return tail.split('').join(' ');
  }

  static bool _isDefault(String t) =>
      RegExp(r'\b(default|standard|usual|normal|same)\b', caseSensitive: false)
          .hasMatch(t);

  /// What the user said → what to do. Public for tests.
  static CallIntent parse(String said) {
    final t = said.toLowerCase();
    if (t.trim().isEmpty) return CallIntent.none;
    // "keep silent / mute the ringer / do not disturb" — ring off, call untouched
    if (RegExp(r'\b(silent|silence|mute|quiet|ringer|dnd|do not disturb|shush|shh+)\b')
        .hasMatch(t)) {
      return CallIntent.silence;
    }
    if (RegExp(r'\b(speaker|speakerphone|loudspeaker|loud)\b').hasMatch(t) &&
        !RegExp(r'\b(reject|decline|cut|end|hang ?up)\b').hasMatch(t)) {
      return CallIntent.answerSpeaker; // "answer on speaker", "speaker"
    }
    final reject = RegExp(
        r"\b(reject|decline|cut|disconnect|dismiss|hang ?up|end|ignore|busy|kaat|cancel|no|don'?t)\b");
    final message = RegExp(r'\b(message|msg|sms|text|reply|whatsapp)\b');
    final answer = RegExp(
        r'\b(answer|accept|pick|receive|attend|yes|yeah|yep|haan|utha|uthao|talk)\b');
    final isReject = reject.hasMatch(t);
    if (isReject && message.hasMatch(t)) return CallIntent.rejectWithMessage;
    if (message.hasMatch(t) && !answer.hasMatch(t)) {
      return CallIntent.rejectWithMessage; // "send a message"
    }
    if (isReject) return CallIntent.reject;
    if (answer.hasMatch(t)) return CallIntent.answer;
    return CallIntent.none;
  }
}

enum CallIntent { answer, answerSpeaker, reject, rejectWithMessage, silence, none }

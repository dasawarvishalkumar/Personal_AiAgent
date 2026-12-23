import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;

import 'device_actions.dart';
import 'voice.dart';

/// Wake word + command capture.
///
///  1. **Wake** — a native offline spotter (WakeWordEngine.kt, Vosk) keeps one
///     microphone stream open and listens for "hey buddy". No beeps, no
///     restarts, nothing is uploaded. (Android's SpeechRecognizer can't do
///     this: it ends every few seconds and beeps on each restart.) If the
///     native engine can't start, we fall back to a SpeechRecognizer restart
///     loop.
///  2. **Capture** — once woken, Android's recognizer listens to ONE command
///     and ends by itself ~1.5 s after the user stops talking.
///
/// While hands-free is on, a visible microphone foreground service is held so
/// listening continues when another app is in front.
class WakeService {
  static final _speech = stt.SpeechToText();
  static bool _enabled = false;
  static bool _paused = false;
  static bool _busy = false;
  static bool _inited = false;
  static bool _holdingMic = false;
  static bool _native = true; // false → SpeechRecognizer fallback loop
  static Timer? _rearm;
  static Timer? _restart;

  /// The native spotter heard "hey buddy". The owner runs the whole
  /// "Yes? → listen → send" sequence and brackets it with [beginFlow]/[endFlow].
  static void Function()? onWake;

  static int _flow = 0;

  /// A voice flow (wake reply, call prompt…) owns the microphone: automatic
  /// [resume] calls are ignored until [endFlow], so nothing restarts the wake
  /// listener in the middle of a conversation.
  static void beginFlow() {
    _flow++;
    _touch();
  }

  // ---- lighter listening: only while the screen is on and in use ----------
  /// "Always listen": keep hearing "hey buddy" with the screen off and while
  /// idle (default). Off = the lighter mode (stops on screen-off / after 10 min).
  static bool _alwaysOn = true;
  static const _alwaysKey = 'always_on_listening';

  static Future<bool> alwaysOn() async =>
      (await SharedPreferences.getInstance()).getBool(_alwaysKey) ?? true;

  static Future<void> setAlwaysOn(bool v) async {
    await (await SharedPreferences.getInstance()).setBool(_alwaysKey, v);
    _alwaysOn = v;
    if (v) {
      _sleeping = false;
      _screenOff = false;
      _touch();
      resume();
    } else {
      _touch();
    }
  }

  static bool _screenOff = false;
  static bool _sleeping = false;
  static Timer? _idle;
  static const _idleAfter = Duration(minutes: 10);

  /// True while the listener is parked (screen off, or idle for a while).
  static bool get asleep => _screenOff || _sleeping;

  /// The user (or a flow) is using vyuan: restart the idle countdown.
  static void _touch() {
    _idle?.cancel();
    if (!_enabled || _alwaysOn) return;
    _idle = Timer(_idleAfter, () {
      _sleeping = true;
      debugPrint('[vyuan] idle — wake listener closed');
      DeviceActions.wakeStop();
    });
  }

  /// Opening vyuan / tapping its button wakes a parked listener.
  static void wakeUp() {
    if (!_sleeping) return;
    _sleeping = false;
    resume();
  }

  static void _onScreen(bool on) {
    if (_alwaysOn) {
      if (on) wakeUp(); // a screen-off in always-on mode never reaches us
      return;
    }
    _screenOff = !on;
    if (on) {
      _sleeping = false;
      resume();
    } else {
      _idle?.cancel();
      _restart?.cancel();
      _rearm?.cancel();
      DeviceActions.wakeStop();
    }
  }

  static void endFlow({bool resume = true}) {
    if (_flow > 0) _flow--;
    _touch();
    if (resume && _flow == 0) WakeService.resume();
  }

  /// Every transcript while listening for the wake phrase: (text, isFinal).
  static void Function(String transcript, bool isFinal)? onPhrase;

  /// Called if the recognizer can't start on this device.
  static void Function(String reason)? onError;

  static const _prefKey = 'hands_free_enabled';

  /// Default ON: the assistant should answer "hey buddy" without setup.
  static Future<bool> loadEnabled() async =>
      (await SharedPreferences.getInstance()).getBool(_prefKey) ?? true;

  static Future<void> setEnabled(bool v) async {
    await (await SharedPreferences.getInstance()).setBool(_prefKey, v);
    if (v) {
      await start();
    } else {
      await stop();
    }
  }

  static bool get enabled => _enabled;
  static bool get listening => _speech.isListening;

  static Future<bool> _init() async {
    if (_inited) return true;
    _inited = await _speech.initialize(
      onError: (_) => _onEngineEnded(),
      onStatus: (s) {
        if (s == 'done' || s == 'notListening') _onEngineEnded();
      },
    );
    return _inited;
  }

  /// The recognizer stopped by itself (silence / timeout / error).
  static void _onEngineEnded() {
    if (_capture != null) {
      _finishCapture();
    } else if (!_native) {
      _scheduleRestart();
    }
  }

  // ===================================================================
  // 1. Wake loop
  // ===================================================================

  static Future<void> start() async {
    if (_enabled) return;
    _enabled = true;
    _paused = false;
    _sleeping = false;
    DeviceActions.onScreenState = _onScreen;
    _alwaysOn = await alwaysOn();
    _screenOff = !_alwaysOn && !await DeviceActions.screenOn();
    _touch();
    DeviceActions.onWakeDetected = _onNativeWake;
    DeviceActions.onWakeFailed = _onNativeFail;
    if (!_holdingMic) {
      _holdingMic = true;
      DeviceActions.voiceSession(true); // visible mic notification + keeps us alive
    }
    await _startWake();
  }

  static Future<void> _startWake() async {
    if (!_enabled || _paused || _capture != null || asleep) return;
    if (_native) {
      try {
        await DeviceActions.wakeStart();
        return;
      } on MissingPluginException {
        // The running app was built before the native wake engine existed
        // (hot reload/restart only update Dart). Don't fall into the
        // flickering recognizer loop — say what to do instead.
        onError?.call(
            'Wake word needs a full rebuild: stop the app and run `flutter run` again (hot reload can\'t add native code).');
        return;
      } catch (_) {
        _native = false;
      }
    }
    if (!await _init()) {
      onError?.call('speech recognition is unavailable on this device');
      return;
    }
    _listen();
  }

  /// Native spotter heard the wake phrase (it has already released the mic).
  static void _onNativeWake() {
    _nativeFails = 0;
    _touch();
    debugPrint('[vyuan] wake heard (enabled=$_enabled flow=$_flow)');
    if (!_enabled) return;
    if (onWake != null) {
      onWake!();
    } else {
      onPhrase?.call('hey buddy', true);
    }
    // If the UI ignored it (busy streaming, etc.) nobody took over — re-arm.
    _rearm?.cancel();
    _rearm = Timer(const Duration(milliseconds: 2500), () {
      if (_enabled && !_paused && _capture == null && _flow == 0) _startWake();
    });
  }

  static int _nativeFails = 0;

  static void _onNativeFail(String reason) {
    debugPrint('[vyuan] wake engine failed: $reason');
    // Not a microphone problem (e.g. the offline model couldn't load): the old
    // behaviour — fall back to the system recognizer loop — is still the best
    // way to keep "hey buddy" working.
    final micProblem = RegExp('microphone|audio|record', caseSensitive: false)
        .hasMatch(reason);
    if (!micProblem) {
      _native = false;
      if (_enabled && !_paused && _capture == null) _startWake();
      return;
    }
    // Retry the same quiet engine a few times, slowly. (Falling back to the
    // system recognizer here caused the beeping open/close loop on phones
    // whose built-in mic is dead.)
    // Usually transient (another recorder was still letting go): keep trying
    // with a growing delay; only tell the user once it is clearly not clearing.
    if (++_nativeFails == 6) {
      onError?.call('Could not open any microphone ($reason). '
          'Check Settings → Microphone, then toggle the ear icon.');
    }
    final wait = (_nativeFails * 2).clamp(2, 20);
    Timer(Duration(seconds: wait), () {
      if (_enabled && !_paused && _capture == null && _flow == 0) _startWake();
    });
  }

  static Future<void> stop() async {
    _enabled = false;
    _idle?.cancel();
    _restart?.cancel();
    _rearm?.cancel();
    await DeviceActions.wakeStop();
    if (_speech.isListening) await _speech.stop();
    if (_holdingMic) {
      _holdingMic = false;
      DeviceActions.voiceSession(false);
    }
  }

  /// Yield the mic during capture, STT upload, streaming, and TTS.
  static Future<void> pause() async {
    _paused = true;
    _restart?.cancel();
    _rearm?.cancel();
    if (_native) await DeviceActions.wakeStop();
    if (_capture == null && _speech.isListening) await _speech.stop();
  }

  static void resume() {
    if (_flow > 0) return; // a voice flow is running — it resumes us when done
    _paused = false;
    if (_enabled && _capture == null && !asleep) {
      if (_native) {
        _startWake();
      } else {
        _scheduleRestart(immediate: true);
      }
    }
  }

  static void _scheduleRestart({bool immediate = false}) {
    if (!_enabled || _paused || _capture != null || asleep) return;
    _restart?.cancel();
    _restart = Timer(Duration(milliseconds: immediate ? 60 : 400), _listen);
  }

  static Future<void> _listen() async {
    if (!_enabled || _paused || _busy || _capture != null || _speech.isListening) {
      return;
    }
    _busy = true;
    try {
      await _speech.listen(
        listenOptions: stt.SpeechListenOptions(
          listenFor: const Duration(seconds: 30),
          pauseFor: const Duration(seconds: 4),
          partialResults: true,
          listenMode: stt.ListenMode.dictation,
        ),
        onResult: (r) {
          if (r.recognizedWords.isNotEmpty) {
            onPhrase?.call(r.recognizedWords, r.finalResult);
          }
        },
      );
    } finally {
      _busy = false;
    }
  }

  // ===================================================================
  // 2. One-shot command capture with automatic end-of-speech
  // ===================================================================

  static Completer<String>? _capture;
  static String _capText = '';
  static Timer? _capNoSpeech;

  /// Live partial transcript while a capture is running.
  static void Function(String partial)? onCapturePartial;

  static bool get capturing => _capture != null;

  /// Listen for one utterance. Returns the transcript ('' if the user said
  /// nothing within [noSpeech]), or `null` if on-device recognition is
  /// unavailable (caller should fall back to recording + server STT).
  /// Ends on its own about [pause] after the user stops speaking.
  static Future<String?> captureOnce({
    Duration noSpeech = const Duration(seconds: 8),
    Duration pause = const Duration(milliseconds: 1100),
  }) async {
    if (!await _init()) return null;
    beginFlow(); // nothing may restart the wake listener while we capture
    try {
      _restart?.cancel();
      _rearm?.cancel();
      _paused = true; // keep the wake loop out of the way until resume()
      await DeviceActions.wakeStop(); // free the mic for the recognizer (waits until released)
      await _speech.stop();
      // Let the microphone settle after the spotter let go of it; starting the
      // recognizer instantly can make it fail and "close right away".
      await Future<void>.delayed(const Duration(milliseconds: 250));

      final started = DateTime.now();
      var text = '';
      for (var attempt = 0; attempt < 3; attempt++) {
        text = await _captureAttempt(noSpeech, pause);
        debugPrint('[vyuan] capture attempt ${attempt + 1}: "${text.length > 40 ? text.substring(0, 40) : text}" in ${DateTime.now().difference(_attemptStart).inMilliseconds}ms');
        if (text.isNotEmpty || _userStopped) break;
        // Closed with nothing almost immediately = the recognizer failed to
        // start (mic still busy), not "the user said nothing". Try again.
        final quick = DateTime.now().difference(_attemptStart) <
            const Duration(milliseconds: 1500);
        final left = noSpeech - DateTime.now().difference(started);
        if (!quick || left < const Duration(seconds: 2)) break;
        await Future<void>.delayed(const Duration(milliseconds: 350));
      }
      VoiceService.level.value = 0;
      return text.trim();
    } finally {
      endFlow(resume: false);
    }
  }

  static bool _userStopped = false;
  static DateTime _attemptStart = DateTime.now();

  static Timer? _capEnd;

  static Future<String> _captureAttempt(Duration noSpeech, Duration pause) async {
    _capText = '';
    _userStopped = false;
    _attemptStart = DateTime.now();
    final c = _capture = Completer<String>();
    _capNoSpeech = Timer(noSpeech, _finishCapture);
    // Level-based end of speech: words keep arriving from TV / chatter, so also
    // finish when the sound has dropped back from my speaking level to the room.
    double? lvlFloor;
    var lvlPeak = -100.0;
    var lastStrong = DateTime.now();
    DateTime? firstWordAt;
    try {
      await _speech.listen(
        onResult: (r) {
          _capText = r.recognizedWords;
          if (_capText.isNotEmpty) {
            firstWordAt ??= DateTime.now();
            _capNoSpeech?.cancel(); // they're talking — no more "nobody spoke" timeout
            onCapturePartial?.call(_capText);
            // OUR end-of-speech: nothing new for [pause] → done. (Android uses
            // pauseFor for BOTH "how long to wait for you to start" and "how
            // long a pause ends the sentence", so we give it the long value
            // and do the short one ourselves.)
            _capEnd?.cancel();
            if (!r.finalResult) _capEnd = Timer(pause, _finishCapture);
          }
          if (r.finalResult) _finishCapture();
        },
        onSoundLevelChange: (db) {
          // plugin range is roughly -2..10 dB; map to 0..1 for the animation
          VoiceService.level.value = ((db + 2) / 12).clamp(0.0, 1.0);
          final now = DateTime.now();
          lvlFloor = lvlFloor == null || db < lvlFloor! ? db : lvlFloor! + 0.03;
          if (_capText.isEmpty) return;
          lvlPeak = db > lvlPeak ? db : lvlPeak - 0.02;
          final f = lvlFloor!;
          if (db > f + 0.5 * (lvlPeak - f)) lastStrong = now;
          final quietFor = now.difference(lastStrong);
          if ((lvlPeak - f > 3 && quietFor > pause + const Duration(milliseconds: 600)) ||
              now.difference(firstWordAt ?? now) > const Duration(seconds: 14)) {
            _finishCapture();
          }
        },
        listenOptions: stt.SpeechListenOptions(
          listenFor: const Duration(seconds: 30),
          pauseFor: noSpeech,
          partialResults: true,
          cancelOnError: true,
          listenMode: stt.ListenMode.search,
        ),
      );
    } catch (_) {
      _finishCapture();
    }
    return c.future;
  }

  /// The user tapped the mic again: finish now with what we have.
  static Future<void> stopCapture() {
    _userStopped = true;
    return _finishCapture();
  }

  /// Abort and discard.
  static Future<void> cancelCapture() async {
    _userStopped = true;
    _capText = '';
    await _finishCapture();
  }

  static Future<void> _finishCapture() async {
    final c = _capture;
    if (c == null || c.isCompleted) return;
    _capture = null;
    _capNoSpeech?.cancel();
    _capEnd?.cancel();
    try {
      await _speech.stop();
    } catch (_) {}
    c.complete(_capText);
  }
}

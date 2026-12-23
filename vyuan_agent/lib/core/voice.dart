import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'device_actions.dart';

/// Voice I/O: mic capture (user-initiated, visible) + streaming TTS.
///
/// Capture: audio is recorded as WAV locally with silence detection (VAD),
/// uploaded once to /api/v1/stt, and deleted after the transcript returns.
///
/// Playback: replies are spoken sentence-by-sentence *while they stream in*
/// (first words are heard in about a second instead of after the whole reply),
/// markdown is stripped, Hindi text switches to a Hindi voice, and speech can
/// be interrupted at any time.
class VoiceService {
  static final _recorder = AudioRecorder();
  static final _tts = FlutterTts();
  static String? _currentPath;

  static const _autoSpeakKey = 'auto_speak_replies';
  static const _autoSendKey = 'voice_auto_send';
  static const _geminiSttKey = 'use_gemini_stt';

  /// Default (false): Android's on-device recognizer — it detects the end of
  /// speech itself and answers instantly. Gemini STT (true) uploads a recording;
  /// slower, but better for mixed languages and unusual names.
  static Future<bool> useGeminiStt() async =>
      (await SharedPreferences.getInstance()).getBool(_geminiSttKey) ?? false;

  static Future<void> setUseGeminiStt(bool v) async =>
      (await SharedPreferences.getInstance()).setBool(_geminiSttKey, v);

  static Future<bool> autoSpeak() async =>
      (await SharedPreferences.getInstance()).getBool(_autoSpeakKey) ?? false;

  static Future<void> setAutoSpeak(bool v) async =>
      (await SharedPreferences.getInstance()).setBool(_autoSpeakKey, v);

  /// When on (default), a finished voice transcript is sent immediately
  /// instead of sitting in the composer waiting for the send button.
  static Future<bool> autoSendVoice() async =>
      (await SharedPreferences.getInstance()).getBool(_autoSendKey) ?? true;

  static Future<void> setAutoSendVoice(bool v) async =>
      (await SharedPreferences.getInstance()).setBool(_autoSendKey, v);

  /// Off by design: after a reply the assistant goes back to waiting for
  /// "hey buddy" (one switch — the ear icon — controls all hands-free listening).
  static Future<bool> conversationMode() async => false;

  /// Microphone path: auto | phone | speaker | external.
  /// "auto" follows whichever path the native listener found working.
  static const _micKey = 'mic_choice';

  static Future<String> micChoice() async =>
      (await SharedPreferences.getInstance()).getString(_micKey) ?? 'auto';

  static Future<void> setMicChoice(String v) async =>
      (await SharedPreferences.getInstance()).setString(_micKey, v);

  /// Remembered result of Settings → Test microphones.
  static Future<void> setBestMic(String? key) async {
    final p = await SharedPreferences.getInstance();
    key == null ? await p.remove('mic_best') : await p.setString('mic_best', key);
  }

  /// A "watch session": the user started this by pressing the watch's voice
  /// button, so every capture that follows — including answers to the
  /// assistant's questions — must come from the watch mic, not the phone's.
  /// Each capture extends it; it lapses on its own, and an explicit phone-side
  /// trigger (hey buddy, bubble, mic button) ends it.
  static DateTime _watchUntil = DateTime(2000);

  static bool get watchSession => DateTime.now().isBefore(_watchUntil);

  static void beginWatchSession() =>
      _watchUntil = DateTime.now().add(const Duration(seconds: 90));

  static void endWatchSession() => _watchUntil = DateTime(2000);

  static void _extendWatchSession() {
    if (watchSession) {
      _watchUntil = DateTime.now().add(const Duration(seconds: 75));
    }
  }

  static bool _btRouted = false;

  static Future<void> _releaseBluetooth() async {
    if (!_btRouted) return;
    _btRouted = false;
    await DeviceActions.audioRoute('release');
  }

  static Future<String> resolvedMic() async {
    if (watchSession) return 'external';
    final c = await micChoice();
    if (c != 'auto') return c;
    final live = await DeviceActions.micActive();
    if (live != 'phone') return live; // listener already moved off the dead mic
    return (await SharedPreferences.getInstance()).getString('mic_best') ??
        'phone';
  }

  /// Android's SpeechRecognizer always uses the built-in mic, so any other
  /// path has to be captured by our own recorder and transcribed by the backend.
  static Future<bool> useAltMic() async => (await resolvedMic()) != 'phone';

  /// Words a recognizer "hears" in noise. Not a command — treat as nothing said.
  static bool isNoise(String text) {
    final t = text.toLowerCase().replaceAll(RegExp(r'[^a-z0-9\u0900-\u097f ]'), '').trim();
    if (t.length < 2) return true;
    const filler = {'uh', 'um', 'hmm', 'mm', 'ah', 'huh', 'the', 'a', 'you', 'oh', 'er'};
    return filler.contains(t);
  }

  static Future<bool> get isRecording => _recorder.isRecording();

  // ===================================================================
  // Capture with voice-activity detection
  // ===================================================================

  /// Fired when VAD ends the recording on its own. [heardSpeech] is false if
  /// the user never said anything (timeout) — the caller should just discard.
  static void Function(bool heardSpeech)? onAutoStop;

  /// Live mic level 0..1 for the listening animation.
  static final level = ValueNotifier<double>(0);

  static StreamSubscription<Amplitude>? _ampSub;
  static const _endSilence = Duration(milliseconds: 1400);
  static const _maxUtterance = Duration(seconds: 25);
  static const _maxSpeech = Duration(seconds: 14); // a command is never longer

  /// Starts capture + the mic foreground service. Returns false if the
  /// mic permission is missing. With [vad], the recording stops by itself
  /// shortly after the user stops talking.
  /// Why the last [startRecording] returned false (null = permission).
  static String? lastStartError;

  static Future<bool> startRecording({
    bool vad = true,
    Duration noSpeechTimeout = const Duration(seconds: 8),
  }) async {
    if (!await _recorder.hasPermission()) return false;
    final dir = await getTemporaryDirectory();
    _currentPath =
        '${dir.path}/vyuan_${DateTime.now().millisecondsSinceEpoch}.wav';
    final mic = await resolvedMic();
    final RecordConfig cfg;
    if (mic == 'phone') {
      cfg = const RecordConfig(
        encoder: AudioEncoder.wav,
        sampleRate: 16000,
        echoCancel: true,
        noiseSuppress: true,
      );
    } else {
      // Mirror the exact path the wake listener found working (see MicRouter.kt).
      final src = switch (mic) {
        'mic' || 'speakermic' => AndroidAudioSource.mic,
        'camcorder' || 'speakercam' => AndroidAudioSource.camcorder,
        'external' || 'speaker' => AndroidAudioSource.voiceCommunication,
        _ => AndroidAudioSource.voiceRecognition,
      };
      final viaSpeaker = mic.startsWith('speaker');
      final comm = viaSpeaker || mic == 'external';
      final bt = mic == 'external';
      if (bt) {
        // We bring the Bluetooth link up (and later down) ourselves: the
        // plugin's own handling left a "virtual call" open that made Android
        // refuse the watch's next voice-button press.
        _btRouted = true;
        await DeviceActions.audioRoute('bluetooth');
        _extendWatchSession();
      }
      cfg = RecordConfig(
        encoder: AudioEncoder.wav,
        sampleRate: 16000,
        echoCancel: false,
        noiseSuppress: false,
        androidConfig: AndroidRecordConfig(
          audioSource: src,
          speakerphone: viaSpeaker,
          audioManagerMode: (comm && !bt)
              ? AudioManagerMode.modeInCommunication
              : AudioManagerMode.modeNormal,
          manageBluetooth: false,
        ),
      );
    }
    // The wake listener / a previous recorder may still be letting go of the
    // microphone: retry a few times instead of failing the whole turn.
    Object? lastError;
    var started = false;
    for (var attempt = 0; attempt < 4 && !started; attempt++) {
      try {
        if (attempt > 0) {
          try { await _recorder.cancel(); } catch (_) {}
          await Future<void>.delayed(Duration(milliseconds: 300 * attempt));
        }
        await _recorder.start(cfg, path: _currentPath!);
        started = true;
      } catch (e) {
        lastError = e;
        debugPrint('[vyuan] mic start failed (attempt ${attempt + 1}): $e');
      }
    }
    if (!started) {
      lastStartError = '$lastError';
      return false;
    }
    lastStartError = null;
    DeviceActions.voiceSession(true);
    if (vad) _watchLevels(noSpeechTimeout);
    return true;
  }

  /// End-of-speech detection that doesn't depend on absolute mic levels
  /// (which differ wildly between phones): it tracks the room's noise floor
  /// and the user's own speaking level, and stops once the signal has been
  /// "quiet" — near the floor and well below speech — for [_endSilence].
  static void _watchLevels(Duration noSpeechTimeout) {
    _ampSub?.cancel();
    final started = DateTime.now();
    var lastActive = started;
    var heard = false;
    var loudRun = 0;
    var samples = 0;
    var ema = -90.0;
    var floor = -90.0;
    var speech = -30.0;
    var heardAt = started;
    var fired = false;

    _ampSub = _recorder
        .onAmplitudeChanged(const Duration(milliseconds: 100))
        .listen((amp) {
      final now = DateTime.now();
      final db = amp.current.isFinite ? amp.current : -90.0;
      level.value = ((db + 55) / 40).clamp(0.0, 1.0);

      ema = samples == 0 ? db : ema * 0.6 + db * 0.4;
      if (samples < 4) {
        floor = samples == 0 ? ema : (ema < floor ? ema : floor);
        samples++;
        return;
      }
      // Real speech must be audible AND clearly above the room's noise.
      final loud = db > -45 && ema > floor + 10;
      // floor snaps down instantly; it creeps up only while nobody is talking
      // (so a TV / fan / street slowly becomes "the room", but speech never does)
      floor = ema < floor ? ema : (loud ? floor : floor + 0.05);
      if (loud) {
        loudRun++;
        if (loudRun >= 4) {
          if (!heard) {
            heard = true;
            heardAt = now;
            speech = ema;
          }
          speech = speech * 0.9 + ema * 0.1;
        }
      } else {
        loudRun = 0;
      }
      // "Still talking" = close to MY speaking level, not merely above the
      // noise: the end of a sentence is when the level falls back halfway to
      // the room, so steady background noise can't keep the mic open.
      final strong = heard ? ema > floor + 0.5 * (speech - floor) : ema > floor + 7;
      if (strong) lastActive = now;

      final stop = (heard && now.difference(lastActive) > _endSilence) ||
          (heard && now.difference(heardAt) > _maxSpeech) ||
          (!heard && now.difference(started) > noSpeechTimeout) ||
          now.difference(started) > _maxUtterance;
      if (stop && !fired) {
        fired = true;
        debugPrint(
          'VAD stop: heard=$heard floor=${floor.toStringAsFixed(0)} '
          'speech=${speech.toStringAsFixed(0)}',
        );
        onAutoStop?.call(heard);
      }
    });
  }

  static Future<void> _stopWatching() async {
    await _ampSub?.cancel();
    _ampSub = null;
    level.value = 0;
  }

  /// Stops capture and returns the audio file (caller disposes it).
  static Future<File?> stopRecording() async {
    await _stopWatching();
    final path = await _recorder.stop();
    await _releaseBluetooth();
    _extendWatchSession();
    DeviceActions.voiceSession(false);
    if (path == null) return null;
    return File(path);
  }

  static Future<void> cancel() async {
    await _stopWatching();
    await _recorder.stop();
    await _releaseBluetooth();
    DeviceActions.voiceSession(false);
    final p = _currentPath;
    if (p != null) File(p).delete().ignore();
  }

  // ===================================================================
  // Streaming text-to-speech
  // ===================================================================

  /// True while anything is queued or being spoken.
  static final speaking = ValueNotifier<bool>(false);

  /// True while a spoken question is waiting to be answered by voice.
  static bool get followUpPending => _notify;

  /// Does this reply ask the user for something? ("Who should I send it to?")
  static bool asksQuestion(String reply) {
    final t = reply.trim();
    final q = t.lastIndexOf('?');
    if (q < 0) return false;
    // the question is the last thing said (allow a short trailing remark)
    if (t.length - q > 40) return false;
    return true;
  }

  /// Just a courtesy ("Anything else?", "Want me to…?"), not something the task
  /// is blocked on. Gets a short listening window; if you don't answer, it closes.
  static bool isOfferOnly(String reply) {
    final t = reply.trim();
    final q = t.lastIndexOf('?');
    if (q < 0) return false;
    final cut = t.lastIndexOf(RegExp(r'[.!]\s'), q);
    final tail = (cut < 0 ? t : t.substring(cut + 1)).toLowerCase();
    const offers = [
      'anything else', 'something else', 'any other', 'need anything',
      'can i help', 'how can i help', 'help with anything', 'what else',
      'would you like me to', 'do you want me to', 'want me to',
      'is there anything', 'shall i',
    ];
    return offers.any(tail.contains);
  }

  /// How long to wait for the user to start answering the last spoken question.
  static Duration followUpWindow = const Duration(seconds: 8);

  /// Fired once when a reply started with `notifyWhenDone` finishes being
  /// spoken (not when interrupted). Used to re-open the mic for follow-ups.
  static void Function()? onSpeechIdle;

  static bool _ttsReady = false;
  static int _gen = 0; // bumped on every new reply / interrupt
  static Future<void> _chain = Future.value(); // keeps sentences in order
  static int _queued = 0;
  static bool _feeding = false;
  static bool _notify = false;
  static String _lang = '';
  static final _buf = StringBuffer();

  /// Bind the TTS engine ahead of time so the first spoken reply isn't delayed.
  static Future<void> warmUp() => _initTts();

  static Future<void> _initTts() async {
    if (_ttsReady) return;
    _ttsReady = true;
    // Prefer Google's speech engine: it ships proper Indian English / Hindi
    // voices (Samsung's default often has none and falls back to a US accent).
    try {
      final engines = (await _tts.getEngines as List?)?.cast<dynamic>() ?? const [];
      if (engines.contains('com.google.android.tts')) {
        await _tts.setEngine('com.google.android.tts');
      }
    } catch (_) {}
    await _tts.setQueueMode(1); // add to queue instead of flushing
    await _tts.setSpeechRate(0.56); // a touch quicker than default; still clear
    void done() {
      if (_queued > 0) _queued--;
      _maybeIdle();
    }

    _tts.setCompletionHandler(done);
    _tts.setCancelHandler(() {
      _queued = 0;
    });
    _tts.setErrorHandler((_) => done());
  }

  static void _maybeIdle() {
    if (_queued > 0 || _feeding) return;
    speaking.value = false;
    if (_notify) {
      _notify = false;
      onSpeechIdle?.call();
    }
  }

  /// Start a new spoken reply; anything still being said is cut off.
  static Future<void> beginReply({bool notifyWhenDone = false}) async {
    await _initTts();
    _gen++;
    await _tts.stop();
    _queued = 0;
    _buf.clear();
    _feeding = true;
    _notify = notifyWhenDone;
  }

  /// Feed streamed text; complete sentences are spoken immediately.
  static void feed(String delta) {
    if (!_feeding) return;
    _buf.write(delta);
    final text = _buf.toString();
    // sentence end = . ! ? । … followed by whitespace, or a paragraph break
    final re = RegExp(r'[.!?।…]+["”)]?\s+|\n+');
    var last = 0;
    for (final m in re.allMatches(text)) {
      final sentence = text.substring(last, m.end);
      last = m.end;
      _enqueue(sentence);
    }
    _buf
      ..clear()
      ..write(text.substring(last));
  }

  /// The reply finished streaming: speak whatever is left.
  static void endReply({bool expectAnswer = false}) {
    if (!_feeding) return;
    // The assistant asked something ("to whom?"): reopen the mic after it has
    // finished speaking, so the user can just answer.
    if (expectAnswer) _notify = true;
    final rest = _buf.toString();
    _buf.clear();
    _enqueue(rest);
    _feeding = false;
    _maybeIdle();
  }

  /// One-shot speech (read-aloud button, "Yes?"). Doesn't trigger follow-up listening.
  static Future<void> speak(String text, {bool notifyWhenDone = false}) async {
    if (text.trim().isEmpty) return;
    await beginReply(notifyWhenDone: notifyWhenDone);
    feed(text);
    endReply();
  }

  /// Completes once everything queued has been spoken (or after [max]).
  static Future<void> untilSilent(
      {Duration max = const Duration(seconds: 15)}) async {
    if (!speaking.value) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      if (!speaking.value) return;
    }
    final done = Completer<void>();
    void l() {
      if (!speaking.value && !done.isCompleted) done.complete();
    }

    speaking.addListener(l);
    await done.future.timeout(max, onTimeout: () {});
    speaking.removeListener(l);
    await Future<void>.delayed(const Duration(milliseconds: 150)); // echo tail
  }

  /// Speak and wait until finished (so we never listen to ourselves).
  static Future<void> speakAndWait(String text) async {
    await speak(text);
    await untilSilent();
  }

  /// Interrupt: drop the queue and go silent immediately.
  static Future<void> stopSpeaking() async {
    _gen++;
    _feeding = false;
    _notify = false;
    _buf.clear();
    _queued = 0;
    speaking.value = false;
    await _tts.stop();
  }

  static void _enqueue(String raw) {
    final text = cleanForSpeech(raw);
    if (text.length < 2) return;
    _queued++;
    speaking.value = true;
    final gen = _gen;
    _chain = _chain.then((_) async {
      if (gen != _gen) return; // interrupted while waiting — stay silent
      await _initTts();
      await _pickVoice(text);
      if (gen != _gen) return;
      await _tts.speak(text);
    }).catchError((_) {
      if (gen == _gen && _queued > 0) _queued--;
      _maybeIdle();
    });
  }

  static final _devanagari = RegExp(r'[ऀ-ॿ]');

  static Future<void> _pickVoice(String text) async {
    final want = _devanagari.hasMatch(text) ? 'hi-IN' : 'en-IN';
    if (want == _lang) return;
    _lang = want; // decide once per language; don't re-check on every sentence
    try {
      await _tts.setLanguage(want);
      final voice = await _bestVoice(want);
      if (voice != null) await _tts.setVoice(voice);
    } catch (_) {}
  }

  /// The nicest installed voice for [lang] (e.g. "en-IN"): offline ones first
  /// (instant, no network), female "ena"/"ene"-style Google voices preferred.
  static Future<Map<String, String>?> _bestVoice(String lang) async {
    final raw = await _tts.getVoices as List?;
    if (raw == null) return null;
    String norm(String v) => v.toLowerCase().replaceAll('_', '-');
    final voices = <Map<String, String>>[];
    for (final v in raw) {
      if (v is! Map) continue;
      final name = v['name']?.toString() ?? '';
      final loc = v['locale']?.toString() ?? '';
      if (norm(loc) == norm(lang)) voices.add({'name': name, 'locale': loc});
    }
    if (voices.isEmpty) return null;
    int rank(Map<String, String> v) {
      final n = v['name']!.toLowerCase();
      var r = 0;
      if (!n.contains('network')) r -= 10; // offline first
      if (n.contains('-ena') || n.contains('-ene') || n.contains('-hia')) r -= 3;
      if (n.contains('female')) r -= 2;
      return r;
    }
    voices.sort((a, b) => rank(a).compareTo(rank(b)));
    return voices.first;
  }

  /// Strip things that sound wrong read aloud: markdown, URLs, emoji, bullets.
  @visibleForTesting
  static String cleanForSpeech(String s) {
    var t = s;
    t = t.replaceAll(RegExp(r'```[\s\S]*?```'), ' ');
    t = t.replaceAllMapped(RegExp(r'\[([^\]]+)\]\([^)]*\)'), (m) => m[1]!);
    t = t.replaceAll(RegExp(r'https?://\S+'), 'link');
    t = t.replaceAll(RegExp(r'[*_`#>~|]+'), '');
    t = t.replaceAll(RegExp(r'^\s*[-•]\s+', multiLine: true), '');
    t = t.replaceAll(
      RegExp(
        r'[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}\u{FE0F}\u{200D}]',
        unicode: true,
      ),
      '',
    );
    return t.replaceAll(RegExp(r'\s+'), ' ').trim();
  }
}

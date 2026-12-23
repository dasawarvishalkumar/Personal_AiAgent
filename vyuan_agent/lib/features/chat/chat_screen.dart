import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/ui.dart';
import '../../core/api_client.dart';
import '../../core/device_actions.dart';
import '../../core/voice.dart';
import '../../core/call_assistant.dart';
import '../../core/wake.dart';
import 'chat_controller.dart';
import 'home_feed.dart';

class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({super.key});

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  bool _recording = false;
  bool _transcribing = false;
  bool _handsFree = false;
  bool _confirming = false; // confirmation dialog currently on screen
  bool _wakeArmed = false; // "hey buddy" heard, saying "Yes?" / about to listen
  bool _onDevice = false; // current capture runs on Android's recognizer
  String _liveText = ''; // live partial transcript while listening
  bool? _a11yOn; // accessibility screen-control enabled? (null = unknown yet)
  bool _a11yPromptShown = false;
  bool _a11yDialogOpen = false;
  // wake-phrase command assembly (partials arrive word by word)
  Timer? _cmdTimer;
  Timer? _bareTimer;
  String _cmdText = '';
  bool _cmdActive = false;
  late final AnimationController _pulse;

  static const _grad = [Color(0xFF6C5CE7), Color(0xFF00B8D4)];

  /// Wake phrase (fallback recognizer path; the native spotter already matched).
  static final _wakeRe = RegExp(r'\b(?:hey|hay|hi|ok|okay)\s+(?:buddy|body|bud)\b');

  static const _suggestions = [
    (Icons.camera_alt_outlined, 'Open camera and take a selfie'),
    (Icons.music_note, 'Play Kesariya on JioSaavn'),
    (Icons.chat_outlined, 'Send hi to Mom on WhatsApp'),
    (Icons.play_circle_outline, 'Play lofi beats on YouTube'),
    (Icons.alarm_add, 'Remind me to call mom in 30 minutes'),
    (Icons.psychology_outlined, 'Remember that my favorite city is Pune'),
  ];

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    );
    WidgetsBinding.instance.addObserver(this);
    // permissions first (mic is needed before the recognizer can start)
    _requestCorePermissions().then((_) {
      if (mounted) _initWake();
    });
    CallAssistant.init(); // spoken answer / reject for incoming calls
    VoiceService.warmUp(); // bind text-to-speech now, not on the first reply
    DeviceActions.onBubbleTap = _onBubbleTap;
    _applyBubble(foreground: true);
    // Messages go out directly by default (the native side reads this flag).
    SharedPreferences.getInstance().then((p) {
      if (!p.containsKey('auto_send_messages')) p.setBool('auto_send_messages', true);
    });
    _checkAssistLaunch();
    _refreshAccess(promptIfOff: true);
    DeviceActions.onNeedAccessibility = () => _showAccessibilityDialog();
    DeviceActions.onAssistPing = _checkAssistLaunch;
    VoiceService.level.addListener(_pushOrbLevel);
    DeviceActions.onNeedUnlock = () {
      VoiceService.stopSpeaking();
      VoiceService.speak('Please unlock your phone to continue.');
    };
    DeviceActions.onHandsFreeOff = () {
      WakeService.setEnabled(false);
      if (mounted) setState(() => _handsFree = false);
    };
    VoiceService.onAutoStop = _onAutoStop;
    VoiceService.onSpeechIdle = _onSpeechIdle;
    VoiceService.speaking.addListener(_onSpeakingChanged);
  }

  // ---------------------------------------------------------------- accessibility

  /// Coming back from Android Settings → re-check whether the user enabled it.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      WakeService.wakeUp(); // reopening vyuan re-arms an idle "hey buddy" listener
      _checkAssistLaunch(); // watch / headset voice button while the app was open
      _refreshAccess();
      _applyBubble(foreground: true);
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _applyBubble(foreground: false);
    }
  }

  DateTime _lastOrbPush = DateTime(2000);

  /// Feeds the live voice level to the orb in the top pill (~12×/s).
  void _pushOrbLevel() {
    final now = DateTime.now();
    if (now.difference(_lastOrbPush).inMilliseconds < 80) return;
    _lastOrbPush = now;
    DeviceActions.orbLevel(VoiceService.level.value);
  }

  // ---------------------------------------------------------------- floating button

  bool _bubbleHold = false;
  String _lastBubble = '';

  /// The floating button is gone (it appeared in screenshots and recordings);
  /// the quick-settings tile replaced it. This just makes sure none is left over.
  Future<void> _applyBubble({required bool foreground}) async {
    if (_bubbleHold) {
      _bubbleHold = false;
      DeviceActions.voiceSession(false);
    }
    await DeviceActions.bubbleVisible(false);
  }

  /// Tap on the quick-settings tile: stop whatever is going on, or start listening.
  void _onBubbleTap() {
    if (!mounted) return;
    VoiceService.endWatchSession();
    final chat = ref.read(chatProvider);
    if (chat.streaming) {
      ref.read(chatProvider.notifier).stop();
    } else if (VoiceService.speaking.value) {
      VoiceService.stopSpeaking();
    } else if (_recording) {
      WakeService.stopCapture();
    } else {
      _handleWake(ack: false, pill: false);
    }
  }


  Future<void> _refreshAccess({bool promptIfOff = false}) async {
    final was = _a11yOn;
    final st = await DeviceActions.accessStatus();
    if (!mounted) return;
    final on = st['accessibility_screen_control'] == true;
    setState(() => _a11yOn = on);
    if (on && was == false) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Screen control is on — vyuan can now finish tasks inside apps')),
      );
    }
    if (!on && promptIfOff && !_a11yPromptShown) {
      _a11yPromptShown = true;
      await Future<void>.delayed(const Duration(milliseconds: 900));
      if (mounted && _a11yOn == false) _showAccessibilityDialog();
    }
  }

  /// Explain and send the user to the exact Android screen to switch it on.
  Future<void> _showAccessibilityDialog() async {
    if (_a11yDialogOpen || !mounted) return;
    _a11yDialogOpen = true;
    final go = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const Icon(Icons.touch_app_outlined),
        title: const Text('Turn on screen control'),
        content: const SingleChildScrollView(
          child: Text(
            'To finish tasks for you — open YouTube and play a song, send a '
            'message — vyuan needs the Accessibility permission.\n\n'
            '1. Tap "Open settings"\n'
            '2. Find "vyuan agent" (on Samsung: Installed apps)\n'
            '3. Switch it on and tap Allow\n\n'
            'vyuan asks before Send / Pay / Delete, never works in banking or '
            'password screens, and shows a Stop button while it works.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Not now'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Open settings'),
          ),
        ],
      ),
    );
    _a11yDialogOpen = false;
    if (go == true) await DeviceActions.openAccessibilitySettings();
  }

  // ---------------------------------------------------------------- voice loop

  /// VAD ended the recording: send it (or drop it if nobody spoke).
  void _onAutoStop(bool heardSpeech) {
    if (!mounted || !_recording) return;
    if (heardSpeech) {
      _toggleMic();
    } else {
      _cancelListening();
    }
  }

  Future<void> _cancelListening() async {
    DeviceActions.agentStatus(null); // clear the "Listening…" pill
    _pulse.stop();
    await VoiceService.cancel();
    if (mounted) setState(() => _recording = false);
    WakeService.resume();
  }

  /// The reply finished being spoken → keep the conversation going by
  /// listening for a follow-up (only while vyuan is on screen).
  Future<void> _onSpeechIdle() async {
    // The reply stream may still be closing out when the last word is spoken.
    for (var i = 0; i < 20 && mounted && ref.read(chatProvider).streaming; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    if (!mounted || _recording || _transcribing) return;
    final st = ref.read(chatProvider);
    if (st.streaming || st.pendingConfirm != null) return;
    // This only fires when the assistant asked a question, so listen even if
    // another app is in front — the user is in the middle of a spoken exchange.
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      DeviceActions.agentStatus('Listening…');
    }
    _startListening(followUp: true);
  }

  void _onSpeakingChanged() {
    if (!mounted) return;
    setState(() {}); // status text / stop button
    if (VoiceService.speaking.value) {
      WakeService.pause(); // don't let our own voice trigger "hey buddy"
    } else if (!ref.read(chatProvider).streaming &&
        !_recording &&
        !VoiceService.followUpPending) {
      WakeService.resume();
    }
  }

  /// Ask for explicit approval of a tier>=2 action the agent is waiting on.
  Future<void> _confirm(AgentAction a) async {
    if (_confirming || !mounted) return;
    _confirming = true;
    final ctrl = ref.read(chatProvider.notifier);
    if (ref.read(chatProvider).voiceTurn) {
      VoiceService.speak('Please confirm on your screen.');
    }
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        icon: const Icon(Icons.shield_outlined),
        title: Text(a.summary),
        content: a.details.isEmpty
            ? const Text('vyuan wants to do this for you.')
            : SingleChildScrollView(child: SelectableText(a.details)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Do it'),
          ),
        ],
      ),
    );
    _confirming = false;
    if (!mounted) return;
    if (ok == true) {
      await ctrl.runAction(a);
    } else {
      await ctrl.denyAction(a);
    }
  }

  Future<void> _initWake() async {
    WakeService.onPhrase = _onWakePhrase;
    WakeService.onWake = _handleWake;
    WakeService.onError = (r) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(r)));
      }
    };
    final on = await WakeService.loadEnabled();
    if (on && mounted) {
      setState(() => _handsFree = true);
      await WakeService.start();
      // Ask once to be exempt from battery optimisation so Android doesn't
      // kill the listener while the phone is idle.
      if (await Permission.ignoreBatteryOptimizations.isDenied) {
        await Permission.ignoreBatteryOptimizations.request();
      }
    }
  }

  /// Long-press-home / assistant-gesture launch → start listening right away.
  Future<void> _checkAssistLaunch() async {
    final kind = await DeviceActions.consumeAssistKind();
    if (kind == null || !mounted) return;
    if (kind == 'tile' || kind == 'tile_hide') {
      // Quick-settings tile: toggles exactly like the old floating button did.
      _onBubbleTap();
      if (kind == 'tile_hide') {
        await Future<void>.delayed(const Duration(milliseconds: 900));
        DeviceActions.moveToBack();
      }
      return;
    }
    if (_recording || _transcribing || _waking) return; // already listening
    if (kind == 'voice_command' || kind == 'voice_command_hide') {
      // The watch's / headset's voice button: take the voice from its mic and
      // work in the background — the app in front is left alone.
      VoiceService.beginWatchSession();
      DeviceActions.voiceSession(true); // keeps the mic service until we're done
      DeviceActions.agentStatus('Listening…');
      try {
        // Give the Bluetooth audio link a moment to come up first.
        await Future<void>.delayed(const Duration(milliseconds: 700));
        if (!mounted || _recording) return;
        await _startListening();
        if (kind == 'voice_command_hide') DeviceActions.moveToBack();
      } finally {
        DeviceActions.voiceSession(false);
      }
    } else {
      VoiceService.endWatchSession(); // a phone-side assistant gesture
      _toggleMic();
    }
  }

  /// Transcripts arrive word by word. Don't fire on the first partial —
  /// that would send "open" instead of "open youtube and play …". Wait until
  /// the recognizer finalizes, or the user has been quiet for ~1.5 s.
  void _onWakePhrase(String transcript, bool isFinal) {
    if (!mounted || _recording || _transcribing) return;
    if (ref.read(chatProvider).streaming) return;
    final t = transcript.trim();
    if (t.isEmpty) return;

    final m = _wakeRe.firstMatch(t.toLowerCase());
    if (m == null) return;
    final rest = t.substring(m.end).trim();

    if (rest.length > 1) {
      // "hey buddy open youtube …" — command follows the wake word
      _bareTimer?.cancel();
      _cmdText = rest;
      _cmdActive = true;
      _cmdTimer?.cancel();
      if (isFinal) {
        _fireCommand();
      } else {
        _cmdTimer = Timer(const Duration(milliseconds: 1500), _fireCommand);
      }
      return;
    }

    // Bare "hey buddy": wait a beat in case more words are coming, then
    // acknowledge and listen for the command.
    if (_cmdActive || _wakeArmed) return;
    _bareTimer?.cancel();
    if (isFinal) {
      _handleWake();
    } else {
      _bareTimer = Timer(const Duration(milliseconds: 900), _handleWake);
    }
  }

  void _fireCommand() {
    _cmdTimer?.cancel();
    final c = _cmdText.trim();
    _cmdText = '';
    _cmdActive = false;
    if (c.length > 1 && mounted) _sendCommand(c);
  }

  bool _waking = false;
  bool _sentByVoice = false;

  /// "hey buddy" heard. One sequential routine — no timers, no racing resumes:
  /// free the mic → say "Yes?" and wait until it's done → listen for the
  /// command (ends ~1.4 s after you stop talking) → send it.
  Future<void> _handleWake({bool ack = true, bool pill = true}) async {
    if (!mounted) return;
    if (_waking || _recording || _transcribing || ref.read(chatProvider).streaming) {
      return; // busy — the wake listener re-arms itself
    }
    VoiceService.endWatchSession(); // spoken to the phone itself
    debugPrint('[vyuan] wake flow start');
    _waking = true;
    _sentByVoice = false;
    WakeService.beginFlow();
    setState(() => _wakeArmed = true);
    try {
      await WakeService.pause();
      await VoiceService.stopSpeaking();
      // Woken from another app: show a "Listening…" pill over it (like Siri).
      if (pill &&
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        DeviceActions.agentStatus('Listening…');
      }
      if (ack) await VoiceService.speakAndWait('Yes?');
      if (!mounted) return;
      if (!await _captureOnDevice(false)) {
        // on-device recognizer unavailable: record + upload instead
        await _startListening();
      }
    } finally {
      debugPrint('[vyuan] wake flow end (sent=$_sentByVoice)');
      _waking = false;
      if (!_recording) DeviceActions.agentStatus(null); // keep it while a recorded capture runs
      if (mounted) setState(() => _wakeArmed = false);
      // After a sent command the reply stream resumes the wake listener itself.
      WakeService.endFlow(resume: !_sentByVoice && !_recording);
    }
  }

  void _sendCommand(String text) {
    WakeService.pause();
    _send(ref.read(chatProvider.notifier), text, voice: true);
  }

  /// Runtime asks for the safe-to-request set. Sensitive ones
  /// (notification access, call screening role) are opt-in via Settings.
  Future<void> _requestCorePermissions() async {
    await [
      Permission.microphone,
      Permission.camera,
      Permission.notification,
      Permission.contacts,
      Permission.calendarFullAccess,
      Permission.phone,
      Permission.sms,
    ].request();
  }

  @override
  Widget build(BuildContext context) {
    // Replies are spoken as they stream (see ChatController); here we only
    // surface notices and raise the confirmation dialog for pending actions.
    ref.listen(chatProvider, (prev, next) {
      if ((prev?.streaming ?? false) && !next.streaming) {
        final n = ref.read(chatProvider.notifier).notice;
        if (n != null && mounted) {
          ref.read(chatProvider.notifier).notice = null;
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(n)));
        }
        DeviceActions.agentStatus(null); // the reply is complete — clear the pill
        if (!VoiceService.speaking.value) WakeService.resume();
      }
      final pending = next.pendingConfirm;
      if (pending != null && pending.actionId != prev?.pendingConfirm?.actionId) {
        _confirm(pending);
      } else if (pending == null && _confirming && mounted) {
        // cancelled elsewhere (stop button) — dismiss the dialog
        Navigator.of(context, rootNavigator: true).maybePop(false);
      }
    });

    final chat = ref.watch(chatProvider);
    final ctrl = ref.read(chatProvider.notifier);
    final theme = Theme.of(context);

    final speaking = VoiceService.speaking.value;
    final status = _recording
        ? 'listening…'
        : _transcribing
            ? 'transcribing…'
            : chat.pendingConfirm != null
                ? 'waiting for your OK'
                : chat.streaming
                    ? (chat.status ?? 'thinking…')
                    : speaking
                        ? 'speaking…'
                        : _wakeArmed
                    ? 'yes?'
                    : _handsFree
                        ? 'say "hey buddy"'
                        : 'online';

    final live = _recording || _wakeArmed || speaking || chat.streaming;
    final bubbleNow = (_recording || _wakeArmed)
        ? 'listening'
        : (chat.streaming || speaking)
            ? 'working'
            : 'idle';
    if (bubbleNow != _lastBubble) {
      _lastBubble = bubbleNow;
      DeviceActions.bubbleState(bubbleNow);
    }
    return AuroraBackground(
      child: Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        toolbarHeight: 66,
        titleSpacing: 16,
        title: Row(
          children: [
            VyuanOrb(size: 40, active: live, pulse: _pulse),
            const SizedBox(width: 12),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'vyuan',
                  style: TextStyle(
                      fontWeight: FontWeight.w800, fontSize: 20, letterSpacing: 0.3),
                ),
                const SizedBox(height: 1),
                Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: _recording
                            ? Palette.pink
                            : (live ? Palette.cyan : const Color(0xFF34D399)),
                        boxShadow: [
                          BoxShadow(
                            color: (_recording ? Palette.pink : Palette.cyan)
                                .withValues(alpha: live ? 0.6 : 0),
                            blurRadius: 6,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      status,
                      style: const TextStyle(
                          fontSize: 12, color: Palette.muted, letterSpacing: 0.2),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
        actions: [
          _EarPill(
            on: _handsFree,
            onTap: () async {
              final v = !_handsFree;
              setState(() => _handsFree = v);
              await WakeService.setEnabled(v);
            },
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert_rounded),
            tooltip: 'More',
            onSelected: (v) => context.push('/$v'),
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: 'tasks',
                child: ListTile(
                  dense: true,
                  leading: Icon(Icons.check_circle_outline),
                  title: Text('Tasks'),
                ),
              ),
              PopupMenuItem(
                value: 'memory',
                child: ListTile(
                  dense: true,
                  leading: Icon(Icons.psychology_outlined),
                  title: Text('Memory'),
                ),
              ),
              PopupMenuItem(
                value: 'settings',
                child: ListTile(
                  dense: true,
                  leading: Icon(Icons.tune),
                  title: Text('Settings'),
                ),
              ),
            ],
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: Column(
        children: [
          if (_a11yOn == false)
            Material(
              color: const Color(0xFF3A2E12),
              child: InkWell(
                onTap: _showAccessibilityDialog,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  child: Row(
                    children: [
                      Icon(Icons.touch_app_outlined,
                          size: 18,
                          color: const Color(0xFFFFD58A)),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Screen control is off — vyuan can open apps but '
                          'can\'t tap inside them yet.',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: const Color(0xFFFFD58A),
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: _showAccessibilityDialog,
                        child: const Text('Enable'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          Expanded(
            child: chat.messages.isEmpty
                ? _EmptyState(
                    onSuggest: (s) => _send(ctrl, s),
                    suggestions: _suggestions,
                  )
                : ListView.builder(
                    controller: _scroll,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    itemCount: chat.messages.length,
                    itemBuilder: (_, i) => _Bubble(
                      message: chat.messages[i],
                      status: chat.streaming && i == chat.messages.length - 1
                          ? chat.status
                          : null,
                    ),
                  ),
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            alignment: Alignment.bottomCenter,
            child: (_recording || _transcribing || _wakeArmed)
                ? _VoiceCard(
                    pulse: _pulse,
                    title: _transcribing
                        ? 'Transcribing…'
                        : (_wakeArmed && !_recording)
                            ? 'Yes? I\'m listening…'
                            : 'Listening',
                    text: _recording
                        ? (_liveText.isEmpty
                            ? 'Speak — I\'ll stop when you pause'
                            : '“$_liveText”')
                        : '',
                    busy: _transcribing,
                    onStop: _recording ? () => _toggleMic() : null,
                  )
                : const SizedBox(width: double.infinity),
          ),
          if (chat.error != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: theme.colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Icon(Icons.wifi_off,
                        size: 16, color: theme.colorScheme.onErrorContainer),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        chat.error!,
                        style: TextStyle(
                          color: theme.colorScheme.onErrorContainer,
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                    TextButton(onPressed: ctrl.retry, child: const Text('Retry')),
                  ],
                ),
              ),
            ),
          _Composer(
            input: _input,
            streaming: chat.streaming,
            recording: _recording,
            transcribing: _transcribing,
            pulse: _pulse,
            gradient: _grad,
            speaking: speaking,
            onMic: () {
              if (chat.streaming) {
                ctrl.stop();
              } else if (VoiceService.speaking.value) {
                VoiceService.stopSpeaking(); // barge-in: shut up
              } else {
                if (!_recording) VoiceService.endWatchSession(); // phone mic button
                _toggleMic();
              }
            },
            onSend: () => _send(ctrl, _input.text),
          ),
        ],
      ),
      ),
    );
  }

  Future<void> _toggleMic() async {
    if (_recording && _onDevice) {
      // user tapped while we're listening: finish now with what we've heard
      await WakeService.stopCapture();
      return;
    }
    if (_recording) {
      // Keep something moving on screen while the audio is being turned into
      // text, so it never looks like nothing is happening.
      DeviceActions.agentStatus('Transcribing…');
      setState(() {
        _recording = false;
        _transcribing = true;
      });
      if (!_pulse.isAnimating) _pulse.repeat(reverse: true);
      try {
        final audio = await VoiceService.stopRecording();
        if (audio == null) {
          DeviceActions.agentStatus(null);
          return;
        }
        final text = await ApiClient().transcribe(audio);
        audio.delete().ignore();
        if (text.isNotEmpty && !VoiceService.isNoise(text)) {
          if (await VoiceService.autoSendVoice()) {
            // voice assistant flow — send immediately, no send button
            DeviceActions.agentStatus('Thinking…'); // until the first action / reply
            _send(ref.read(chatProvider.notifier), text, voice: true);
          } else {
            DeviceActions.agentStatus(null);
            // transcript lands in the composer — editable before sending
            _input.text = text;
            _input.selection =
                TextSelection.collapsed(offset: text.length);
            WakeService.resume();
          }
        } else {
          DeviceActions.agentStatus(null);
          WakeService.resume();
        }
      } catch (e) {
        DeviceActions.agentStatus(null);
        WakeService.resume();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Couldn\'t catch that — please try again.'),
            ),
          );
        }
      } finally {
        _pulse.stop();
        if (mounted) setState(() => _transcribing = false);
      }
    } else {
      await _startListening();
    }
  }

  Future<void> _startListening({bool followUp = false}) async {
    // Wait until the wake listener has really let go of the microphone —
    // starting the recorder while it still holds it gives a failed/silent mic.
    await WakeService.pause();
    VoiceService.stopSpeaking(); // barge-in
    setState(() => _wakeArmed = false);

    // Preferred: Android's own recognizer. It detects the end of speech by
    // itself (~1.5 s after you stop), returns text instantly, and shows what
    // it hears live. Falls back to recording + Gemini if unavailable.
    // (Not when the phone's own mic isn't the one in use — the on-device
    // recognizer can't listen to any other microphone.)
    if (!await VoiceService.useGeminiStt() && !await VoiceService.useAltMic()) {
      if (await _captureOnDevice(followUp)) return;
    }

    final ok = await VoiceService.startRecording(
      noSpeechTimeout: (followUp ? VoiceService.followUpWindow : const Duration(seconds: 8)),
    );
    if (ok) {
      if (mounted) setState(() => _recording = true);
      _pulse.repeat(reverse: true);
      DeviceActions.agentStatus('Listening…');
    } else {
      DeviceActions.agentStatus(null);
      WakeService.resume();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(VoiceService.lastStartError == null
                  ? 'Microphone permission needed for voice input'
                  : 'Couldn\'t open the microphone — tap the mic to try again')),
        );
      }
    }
  }

  /// Returns false when on-device recognition isn't available.
  Future<bool> _captureOnDevice(bool followUp) async {
    // The system recognizer always listens to the phone's own mic — useless
    // when the working mic is the speaker-mode / headset one. Record instead.
    if (await VoiceService.useAltMic()) return false;
    setState(() {
      _recording = true;
      _onDevice = true;
      _liveText = '';
    });
    _pulse.repeat(reverse: true);
    WakeService.onCapturePartial = (t) {
      if (mounted) setState(() => _liveText = t);
    };
    final text = await WakeService.captureOnce(
      noSpeech: (followUp ? VoiceService.followUpWindow : const Duration(seconds: 8)),
    );
    WakeService.onCapturePartial = null;
    DeviceActions.agentStatus(null); // clear the "Listening…" pill
    _pulse.stop();
    if (mounted) {
      setState(() {
        _recording = false;
        _onDevice = false;
        _liveText = '';
      });
    }
    if (text == null) return false; // engine unavailable → caller falls back
    if (text.isEmpty || VoiceService.isNoise(text) || !mounted) {
      WakeService.resume(); // heard nothing — back to the wake loop
      return true;
    }
    if (await VoiceService.autoSendVoice()) {
      _sentByVoice = true;
      _send(ref.read(chatProvider.notifier), text, voice: true);
    } else {
      _input.text = text;
      _input.selection = TextSelection.collapsed(offset: text.length);
      WakeService.resume();
    }
    return true;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cmdTimer?.cancel();
    _bareTimer?.cancel();
    DeviceActions.onNeedAccessibility = null;
    DeviceActions.onHandsFreeOff = null;
    DeviceActions.onBubbleTap = null;
    WakeService.onPhrase = null;
    WakeService.onWake = null;
    WakeService.onError = null;
    VoiceService.onAutoStop = null;
    VoiceService.onSpeechIdle = null;
    VoiceService.speaking.removeListener(_onSpeakingChanged);
    if (_recording && _onDevice) {
      WakeService.cancelCapture();
    } else if (_recording) {
      VoiceService.cancel();
    }
    VoiceService.level.removeListener(_pushOrbLevel);
    _pulse.dispose();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _send(ChatController ctrl, String text, {bool voice = false}) {
    if (text.trim().isEmpty) return;
    _input.clear();
    if (voice) WakeService.pause();
    ctrl.send(text, voice: voice);
    Future.delayed(const Duration(milliseconds: 120), () {
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      }
    });
  }
}

/// Centered greeting + tap-to-send suggestion chips shown before first message.
class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onSuggest, required this.suggestions});

  final void Function(String) onSuggest;
  final List<(IconData, String)> suggestions;

  String _greeting() {
    final h = DateTime.now().hour;
    if (h < 5) return 'Still up?';
    if (h < 12) return 'Good morning';
    if (h < 17) return 'Good afternoon';
    if (h < 21) return 'Good evening';
    return 'Good night';
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 6, 18, 24),
      children: [
        const SizedBox(height: 6),
        Row(
          children: [
            const VyuanOrb(size: 58),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(_greeting(),
                      style: const TextStyle(
                          fontSize: 25,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.3)),
                  const SizedBox(height: 3),
                  const Text('Say "hey buddy" or tap the mic.',
                      style: TextStyle(fontSize: 13.5, color: Palette.muted)),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 18),
        SizedBox(
          height: 40,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: suggestions.length,
            separatorBuilder: (_, _) => const SizedBox(width: 8),
            itemBuilder: (_, i) {
              final (icon, label) = suggestions[i];
              return GestureDetector(
                onTap: () => onSuggest(label),
                child: Glass(
                  radius: 20,
                  alpha: 0.07,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: Row(
                    children: [
                      Icon(icon, size: 16, color: Palette.cyan),
                      const SizedBox(width: 8),
                      Text(label, style: const TextStyle(fontSize: 12.5)),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(height: 16),
        HomeFeed(onAsk: onSuggest),
      ],
    );
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble({required this.message, this.status});
  final ChatMessage message;

  /// What the agent is doing right now (only on the in-progress bubble).
  final String? status;

  String _time(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isUser = message.role == 'user';
    final typing = !isUser && message.text.isEmpty && message.actions.isEmpty;

    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 5),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.80,
        ),
        decoration: BoxDecoration(
          gradient: isUser
              ? const LinearGradient(
                  colors: [Color(0xFF7C6CFF), Color(0xFF5B8CFF), Color(0xFF22B8E8)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                )
              : null,
          color: isUser ? null : Colors.white.withValues(alpha: 0.07),
          border: isUser
              ? null
              : Border.all(color: Colors.white.withValues(alpha: 0.09)),
          boxShadow: isUser
              ? [
                  BoxShadow(
                    color: Palette.violet.withValues(alpha: 0.28),
                    blurRadius: 14,
                    offset: const Offset(0, 4),
                  ),
                ]
              : null,
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(22),
            topRight: const Radius.circular(22),
            bottomLeft: Radius.circular(isUser ? 22 : 6),
            bottomRight: Radius.circular(isUser ? 6 : 22),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (typing)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const _TypingDots(),
                  if (status != null) ...[
                    const SizedBox(width: 8),
                    Text(
                      status!,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              )
            else
              SelectableText(
                message.text,
                style: TextStyle(
                  color: isUser ? Colors.white : Palette.text,
                  fontSize: 15.5,
                  height: 1.4,
                ),
              ),
            if (status != null && !typing)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  status!,
                  style: TextStyle(
                    fontSize: 12,
                    fontStyle: FontStyle.italic,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            for (final a in message.actions) _ActionCard(action: a),
            const SizedBox(height: 2),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _time(message.createdAt),
                  style: TextStyle(
                    fontSize: 10.5,
                    color: isUser
                        ? Colors.white70
                        : theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                if (!isUser && message.text.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => VoiceService.speak(message.text),
                    child: Padding(
                      padding: const EdgeInsets.all(2),
                      child: Icon(
                        Icons.volume_up_outlined,
                        size: 14,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Animated "…" while the model is thinking / streaming has begun.
class _TypingDots extends StatefulWidget {
  const _TypingDots();

  @override
  State<_TypingDots> createState() => _TypingDotsState();
}

class _TypingDotsState extends State<_TypingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: AnimatedBuilder(
        animation: _c,
        builder: (_, child) => Row(
          mainAxisSize: MainAxisSize.min,
          children: List.generate(3, (i) {
            final t = (_c.value * 3 - i).clamp(0.0, 1.0);
            return Container(
              margin: const EdgeInsets.symmetric(horizontal: 2),
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: color.withValues(alpha: 0.25 + 0.75 * t),
              ),
            );
          }),
        ),
      ),
    );
  }
}

/// Pill-shaped input + pulsing mic + send.
/// Hands-free toggle in the app bar (the one switch for "hey buddy").
class _EarPill extends StatelessWidget {
  const _EarPill({required this.on, required this.onTap});
  final bool on;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 2),
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 220),
          height: 36,
          padding: EdgeInsets.symmetric(horizontal: on ? 12 : 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            gradient: on
                ? LinearGradient(colors: [
                    Palette.violet.withValues(alpha: 0.32),
                    Palette.cyan.withValues(alpha: 0.28),
                  ])
                : null,
            color: on ? null : Colors.white.withValues(alpha: 0.06),
            border: Border.all(
              color: on
                  ? Palette.cyan.withValues(alpha: 0.55)
                  : Colors.white.withValues(alpha: 0.10),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                on ? Icons.hearing_rounded : Icons.hearing_disabled_rounded,
                size: 18,
                color: on ? Palette.cyan : Palette.muted,
              ),
              if (on) ...[
                const SizedBox(width: 6),
                const Text('Hey buddy',
                    style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: Palette.text)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Floating "listening" panel above the composer: live bars + transcript.
final _busyLevel = ValueNotifier<double>(0.75);

class _VoiceCard extends StatelessWidget {
  const _VoiceCard({
    required this.pulse,
    required this.title,
    required this.text,
    required this.busy,
    this.onStop,
  });

  final Animation<double> pulse;
  final String title;
  final String text;
  final bool busy;
  final VoidCallback? onStop;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 6),
      child: Glass(
        radius: 24,
        alpha: 0.08,
        borderAlpha: 0.14,
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
        child: Row(
          children: [
            SizedBox(
              width: 44,
              child: busy
                  ? Center(
                      // steady "working" wave (no mic level while transcribing)
                      child: WaveBars(
                        level: _busyLevel,
                        phase: pulse,
                        color: Palette.violet,
                      ),
                    )
                  : Center(
                      child: WaveBars(
                        level: VoiceService.level,
                        phase: pulse,
                        color: Palette.cyan,
                      ),
                    ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(title,
                      style: const TextStyle(
                          fontSize: 13.5, fontWeight: FontWeight.w700)),
                  if (text.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(text,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 13, color: Palette.muted, height: 1.3)),
                  ],
                ],
              ),
            ),
            if (onStop != null)
              IconButton(
                onPressed: onStop,
                tooltip: 'Done',
                icon: const Icon(Icons.check_circle_rounded,
                    color: Palette.cyan, size: 28),
              ),
          ],
        ),
      ),
    );
  }
}

class _Composer extends StatelessWidget {
  const _Composer({
    required this.input,
    required this.streaming,
    required this.recording,
    required this.transcribing,
    required this.speaking,
    required this.pulse,
    required this.gradient,
    required this.onMic,
    required this.onSend,
  });

  final TextEditingController input;
  final bool streaming;
  final bool recording;
  final bool transcribing;
  final bool speaking;
  final AnimationController pulse;
  final List<Color> gradient;
  final VoidCallback onMic;
  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    final stop = streaming || speaking || recording;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: Glass(
                radius: 30,
                alpha: 0.08,
                borderAlpha: 0.12,
                padding: const EdgeInsets.only(left: 18, right: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: TextField(
                        controller: input,
                        minLines: 1,
                        maxLines: 5,
                        textCapitalization: TextCapitalization.sentences,
                        style: const TextStyle(fontSize: 15.5),
                        decoration: const InputDecoration(
                          hintText: 'Ask vyuan or give a task…',
                          hintStyle: TextStyle(color: Palette.muted),
                          filled: false,
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          contentPadding: EdgeInsets.symmetric(vertical: 15),
                        ),
                        onSubmitted: (_) => onSend(),
                      ),
                    ),
                    ValueListenableBuilder<TextEditingValue>(
                      valueListenable: input,
                      builder: (_, v, _) => AnimatedSwitcher(
                        duration: const Duration(milliseconds: 180),
                        transitionBuilder: (c, a) =>
                            ScaleTransition(scale: a, child: c),
                        child: v.text.trim().isEmpty
                            ? const SizedBox(key: ValueKey('none'), width: 6, height: 50)
                            : Padding(
                                key: const ValueKey('send'),
                                padding: const EdgeInsets.only(bottom: 7),
                                child: GestureDetector(
                                  onTap: onSend,
                                  child: Container(
                                    width: 38,
                                    height: 38,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      gradient: LinearGradient(colors: gradient),
                                    ),
                                    child: const Icon(Icons.arrow_upward_rounded,
                                        color: Colors.white, size: 20),
                                  ),
                                ),
                              ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 10),
            _MicOrb(
              pulse: pulse,
              recording: recording,
              busy: transcribing,
              stop: stop,
              onTap: onMic,
            ),
          ],
        ),
      ),
    );
  }
}

/// The big round microphone button, with ripples while listening.
class _MicOrb extends StatelessWidget {
  const _MicOrb({
    required this.pulse,
    required this.recording,
    required this.busy,
    required this.stop,
    required this.onTap,
  });

  final Animation<double> pulse;
  final bool recording;
  final bool busy;
  final bool stop;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    const size = 56.0;
    final colors = recording ? Palette.accentWarm : Palette.accent;
    return SizedBox(
      width: size + 20,
      height: size + 20,
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (recording)
            AnimatedBuilder(
              animation: pulse,
              builder: (_, _) => Container(
                width: size + 18 * pulse.value,
                height: size + 18 * pulse.value,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: Palette.pink.withValues(alpha: 0.5 * (1 - pulse.value)),
                    width: 2,
                  ),
                ),
              ),
            ),
          GestureDetector(
            onTap: onTap,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 220),
              width: size,
              height: size,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  colors: colors,
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                boxShadow: [
                  BoxShadow(
                    color: colors.first.withValues(alpha: 0.5),
                    blurRadius: 18,
                    spreadRadius: 1,
                  ),
                ],
              ),
              child: Icon(
                busy
                    ? Icons.sync_rounded
                    : stop
                        ? Icons.stop_rounded
                        : Icons.mic_rounded,
                color: Colors.white,
                size: 28,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Card for a device action. Shows what the agent did / is doing; tier>=2
/// actions the agent is not waiting on (legacy mode) keep a Review button.
class _ActionCard extends ConsumerWidget {
  const _ActionCard({required this.action});
  final AgentAction action;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final a = action;
    final theme = Theme.of(context);
    final ctrl = ref.read(chatProvider.notifier);
    final done = a.result;
    final waiting = a.awaitResult && done == null && !a.isExpired;
    // Only data lookups return something worth showing inline.
    final showResult = done != null && done.length < 70 && !done.startsWith('[');

    Widget trailing;
    if (done != null) {
      final failed = done == 'cancelled' ||
          done.startsWith('failed') ||
          done.contains('denied') ||
          done.contains('not granted') ||
          done.startsWith('no ') && a.type != 'read_calendar';
      trailing = Icon(
        failed ? Icons.error_outline : Icons.check_circle,
        size: 16,
        color: failed ? theme.colorScheme.error : Colors.greenAccent.shade700,
      );
    } else if (waiting) {
      trailing = const SizedBox(
        width: 14,
        height: 14,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    } else if (a.isExpired) {
      trailing = const SizedBox.shrink();
    } else {
      trailing = TextButton(
        style: TextButton.styleFrom(
          visualDensity: VisualDensity.compact,
          padding: const EdgeInsets.symmetric(horizontal: 10),
        ),
        onPressed: () async {
          if (a.requiresConfirmation) {
            final ok = await showDialog<bool>(
              context: context,
              builder: (c) => AlertDialog(
                title: Text(a.summary),
                content: a.details.isEmpty ? null : SelectableText(a.details),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(c, false),
                    child: const Text('Cancel'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(c, true),
                    child: const Text('Do it'),
                  ),
                ],
              ),
            );
            if (ok != true) return;
          }
          await ctrl.runAction(a);
        },
        child: Text(a.requiresConfirmation ? 'Review' : 'Run'),
      );
    }

    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.22),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.bolt_rounded, size: 18, color: theme.colorScheme.primary),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              showResult
                  ? '${a.summary}  ·  $done'
                  : a.isExpired && done == null
                      ? '${a.summary}  ·  expired — ask again'
                      : a.summary,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13),
            ),
          ),
          const SizedBox(width: 8),
          trailing,
        ],
      ),
    );
  }
}

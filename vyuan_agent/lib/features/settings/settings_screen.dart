import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:go_router/go_router.dart';

import '../../core/api_client.dart';
import '../../core/auth.dart';
import '../../core/config.dart';
import '../../core/device_actions.dart';
import '../../core/voice.dart';
import '../../core/wake.dart';

/// Backend URL, pairing state, and sensitive-access status.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _url = TextEditingController();
  Map<String, bool> _access = {};
  bool _paired = false;
  bool _autoSpeak = false;
  bool _autoSend = true;
  bool _autoSendMessages = true;
  bool _geminiStt = false;
  String _mic = 'auto';
  bool _alwaysOn = true;
  bool _paySafe = true;
  bool _onDemand = true;

  @override
  void initState() {
    super.initState();
    AppConfig.baseUrl().then((v) => _url.text = v);
    DeviceActions.accessStatus().then((v) => setState(() => _access = v));
    AuthStore.token().then((t) => setState(() => _paired = t != null));
    VoiceService.autoSpeak().then((v) => setState(() => _autoSpeak = v));
    VoiceService.autoSendVoice().then((v) => setState(() => _autoSend = v));
    SharedPreferences.getInstance().then((p) =>
        setState(() => _autoSendMessages = p.getBool('auto_send_messages') ?? true));
    VoiceService.useGeminiStt().then((v) => setState(() => _geminiStt = v));
    VoiceService.micChoice().then((v) => setState(() => _mic = v));
    WakeService.alwaysOn().then((v) => setState(() => _alwaysOn = v));
    SharedPreferences.getInstance().then((p) =>
        setState(() {
          _paySafe = p.getBool('payment_safe') ?? true;
          _onDemand = p.getBool('screen_on_demand') ?? true;
        }));
  }

  Future<void> _revoke() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Unpair this device?'),
        content: const Text(
            'The token is revoked server-side and deleted from this phone.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Unpair'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await ApiClient().revoke();
    if (mounted) context.go('/pair');
  }

  static const _micLabels = {
    'auto': 'Auto (recommended)',
    'phone': 'Phone microphone',
    'mic': 'Phone mic (standard)',
    'camcorder': 'Second phone mic (camera)',
    'speaker': 'Speaker-mode mic',
    'speakermic': 'Speaker-mode mic (standard)',
    'speakercam': 'Speaker-mode mic (camera)',
    'external': 'Headset / USB / Bluetooth mic',
  };

  Future<void> _testMics() async {
    final wasHandsFree = WakeService.enabled;
    WakeService.pause();
    if (!mounted) return;
    final results = ValueNotifier<List<Map<String, dynamic>>?>(null);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (c) => ValueListenableBuilder(
        valueListenable: results,
        builder: (c, r, _) => AlertDialog(
          title: const Text('Test microphones'),
          content: r == null
              ? const Column(mainAxisSize: MainAxisSize.min, children: [
                  Text('Keep talking for about 15 seconds — say anything, '
                      'like "testing one two three". Each microphone is tried in turn.'),
                  SizedBox(height: 16),
                  LinearProgressIndicator(),
                ])
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final m in r)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('${m['label']}'),
                            const SizedBox(height: 4),
                            LinearProgressIndicator(
                              value: ((m['peak'] as num) * 4).clamp(0.0, 1.0).toDouble(),
                            ),
                            Text(
                              m['ok'] != true
                                  ? "couldn't open"
                                  : (m['peak'] as num) < 0.002
                                      ? 'silent — not picking you up'
                                      : 'hearing you',
                              style: Theme.of(c).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
          actions: [
            if (r != null)
              TextButton(
                onPressed: () => Navigator.pop(c),
                child: const Text('Close'),
              ),
          ],
        ),
      ),
    );
    // Probe each path in turn (takes ~2 s per mic).
    final r = await DeviceActions.micProbe(ms: 1800);
    results.value = r;
    // Pick the loudest working mic automatically.
    Map<String, dynamic>? best;
    for (final m in r) {
      if (m['ok'] == true &&
          (m['peak'] as num) >= 0.002 &&
          (best == null || (m['rms'] as num) > (best['rms'] as num))) {
        best = m;
      }
    }
    await VoiceService.setBestMic(best?['key'] as String?);
    if (best != null) {
      await VoiceService.setMicChoice('auto');
      if (mounted) setState(() => _mic = 'auto');
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(best == null
            ? 'No microphone picked up your voice. Try again, closer.'
            : 'Using: ${best['label']}'),
      ));
    }
    if (wasHandsFree) WakeService.resume();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          ListTile(
            leading: Icon(_paired ? Icons.link : Icons.link_off),
            title: Text(_paired ? 'Device paired' : 'Not paired'),
            subtitle: const Text('Token stored in secure storage'),
            trailing: _paired
                ? TextButton(onPressed: _revoke, child: const Text('Unpair'))
                : null,
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _url,
            decoration: const InputDecoration(
              labelText: 'Backend URL',
              helperText:
                  'Physical phone: use your Mac\'s LAN IP, e.g. http://192.168.1.10:8000',
              border: OutlineInputBorder(),
            ),
            onSubmitted: (v) => AppConfig.setBaseUrl(v.trim()),
          ),
          const ListTile(
            leading: Icon(Icons.mic_none_rounded),
            title: Text('Quick Settings tile'),
            subtitle: Text(
                'Swipe down twice, tap the pencil / "+" in the panel and drag the '
                '"vyuan" tile in, next to Wi-Fi and Bluetooth. Tap it to talk from '
                'any screen, tap again to stop. It never appears in screenshots.'),
          ),
          SwitchListTile(
            title: const Text('Always listen for "hey buddy"'),
            subtitle: const Text(
                'Keeps hearing the wake word with the screen off and when idle, like '
                'Siri. Uses a low-power sound gate, but costs some battery. Phones '
                'reserve their always-on hardware chip for the built-in assistant, so '
                'this runs in software. Turn off to listen only while the screen is on.'),
            value: _alwaysOn,
            onChanged: (v) {
              WakeService.setAlwaysOn(v);
              setState(() => _alwaysOn = v);
            },
          ),
          SwitchListTile(
            title: const Text('Screen control only when needed'),
            subtitle: Text(
                'Paytm / Google Pay raise a fraud alert while any app has screen '
                'control (accessibility) switched on. With this on, vyuan keeps it OFF '
                'and turns it on only while a task is tapping around in other apps, '
                'then off again. Voice, calls, messages and the assistant work without it.'
                '${_access['payment_auto_off_ready'] == true ? '' : '\n\nNeeds a one-time permission — on the computer, with the phone connected, run:\nadb shell pm grant com.example.vyuan_agent android.permission.WRITE_SECURE_SETTINGS'}'),
            value: _onDemand,
            onChanged: (v) async {
              (await SharedPreferences.getInstance()).setBool('screen_on_demand', v);
              setState(() => _onDemand = v);
            },
          ),
          SwitchListTile(
            title: const Text('Payment-safe mode'),
            subtitle: Text(
                'Google Pay, Paytm, PhonePe and bank apps block phones that have a '
                'screen-reading service on, and may call vyuan "unsafe". With this on, '
                'vyuan hides itself and stops any task when one of them opens'
                '${_access['payment_auto_off_ready'] == true ? ', and switches screen control off until you finish (it returns by itself after a few minutes, when the screen turns off, or when you open vyuan).' : '.\n\nTo also switch screen control off automatically, run this once on the computer with the phone connected:\nadb shell pm grant com.example.vyuan_agent android.permission.WRITE_SECURE_SETTINGS'}'),
            value: _paySafe,
            onChanged: (v) async {
              (await SharedPreferences.getInstance()).setBool('payment_safe', v);
              setState(() => _paySafe = v);
            },
          ),
          SwitchListTile(
            title: const Text('Send messages without asking'),
            subtitle: const Text(
                'When you tell vyuan to message someone, it taps Send in WhatsApp, '
                'Instagram, Telegram and SMS apps by itself. Turn off to approve '
                'each Send on screen. Payments, deletes and other apps always ask.'),
            value: _autoSendMessages,
            onChanged: (v) async {
              (await SharedPreferences.getInstance())
                  .setBool('auto_send_messages', v);
              setState(() => _autoSendMessages = v);
            },
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Microphone',
                    style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 4),
                Text(
                  'If your phone\'s own mic is dead, run the test: vyuan finds the '
                  'mic that still hears you (speaker-mode, headset…) and uses it in Auto.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  key: ValueKey(_mic),
                  initialValue: _micLabels.containsKey(_mic) ? _mic : 'auto',
                  isExpanded: true,
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  ),
                  items: [
                    for (final e in _micLabels.entries)
                      DropdownMenuItem(
                        value: e.key,
                        child: Text(e.value, overflow: TextOverflow.ellipsis),
                      ),
                  ],
                  onChanged: (v) async {
                    if (v == null) return;
                    await VoiceService.setMicChoice(v);
                    setState(() => _mic = v);
                    // restart the listener so it re-opens on the chosen mic
                    if (WakeService.enabled) {
                      await WakeService.pause();
                      WakeService.resume();
                    }
                  },
                ),
              ],
            ),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(left: 12, bottom: 8),
              child: OutlinedButton.icon(
                onPressed: _testMics,
                icon: const Icon(Icons.mic_external_on_outlined),
                label: const Text('Test microphones'),
              ),
            ),
          ),
          SwitchListTile(
            title: const Text('Auto-send voice commands'),
            subtitle: const Text(
                'Spoken commands are sent immediately without the send button'),
            value: _autoSend,
            onChanged: (v) {
              VoiceService.setAutoSendVoice(v);
              setState(() => _autoSend = v);
            },
          ),
          SwitchListTile(
            title: const Text('Use Gemini for transcription'),
            subtitle: const Text(
                'Off (default): instant on-device recognition that stops by itself when you pause. '
                'On: uploads audio — slower, but better with mixed languages and unusual names'),
            value: _geminiStt,
            onChanged: (v) {
              VoiceService.setUseGeminiStt(v);
              setState(() => _geminiStt = v);
            },
          ),
          SwitchListTile(
            title: const Text('Speak replies automatically'),
            subtitle: const Text('vyuan reads answers aloud after they finish'),
            value: _autoSpeak,
            onChanged: (v) {
              VoiceService.setAutoSpeak(v);
              setState(() => _autoSpeak = v);
            },
          ),
          const SizedBox(height: 24),
          Text('Sensitive access',
              style: Theme.of(context).textTheme.titleMedium),
          for (final e in _access.entries)
            SwitchListTile(
              title: Text(e.key),
              value: e.value,
              onChanged: null, // read-only; granted in system settings
            ),
          ListTile(
            leading: const Icon(Icons.notifications_paused_outlined),
            title: const Text('Do Not Disturb access'),
            subtitle: Text(_access['do_not_disturb_access'] == true
                ? 'Granted — "keep silent" can mute a ringing call'
                : 'Needed so "keep silent" can mute a ringing call without answering'),
            trailing: TextButton(
              onPressed: DeviceActions.openDndSettings,
              child: const Text('Open'),
            ),
          ),
          Card(
            margin: const EdgeInsets.symmetric(vertical: 12),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        _access['accessibility_screen_control'] == true
                            ? Icons.check_circle
                            : Icons.touch_app_outlined,
                        color: _access['accessibility_screen_control'] == true
                            ? Colors.greenAccent.shade700
                            : null,
                      ),
                      const SizedBox(width: 10),
                      Text(
                        'Agent screen control',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Lets vyuan finish tasks inside other apps — open YouTube '
                    'and play a song, send a message — by seeing the screen and '
                    'tapping for you. It asks before Send / Pay / Delete, never '
                    'works in banking, payment, password or permission screens, '
                    'and a Stop button is always on screen while it works.\n\n'
                    'Turn on "vyuan agent" under Accessibility. If Android says '
                    '"restricted setting", open App info → ⋮ → Allow restricted '
                    'settings first.',
                    style: TextStyle(fontSize: 12.5),
                  ),
                  const SizedBox(height: 10),
                  FilledButton.tonal(
                    onPressed: () async {
                      await DeviceActions.openAccessibilitySettings();
                    },
                    child: const Text('Open Accessibility settings'),
                  ),
                  TextButton(
                    onPressed: () => DeviceActions.accessStatus()
                        .then((v) => setState(() => _access = v)),
                    child: const Text('Refresh status'),
                  ),
                ],
              ),
            ),
          ),
          FilledButton.tonalIcon(
            icon: const Icon(Icons.notifications_active),
            label: const Text('Grant notification access (system setting)'),
            onPressed: DeviceActions.openNotificationAccessSettings,
          ),
          const SizedBox(height: 12),
          const Text(
            'Call screening: set vyuan as the call-screening app in '
            'Settings > Apps > Default apps to enable reject+SMS.',
          ),
        ],
      ),
    );
  }
}

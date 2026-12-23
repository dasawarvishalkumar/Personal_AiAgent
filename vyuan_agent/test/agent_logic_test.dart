import 'package:flutter_test/flutter_test.dart';
import 'package:vyuan_agent/core/call_assistant.dart';
import 'package:vyuan_agent/core/device_actions.dart';
import 'package:vyuan_agent/core/voice.dart';

void main() {
  group('cleanForSpeech', () {
    test('strips markdown, urls and emoji', () {
      expect(
        VoiceService.cleanForSpeech('**Done!** Open https://a.b/c now 🎉'),
        'Done! Open link now',
      );
    });
    test('keeps link text, drops target', () {
      expect(
        VoiceService.cleanForSpeech('See [the docs](https://x.y) please'),
        'See the docs please',
      );
    });
    test('removes bullets and code blocks', () {
      expect(
        VoiceService.cleanForSpeech('- one\n- two\n```\ncode\n```\nend'),
        'one two end',
      );
    });
    test('keeps Hindi text intact', () {
      expect(VoiceService.cleanForSpeech('नमस्ते, कैसे हैं?'), 'नमस्ते, कैसे हैं?');
    });
  });

  group('AgentAction', () {
    Map<String, dynamic> json(String type, Map<String, dynamic> args,
            {bool awaitResult = true, bool confirm = false}) =>
        {
          'type': type,
          'args': args,
          'label': '$type label',
          'risk_level': confirm ? 2 : 0,
          'requires_confirmation': confirm,
          'action_id': 'id1',
          'expires_at': DateTime.now().millisecondsSinceEpoch / 1000 + 60,
          'await_result': awaitResult,
        };

    test('parses await_result and defaults it to false', () {
      expect(AgentAction.fromJson(json('battery_status', {})).awaitResult, isTrue);
      final legacy = json('web_search', {'query': 'x'})..remove('await_result');
      expect(AgentAction.fromJson(legacy).awaitResult, isFalse);
    });

    test('summary and details are human readable', () {
      final a = AgentAction.fromJson(json(
        'compose_email',
        {'to': 'a@b.com', 'subject': 'Hi', 'body': 'Hello there'},
        confirm: true,
      ));
      expect(a.summary, 'Email a@b.com');
      expect(a.details, contains('Subject: Hi'));
      expect(a.details, contains('Hello there'));

      final alarm = AgentAction.fromJson(
        json('set_alarm', {'hour': '6', 'minute': '5'}),
      );
      expect(alarm.summary, 'Alarm at 06:05');
    });

    test('expired actions refuse to run', () async {
      final a = AgentAction.fromJson(
        json('web_search', {'query': 'x'})..['expires_at'] = 1.0,
      );
      expect(a.isExpired, isTrue);
      final out = await DeviceActions.perform(a);
      expect(out.ok, isFalse);
    });
  });

  group('CallAssistant.parse', () {
    test('answer', () {
      for (final t in ['answer', 'accept the call', 'pick it up', 'yes', 'haan utha']) {
        expect(CallAssistant.parse(t), CallIntent.answer, reason: t);
      }
    });
    test('reject', () {
      for (final t in ['reject', 'decline it', 'cut the call', 'no', "don't pick up"]) {
        expect(CallAssistant.parse(t), CallIntent.reject, reason: t);
      }
    });
    test('reject with message', () {
      for (final t in ['reject with message', 'decline and send a message', 'reply with a text']) {
        expect(CallAssistant.parse(t), CallIntent.rejectWithMessage, reason: t);
      }
    });
    test('answer on speaker', () {
      for (final t in ['answer on speaker', 'pick up on loudspeaker', 'speaker', 'accept it on speakerphone']) {
        expect(CallAssistant.parse(t), CallIntent.answerSpeaker, reason: t);
      }
    });
    test('keep silent', () {
      for (final t in ['keep silent', 'silence it', 'mute the ringer', 'do not disturb', 'keep it on silent']) {
        expect(CallAssistant.parse(t), CallIntent.silence, reason: t);
      }
    });
    test('unclear', () {
      expect(CallAssistant.parse(''), CallIntent.none);
      expect(CallAssistant.parse('what time is it'), CallIntent.none);
    });
  });
}

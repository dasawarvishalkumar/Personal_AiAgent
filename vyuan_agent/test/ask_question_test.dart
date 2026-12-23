import 'package:flutter_test/flutter_test.dart';
import 'package:vyuan_agent/core/voice.dart';

void main() {
  test('only real questions keep the mic open', () {
    expect(VoiceService.asksQuestion('Who should I send it to?'), isTrue);
    expect(VoiceService.asksQuestion('Hukum song is playing.'), isFalse);
    expect(VoiceService.asksQuestion('Hukum song is playing. Anything else?'), isTrue);
    expect(VoiceService.isOfferOnly('Hukum song is playing. Anything else?'), isTrue);
    expect(VoiceService.isOfferOnly('Who should I send it to?'), isFalse);
  });
}

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:vyuan_agent/app/app.dart';
import 'package:vyuan_agent/core/auth.dart';
import 'package:vyuan_agent/features/auth/pair_screen.dart';

void main() {
  testWidgets('unpaired device lands on pair screen', (tester) async {
    // No token -> router redirects to /pair.
    PairScreen.autoSearch = false;
    AuthStore.tokenOverride = () async => null;
    addTearDown(() => AuthStore.tokenOverride = null);

    await tester.pumpWidget(const ProviderScope(child: VyuanApp()));
    await tester.pumpAndSettle();
    expect(find.text('Pair with vyuan'), findsOneWidget);
    expect(find.byType(TextField), findsNWidgets(2)); // URL + code
  });
}

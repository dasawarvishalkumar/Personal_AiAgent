import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app/app.dart';
import 'core/device_actions.dart';
import 'core/discovery.dart';
import 'core/reminders.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  ReminderService.init(); // fire-and-forget; tz + channel setup
  runApp(const ProviderScope(child: VyuanApp()));
  DeviceActions.audioRoute('release'); // clear any Bluetooth link a past run left open
  Discovery.ensure(); // re-find the backend if its address changed
}

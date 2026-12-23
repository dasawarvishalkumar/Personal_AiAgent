import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import 'api_client.dart';

/// On-device reminder scheduling. Local notifications are the source of truth
/// for firing; a copy is mirrored to the backend `tasks` table (best-effort)
/// so vyuan can see open tasks in its context.
class ReminderService {
  static final _plugin = FlutterLocalNotificationsPlugin();
  static bool _ready = false;

  static Future<void> init() async {
    if (_ready) return;
    tzdata.initializeTimeZones();
    try {
      final zone = await FlutterTimezone.getLocalTimezone();
      tz.setLocalLocation(tz.getLocation(zone.identifier));
    } catch (_) {
      tz.setLocalLocation(tz.UTC);
    }
    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      ),
    );
    _ready = true;
  }

  /// Schedules a local notification at [dueAt] and mirrors it to the backend.
  static Future<String> schedule(String title, DateTime? dueAt) async {
    await init();
    dueAt ??= DateTime.now().add(const Duration(hours: 1));
    final id = title.hashCode & 0x7fffffff;
    await _plugin.zonedSchedule(
      id: id,
      title: 'vyuan reminder',
      body: title,
      scheduledDate: tz.TZDateTime.from(dueAt, tz.local),
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          'vyuan_reminders',
          'Reminders',
          importance: Importance.high,
          priority: Priority.high,
        ),
      ),
      // inexact — no restricted exact-alarm permission needed
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
    );

    // mirror to backend (best-effort — local fire is the source of truth)
    try {
      await ApiClient().createTask(title, dueAt);
    } catch (_) {}
    return 'reminder set for ${_fmt(dueAt)}';
  }

  static String _fmt(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')} '
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
}

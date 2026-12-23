import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Backend base URL. Defaults: Android emulator -> host loopback via 10.0.2.2;
/// a physical phone needs the Mac's LAN IP — set it in Settings.
class AppConfig {
  static const _key = 'backend_base_url';
  static const defaultUrl = 'http://10.0.2.2:8000';

  static Future<String> baseUrl() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_key);
    if (saved != null && saved.isNotEmpty) return saved;
    return kIsWeb ? 'http://127.0.0.1:8000' : defaultUrl;
  }

  static Future<void> setBaseUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, url);
  }
}

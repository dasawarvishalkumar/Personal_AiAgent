import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Backend base URL. Defaults to the hosted (Railway) backend so the app works
/// over the internet out of the box. For a local backend, change it in
/// Settings (emulator: http://10.0.2.2:8000, phone: the Mac's LAN IP).
class AppConfig {
  static const _key = 'backend_base_url';
  static const defaultUrl =
      'https://personalaiagent-production-58643f8f.up.railway.app';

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

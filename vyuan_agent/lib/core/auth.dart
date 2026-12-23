import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Device token storage — Keychain on iOS, EncryptedSharedPreferences/Keystore
/// on Android. Falls back to SharedPreferences when secure storage is
/// unavailable or hangs (tests, desktops without a secrets service).
class AuthStore {
  static const _storage = FlutterSecureStorage();
  static const _key = 'vyuan_device_token';
  static const _timeout = Duration(seconds: 2);

  /// Test seam: when set, secure storage is bypassed entirely.
  static Future<String?> Function()? tokenOverride;

  static Future<String?> token() async {
    if (tokenOverride != null) return tokenOverride!();
    try {
      return await _storage.read(key: _key).timeout(_timeout);
    } catch (_) {
      return (await SharedPreferences.getInstance()).getString(_key);
    }
  }

  static Future<void> save(String token) async {
    try {
      await _storage.write(key: _key, value: token).timeout(_timeout);
    } catch (_) {
      await (await SharedPreferences.getInstance()).setString(_key, token);
    }
  }

  static Future<void> clear() async {
    try {
      await _storage.delete(key: _key).timeout(_timeout);
    } catch (_) {
      await (await SharedPreferences.getInstance()).remove(_key);
    }
  }
}

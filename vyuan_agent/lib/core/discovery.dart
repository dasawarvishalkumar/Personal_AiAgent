import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'config.dart';

/// Finds the vyuan backend on the local Wi-Fi so nobody has to type an IP.
///
/// The backend listens on 0.0.0.0:8000 and answers GET /health with
/// {"app":"vyuan"}. We try the last known address first, then sweep the
/// phone's own /24 subnet (e.g. 192.168.0.1–254) for that answer.
class Discovery {
  /// Ports the backend may listen on (8011 is the one currently used).
  static const ports = [8011, 8000];
  static Future<String?>? _running;

  /// GET {base}/health → decoded JSON if it is a vyuan backend, else null.
  static Future<Map<String, dynamic>?> probe(
    String base, {
    Duration timeout = const Duration(milliseconds: 700),
  }) async {
    final c = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await c.getUrl(Uri.parse('$base/health')).timeout(timeout);
      final res = await req.close().timeout(timeout);
      if (res.statusCode != 200) return null;
      final body = await res.transform(utf8.decoder).join().timeout(timeout);
      final j = jsonDecode(body);
      if (j is Map<String, dynamic> && j['app'] == 'vyuan') return j;
    } catch (_) {
    } finally {
      c.close(force: true);
    }
    return null;
  }

  /// Returns a working backend URL (saving it), or null if none was found.
  /// Concurrent callers share one search.
  static Future<String?> ensure({bool force = false}) {
    return _running ??= _ensure(force).whenComplete(() => _running = null);
  }

  static Future<String?> _ensure(bool force) async {
    final saved = await AppConfig.baseUrl();
    if (!force && await probe(saved, timeout: const Duration(seconds: 2)) != null) {
      return saved;
    }
    final found = await _search(skip: saved);
    if (found != null) {
      debugPrint('[vyuan] backend found at $found');
      await AppConfig.setBaseUrl(found);
    }
    return found;
  }

  static Future<String?> _search({String? skip}) async {
    // emulator → host machine
    for (final port in ports) {
      if (await probe('http://10.0.2.2:$port') != null) {
        return 'http://10.0.2.2:$port';
      }
    }
    final own = <String>{};
    final prefixes = <String>{};
    try {
      final ifs = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final i in ifs) {
        final n = i.name.toLowerCase();
        if (n.contains('rmnet') || n.contains('ccmni') || n.contains('tun')) {
          continue; // mobile data / VPN — not the Wi-Fi
        }
        for (final a in i.addresses) {
          if (!_isPrivate(a.address)) continue;
          own.add(a.address);
          prefixes.add(a.address.substring(0, a.address.lastIndexOf('.')));
        }
      }
    } catch (_) {}
    for (final prefix in prefixes) {
      final hosts = [
        for (var h = 1; h <= 254; h++)
          for (final port in ports) 'http://$prefix.$h:$port',
      ]..removeWhere((b) => own.any((o) => b.startsWith('http://$o:')));
      for (var i = 0; i < hosts.length; i += 64) {
        final batch = hosts.skip(i).take(64);
        final hits = await Future.wait(batch.map((base) async {
          return await probe(base, timeout: const Duration(milliseconds: 600)) != null
              ? base
              : null;
        }));
        final hit = hits.whereType<String>().firstOrNull;
        if (hit != null) return hit;
      }
    }
    return null;
  }

  static bool _isPrivate(String ip) {
    final p = ip.split('.').map(int.tryParse).toList();
    if (p.length != 4 || p.contains(null)) return false;
    final a = p[0]!, b = p[1]!;
    return a == 10 || (a == 192 && b == 168) || (a == 172 && b >= 16 && b <= 31);
  }
}

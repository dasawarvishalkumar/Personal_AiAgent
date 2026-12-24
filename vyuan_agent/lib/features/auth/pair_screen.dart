import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../core/api_client.dart';
import '../../core/config.dart';
import '../../core/discovery.dart';

/// Pair this phone to the vyuan backend.
/// The owner mints a code. Local backend (on the Mac):
///   curl -X POST http://127.0.0.1:8000/api/v1/auth/pairing-code
/// Hosted backend (needs ADMIN_KEY set on the server):
///   curl -X POST `URL`/api/v1/auth/admin-pairing-code -H "X-Admin-Key: `KEY`"
class PairScreen extends StatefulWidget {
  const PairScreen({super.key});

  /// Tests switch this off (the search animates and touches the network).
  static bool autoSearch = true;

  @override
  State<PairScreen> createState() => _PairScreenState();
}

class _PairScreenState extends State<PairScreen> {
  final _url = TextEditingController();
  final _code = TextEditingController();
  bool _busy = false;
  String? _error;
  String? _status;

  @override
  void initState() {
    super.initState();
    AppConfig.baseUrl().then((v) => _url.text = v);
    if (PairScreen.autoSearch) _auto();
  }

  /// Find the backend on the Wi-Fi and, if it allows, pair without a code.
  Future<void> _auto() async {
    setState(() {
      _busy = true;
      _error = null;
      _status = 'Looking for vyuan on your Wi-Fi…';
    });
    try {
      final url = await Discovery.ensure();
      if (url == null) {
        setState(() => _error =
            'Could not find the backend. Is it running on the Mac, and are both on the same Wi-Fi?');
        return;
      }
      _url.text = url;
      final health = await Discovery.probe(url);
      if (health?['lan_pair'] == true) {
        setState(() => _status = 'Found it — connecting…');
        await ApiClient().pairLan('android-phone');
        if (mounted) context.go('/chat');
        return;
      }
      setState(() =>
          _status = 'Found the backend. Enter the 6-digit pairing code to finish.');
    } on DioException catch (e) {
      setState(() => _error = 'Could not pair automatically: ${e.response?.statusCode ?? e.message}');
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pair() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await AppConfig.setBaseUrl(_url.text.trim());
      await ApiClient().pair(_code.text.trim(), 'android-phone');
      if (mounted) context.go('/chat');
    } on DioException catch (e) {
      setState(() => _error = e.response?.statusCode == 401
          ? 'Invalid or expired code — mint a fresh one'
          : 'Cannot reach backend: ${e.message}');
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Pair with vyuan')),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_status != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(_status!),
              ),
            const Text(
              'Manual pairing — mint a code on your computer.\n'
              'Hosted server:\n'
              'curl -X POST <backend-url>/api/v1/auth/admin-pairing-code '
              '-H "X-Admin-Key: <your key>"\n'
              'Local server:\n'
              'curl -X POST http://127.0.0.1:8000/api/v1/auth/pairing-code',
              style: TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
            const SizedBox(height: 20),
            TextField(
              controller: _url,
              decoration: const InputDecoration(
                labelText: 'Backend URL',
                hintText: 'https://your-app.up.railway.app',
                border: OutlineInputBorder(),
              ),
              keyboardType: TextInputType.url,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _code,
              decoration: const InputDecoration(
                labelText: '6-digit pairing code',
                border: OutlineInputBorder(),
              ),
              keyboardType: TextInputType.number,
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(_error!,
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error)),
              ),
            const SizedBox(height: 20),
            FilledButton(
              onPressed: _busy ? null : _pair,
              child: _busy
                  ? const SizedBox(
                      height: 18,
                      width: 18,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Text('Pair'),
            ),
            TextButton(
              onPressed: _busy ? null : _auto,
              child: const Text('Search for backend again'),
            ),
          ],
        ),
      ),
    );
  }
}

import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_timezone/flutter_timezone.dart';

import 'auth.dart';
import 'config.dart';
import 'discovery.dart';

class SseEvent {
  SseEvent(this.event, this.data);
  final String event;
  final String data;
}

class UnauthorizedException implements Exception {
  @override
  String toString() => 'device token rejected — re-pair this phone';
}

class ApiClient {
  Future<Dio> _dio() async {
    final dio = Dio(BaseOptions(
      baseUrl: await AppConfig.baseUrl(),
      // Fail fast (default is the OS timeout, ~2 min) so a changed IP is noticed
      connectTimeout: const Duration(seconds: 5),
    ));
    final token = await AuthStore.token();
    if (token != null) {
      dio.options.headers['Authorization'] = 'Bearer $token';
    }
    dio.interceptors.add(
      InterceptorsWrapper(
        onError: (e, handler) async {
          // Can't reach the backend (Mac got a new IP / app just started on a
          // new Wi-Fi): look for it on the network once, then retry.
          final conn = e.type == DioExceptionType.connectionTimeout ||
              e.type == DioExceptionType.connectionError;
          if (conn && e.requestOptions.extra['rediscovered'] != true) {
            final found = await Discovery.ensure(force: true);
            if (found != null) {
              final ro = e.requestOptions
                ..baseUrl = found
                ..extra['rediscovered'] = true;
              dio.options.baseUrl = found;
              try {
                return handler.resolve(await dio.fetch(ro));
              } on DioException catch (e2) {
                return handler.next(e2);
              }
            }
          }
          if (e.response?.statusCode == 401) {
            handler.reject(
              DioException(
                requestOptions: e.requestOptions,
                error: UnauthorizedException(),
              ),
            );
          } else {
            handler.next(e);
          }
        },
      ),
    );
    return dio;
  }

  /// Pairing needs no auth — the phone sends the one-time code.
  Future<String> pair(String code, String deviceName) async {
    final dio = Dio(BaseOptions(baseUrl: await AppConfig.baseUrl()));
    final res = await dio.post(
      '/api/v1/auth/pair',
      data: {'code': code, 'device_name': deviceName},
    );
    final token = res.data['device_token'] as String;
    await AuthStore.save(token);
    return token;
  }

  /// Code-free pairing on the home network (backend: LAN_AUTO_PAIR=true).
  Future<String> pairLan(String deviceName) async {
    final dio = Dio(BaseOptions(
      baseUrl: await AppConfig.baseUrl(),
      connectTimeout: const Duration(seconds: 5),
    ));
    final res = await dio
        .post('/api/v1/auth/pair-lan', data: {'device_name': deviceName});
    final token = res.data['device_token'] as String;
    await AuthStore.save(token);
    return token;
  }

  Future<void> revoke() async {
    final dio = await _dio();
    try {
      await dio.post('/api/v1/auth/revoke');
    } finally {
      await AuthStore.clear();
    }
  }

  Future<String> createConversation() async {
    final dio = await _dio();
    final res = await dio.post('/api/v1/conversations');
    return res.data['id'] as String;
  }

  Future<List<Map<String, dynamic>>> getMessages(String cid) async {
    final dio = await _dio();
    final res = await dio.get('/api/v1/conversations/$cid/messages');
    return (res.data as List).cast<Map<String, dynamic>>();
  }

  // ---------- tasks ----------

  /// Weather (for lat/lon, if known) + live news for the home screen.
  Future<Map<String, dynamic>> feed({double? lat, double? lon}) async {
    final dio = await _dio();
    final res = await dio.get(
      '/api/v1/feed',
      queryParameters: {
        if (lat != null && lon != null) ...{'lat': lat, 'lon': lon},
      },
      options: Options(receiveTimeout: const Duration(seconds: 20)),
    );
    return Map<String, dynamic>.from(res.data as Map);
  }

  Future<List<Map<String, dynamic>>> listTasks({String status = 'all'}) async {
    final dio = await _dio();
    final res = await dio.get('/api/v1/tasks', queryParameters: {'status': status});
    return (res.data as List).cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> createTask(String title, [DateTime? dueAt]) async {
    final dio = await _dio();
    final res = await dio.post('/api/v1/tasks', data: {
      'title': title,
      if (dueAt != null) 'due_at': dueAt.toUtc().toIso8601String(),
      'source': 'app',
    });
    return res.data as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> updateTask(String id, Map<String, dynamic> patch) async {
    final dio = await _dio();
    final res = await dio.patch('/api/v1/tasks/$id', data: patch);
    return res.data as Map<String, dynamic>;
  }

  Future<void> deleteTask(String id) async {
    final dio = await _dio();
    await dio.delete('/api/v1/tasks/$id');
  }

  // ---------- memories ----------

  Future<List<Map<String, dynamic>>> listMemories({String status = 'all'}) async {
    final dio = await _dio();
    final res = await dio.get('/api/v1/memories', queryParameters: {'status': status});
    return (res.data as List).cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> createMemory(String content, {String kind = 'fact'}) async {
    final dio = await _dio();
    final res = await dio.post('/api/v1/memories', data: {'content': content, 'kind': kind});
    return res.data as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> updateMemory(String id, Map<String, dynamic> patch) async {
    final dio = await _dio();
    final res = await dio.patch('/api/v1/memories/$id', data: patch);
    return res.data as Map<String, dynamic>;
  }

  Future<void> deleteMemory(String id) async {
    final dio = await _dio();
    await dio.delete('/api/v1/memories/$id');
  }

  Future<Map<String, dynamic>> exportMemories() async {
    final dio = await _dio();
    final res = await dio.post('/api/v1/memories/export');
    return res.data as Map<String, dynamic>;
  }

  /// Upload recorded audio for transcription.
  Future<String> transcribe(File audio) async {
    final dio = await _dio();
    final form = FormData.fromMap({
      'file': await MultipartFile.fromFile(
        audio.path,
        filename: 'voice.wav',
        contentType: DioMediaType('audio', 'wav'),
      ),
    });
    final res = await dio.post('/api/v1/stt', data: form);
    return res.data['text'] as String;
  }

  /// Tell the agent what happened when the phone ran (or the user denied)
  /// an action it is waiting on. Best-effort: a late/duplicate report 404s.
  Future<void> reportActionResult(
    String actionId,
    bool ok,
    String result,
  ) async {
    try {
      final dio = await _dio();
      await dio.post(
        '/api/v1/actions/$actionId/result',
        data: {'ok': ok, 'result': result},
      );
    } catch (_) {}
  }

  /// Streams SSE events for a user message. Cancel with [token].
  Stream<SseEvent> sendMessage(
    String cid,
    String content, {
    CancelToken? token,
    bool voice = false,
  }) async* {
    final dio = await _dio();
    String? zone;
    try {
      zone = (await FlutterTimezone.getLocalTimezone()).identifier;
    } catch (_) {}
    final res = await dio.post<ResponseBody>(
      '/api/v1/conversations/$cid/messages',
      data: {
        'content': content,
        'voice': voice,
        'timezone': ?zone,
      },
      options: Options(
        responseType: ResponseType.stream,
        headers: {'Accept': 'text/event-stream'},
      ),
      cancelToken: token,
    );

    var event = 'message';
    final buf = StringBuffer();
    await for (final chunk in res.data!.stream) {
      buf.write(utf8.decode(chunk, allowMalformed: true));
      var text = buf.toString();
      var idx = text.indexOf('\n\n');
      while (idx >= 0) {
        final frame = text.substring(0, idx);
        text = text.substring(idx + 2);
        idx = text.indexOf('\n\n');
        for (final line in frame.split('\n')) {
          if (line.startsWith('event:')) {
            event = line.substring(6).trim();
          } else if (line.startsWith('data:')) {
            yield SseEvent(event, line.substring(5).trim());
          }
        }
      }
      buf
        ..clear()
        ..write(text);
    }
  }
}

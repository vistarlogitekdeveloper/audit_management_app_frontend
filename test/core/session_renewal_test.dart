import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:audit_management_app_frontend/core/constants/app_constants.dart';
import 'package:audit_management_app_frontend/core/services/api_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _token(String name, {String role = 'auditor'}) =>
    'h.${base64Url.encode(utf8.encode(jsonEncode({'id': 'u1', 'role': role, 'name': name})))}.s';

final _old = _token('old');
final _new = _token('new');

/// Knows one good access token; every other one gets a 401. [renewal] answers
/// POST /auth/refresh: a token to hand out, a status, or 'drop' for no answer.
class _Server implements HttpClientAdapter {
  _Server({required this.good, required this.renewal});
  String good;
  Object renewal;
  int renewals = 0;
  final asked = <String>[];

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? body, Future<void>? cancel) async {
    asked.add('${o.method} ${o.path}');
    if (o.path == '/auth/refresh') {
      renewals++;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (renewal == 'drop') throw DioException.connectionError(requestOptions: o, reason: 'no route');
      if (renewal == 'page' || renewal == 'proxy') {
        return ResponseBody.fromString('<html>Plant Wi-Fi</html>', renewal == 'page' ? 200 : 403, headers: {
          Headers.contentTypeHeader: ['text/html'],
        });
      }
      return renewal is int
          ? _json({'success': false, 'message': 'Invalid refresh token'}, renewal as int)
          : _json({'success': true, 'data': {'accessToken': renewal}}, 200);
    }
    return o.headers['Authorization'] == 'Bearer $good'
        ? _json({'success': true, 'data': {'ok': true}}, 200)
        : _json({'success': false, 'message': 'Invalid or expired token'}, 401);
  }

  ResponseBody _json(Object data, int status) => ResponseBody.fromString(jsonEncode(data), status, headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      });

  @override
  void close({bool force = false}) {}
}

void main() {
  late SharedPreferences prefs;
  late ApiService api;
  late int signedOut;

  Future<void> start(_Server server, {String? refresh = 'r1'}) async {
    SharedPreferences.setMockInitialValues({
      AppConstants.authTokenKey: _old,
      if (refresh != null) AppConstants.refreshTokenKey: refresh,
      AppConstants.userRoleKey: AppConstants.roleAuditor,
      AppConstants.userIdKey: 'u1',
    });
    prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [sharedPreferencesProvider.overrideWithValue(prefs)]);
    addTearDown(c.dispose);
    api = c.read(apiServiceProvider);
    api.dio.httpClientAdapter = server;
    signedOut = 0;
    api.onUnauthorized.listen((_) => signedOut++);
  }

  String? saved() => prefs.getString(AppConstants.authTokenKey);

  test('an expired session is renewed, and the request goes through', () async {
    final server = _Server(good: _new, renewal: _new);
    await start(server);
    expect(await api.post('/audit-plans', data: {'a': 1}), {'success': true, 'data': {'ok': true}});
    expect(saved(), _new);
    expect(server.asked, ['POST /audit-plans', 'POST /auth/refresh', 'POST /audit-plans']);
    expect(signedOut, 0);
  });

  test('a screen full of requests renews once', () async {
    final server = _Server(good: _new, renewal: _new);
    await start(server);
    await Future.wait([for (var i = 0; i < 5; i++) api.get('/projects')]);
    expect(server.renewals, 1);
  });

  for (final refused in [401, 403]) {
    test('a refused renewal ($refused) signs out', () async {
      await start(_Server(good: _new, renewal: refused));
      await expectLater(api.get('/projects'), throwsA(isA<ApiException>()));
      await pumpEventQueue();
      expect(saved(), isNull);
      expect(signedOut, 1);
    });
  }

  for (final silent in ['drop', 'page', 'proxy', 500, 503]) {
    test('a renewal without an answer ($silent) keeps the session', () async {
      final server = _Server(good: _new, renewal: silent);
      await start(server);
      await expectLater(api.get('/projects'),
          throwsA(isA<ApiException>().having((e) => e.statusCode, 'status', isNot(401))));
      await pumpEventQueue();
      expect(saved(), _old);
      expect(signedOut, 0);
      server.renewal = _new;
      await api.get('/projects');
      expect(saved(), _new);
    });
  }

  test('without a renewal token a 401 signs out, as before', () async {
    final server = _Server(good: _new, renewal: _new);
    await start(server, refresh: null);
    await expectLater(api.get('/projects'), throwsA(isA<ApiException>()));
    await pumpEventQueue();
    expect(server.renewals, 0);
    expect(signedOut, 1);
  });

  test('a new token that is refused too signs out, and asks no third time', () async {
    final server = _Server(good: 'none', renewal: _new);
    await start(server);
    await expectLater(api.get('/projects'), throwsA(isA<ApiException>()));
    await pumpEventQueue();
    expect(server.asked.length, 3);
    expect(signedOut, 1);
  });

  test('someone whose role was changed signs in again', () async {
    final admin = _token('new', role: 'admin');
    await start(_Server(good: admin, renewal: admin));
    await expectLater(api.get('/projects'), throwsA(isA<ApiException>()));
    await pumpEventQueue();
    expect(saved(), isNull);
    expect(signedOut, 1);
  });

  test('a wrong password asks for no renewal', () async {
    final server = _Server(good: _new, renewal: _new);
    await start(server);
    await expectLater(api.post('/auth/login', data: {}), throwsA(isA<ApiException>()));
    expect(server.renewals, 0);
  });

  test('a photo upload renews too (it does not go through Dio)', () async {
    final tokens = <String?>[];
    final uploads = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => uploads.close(force: true));
    uploads.listen((r) async {
      await r.drain<void>();
      tokens.add(r.headers.value('authorization'));
      r.response.statusCode = tokens.last == 'Bearer $_new' ? 200 : 401;
      r.response.write('{"success":true}');
      await r.response.close();
    });
    await start(_Server(good: _new, renewal: _new));
    await HttpOverrides.runWithHttpOverrides(
      () => api.postMultipart('/audit-sheets/s1/upload-image', fileField: 'image', bytes: [1, 2, 3]),
      _ToLocal(uploads.port),
    );
    expect(tokens, ['Bearer $_old', 'Bearer $_new']);
  });
}

/// Sends every connection to a local port, whatever the address says.
class _ToLocal extends HttpOverrides {
  _ToLocal(this.port);
  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) => super.createHttpClient(context)
    ..connectionFactory = (_, _, _) => Socket.startConnect(InternetAddress.loopbackIPv4, port);
}

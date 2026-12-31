import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

// The dispatcher the Android app uses.
import 'package:audit_management_app_frontend/core/services/multipart_dispatcher_native.dart';

void main() {
  // The test binding answers every request with a 400; this test has its own server.
  setUp(() => HttpOverrides.global = null);

  Future<String> bodyOf(String answer, ContentType type) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await request.drain<void>();
      request.response
        ..headers.contentType = type
        ..write(answer);
      await request.response.close();
    });
    final response = await platformSend(
      url: 'http://127.0.0.1:${server.port}/upload',
      fileField: 'photo',
      filename: 'a.jpg',
      mimeType: 'image/jpeg',
      bytes: Uint8List.fromList([1, 2, 3]),
      fields: const {},
      headers: const {},
    );
    expect(response.statusCode, 200);
    return response.body;
  }

  // It used to come back as {success: true, ...}, which is not JSON: the app
  // said the photo had failed although it was stored, and people sent it again.
  test('a JSON answer to an upload stays JSON', () async {
    const answer = {
      'success': true,
      'data': {'url': 'https://files.example.test/a b.jpg'},
    };
    final body = await bodyOf(jsonEncode(answer), ContentType.json);
    expect(jsonDecode(body), answer);
  });

  test('a plain answer stays as it is', () async {
    expect(await bodyOf('Too large', ContentType.text), 'Too large');
  });
}

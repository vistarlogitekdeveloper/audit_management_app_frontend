import 'dart:async';
import 'dart:convert' show base64Url, jsonDecode, utf8;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../constants/api_constants.dart';
import '../constants/app_constants.dart';
import '../telemetry/telemetry.dart';
import '../utils/helpers.dart';
import 'multipart_dispatcher.dart';

/// Error thrown by [ApiService] for non-2xx responses / transport failures.
/// Carries the HTTP [statusCode] (null for transport errors) so callers can
/// react to specific cases — e.g. treating 404 as "resource doesn't exist
/// yet" rather than a hard failure.
class ApiException implements Exception {
  const ApiException({
    required this.message,
    this.statusCode,
  });

  final String message;
  final int? statusCode;

  bool get isNotFound => statusCode == 404;

  @override
  String toString() => message;
}

final sharedPreferencesProvider = Provider<SharedPreferences>(
  (ref) => throw UnimplementedError('SharedPreferences not initialized'),
);

final apiServiceProvider = Provider<ApiService>((ref) {
  final prefs = ref.watch(sharedPreferencesProvider);
  final service = ApiService(ref, prefs);
  ref.onDispose(service.dispose);
  return service;
});

class ApiService {
  ApiService(this.ref, this.preferences)
    : dio = Dio(
        BaseOptions(
          baseUrl: ApiConstants.baseUrl,
          connectTimeout: const Duration(seconds: 20),
          receiveTimeout: const Duration(seconds: 20),
          // Intentionally no global Content-Type. dio defaults to
          // application/json for POST/PATCH with a Map/JSON body, and for
          // FormData uploads it generates `multipart/form-data; boundary=...`
          // at send time. Forcing a global `application/json` here broke
          // multipart uploads (boundary stripped → backend 400 "File is
          // required") and any attempt to override it per-request triggered
          // dio's "contentType vs content-type header mismatch" assertion.
          headers: {
            'Cache-Control': 'no-store, no-cache, must-revalidate, max-age=0',
            'Pragma': 'no-cache',
            'Expires': '0',
          },
        ),
      ) {
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          final token = preferences.getString(AppConstants.authTokenKey);
          if (token != null && token.isNotEmpty) {
            options.headers['Authorization'] = 'Bearer $token';
          }
          handler.next(options);
        },
        onError: (error, handler) async {
          final request = error.requestOptions;
          if (error.response?.statusCode != 401 || request.extra[_isRenewal] == true) {
            return handler.next(error);
          }
          if (request.extra[_isSecondTry] != true && !request.path.startsWith('/auth/')) {
            try {
              if (await _renew(request.headers['Authorization']?.toString())) {
                request.extra[_isSecondTry] = true;
                return handler.resolve(await dio.fetch<dynamic>(request));
              }
            } on DioException catch (e) {
              // The renewal got no answer (the session is kept), or this is
              // the second try's own failure. Reported to telemetry already.
              return handler.reject(e);
            }
          }
          _endSession();
          handler.next(error);
        },
      ),
    );
    // Usage analytics: named actions and failed calls. Changes nothing about
    // the request or its handling (core/telemetry/telemetry.dart).
    dio.interceptors.add(TelemetryInterceptor());
  }

  final Ref ref;
  final SharedPreferences preferences;
  final Dio dio;

  /// Emits when the backend rejects a request with 401 and the local session
  /// has been cleared. The auth layer listens to drive a redirect to /login.
  final _unauthorizedController = StreamController<void>.broadcast();
  Stream<void> get onUnauthorized => _unauthorizedController.stream;

  static const _isRenewal = 'session_renewal';
  static const _isSecondTry = 'session_second_try';

  /// The renewal under way, shared by every request that needs it.
  Future<bool>? _renewal;

  /// Gets a new access token after a 401 on a request that carried [sent].
  /// The one from sign-in lasts a day, the refresh token thirty.
  ///
  /// True: there is another token now, try again. False: the session is over.
  /// Throws a [DioException] when the server did not answer, which says
  /// nothing about the session.
  Future<bool> _renew(String? sent) {
    final current = preferences.getString(AppConstants.authTokenKey);
    if (current != null && 'Bearer $current' != sent) return Future.value(true);
    return _renewal ??= _askForToken().whenComplete(() => _renewal = null);
  }

  Future<bool> _askForToken() async {
    final refresh = preferences.getString(AppConstants.refreshTokenKey);
    if (refresh == null || refresh.isEmpty) return false;
    final Response<dynamic> response;
    try {
      response = await dio.post<dynamic>(
        ApiConstants.refreshToken,
        data: {'refreshToken': refresh},
        options: Options(extra: {_isRenewal: true}),
      );
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      // The API refuses in JSON; the page of a company proxy says nothing.
      if ((status == 401 || status == 403) && e.response?.data is Map) return false;
      rethrow;
    }
    final body = response.data;
    final data = body is Map ? body['data'] : null;
    final token = data is Map ? data['accessToken'] : null;
    if (token is! String || token.isEmpty) {
      // Not our server's answer (the sign-in page of a Wi-Fi network).
      throw DioException.connectionError(
        requestOptions: response.requestOptions,
        reason: 'The renewal answer held no token',
      );
    }
    // Signed out, or in as someone else, while it was asked.
    if (preferences.getString(AppConstants.refreshTokenKey) != refresh) {
      return preferences.getString(AppConstants.authTokenKey) != null;
    }
    // The screens follow the role from sign-in: a changed one starts there.
    final role = _roleIn(token);
    if (role != null &&
        AppConstants.normalizeRole(role) != preferences.getString(AppConstants.userRoleKey)) {
      return false;
    }
    await preferences.setString(AppConstants.authTokenKey, token);
    return true;
  }

  static String? _roleIn(String token) {
    try {
      final claims = utf8.decode(base64Url.decode(base64Url.normalize(token.split('.')[1])));
      return (jsonDecode(claims) as Map)['role']?.toString();
    } catch (_) {
      return null;
    }
  }

  void _endSession() {
    _clearSessionPrefs();
    // Notify the auth layer so it drops the in-memory user and the
    // router redirects to /login — clearing only the token left the
    // app "logged in" with every request failing.
    if (!_unauthorizedController.isClosed) _unauthorizedController.add(null);
  }

  void _clearSessionPrefs() {
    preferences.remove(AppConstants.authTokenKey);
    preferences.remove(AppConstants.refreshTokenKey);
    preferences.remove(AppConstants.userRoleKey);
    preferences.remove(AppConstants.userIdKey);
    preferences.remove(AppConstants.userNameKey);
    preferences.remove(AppConstants.userEmailKey);
  }

  void dispose() => _unauthorizedController.close();

  Future<dynamic> get(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async {
    try {
      final response = await dio.get(path, queryParameters: queryParameters);
      return response.data;
    } on DioException catch (error) {
      throw _toApiException(error);
    }
  }

  Future<dynamic> post(String path, {Object? data}) async {
    try {
      final response = await dio.post(path, data: data);
      return response.data;
    } on DioException catch (error) {
      throw _toApiException(error);
    }
  }

  Future<dynamic> patch(String path, {Object? data}) async {
    try {
      final response = await dio.patch(path, data: data);
      return response.data;
    } on DioException catch (error) {
      throw _toApiException(error);
    }
  }

  Future<dynamic> delete(String path) async {
    try {
      final response = await dio.delete(path);
      return response.data;
    } on DioException catch (error) {
      throw _toApiException(error);
    }
  }

  /// Multipart POST. Delegates to [MultipartDispatcher], which uses a
  /// hand-rolled byte-level multipart envelope on web (after dio,
  /// `package:http`, and the browser's own FormData all failed against
  /// this backend's multer pipeline) and dio's FormData on native.
  ///
  /// [fileField] is the form-data key (e.g. `image`). Pass [bytes] +
  /// [filename]. [mimeType] is the wire-level Content-Type for the file
  /// part; falls back to a filename-extension lookup, then `image/jpeg`.
  Future<dynamic> postMultipart(
    String path, {
    required String fileField,
    required List<int> bytes,
    String? filename,
    String? mimeType,
    Map<String, String> fields = const {},
  }) async {
    final effectiveMime = _resolveMimeType(
      mimeType: mimeType,
      filename: filename,
    );
    String? sent;
    Future<MultipartResponse> send() {
      final token = preferences.getString(AppConstants.authTokenKey);
      sent = token != null && token.isNotEmpty ? 'Bearer $token' : null;
      return MultipartDispatcher.send(
        url: '${ApiConstants.baseUrl}$path',
        fileField: fileField,
        filename: filename ?? 'upload.jpg',
        mimeType: effectiveMime,
        bytes: Uint8List.fromList(bytes),
        fields: fields,
        headers: {if (sent case final auth?) 'Authorization': auth},
      );
    }

    MultipartResponse response;
    try {
      response = await send();
      if (response.statusCode == 401 && await _renew(sent)) response = await send();
    } on DioException catch (error) {
      Telemetry.upload(path, null);
      throw _toApiException(error);
    } catch (error) {
      Telemetry.upload(path, null);
      throw ApiException(message: 'Upload transport error: $error');
    }
    // Usage analytics for uploads, which bypass Dio (core/telemetry).
    Telemetry.upload(path, response.statusCode);

    if (!response.isSuccess) {
      String message = 'Request failed (HTTP ${response.statusCode}).';
      if (response.body.isNotEmpty) {
        try {
          final decoded = jsonDecode(response.body);
          if (decoded is Map && decoded['message'] != null) {
            message = decoded['message'].toString();
          }
        } catch (_) {
          // Non-JSON body, keep the generic HTTP message.
        }
      }
      throw ApiException(message: message, statusCode: response.statusCode);
    }

    if (response.body.isEmpty) return null;
    try {
      return jsonDecode(response.body);
    } catch (_) {
      return response.body;
    }
  }

  /// Picks the wire-level MIME string for the upload part. Prefers an
  /// explicit [mimeType] from the caller (image_picker's `XFile.mimeType`);
  /// falls back to a filename-extension lookup. Defaults to `image/jpeg`
  /// because every current caller is uploading a photo.
  String _resolveMimeType({String? mimeType, String? filename}) {
    if (mimeType != null && mimeType.contains('/')) return mimeType;
    final ext = filename?.split('.').last.toLowerCase() ?? '';
    switch (ext) {
      case 'png':
        return 'image/png';
      case 'webp':
        return 'image/webp';
      case 'jpg':
      case 'jpeg':
      default:
        return 'image/jpeg';
    }
  }

  ApiException _toApiException(DioException error) {
    return ApiException(
      message: _mapDioError(error),
      statusCode: error.response?.statusCode,
    );
  }

  String _mapDioError(DioException error) {
    if (error.type == DioExceptionType.connectionTimeout ||
        error.type == DioExceptionType.connectionError ||
        error.type == DioExceptionType.unknown) {
      return 'No internet connection. Please try again.';
    }
    final data = error.response?.data;
    if (data is Map) {
      final message = data['message'];
      if (message != null) return message.toString();
    }
    final status = error.response?.statusCode;
    if (status != null) return 'Request failed (HTTP $status).';
    return AppHelpers.readableError(error);
  }

  Map<String, dynamic> extractObject(dynamic response) {
    if (response is Map<String, dynamic>) {
      final data = response['data'];
      if (data is Map<String, dynamic>) return data;
      return response;
    }
    return <String, dynamic>{};
  }

  List<dynamic> extractList(dynamic response) {
    if (response is List) return response;
    if (response is Map<String, dynamic>) {
      final data = response['data'];
      if (data is List) return data;
    }
    return <dynamic>[];
  }
}

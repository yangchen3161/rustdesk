import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:http/http.dart' as http;
import '../models/platform_model.dart';
import 'package:flutter_hbb/common.dart';
export 'package:http/http.dart' show ClientException, Response;

enum HttpMethod { get, post, put, delete }

String? formatSafeUrlEndpoint(Uri? uri) {
  if (uri == null || uri.scheme.isEmpty || uri.host.isEmpty) return null;
  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  try {
    final port = uri.hasPort ? ':${uri.port}' : '';
    return '${uri.scheme}://$host$port';
  } on FormatException {
    // Dart can defer parsing an oversized port until uri.port is read.
    return null;
  }
}

final _diagnosticUrl = RegExp(r'https?://[^\s"<>]+', caseSensitive: false);

String redactUrlSecrets(String text) =>
    text.replaceAllMapped(_diagnosticUrl, (m) {
      final uri = Uri.tryParse(m[0]!);
      final endpoint = formatSafeUrlEndpoint(uri);
      if (endpoint == null) return '<redacted>';
      return uri!.userInfo.isEmpty
          ? endpoint
          : endpoint.replaceFirst('://', '://<redacted>@');
    });

class HttpTransportException implements Exception {
  final Uri? url;
  final String detail;
  final String? reason;

  HttpTransportException({
    this.url,
    required String detail,
    String? reason,
  })  : detail = redactUrlSecrets(detail),
        reason = reason == null ? null : redactUrlSecrets(reason);

  String? get target => formatSafeUrlEndpoint(url);

  @override
  String toString() {
    final endpoint = target;
    final summary = reason?.trim() ?? '';
    if (endpoint != null && summary.isNotEmpty) {
      return 'Failed to connect to $endpoint ($summary)';
    }
    if (endpoint != null) {
      return 'Failed to connect to $endpoint';
    }
    if (summary.isNotEmpty) {
      return 'HTTP request failed ($summary)';
    }
    return 'HTTP request failed';
  }
}

bool isRustHttpTransportError(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return false;
  final lower = trimmed.toLowerCase();
  return lower.contains('reqwest::error') ||
      lower.contains('hyper::error') ||
      lower.contains('hyper_util::') ||
      lower.contains('error decoding response body') ||
      lower.contains('connecterror(') ||
      lower.contains('tcp connect error') ||
      lower.contains('connectionrefused') ||
      lower.contains('connection refused') ||
      lower.contains('error sending request') ||
      lower.contains('error trying to connect') ||
      lower.contains('dns error') ||
      lower.contains('failed to lookup address') ||
      lower.contains('nodename nor servname') ||
      lower.contains('no such host') ||
      lower.contains('connectionreset') ||
      lower.contains('connection reset') ||
      lower.contains('network is unreachable') ||
      lower.contains('networkunreachable') ||
      lower.contains('hostunreachable') ||
      lower.contains('host is unreachable') ||
      lower.contains('timedout') ||
      lower.contains('timed out') ||
      lower.contains('deadline has elapsed') ||
      lower.contains('unexpectedeof') ||
      lower.contains('brokenpipe') ||
      lower.contains('tcp proxy');
}

String extractHttpTransportReason(String raw) {
  final lower = raw.toLowerCase();
  if (lower.contains('error decoding response body')) {
    return 'Connection interrupted while reading response';
  }
  if (lower.contains('connectionrefused') ||
      lower.contains('connection refused')) {
    return 'Connection refused';
  }
  if (lower.contains('timedout') ||
      lower.contains('timed out') ||
      lower.contains('deadline has elapsed')) {
    return 'Connection timed out';
  }
  if (lower.contains('dns error') ||
      lower.contains('failed to lookup address') ||
      lower.contains('nodename nor servname') ||
      lower.contains('no such host')) {
    return 'DNS lookup failed';
  }
  if (lower.contains('connectionreset') ||
      lower.contains('connection reset')) {
    return 'Connection reset';
  }
  if (lower.contains('network is unreachable') ||
      lower.contains('networkunreachable') ||
      lower.contains('hostunreachable') ||
      lower.contains('host is unreachable')) {
    return 'Network unreachable';
  }
  if (lower.contains('certificate') ||
      lower.contains('handshake') ||
      lower.contains('tls handshake') ||
      lower.contains('rustls') ||
      lower.contains('native_tls') ||
      lower.contains('ssl')) {
    return 'TLS handshake failed';
  }
  if (lower.contains('connecterror') ||
      lower.contains('tcp connect error') ||
      lower.contains('error trying to connect')) {
    return 'Connection failed';
  }
  return 'Network request failed';
}

http.Response parseRustHttpResponse(String responseJson, {Uri? url}) {
  Object? decoded;
  try {
    decoded = jsonDecode(responseJson);
  } on FormatException catch (e) {
    if (isRustHttpTransportError(responseJson)) {
      final error = HttpTransportException(
        url: url,
        detail: responseJson,
        reason: extractHttpTransportReason(responseJson),
      );
      debugPrint('$error\n${error.detail}');
      throw error;
    }
    final detail = redactUrlSecrets(responseJson);
    debugPrint('Failed to parse response\n$detail\nError:\n${e.message}');
    throw Exception('Failed to parse response.\n$detail');
  }

  try {
    if (decoded is! Map) {
      throw const FormatException('Expected JSON object');
    }
    final body = decoded['body'];
    final rawHeaders = decoded['headers'];
    final statusCode = decoded['status_code'];
    if (body is! String || rawHeaders is! Map || statusCode is! int) {
      throw const FormatException('Missing HTTP response fields');
    }
    final headers = <String, String>{};
    for (final entry in rawHeaders.entries) {
      headers[entry.key.toString()] = entry.value.toString();
    }
    return http.Response(body, statusCode, headers: headers);
  } catch (e) {
    final detail = redactUrlSecrets(responseJson);
    debugPrint(
        'Failed to parse response\n$detail\nError:\n${redactUrlSecrets(e.toString())}');
    throw Exception('Failed to parse response.\n$detail');
  }
}

class HttpService {
  Future<http.Response> sendRequest(
    Uri url,
    HttpMethod method, {
    Map<String, String>? headers,
    dynamic body,
  }) async {
    headers ??= {'Content-Type': 'application/json'};

    // Use Rust HTTP implementation for non-web platforms for consistency.
    var useFlutterHttp = (isWeb || kIsWeb);
    if (!useFlutterHttp) {
      final enableFlutterHttpOnRust =
          mainGetLocalBoolOptionSync(kOptionEnableFlutterHttpOnRust);
      // Use flutter http if:
      // Not `enableFlutterHttpOnRust` and no proxy is set
      useFlutterHttp =
          !(enableFlutterHttpOnRust || await bind.mainGetProxyStatus());
    }

    if (useFlutterHttp) {
      return await _pollFlutterHttp(url, method, headers: headers, body: body);
    }

    String headersJson = jsonEncode(headers);
    String methodName = method.toString().split('.').last;
    await bind.mainHttpRequest(
        url: url.toString(),
        method: methodName.toLowerCase(),
        body: body,
        header: headersJson);

    var resJson = await _pollForResponse(url.toString());
    return parseRustHttpResponse(resJson, url: url);
  }

  // Bounds only the pure-Dart branch below, which the OS would otherwise
  // let hang forever (e.g. a black-holed TLS handshake), see #15700.
  // The Rust branch has its own 12s-per-attempt timeouts and must be
  // awaited to completion: a Dart-side timeout there would race the
  // URL-keyed ASYNC_HTTP_STATUS entry of the abandoned request.
  static const _requestTimeout = Duration(seconds: 30);

  Future<http.Response> _pollFlutterHttp(
    Uri url,
    HttpMethod method, {
    Map<String, String>? headers,
    dynamic body,
  }) async {
    final client = http.Client();
    try {
      var response = http.Response('', 400);

      switch (method) {
        case HttpMethod.get:
          response =
              await client.get(url, headers: headers).timeout(_requestTimeout);
          break;
        case HttpMethod.post:
          response = await client
              .post(url, headers: headers, body: body)
              .timeout(_requestTimeout);
          break;
        case HttpMethod.put:
          response = await client
              .put(url, headers: headers, body: body)
              .timeout(_requestTimeout);
          break;
        case HttpMethod.delete:
          response = await client
              .delete(url, headers: headers, body: body)
              .timeout(_requestTimeout);
          break;
        default:
          throw Exception('Unsupported HTTP method');
      }

      return response;
    } finally {
      client.close();
    }
  }

  Future<String> _pollForResponse(String url) async {
    String? responseJson = " ";
    while (responseJson == " ") {
      responseJson = await bind.mainGetHttpStatus(url: url);
      if (responseJson == null) {
        throw Exception('The HTTP request failed');
      }
      if (responseJson == " ") {
        await Future.delayed(const Duration(milliseconds: 100));
      }
    }
    return responseJson!;
  }
}

Future<http.Response> get(Uri url, {Map<String, String>? headers}) async {
  return await HttpService().sendRequest(url, HttpMethod.get, headers: headers);
}

Future<http.Response> post(Uri url,
    {Map<String, String>? headers, Object? body, Encoding? encoding}) async {
  return await HttpService()
      .sendRequest(url, HttpMethod.post, body: body, headers: headers);
}

Future<http.Response> put(Uri url,
    {Map<String, String>? headers, Object? body, Encoding? encoding}) async {
  return await HttpService()
      .sendRequest(url, HttpMethod.put, body: body, headers: headers);
}

Future<http.Response> delete(Uri url,
    {Map<String, String>? headers, Object? body, Encoding? encoding}) async {
  return await HttpService()
      .sendRequest(url, HttpMethod.delete, body: body, headers: headers);
}

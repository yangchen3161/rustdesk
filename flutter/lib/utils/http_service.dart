import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:http/http.dart' as http;
import '../models/platform_model.dart';
import 'package:flutter_hbb/common.dart';
export 'package:http/http.dart' show ClientException, Response;

enum HttpMethod { get, post, put, delete }

class HttpTransportException implements Exception {
  final Uri? url;
  final String detail;
  final String? reason;

  const HttpTransportException({
    this.url,
    required this.detail,
    this.reason,
  });

  String? get target {
    final uri = url;
    if (uri == null) return null;
    if (uri.hasAuthority && uri.scheme.isNotEmpty) {
      return '${uri.scheme}://${uri.authority}';
    }
    final text = uri.toString().trim();
    return text.isEmpty ? null : text;
  }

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
  } catch (e) {
    if (isRustHttpTransportError(responseJson)) {
      debugPrint(
          'HTTP transport error${url != null ? ' ($url)' : ''}:\n$responseJson');
      throw HttpTransportException(
        url: url,
        detail: responseJson,
        reason: extractHttpTransportReason(responseJson),
      );
    }
    debugPrint('Failed to parse response\n$responseJson\nError:\n$e');
    throw Exception('Failed to parse response.\n$responseJson');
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
    debugPrint('Failed to parse response\n$responseJson\nError:\n$e');
    throw Exception('Failed to parse response.\n$responseJson');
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

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;

@immutable
class KapiDirectoryUser {
  final String username;
  final String email;
  final String displayName;

  const KapiDirectoryUser({
    required this.username,
    required this.email,
    required this.displayName,
  });

  factory KapiDirectoryUser.fromJson(Map<String, dynamic> json) {
    return KapiDirectoryUser(
      username: (json['username'] ?? '').toString().trim(),
      email: (json['email'] ?? '').toString().trim(),
      displayName: (json['display_name'] ?? '').toString().trim(),
    );
  }

  String get displayLabel {
    if (displayName.isNotEmpty && displayName != username) {
      return '$displayName (@$username)';
    }
    return username.isNotEmpty ? username : email;
  }

  String get targetValue => username.isNotEmpty ? username : email;
}

@immutable
class KapiOutgoingShare {
  final String id;
  final String peerId;
  final String targetUsername;
  final String targetEmail;
  final String alias;
  final String note;
  final String expiresAt;
  final bool hasPassword;

  const KapiOutgoingShare({
    required this.id,
    required this.peerId,
    required this.targetUsername,
    required this.targetEmail,
    this.alias = '',
    this.note = '',
    this.expiresAt = '',
    this.hasPassword = false,
  });

  factory KapiOutgoingShare.fromJson(Map<String, dynamic> json) {
    return KapiOutgoingShare(
      id: (json['id'] ?? '').toString().trim(),
      peerId: (json['peer_id'] ?? '').toString().trim(),
      targetUsername: (json['target_username'] ?? '').toString().trim(),
      targetEmail: (json['target_email'] ?? '').toString().trim(),
      alias: (json['alias'] ?? '').toString().trim(),
      note: (json['note'] ?? '').toString().trim(),
      expiresAt: (json['expires_at'] ?? '').toString().trim(),
      hasPassword: json['has_password'] == true,
    );
  }

  String get recipientLabel {
    if (targetUsername.isNotEmpty && targetEmail.isNotEmpty) {
      return '$targetUsername ($targetEmail)';
    }
    if (targetUsername.isNotEmpty) return targetUsername;
    return targetEmail;
  }
}

class KapiDeviceManageException implements Exception {
  final int statusCode;
  final String message;
  final bool hasStructuredApiError;

  const KapiDeviceManageException(
    this.statusCode,
    this.message, {
    this.hasStructuredApiError = false,
  });

  /// True only for route-level 404/405 from older servers lacking these routes,
  /// NOT for application-level JSON errors such as `404 {"error":"Not found"}`.
  bool get isUnsupportedServer =>
      (statusCode == 404 || statusCode == 405) && !hasStructuredApiError;

  @override
  String toString() => message.isNotEmpty ? message : 'HTTP $statusCode';
}

/// Validates and normalizes an HTTP(S) API base URL, rejecting non-HTTP schemes,
/// empty hosts, embedded credentials, queries, fragments, and invalid ports.
@visibleForTesting
Uri? tryParseKapiApiBaseUri(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null) return null;
  final scheme = parsed.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  if (parsed.host.isEmpty ||
      parsed.userInfo.isNotEmpty ||
      parsed.hasQuery ||
      parsed.hasFragment) {
    return null;
  }
  if (parsed.hasPort && (parsed.port <= 0 || parsed.port > 65535)) {
    return null;
  }
  final cleanPath = parsed.path.replaceAll(RegExp(r'/+$'), '');
  return parsed.replace(
    scheme: scheme,
    path: cleanPath,
  );
}

class KapiDeviceManageHttpResponse {
  final int statusCode;
  final String body;

  const KapiDeviceManageHttpResponse(this.statusCode, this.body);
}

typedef KapiDeviceManageRequestFn = Future<KapiDeviceManageHttpResponse>
    Function(
  String method,
  Uri uri, {
  Map<String, String>? headers,
  String? body,
});

/// Client API adapter for native in-app device sharing and unbinding against
/// `kapidesk-api` (`/api/devices`, `/api/shares`, `/api/users/search`).
class KapiDeviceManageService {
  final Future<String> Function()? apiBaseUrlProvider;
  final Map<String, String> Function()? headersProvider;
  final KapiDeviceManageRequestFn? requestOverride;

  const KapiDeviceManageService({
    this.apiBaseUrlProvider,
    this.headersProvider,
    this.requestOverride,
  });

  Future<String> resolveApiBaseUrl() async {
    final raw = apiBaseUrlProvider != null
        ? await apiBaseUrlProvider!()
        : await bind.mainGetApiServer();
    return raw.trim().replaceAll(RegExp(r'/+$'), '');
  }

  Future<Uri> buildConsoleUri() async {
    final base = await resolveApiBaseUrl();
    final parsed = tryParseKapiApiBaseUri(base);
    if (parsed == null) {
      return Uri.parse('https://kapidesk-api.kapi.work/console');
    }
    return parsed.replace(path: '${parsed.path}/console');
  }

  Map<String, String> _buildHeaders({bool jsonBody = false}) {
    final base = headersProvider != null
        ? Map<String, String>.from(headersProvider!())
        : Map<String, String>.from(getHttpHeaders());
    if (jsonBody) {
      base['Content-Type'] = 'application/json';
    }
    return base;
  }

  Future<KapiDeviceManageHttpResponse> _send(
    String method,
    String path, {
    Map<String, String>? queryParameters,
    Map<String, dynamic>? jsonBody,
  }) async {
    final base = await resolveApiBaseUrl();
    final baseUri = tryParseKapiApiBaseUri(base);
    if (baseUri == null) {
      throw const KapiDeviceManageException(0, 'API server not configured');
    }
    final headers = _buildHeaders(jsonBody: jsonBody != null);
    final authHeader = headers.entries
        .firstWhere(
          (e) => e.key.toLowerCase() == 'authorization',
          orElse: () => const MapEntry('', ''),
        )
        .value
        .trim();
    if (authHeader.isEmpty ||
        (authHeader.toLowerCase().startsWith('bearer') &&
            authHeader.substring(6).trim().isEmpty)) {
      throw const KapiDeviceManageException(401, 'Not logged in');
    }
    var uri = baseUri.replace(path: '${baseUri.path}$path');
    if (queryParameters != null && queryParameters.isNotEmpty) {
      uri = uri.replace(queryParameters: queryParameters);
    }
    final encoded = jsonBody != null ? jsonEncode(jsonBody) : null;

    if (requestOverride != null) {
      return requestOverride!(method, uri, headers: headers, body: encoded);
    }

    // Do not apply an outer Dart .timeout() here: http_service.dart manages its
    // own Dart/Rust transport timeouts and TCP-proxy fallback via
    // ASYNC_HTTP_STATUS[url].
    final http.Response resp;
    switch (method) {
      case 'GET':
        resp = await http.get(uri, headers: headers);
        break;
      case 'POST':
        resp = await http.post(uri, headers: headers, body: encoded);
        break;
      case 'DELETE':
        resp = await http.delete(uri, headers: headers);
        break;
      default:
        throw KapiDeviceManageException(0, 'Unsupported method $method');
    }
    return KapiDeviceManageHttpResponse(
      resp.statusCode,
      decode_http_response(resp),
    );
  }

  dynamic _decodeOrThrow(KapiDeviceManageHttpResponse resp) {
    dynamic decoded;
    if (resp.body.trim().isNotEmpty) {
      try {
        decoded = jsonDecode(resp.body);
      } catch (_) {
        decoded = null;
      }
    }
    final structuredError = decoded is Map && decoded['error'] is String
        ? (decoded['error'] as String).trim()
        : '';
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      if (structuredError.isNotEmpty) {
        throw KapiDeviceManageException(
          resp.statusCode,
          structuredError,
          hasStructuredApiError: true,
        );
      }
      throw KapiDeviceManageException(
        resp.statusCode,
        'HTTP ${resp.statusCode}',
        hasStructuredApiError: false,
      );
    }
    if (structuredError.isNotEmpty) {
      throw KapiDeviceManageException(
        resp.statusCode,
        structuredError,
        hasStructuredApiError: true,
      );
    }
    return decoded;
  }

  Future<List<KapiDirectoryUser>> searchUsers(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];
    final resp = await _send(
      'GET',
      '/api/users/search',
      queryParameters: {'q': trimmed},
    );
    final decoded = _decodeOrThrow(resp);
    if (decoded is! List) return const [];
    return decoded
        .whereType<Map>()
        .map((m) => KapiDirectoryUser.fromJson(Map<String, dynamic>.from(m)))
        .where((u) => u.targetValue.isNotEmpty)
        .toList(growable: false);
  }

  Future<List<KapiOutgoingShare>> listOutgoingSharesForPeer(
      String peerId) async {
    final targetId = trimID(peerId);
    if (targetId.isEmpty) return const [];
    final resp = await _send('GET', '/api/shares');
    final decoded = _decodeOrThrow(resp);
    if (decoded is! Map) return const [];
    final outgoing = decoded['outgoing'];
    if (outgoing is! List) return const [];
    return outgoing
        .whereType<Map>()
        .map((m) => KapiOutgoingShare.fromJson(Map<String, dynamic>.from(m)))
        .where((s) => s.id.isNotEmpty && trimID(s.peerId) == targetId)
        .toList(growable: false);
  }

  Future<String> createShare({
    required String peerId,
    required String target,
    String alias = '',
    String note = '',
    int expiryHours = 0,
  }) async {
    final resp = await _send(
      'POST',
      '/api/shares',
      jsonBody: {
        'peer_id': trimID(peerId),
        'target': target.trim(),
        if (alias.trim().isNotEmpty) 'alias': alias.trim(),
        if (note.trim().isNotEmpty) 'note': note.trim(),
        'expiry_hours': expiryHours,
      },
    );
    final decoded = _decodeOrThrow(resp);
    if (decoded is Map && decoded['id'] != null) {
      return decoded['id'].toString();
    }
    return '';
  }

  Future<void> revokeShare(String shareId) async {
    final cleanId = shareId.trim();
    if (cleanId.isEmpty) {
      throw const KapiDeviceManageException(400, 'Invalid share id');
    }
    final resp = await _send(
      'DELETE',
      '/api/shares/${Uri.encodeComponent(cleanId)}',
    );
    _decodeOrThrow(resp);
  }

  Future<void> unbindDevice(String peerId) async {
    final cleanId = trimID(peerId);
    if (cleanId.isEmpty) {
      throw const KapiDeviceManageException(400, 'Invalid device id');
    }
    final resp = await _send(
      'DELETE',
      '/api/devices/${Uri.encodeComponent(cleanId)}',
    );
    _decodeOrThrow(resp);
  }
}

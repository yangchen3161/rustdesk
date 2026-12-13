import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/models/kapi_device_manage_service.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;

/// Snapshot of a live remote-control session reported by a controlled host to
/// `kapidesk-api` (`/api/active-sessions`, `/api/ab/peers`, `/api/devices`).
@immutable
class KapiActiveSessionInfo {
  final bool isSelfAccount;
  final bool isOwnerControlled;
  final String actorUsername;
  final String actorName;
  final String controllerPeerId;
  final String controllerName;
  final String controllerPlatform;
  final bool privacyActive;
  final String startedAt;
  final String updatedAt;
  final String expiresAt;

  const KapiActiveSessionInfo({
    required this.isSelfAccount,
    this.isOwnerControlled = false,
    this.actorUsername = '',
    this.actorName = '',
    this.controllerPeerId = '',
    this.controllerName = '',
    this.controllerPlatform = '',
    this.privacyActive = false,
    this.startedAt = '',
    this.updatedAt = '',
    this.expiresAt = '',
  });

  static KapiActiveSessionInfo? tryParse(dynamic raw) {
    if (raw is! Map) return null;
    final expiresAt = (raw['expires_at'] ?? '').toString().trim();
    if (expiresAt.isNotEmpty) {
      final exp = DateTime.tryParse(expiresAt);
      if (exp != null && !exp.isAfter(DateTime.now().toUtc())) {
        return null;
      }
    }
    return KapiActiveSessionInfo(
      isSelfAccount: raw['is_self_account'] == true,
      isOwnerControlled: raw['is_owner_controlled'] == true,
      actorUsername: (raw['actor_username'] ?? '').toString().trim(),
      actorName: (raw['actor_name'] ?? '').toString().trim(),
      controllerPeerId:
          trimID((raw['controller_peer_id'] ?? '').toString().trim()),
      controllerName: (raw['controller_name'] ?? '').toString().trim(),
      controllerPlatform: (raw['controller_platform'] ?? '').toString().trim(),
      privacyActive: raw['privacy_active'] == true,
      startedAt: (raw['started_at'] ?? '').toString().trim(),
      updatedAt: (raw['updated_at'] ?? '').toString().trim(),
      expiresAt: expiresAt,
    );
  }

  bool isControlledByLocalPeer(String myPeerId) {
    if (!isSelfAccount) return false;
    final cleanMine = trimID(myPeerId.trim());
    return cleanMine.isNotEmpty &&
        controllerPeerId.isNotEmpty &&
        controllerPeerId == cleanMine;
  }

  /// Short friendly controller label for cards & takeover banners.
  String controllerDisplayLabel({required bool isZh}) {
    if (controllerName.isNotEmpty) return controllerName;
    final plat = controllerPlatform.toLowerCase();
    if (plat.contains('ios')) return 'iPhone / iPad';
    if (plat.contains('android')) return isZh ? '安卓手机' : 'Android';
    if (plat.contains('mac')) return 'Mac';
    if (plat.contains('win')) return 'Windows';
    if (plat.contains('linux')) return 'Linux';
    return isZh ? '其他设备' : 'Another device';
  }

  /// Concise pill label shown on Home device cards.
  String cardBadgeLabel({
    required bool isZh,
    required String myPeerId,
  }) {
    if (isControlledByLocalPeer(myPeerId)) {
      return isZh ? '本机控制中' : 'Controlling here';
    }
    if (isSelfAccount) {
      final dev = controllerDisplayLabel(isZh: isZh);
      return isZh ? '$dev 控制中 · 接管' : '$dev controlling · Take over';
    }
    final who = actorName.isNotEmpty
        ? actorName
        : (actorUsername.isNotEmpty
            ? actorUsername
            : (isOwnerControlled
                ? (isZh ? '机主' : 'Owner')
                : (controllerName.isNotEmpty
                    ? controllerName
                    : (isZh ? '其他设备' : 'Other device'))));
    return isZh ? '$who 控制中' : '$who controlling';
  }

  @override
  bool operator ==(Object other) {
    return other is KapiActiveSessionInfo &&
        other.isSelfAccount == isSelfAccount &&
        other.isOwnerControlled == isOwnerControlled &&
        other.actorUsername == actorUsername &&
        other.actorName == actorName &&
        other.controllerPeerId == controllerPeerId &&
        other.controllerName == controllerName &&
        other.controllerPlatform == controllerPlatform &&
        other.privacyActive == privacyActive &&
        other.startedAt == startedAt &&
        other.updatedAt == updatedAt &&
        other.expiresAt == expiresAt;
  }

  @override
  int get hashCode => Object.hash(
        isSelfAccount,
        isOwnerControlled,
        actorUsername,
        actorName,
        controllerPeerId,
        controllerName,
        controllerPlatform,
        privacyActive,
        startedAt,
        updatedAt,
        expiresAt,
      );
}

typedef KapiActiveSessionRequestFn = Future<KapiDeviceManageHttpResponse>
    Function(Uri uri, {Map<String, String>? headers});

/// Shared reactive cache & lightweight foreground poller for `GET /api/active-sessions`
/// and inline `active_session` fields returned by `/api/ab/peers` and `/api/devices`.
class KapiActiveSessionStore extends ChangeNotifier {
  static final KapiActiveSessionStore instance = KapiActiveSessionStore();

  final Future<String> Function()? apiBaseUrlProvider;
  final Map<String, String> Function()? headersProvider;
  final KapiActiveSessionRequestFn? requestOverride;
  final Duration pollInterval;

  KapiActiveSessionStore({
    this.apiBaseUrlProvider,
    this.headersProvider,
    this.requestOverride,
    Duration? pollInterval,
  }) : pollInterval = pollInterval ??
            (isMobile
                ? const Duration(seconds: 8)
                : const Duration(seconds: 6));

  final Map<String, KapiActiveSessionInfo> _sessions =
      <String, KapiActiveSessionInfo>{};
  int _pollRefCount = 0;
  Timer? _pollTimer;
  bool _inFlight = false;
  bool _unsupportedServer = false;
  bool _backgrounded = false;
  int _generation = 0;

  Map<String, KapiActiveSessionInfo> get sessions =>
      Map<String, KapiActiveSessionInfo>.unmodifiable(_sessions);

  KapiActiveSessionInfo? sessionFor(String peerId) {
    final key = trimID(peerId.trim());
    if (key.isEmpty) return null;
    final info = _sessions[key];
    if (info == null) return null;
    if (info.expiresAt.isNotEmpty) {
      final exp = DateTime.tryParse(info.expiresAt);
      if (exp != null && !exp.isAfter(DateTime.now().toUtc())) {
        return null;
      }
    }
    return info;
  }

  /// Merges inline `active_session` payloads for a batch of peers with at most
  /// one `notifyListeners()` call per page.
  void mergeFromPeerJsonBatch(
    Iterable<MapEntry<String, Map<String, dynamic>>> entries,
  ) {
    bool changed = false;
    for (final entry in entries) {
      final key = trimID(entry.key.trim());
      if (key.isEmpty) continue;
      if (!entry.value.containsKey('active_session')) {
        continue;
      }
      final parsed =
          KapiActiveSessionInfo.tryParse(entry.value['active_session']);
      if (parsed == null) {
        if (_sessions.remove(key) != null) {
          changed = true;
        }
        continue;
      }
      if (_sessions[key] != parsed) {
        _sessions[key] = parsed;
        changed = true;
      }
    }
    if (changed) {
      notifyListeners();
    }
  }

  /// Merges an optional `active_session` projection returned inline on a peer
  /// object from `/api/ab/peers` or `/api/devices`.
  void mergeFromPeerJson(String peerId, Map<String, dynamic> peerJson) {
    mergeFromPeerJsonBatch([MapEntry(peerId, peerJson)]);
  }

  void clear({bool resetUnsupported = true}) {
    _generation++;
    if (resetUnsupported) {
      _unsupportedServer = false;
    }
    if (_sessions.isNotEmpty) {
      _sessions.clear();
      notifyListeners();
    }
  }

  void setBackgrounded(bool backgrounded) {
    if (_backgrounded == backgrounded) return;
    _backgrounded = backgrounded;
    if (_backgrounded) {
      _pollTimer?.cancel();
      _pollTimer = null;
    } else if (_pollRefCount > 0) {
      _startTimerIfNeeded();
      unawaited(refresh());
    }
  }

  void acquirePolling() {
    _pollRefCount++;
    if (_pollRefCount == 1 && !_backgrounded) {
      _startTimerIfNeeded();
      unawaited(refresh());
    }
  }

  void releasePolling() {
    if (_pollRefCount > 0) {
      _pollRefCount--;
    }
    if (_pollRefCount == 0) {
      _pollTimer?.cancel();
      _pollTimer = null;
    }
  }

  void _startTimerIfNeeded() {
    if (_pollTimer != null || _backgrounded || _pollRefCount <= 0) return;
    _pollTimer = Timer.periodic(pollInterval, (_) {
      if (!_backgrounded && _pollRefCount > 0) {
        unawaited(refresh());
      }
    });
  }

  Future<void> refresh({bool force = false}) async {
    if (_inFlight || _unsupportedServer || (!force && _backgrounded)) return;
    final gen = _generation;
    _inFlight = true;
    try {
      final base = apiBaseUrlProvider != null
          ? (await apiBaseUrlProvider!()).trim().replaceAll(RegExp(r'/+$'), '')
          : (await bind.mainGetApiServer())
              .trim()
              .replaceAll(RegExp(r'/+$'), '');
      final baseUri = _tryParseApiBaseUri(base);
      if (baseUri == null) return;

      final headers = headersProvider != null
          ? Map<String, String>.from(headersProvider!())
          : Map<String, String>.from(getHttpHeaders());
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
        if (gen == _generation && _sessions.isNotEmpty) {
          _sessions.clear();
          notifyListeners();
        }
        return;
      }

      final uri = baseUri.replace(path: '${baseUri.path}/api/active-sessions');
      final KapiDeviceManageHttpResponse resp;
      if (requestOverride != null) {
        resp = await requestOverride!(uri, headers: headers);
      } else {
        final raw = await http.get(uri, headers: headers);
        resp = KapiDeviceManageHttpResponse(
          raw.statusCode,
          decode_http_response(raw),
        );
      }

      if (gen != _generation) return;

      if (resp.statusCode == 404 || resp.statusCode == 405) {
        dynamic decoded;
        try {
          decoded = jsonDecode(resp.body);
        } catch (_) {}
        final hasStructuredError = decoded is Map && decoded['error'] is String;
        if (!hasStructuredError) {
          _unsupportedServer = true;
        }
        return;
      }
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        if (_sessions.isNotEmpty) {
          _sessions.clear();
          notifyListeners();
        }
        return;
      }
      if (resp.statusCode != 200) return;

      final decoded = jsonDecode(resp.body);
      if (decoded is! Map) return;
      final rawMap = decoded['sessions'];
      if (rawMap is! Map) return;

      final next = <String, KapiActiveSessionInfo>{};
      for (final entry in rawMap.entries) {
        final key = trimID(entry.key.toString().trim());
        if (key.isEmpty) continue;
        final parsed = KapiActiveSessionInfo.tryParse(entry.value);
        if (parsed != null) {
          next[key] = parsed;
        }
      }

      if (!_mapEquals(_sessions, next)) {
        _sessions
          ..clear()
          ..addAll(next);
        notifyListeners();
      }
    } catch (_) {
      // Transient network errors never disrupt Home cards.
    } finally {
      _inFlight = false;
    }
  }

  static Uri? _tryParseApiBaseUri(String raw) {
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
    return parsed.replace(
      scheme: scheme,
      path: parsed.path.replaceAll(RegExp(r'/+$'), ''),
    );
  }

  static bool _mapEquals(
    Map<String, KapiActiveSessionInfo> a,
    Map<String, KapiActiveSessionInfo> b,
  ) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }

  @visibleForTesting
  void setSessionsForTest(Map<String, KapiActiveSessionInfo> next) {
    _sessions
      ..clear()
      ..addAll(next);
    notifyListeners();
  }
}

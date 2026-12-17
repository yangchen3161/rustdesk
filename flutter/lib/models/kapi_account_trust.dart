import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'platform_model.dart';

const String kOptionKapiAccountTrust = 'kapi-account-trust';
const String kOptionAllowSameAccountConnect = 'allow-same-account-connect';
const String kOptionAllowSharedAccountConnect = 'allow-shared-account-connect';
const String kLocalOptionPreLoginSyncDismissedOwner =
    'kapi-prelogin-sync-dismissed-owner';

const Duration kKapiAccountTrustRefreshInterval = Duration(minutes: 30);
const Duration kKapiAccountTrustRetryBackoff = Duration(seconds: 10);

String? _pendingKapiAccountTrustWrite;
DateTime? _lastKapiAccountTrustWriteAttemptAt;
DateTime? _lastKapiAccountTrustRefreshAt;
bool _kapiAccountTrustReconcileInFlight = false;

@visibleForTesting
void resetKapiAccountTrustSyncStateForTest() {
  _pendingKapiAccountTrustWrite = null;
  _lastKapiAccountTrustWriteAttemptAt = null;
  _lastKapiAccountTrustRefreshAt = null;
  _kapiAccountTrustReconcileInFlight = false;
}

/// Extracts a normalized non-secret trust binding JSON string for the local
/// host daemon from a `/api/currentUser` or `/api/oidc/auth-query` payload.
///
/// Returns:
/// - `null` when the server response does not include an `account_trust` object
///   (e.g. legacy server before Ed25519 connect tickets), so callers leave
///   existing local state untouched.
/// - `''` (empty string) when the server explicitly reports `bound != true` or
///   incomplete trust metadata, so callers clear any prior host trust binding.
/// - non-empty JSON string when this device is bound to the signed-in owner and
///   at least one valid Ed25519 verification key is present.
@visibleForTesting
String? parseKapiAccountTrustJson(Map<String, dynamic>? payload) {
  if (payload == null) return null;
  dynamic raw = payload['account_trust'];
  if (raw == null && payload['user'] is Map) {
    raw = (payload['user'] as Map)['account_trust'];
  }
  if (raw is! Map) return null;

  final bound = raw['bound'] == true;
  if (!bound) return '';

  final ownerUserId =
      (raw['bound_owner_user_id'] ?? raw['user_id'] ?? '').toString().trim();
  final issuer = (raw['issuer'] ?? 'kapidesk-api').toString().trim();
  final username = (raw['username'] ?? '').toString().trim();
  final rawKeys = raw['keys'];
  if (ownerUserId.isEmpty || issuer.isEmpty || rawKeys is! List) {
    return '';
  }

  final validKeys = <Map<String, String>>[];
  for (final item in rawKeys) {
    if (item is! Map) continue;
    final kid = (item['kid'] ?? '').toString().trim();
    final alg = (item['alg'] ?? '').toString().trim();
    final publicKey = (item['public_key'] ?? '').toString().trim();
    if (kid.isNotEmpty && alg == 'Ed25519' && publicKey.isNotEmpty) {
      validKeys.add(<String, String>{
        'kid': kid,
        'alg': alg,
        'public_key': publicKey,
      });
    }
  }
  if (validKeys.isEmpty) {
    return '';
  }

  return jsonEncode(<String, dynamic>{
    'issuer': issuer,
    'owner_user_id': ownerUserId,
    'username': username,
    'keys': validKeys,
  });
}

Future<bool> _writeKapiAccountTrustOption(
  String encoded, {
  Future<void> Function(String key, String value)? setOptionOverride,
  DateTime? now,
}) async {
  try {
    if (setOptionOverride != null) {
      await setOptionOverride(kOptionKapiAccountTrust, encoded);
    } else {
      await bind.mainSetOption(key: kOptionKapiAccountTrust, value: encoded);
    }
    _pendingKapiAccountTrustWrite = null;
    _lastKapiAccountTrustWriteAttemptAt = null;
    return true;
  } catch (e) {
    _pendingKapiAccountTrustWrite = encoded;
    _lastKapiAccountTrustWriteAttemptAt = now ?? DateTime.now();
    debugPrint('write kapi-account-trust failed (queued for retry): $e');
    return false;
  }
}

Future<void> applyKapiAccountTrustPayload(
  Map<String, dynamic>? payload, {
  Future<void> Function(String key, String value)? setOptionOverride,
  String Function(String key)? getOptionOverride,
  Future<bool> Function()? optionSyncedOverride,
  DateTime? now,
}) async {
  final encoded = parseKapiAccountTrustJson(payload);
  if (encoded == null) return;
  // Never skip daemon revocation (`encoded.isEmpty`) or retry of a pending write;
  // skip redundant strict-IPC writes only when a non-empty payload matches a
  // daemon-synced option snapshot (not stale unsynced GUI-local config).
  if (encoded.isNotEmpty &&
      _pendingKapiAccountTrustWrite == null &&
      (setOptionOverride == null || getOptionOverride != null)) {
    try {
      final synced = optionSyncedOverride != null
          ? await optionSyncedOverride()
          : await bind.optionSynced();
      if (synced) {
        final current = getOptionOverride != null
            ? getOptionOverride(kOptionKapiAccountTrust)
            : bind.mainGetOptionSync(key: kOptionKapiAccountTrust);
        if (current == encoded) {
          _lastKapiAccountTrustRefreshAt = now ?? DateTime.now();
          return;
        }
      }
    } catch (_) {
      // Fall through to explicit write if read fails.
    }
  }
  final ok = await _writeKapiAccountTrustOption(
    encoded,
    setOptionOverride: setOptionOverride,
    now: now,
  );
  if (ok) {
    _lastKapiAccountTrustRefreshAt = now ?? DateTime.now();
  }
}

Future<void> clearKapiAccountTrust({
  bool skipIfAlreadyEmpty = false,
  Future<void> Function(String key, String value)? setOptionOverride,
  String Function(String key)? getOptionOverride,
  DateTime? now,
}) async {
  _lastKapiAccountTrustRefreshAt = null;
  if (skipIfAlreadyEmpty) {
    try {
      final current = getOptionOverride != null
          ? getOptionOverride(kOptionKapiAccountTrust)
          : bind.mainGetOptionSync(key: kOptionKapiAccountTrust);
      if (current.isEmpty) {
        _pendingKapiAccountTrustWrite = null;
        return;
      }
    } catch (_) {
      // Fall through to explicit clear if read fails.
    }
  }
  await _writeKapiAccountTrustOption(
    '',
    setOptionOverride: setOptionOverride,
    now: now,
  );
}

Future<void> maybeRefreshKapiAccountTrust({
  required Future<void> Function() refreshUser,
  Duration interval = kKapiAccountTrustRefreshInterval,
  DateTime? now,
  bool Function()? isDisabledOverride,
  String Function(String key)? getLocalOptionOverride,
}) async {
  final disabled =
      isDisabledOverride != null ? isDisabledOverride() : bind.isDisableAccount();
  if (disabled) return;
  final token = (getLocalOptionOverride != null
          ? getLocalOptionOverride('access_token')
          : bind.mainGetLocalOption(key: 'access_token'))
      .trim();
  if (token.isEmpty) return;

  final currentNow = now ?? DateTime.now();
  if (_lastKapiAccountTrustRefreshAt != null &&
      currentNow.difference(_lastKapiAccountTrustRefreshAt!) < interval) {
    return;
  }
  _lastKapiAccountTrustRefreshAt = currentNow;
  try {
    await refreshUser();
  } catch (e) {
    debugPrint('maybeRefreshKapiAccountTrust ignored: $e');
  }
}

/// Reconciles desktop daemon `kapi-account-trust` state once IPC options are
/// synced: retries any write/revocation that failed while the daemon was down,
/// clears stale daemon trust when logged out, and periodically refreshes trust
/// keys for unattended signed-in hosts.
Future<void> reconcileDesktopKapiAccountTrust({
  required Future<void> Function() refreshUser,
  DateTime? now,
  Future<bool> Function()? optionSyncedOverride,
  bool Function()? isDisabledOverride,
  String Function(String key)? getLocalOptionOverride,
  String Function(String key)? getOptionOverride,
  Future<void> Function(String key, String value)? setOptionOverride,
}) async {
  if (_kapiAccountTrustReconcileInFlight) return;
  _kapiAccountTrustReconcileInFlight = true;
  try {
    final synced = optionSyncedOverride != null
        ? await optionSyncedOverride()
        : await bind.optionSynced();
    if (!synced) return;

    final currentNow = now ?? DateTime.now();
    final backoffElapsed = _lastKapiAccountTrustWriteAttemptAt == null ||
        currentNow.difference(_lastKapiAccountTrustWriteAttemptAt!) >=
            kKapiAccountTrustRetryBackoff;

    final token = (getLocalOptionOverride != null
            ? getLocalOptionOverride('access_token')
            : bind.mainGetLocalOption(key: 'access_token'))
        .trim();

    if (token.isEmpty) {
      final currentTrust = getOptionOverride != null
          ? getOptionOverride(kOptionKapiAccountTrust)
          : bind.mainGetOptionSync(key: kOptionKapiAccountTrust);
      if ((_pendingKapiAccountTrustWrite == '' || currentTrust.isNotEmpty) &&
          backoffElapsed) {
        await clearKapiAccountTrust(
          setOptionOverride: setOptionOverride,
          getOptionOverride: getOptionOverride,
          now: currentNow,
        );
      }
      return;
    }

    if (_pendingKapiAccountTrustWrite != null && backoffElapsed) {
      await _writeKapiAccountTrustOption(
        _pendingKapiAccountTrustWrite!,
        setOptionOverride: setOptionOverride,
        now: currentNow,
      );
    }

    await maybeRefreshKapiAccountTrust(
      refreshUser: refreshUser,
      now: currentNow,
      isDisabledOverride: isDisabledOverride,
      getLocalOptionOverride: getLocalOptionOverride,
    );
  } catch (e) {
    debugPrint('reconcileDesktopKapiAccountTrust ignored: $e');
  } finally {
    _kapiAccountTrustReconcileInFlight = false;
  }
}

bool isKapiSameAccountConnectEnabled() {
  try {
    return bind.mainGetOptionSync(key: kOptionAllowSameAccountConnect) != 'N';
  } catch (_) {
    return true;
  }
}

Future<void> setKapiSameAccountConnectEnabled(bool enabled) async {
  await bind.mainSetOption(
    key: kOptionAllowSameAccountConnect,
    value: enabled ? 'Y' : 'N',
  );
}

bool isKapiSharedAccountConnectEnabled() {
  try {
    return bind.mainGetOptionSync(key: kOptionAllowSharedAccountConnect) != 'N';
  } catch (_) {
    return true;
  }
}

Future<void> setKapiSharedAccountConnectEnabled(bool enabled) async {
  await bind.mainSetOption(
    key: kOptionAllowSharedAccountConnect,
    value: enabled ? 'Y' : 'N',
  );
}

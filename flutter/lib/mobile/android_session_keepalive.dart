import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

class _StartingSession {
  _StartingSession(this.sessionId);

  String sessionId;
  late final Future<void> result;
}

class _ResumeObserver with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      AndroidSessionKeepalive._resumeEpoch++;
      AndroidSessionKeepalive._retryDenied();
    }
  }
}

class AndroidSessionKeepalive {
  static const _channel =
      MethodChannel('com.orbilume.lumedesk/android_session_keepalive');

  static int _counter = 0;
  static final _activeTokens = <String, String>{};
  static final _pendingDeniedTokens = <String, String>{};
  static final _startingTokens = <String, _StartingSession>{};
  static final _observer = _ResumeObserver();
  static bool _observerAttached = false;
  static int _resumeEpoch = 0;

  static String nextToken() => 'remote-${++_counter}';

  static bool shouldEndOnMsgBox({
    required String type,
    required String title,
    required String text,
    required bool hasReconnect,
  }) =>
      type == 'error' &&
      !hasReconnect &&
      !(title == 'Error' && (text == 'No displays' || text == 'No cameras')) &&
      !(title == 'Login Error' &&
          text == 'Login screen using Wayland is not supported');

  static bool shouldEndOnAuditDialog({String? type, String? title}) =>
      type == 'error' && title == 'Connection Error';

  static Future<void> beginSession(String token, {String sessionId = ''}) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return Future.value();
    }
    if (_activeTokens.containsKey(token)) {
      // Native ownership is keyed by the page token.
      _activeTokens[token] = sessionId;
      return Future.value();
    }
    if (_pendingDeniedTokens.containsKey(token)) {
      _pendingDeniedTokens[token] = sessionId;
    }
    final starting = _startingTokens[token];
    if (starting != null) {
      starting.sessionId = sessionId;
      return starting.result;
    }
    final request = _StartingSession(sessionId);
    _startingTokens[token] = request;
    _syncObserver();
    return request.result = _start(token, request);
  }

  static Future<void> _start(String token, _StartingSession request) async {
    final binding = WidgetsBinding.instance;
    final startResumeEpoch = _resumeEpoch;
    final started = await _invoke<bool>('beginSession', token);
    if (!identical(_startingTokens[token], request)) {
      // A close can overtake the reply. A newer start on this token owns its
      // own native request and must keep it.
      if (started == true &&
          !_startingTokens.containsKey(token) &&
          !_activeTokens.containsKey(token)) {
        await _invoke<void>('endSession', token);
      }
      return;
    }
    _startingTokens.remove(token);
    if (started == false) {
      _pendingDeniedTokens[token] = request.sessionId;
      // The resume event may have arrived while the denial was in flight.
      if (_resumeEpoch != startResumeEpoch &&
          binding.lifecycleState == AppLifecycleState.resumed) {
        await beginSession(token, sessionId: request.sessionId);
      }
    } else {
      _pendingDeniedTokens.remove(token);
      if (started == true) _activeTokens[token] = request.sessionId;
    }
    _syncObserver();
  }

  static void _retryDenied() {
    for (final entry in _pendingDeniedTokens.entries.toList()) {
      if (!_startingTokens.containsKey(entry.key)) {
        unawaited(beginSession(entry.key, sessionId: entry.value));
      }
    }
  }

  static void _syncObserver() {
    final needed =
        _startingTokens.isNotEmpty || _pendingDeniedTokens.isNotEmpty;
    if (needed == _observerAttached) return;
    _observerAttached = needed;
    if (needed) {
      WidgetsBinding.instance.addObserver(_observer);
    } else {
      WidgetsBinding.instance.removeObserver(_observer);
    }
  }

  static Future<void> endSession(String token, [String? successorToken]) async {
    final denied = _pendingDeniedTokens.remove(token);
    final starting = _startingTokens.remove(token);
    final active = _activeTokens.remove(token);
    _syncObserver();
    if (active != null ||
        starting != null ||
        (denied != null && successorToken != null)) {
      await _invoke<void>('endSession', token, successorToken);
    }
  }

  static Future<void> endSessionsForSessionId(String sessionId) async {
    final tokens = {
      for (final e in _activeTokens.entries)
        if (e.value == sessionId) e.key,
      for (final e in _pendingDeniedTokens.entries)
        if (e.value == sessionId) e.key,
      for (final e in _startingTokens.entries)
        if (e.value.sessionId == sessionId) e.key,
    };
    await Future.wait(tokens.map(endSession));
  }

  static Future<Set<String>> consumeExpiredSessions() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return {};
    try {
      final expired =
          await _channel.invokeListMethod<String>('consumeExpiredSessions');
      for (final token in expired ?? const <String>[]) {
        _activeTokens.remove(token);
        _pendingDeniedTokens.remove(token);
        _startingTokens.remove(token);
      }
      _syncObserver();
      return expired?.toSet() ?? {};
    } on MissingPluginException {
      return {};
    }
  }

  static Future<void> setAppBackgrounded(
    bool backgrounded, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    final timeoutMs = timeout.inMilliseconds < 0 ? 0 : timeout.inMilliseconds;
    try {
      await _channel.invokeMethod<void>('setAppBackgrounded', {
        'backgrounded': backgrounded,
        'timeoutMs': timeoutMs,
      });
    } on MissingPluginException {
      return;
    } on PlatformException catch (e) {
      debugPrint(
          'Android session keepalive setAppBackgrounded failed: ${e.code}');
    }
  }

  static Future<T?> _invoke<T>(String method, String token,
      [String? successorToken]) async {
    try {
      return await _channel.invokeMethod<T>(method, {
        'sessionId': token,
        if (successorToken != null) 'successorToken': successorToken,
      });
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      debugPrint('Android session keepalive $method failed: ${e.code}');
      return null;
    }
  }
}

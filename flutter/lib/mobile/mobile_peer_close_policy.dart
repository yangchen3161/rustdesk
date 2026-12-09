import 'package:flutter/foundation.dart';

/// Canonical RustDesk `CloseReason` strings emitted when the controlled host
/// (or web console operator) explicitly ends the session.
const Set<String> kPeerManualDisconnectReasons = {
  'closed manually by the peer',
  'closed manually by web console',
};

/// Post-authentication `Error` notices emitted by `src/ui_session_interface.rs`
/// (`handle_peer_info`) that return early before forwarding Flutter's
/// `peer_info` event while keeping the authenticated session alive.
const Set<String> kPostAuthEarlyReturnNotices = {
  'No displays',
  'No cameras',
  'No active console user logged on, please connect and logon first.',
};

/// `msgbox` event types emitted during the pre-authentication / approval phase.
const Set<String> kPreAuthChallengeMsgBoxTypes = {
  're-input-password',
  'input-2fa',
  'input-password',
  'terminal-admin-login',
  'terminal-admin-login-request-approval',
  'terminal-admin-login-password',
  'wait-remote-accept-nook',
};

/// Returns true when [text] matches a canonical manual-disconnect close reason
/// sent by the controlled host or web console.
bool isPeerManualDisconnectReason(String? text) {
  if (text == null) return false;
  return kPeerManualDisconnectReasons.contains(text.trim().toLowerCase());
}

/// Returns true when Rust emits a post-authentication early-return `Error`
/// notice (`No displays`, `No cameras`, or `No active console user logged on,
/// please connect and logon first.`) before sending Flutter's `peer_info`.
bool isPostAuthEarlyReturnNotice({
  required String? type,
  required String? title,
  required String? text,
}) {
  return type == 'error' &&
      title == 'Error' &&
      text != null &&
      kPostAuthEarlyReturnNotices.contains(text);
}

/// Returns true when a `msgbox` event indicates the session has entered or
/// re-entered authentication/approval (password, 2FA, or host approval wait).
bool isPreAuthChallengeMsgBoxType(String? type) {
  return type != null && kPreAuthChallengeMsgBoxTypes.contains(type);
}

/// Returns true when a mobile remote session should exit immediately instead of
/// leaving the frozen last video frame behind a blocking modal dialog.
///
/// Only established sessions (`isEstablishedSession == true`, i.e. after
/// `peer_info` or a post-auth early-return notice, and before any subsequent
/// transport reconnect / pre-auth challenge) auto-close. Pre-auth approval
/// declines reuse the same reason string and must keep showing the error dialog.
bool shouldAutoCloseOnPeerManualDisconnect({
  required bool isMobilePlatform,
  required bool isEstablishedSession,
  required String? type,
  required String? title,
  required String? text,
  required String? link,
  required bool hasRetry,
  required bool allowAuditNote,
}) {
  if (!isMobilePlatform || !isEstablishedSession || hasRetry || allowAuditNote) {
    return false;
  }
  if (type != 'error' || title != 'Connection Error') {
    return false;
  }
  if ((link ?? '').trim().isNotEmpty) {
    return false;
  }
  return isPeerManualDisconnectReason(text);
}

/// Tracks mobile session attempt ownership, established state, and one-shot
/// manual-disconnect consumption across mobile's reused constant `SessionID`.
class MobilePeerCloseGuard {
  /// Shared process-wide mobile guard covering both `gFFI` and dedicated
  /// mobile session `FFI` instances (e.g. `TerminalPage`) that share the
  /// mobile constant `SessionID` and single `Navigator`.
  static final MobilePeerCloseGuard shared = MobilePeerCloseGuard();

  int _activeGeneration = 0;
  int _establishedGeneration = -1;
  int _dispatchedGeneration = -1;

  int get activeGeneration => _activeGeneration;

  @visibleForTesting
  bool get dispatched =>
      _activeGeneration > 0 && _dispatchedGeneration == _activeGeneration;

  /// Begins a new mobile connection attempt and invalidates any previous
  /// attempt's queued events (including raw stream `"close"` markers).
  int beginSession() {
    _activeGeneration++;
    _establishedGeneration = -1;
    _dispatchedGeneration = -1;
    return _activeGeneration;
  }

  /// Returns true iff [generation] owns the currently active mobile session.
  bool isCurrentGeneration(int generation) =>
      generation > 0 && generation == _activeGeneration;

  /// Returns true iff [generation] is the current mobile session AND has not
  /// already initiated peer-manual-disconnect teardown. Used to abort async
  /// UI continuations (such as Android document picker imports or delayed
  /// privacy-failed alerts) immediately even before route disposal completes.
  bool isSessionLive(int generation) =>
      isCurrentGeneration(generation) && _dispatchedGeneration != generation;

  /// Marks [generation] as authenticated/established once `peer_info` (or a
  /// post-auth early-return notice) arrives. Stale generations are ignored.
  void markEstablished(int generation) {
    if (isCurrentGeneration(generation)) {
      _establishedGeneration = generation;
    }
  }

  /// Clears established state when [generation] reconnects (`connection_ready`,
  /// `sessionReconnect`, or pre-auth challenge) so a declined approval during
  /// reconnect keeps showing the blocking error dialog.
  void clearEstablished(int? generation) {
    if (generation != null && isCurrentGeneration(generation)) {
      _establishedGeneration = -1;
    }
  }

  /// Returns true iff [generation] is the active session AND has completed
  /// authentication for its current connection attempt.
  bool isEstablished(int generation) =>
      isCurrentGeneration(generation) && _establishedGeneration == generation;

  /// Atomically consumes manual-close dispatch for [generation] once.
  bool tryConsume(int generation) {
    if (!isCurrentGeneration(generation) ||
        _dispatchedGeneration == generation) {
      return false;
    }
    _dispatchedGeneration = generation;
    return true;
  }

  @visibleForTesting
  void resetForTest() {
    _activeGeneration = 0;
    _establishedGeneration = -1;
    _dispatchedGeneration = -1;
  }
}

/// Returns true when a mobile `EventToUI_Event` (including raw `"close"`)
/// belongs to a superseded session attempt and must be dropped before touching
/// shared `FFI.closed` or dispatching callbacks.
bool shouldDropStaleMobileStreamEvent({
  required MobilePeerCloseGuard guard,
  required int? generation,
}) {
  return generation != null && !guard.isCurrentGeneration(generation);
}

typedef MobileMsgBoxIntercept = bool Function({
  required String type,
  required String title,
  required String text,
  required String link,
  required bool hasRetry,
  required bool hasCustomSubmit,
});

/// Scopes a synchronous `msgBox` interceptor around `showMsgBox` calls on
/// mobile so `common.dart:msgBox` still runs platform keepalive teardown (such
/// as Android foreground-service release) and dialog dismissal before deciding
/// whether to auto-close the route instead of showing a blocking modal dialog.
class MobilePeerCloseScope {
  static MobileMsgBoxIntercept? _activeIntercept;

  static T runWithMsgBoxIntercept<T>(
    MobileMsgBoxIntercept intercept,
    T Function() action,
  ) {
    final previous = _activeIntercept;
    _activeIntercept = intercept;
    try {
      return action();
    } finally {
      _activeIntercept = previous;
    }
  }

  static bool tryInterceptMsgBox({
    required String type,
    required String title,
    required String text,
    required String link,
    required bool hasRetry,
    required bool hasCustomSubmit,
  }) {
    final intercept = _activeIntercept;
    if (intercept == null) return false;
    _activeIntercept = null;
    return intercept(
      type: type,
      title: title,
      text: text,
      link: link,
      hasRetry: hasRetry,
      hasCustomSubmit: hasCustomSubmit,
    );
  }
}

/// Orchestrates mobile teardown when the remote peer manually disconnects.
/// Returns true if the close sequence was executed (false if deduplicated,
/// superseded by a newer session attempt, or the session was already closed).
///
/// NOTE: Intentionally does NOT clear `_permissions`; `RemotePage.dispose()`
/// inspects `ffiModel.keyboard` to decide `shouldAutoLockOnClose`, and clearing
/// an explicit `keyboard: false` would flip the getter back to `true`.
bool dispatchMobilePeerManualClose({
  required MobilePeerCloseGuard guard,
  required int generation,
  required bool isSessionAlreadyClosed,
  required String reasonText,
  required VoidCallback cancelTimersAndResetState,
  required VoidCallback releaseRelativeMouse,
  required VoidCallback dismissDialogs,
  required VoidCallback closeConnectionPage,
  required void Function(String reasonText) notifyUser,
}) {
  if (isSessionAlreadyClosed) {
    return false;
  }
  if (!guard.tryConsume(generation)) {
    return false;
  }
  cancelTimersAndResetState();
  releaseRelativeMouse();
  dismissDialogs();
  if (guard.isCurrentGeneration(generation)) {
    closeConnectionPage();
  }
  final trimmed = reasonText.trim();
  if (trimmed.isNotEmpty) {
    notifyUser(trimmed);
  }
  return true;
}

import 'dart:async';

import 'package:flutter/material.dart';

/// Session event emitted by Rust with 4-stage connection timing telemetry.
const String kAdaptiveConnectTimingEventName = 'connect_timing_stages';

/// Session event emitted by Rust when Phase 1 direct P2P probe passed the RTT
/// quality gate and persisted the `Direct` route for seamless Phase 2 handoff.
const String kAdaptiveP2pUpgradeEventName = 'adaptive_p2p_upgrade_ready';

/// Transient in-memory Flutter option key telling Rust's `Session::reconnect`
/// that this `forceRelay: true` call is a bounded first-frame self-recovery
/// attempt and must not permanently overwrite the user's `force-always-relay`
/// peer option.
const String kOptionMobileAdaptiveRecoveryRelay =
    'mobile-adaptive-recovery-relay';

const Duration kDefaultFirstFrameRecoveryTimeout = Duration(seconds: 9);
const Duration kDefaultP2pUpgradeGuardTimeout = Duration(seconds: 4);

const String kFirstFrameRecoveryStatusText = '正在切换稳定通道恢复画面...';
const String kFirstFrameDiagnosticTitle = '暂未收到远端画面';
const String kFirstFrameDiagnosticMessage =
    '已连接但长时间未收到画面。被控端可能已息屏/盒盖，或缺少录屏权限，请检查被控端状态后重试。';

/// Dedicated OverlayDialogManager tag for the 18s actionable first-frame
/// diagnostic dialog so late waiting-for-image / PeerInfo events never
/// overwrite or dismiss it while no frame has arrived.
String firstFrameDiagnosticDialogTag(Object sessionId) =>
    '$sessionId-first-frame-diagnostic';

int? _parseNonNegativeInt(dynamic raw) {
  if (raw == null) return null;
  if (raw is int) return raw >= 0 ? raw : null;
  if (raw is num) {
    final v = raw.round();
    return v >= 0 ? v : null;
  }
  final parsed = int.tryParse(raw.toString().trim());
  if (parsed == null || parsed < 0) return null;
  return parsed;
}

/// 4-stage connection timing metrics received from Rust (`prep`, `signaling`,
/// `transport`, `auth`) combined with Flutter's `firstFrameConnectMs` to compute
/// `first_frame_ms` (image delivery latency after auth/peer_info).
@immutable
class MobileConnectStageMetrics {
  const MobileConnectStageMetrics({
    required this.prepMs,
    required this.signalingMs,
    required this.transportMs,
    this.authMs,
    this.firstFrameMs,
    this.round,
    this.mode = '',
    this.transport = '',
    this.direct = false,
  });

  final int prepMs;
  final int signalingMs;
  final int transportMs;
  final int? authMs;
  final int? firstFrameMs;
  final int? round;
  final String mode;
  final String transport;
  final bool direct;

  static MobileConnectStageMetrics? tryParse(Map<String, dynamic> evt) {
    final prepMs = _parseNonNegativeInt(evt['prep_ms']);
    final signalingMs = _parseNonNegativeInt(evt['signaling_ms']);
    final transportMs = _parseNonNegativeInt(evt['transport_ms']);
    if (prepMs == null || signalingMs == null || transportMs == null) {
      return null;
    }
    final authMs = _parseNonNegativeInt(evt['auth_ms']);
    final firstFrameMs = _parseNonNegativeInt(evt['first_frame_ms']);
    final roundRaw = _parseNonNegativeInt(evt['round']);
    final round = (roundRaw != null && roundRaw > 0) ? roundRaw : null;
    final mode = evt['mode']?.toString().trim() ?? '';
    final transport = evt['transport']?.toString().trim() ?? '';
    final directRaw = evt['direct'];
    final direct = directRaw == true || directRaw?.toString() == 'true';
    return MobileConnectStageMetrics(
      prepMs: prepMs,
      signalingMs: signalingMs,
      transportMs: transportMs,
      authMs: authMs,
      firstFrameMs: firstFrameMs,
      round: round,
      mode: mode,
      transport: transport,
      direct: direct,
    );
  }

  /// Computes time spent from auth/peer_info completion to first rendered frame.
  ///
  /// Prefers Rust's exact per-round [firstFrameMs] when reported. Otherwise uses
  /// [totalConnectMs] ONLY when [totalConnectRound] matches [round] (never
  /// mixing a prior round's stopwatch total with a later round's stage timings).
  int? computeFirstFrameMs({int? totalConnectMs, int? totalConnectRound}) {
    if (firstFrameMs != null) {
      return firstFrameMs;
    }
    if (totalConnectMs == null || totalConnectMs <= 0) {
      return null;
    }
    if (round != null &&
        totalConnectRound != null &&
        round != totalConnectRound) {
      return null;
    }
    final preFrameMs = prepMs + signalingMs + transportMs + (authMs ?? 0);
    final diff = totalConnectMs - preFrameMs;
    return diff >= 0 ? diff : 0;
  }

  /// Compact single-line HUD readout for QualityMonitor, e.g.
  /// `sig 180 / tr 140 / img 600` (or with `p <prep>` when prep >= 50ms).
  String formatCompact({int? totalConnectMs, int? totalConnectRound}) {
    final imgMs = computeFirstFrameMs(
      totalConnectMs: totalConnectMs,
      totalConnectRound: totalConnectRound,
    );
    final parts = <String>[
      if (prepMs >= 50) 'p $prepMs',
      'sig $signalingMs',
      'tr $transportMs',
      if (imgMs != null)
        'img $imgMs'
      else if (authMs != null)
        'auth $authMs',
    ];
    return parts.join(' / ');
  }

  String formatDetailed({int? totalConnectMs, int? totalConnectRound}) {
    final imgMs = computeFirstFrameMs(
      totalConnectMs: totalConnectMs,
      totalConnectRound: totalConnectRound,
    );
    return 'prep=${prepMs}ms sig=${signalingMs}ms tr=${transportMs}ms '
        'auth=${authMs ?? '-'}ms img=${imgMs ?? '-'}ms '
        'mode=${mode.isEmpty ? '-' : mode} transport=${transport.isEmpty ? '-' : transport}';
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is MobileConnectStageMetrics &&
        other.prepMs == prepMs &&
        other.signalingMs == signalingMs &&
        other.transportMs == transportMs &&
        other.authMs == authMs &&
        other.firstFrameMs == firstFrameMs &&
        other.round == round &&
        other.mode == mode &&
        other.transport == transport &&
        other.direct == direct;
  }

  @override
  int get hashCode => Object.hash(prepMs, signalingMs, transportMs, authMs,
      firstFrameMs, round, mode, transport, direct);
}

/// Formats the 4-route connection label for the QualityMonitor HUD:
/// - `P2P (WebRTC)`, `P2P (IPv6+WebRTC)`, `P2P (IPv6+UDP)`, `P2P (IPv4+UDP)`, `P2P (TCP)`
/// - `Relay (TURN-UDP)` (when WebRTC nominated a TURN relay pair)
/// - `Relay (TCP)` (standard hbbr TCP relay)
/// - `Relay (WSS-443)` (automatic 443 WSS fallback or WebSocket relay)
({String label, bool isDirect})? formatAdaptiveConnectionRoute({
  required bool? direct,
  required String streamType,
}) {
  final raw = streamType.trim();
  if (direct == null && raw.isEmpty) {
    return null;
  }
  final isDirect = direct == true;
  if (isDirect) {
    final proto = switch (raw) {
      'IPv6' => 'IPv6+UDP',
      'UDP' => 'IPv4+UDP',
      'WebRTC/IPv6' => 'IPv6+WebRTC',
      _ => raw,
    };
    return (label: proto.isEmpty ? 'P2P' : 'P2P ($proto)', isDirect: true);
  }
  final proto = switch (raw) {
    'Relay' || 'TCP' => 'TCP',
    'WSS-443' || 'WebSocket' => 'WSS-443',
    'WebRTC' || 'WebRTC/IPv6' || 'TURN-UDP' => 'TURN-UDP',
    _ => raw,
  };
  return (label: proto.isEmpty ? 'Relay' : 'Relay ($proto)', isDirect: false);
}

enum FirstFrameRecoveryPhase {
  idle,
  waitingInitial,
  recoveringRelay,
  diagnosticShown,
  completed,
}

/// Bounds the "Connected, waiting for image..." wait on mobile so users never
/// hang indefinitely:
/// 1. After [timeout] (default 9s) with no first frame, performs 1 bounded
///    self-recovery reconnect over reliable relay + video keyframe refresh,
///    showing non-alarming status ([kFirstFrameRecoveryStatusText]).
/// 2. If another [timeout] (9s) passes with still no frame, stops looping and
///    replaces the spinner with an actionable host diagnostic message and
///    one-tap Retry + Cancel buttons.
/// 3. Immediately cancels if the first frame arrives, the session closes, or
///    an auth/approval/permission block is active.
class FirstFrameTimeoutRecoveryController {
  FirstFrameTimeoutRecoveryController({
    this.timeout = kDefaultFirstFrameRecoveryTimeout,
    required this.isSessionActive,
    required this.hasFrame,
    required this.isBlockedByAuthOrPermission,
    required this.onTriggerRelayRecovery,
    required this.onShowDiagnostic,
    required this.onManualRetry,
    required this.onCancelSession,
    this.onRecoveryCancelled,
  });

  final Duration timeout;
  final bool Function() isSessionActive;
  final bool Function() hasFrame;
  final bool Function() isBlockedByAuthOrPermission;
  final Future<void> Function() onTriggerRelayRecovery;
  final void Function(VoidCallback onRetry, VoidCallback onCancel)
      onShowDiagnostic;
  final VoidCallback onManualRetry;
  final VoidCallback onCancelSession;
  final VoidCallback? onRecoveryCancelled;

  FirstFrameRecoveryPhase _phase = FirstFrameRecoveryPhase.idle;
  Timer? _timer;
  bool _recoveryAttempted = false;
  int _recoveryCount = 0;
  bool _disposed = false;

  FirstFrameRecoveryPhase get phase => _phase;
  bool get isRecoveringRelay =>
      _phase == FirstFrameRecoveryPhase.recoveringRelay;
  bool get isDiagnosticShown =>
      _phase == FirstFrameRecoveryPhase.diagnosticShown;
  int get recoveryCount => _recoveryCount;
  bool get hasActiveTimer => _timer?.isActive ?? false;

  /// Called when the waiting-for-image state becomes active. Idempotent within
  /// the same wait/recovery cycle.
  void onWaitingForImageShown() {
    if (_disposed ||
        !isSessionActive() ||
        hasFrame() ||
        isBlockedByAuthOrPermission()) {
      return;
    }
    if (_phase == FirstFrameRecoveryPhase.diagnosticShown) {
      return;
    }
    if (_phase == FirstFrameRecoveryPhase.completed) {
      // `hasFrame()` is already false here, meaning a later ordinary reconnect
      // cleared the frame and re-entered waiting-for-image; re-arm cleanly.
      _recoveryAttempted = false;
      _phase = FirstFrameRecoveryPhase.waitingInitial;
      _timer?.cancel();
      _timer = Timer(timeout, _handleFirstTimeout);
      return;
    }
    if (_phase == FirstFrameRecoveryPhase.waitingInitial) {
      if (_timer?.isActive == true) return;
      _timer = Timer(timeout, _handleFirstTimeout);
      return;
    }
    if (_phase == FirstFrameRecoveryPhase.recoveringRelay) {
      // Keep the existing second-window deadline running; never loop recoveries.
      if (_timer?.isActive == true) return;
      _timer = Timer(timeout, _handleSecondTimeout);
      return;
    }
    _phase = FirstFrameRecoveryPhase.waitingInitial;
    _timer?.cancel();
    _timer = Timer(timeout, _handleFirstTimeout);
  }

  /// Called when an auth/approval/permission prompt interrupts waiting.
  void onAuthOrPermissionPrompted() {
    if (_disposed) return;
    _timer?.cancel();
    _timer = null;
    if (_phase == FirstFrameRecoveryPhase.waitingInitial) {
      _phase = FirstFrameRecoveryPhase.idle;
    }
  }

  /// Called when the first video frame is rendered.
  void onFirstFrameArrived() {
    if (_disposed) return;
    final hadPending = _timer != null ||
        _phase == FirstFrameRecoveryPhase.waitingInitial ||
        _phase == FirstFrameRecoveryPhase.recoveringRelay ||
        _phase == FirstFrameRecoveryPhase.diagnosticShown;
    _timer?.cancel();
    _timer = null;
    _phase = FirstFrameRecoveryPhase.completed;
    if (hadPending) {
      onRecoveryCancelled?.call();
    }
  }

  /// Resets state for a fresh connection round (ordinary reconnect or Retry).
  void resetForNewRound() {
    if (_disposed) return;
    _timer?.cancel();
    _timer = null;
    _recoveryAttempted = false;
    _phase = FirstFrameRecoveryPhase.idle;
  }

  /// Resets state for an explicit user-triggered Retry.
  void resetForManualRetry() => resetForNewRound();

  void _handleFirstTimeout() {
    _timer = null;
    if (_disposed || !isSessionActive()) {
      return;
    }
    if (hasFrame()) {
      onFirstFrameArrived();
      return;
    }
    if (isBlockedByAuthOrPermission()) {
      _phase = FirstFrameRecoveryPhase.idle;
      return;
    }
    if (_recoveryAttempted) {
      _showDiagnosticNow();
      return;
    }
    _recoveryAttempted = true;
    _recoveryCount++;
    _phase = FirstFrameRecoveryPhase.recoveringRelay;
    _timer = Timer(timeout, _handleSecondTimeout);
    unawaited(onTriggerRelayRecovery());
  }

  void _handleSecondTimeout() {
    _timer = null;
    if (_disposed || !isSessionActive()) {
      return;
    }
    if (hasFrame()) {
      onFirstFrameArrived();
      return;
    }
    if (isBlockedByAuthOrPermission()) {
      _phase = FirstFrameRecoveryPhase.idle;
      return;
    }
    _showDiagnosticNow();
  }

  void _showDiagnosticNow() {
    _timer?.cancel();
    _timer = null;
    _phase = FirstFrameRecoveryPhase.diagnosticShown;
    onShowDiagnostic(_handleRetryPressed, onCancelSession);
  }

  void _handleRetryPressed() {
    if (_disposed) return;
    resetForManualRetry();
    onManualRetry();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _timer?.cancel();
    _timer = null;
  }
}

/// Reusable actionable diagnostic dialog shown when first-frame self-recovery
/// still receives no video frame.
class FirstFrameDiagnosticDialog extends StatelessWidget {
  const FirstFrameDiagnosticDialog({
    super.key,
    required this.onRetry,
    required this.onCancel,
    this.title = kFirstFrameDiagnosticTitle,
    this.message = kFirstFrameDiagnosticMessage,
    this.retryLabel = '重试',
    this.cancelLabel = '取消',
  });

  final VoidCallback onRetry;
  final VoidCallback onCancel;
  final String title;
  final String message;
  final String retryLabel;
  final String cancelLabel;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(title),
      content: Text(message),
      actions: [
        OutlinedButton(
          onPressed: onCancel,
          child: Text(cancelLabel),
        ),
        ElevatedButton(
          onPressed: onRetry,
          child: Text(retryLabel),
        ),
      ],
    );
  }
}

/// Parsed payload for `adaptive_p2p_upgrade_ready` emitted by Rust Phase 1.
@immutable
class AdaptiveP2pUpgradeEvent {
  const AdaptiveP2pUpgradeEvent({
    required this.peer,
    required this.directRttMs,
    required this.relayRttMs,
    required this.transport,
    required this.round,
  });

  final String peer;
  final int directRttMs;
  final int relayRttMs;
  final String transport;
  final int round;

  static AdaptiveP2pUpgradeEvent? tryParse(Map<String, dynamic> evt) {
    final directRtt = _parseNonNegativeInt(evt['direct_rtt_ms']);
    if (directRtt == null || directRtt <= 0) {
      return null;
    }
    final relayRtt = _parseNonNegativeInt(evt['relay_rtt_ms']) ?? 0;
    final round = _parseNonNegativeInt(evt['round']) ?? 0;
    final peer = evt['peer']?.toString().trim() ?? '';
    final transport = evt['transport']?.toString().trim() ?? '';
    return AdaptiveP2pUpgradeEvent(
      peer: peer,
      directRttMs: directRtt,
      relayRttMs: relayRtt,
      transport: transport,
      round: round,
    );
  }
}

enum AdaptiveP2pUpgradeState {
  idle,
  upgrading,
  completed,
}

/// Coordinates Phase 2 silent frame-preserving P2P upgrade on Flutter when Rust
/// emits `adaptive_p2p_upgrade_ready`.
///
/// Safety guarantees:
/// - Preserves the last rendered frame (never clears image or flashes waiting dialog).
/// - Briefly guards input while the new direct P2P stream completes handshake,
///   with a bounded [guardTimeout] failsafe so input can never stay locked.
/// - Blocks whenever force-relay is enabled, app is backgrounded, file transfer
///   or voice call is active, a modal dialog is open, or no frame is present.
/// - Deduplicates repeated/stale round events and ignores events for other peers.
class AdaptiveP2pUpgradeCoordinator with WidgetsBindingObserver {
  AdaptiveP2pUpgradeCoordinator({
    required this.peerId,
    required this.isSessionActive,
    required this.isForceRelay,
    required this.isForegrounded,
    required this.hasFrame,
    required this.hasActiveTransferOrVoice,
    required this.hasOpenDialog,
    required this.performSilentReconnect,
    required this.onInputGuardChanged,
    this.getRenderedFrameSeq,
    this.onHandoffTimedOutWithoutFrame,
    this.guardTimeout = kDefaultP2pUpgradeGuardTimeout,
    bool observeAppLifecycle = false,
  }) : _observeAppLifecycle = observeAppLifecycle {
    if (_observeAppLifecycle) {
      _lifecycleState =
          WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
      WidgetsBinding.instance.addObserver(this);
    }
  }

  final String peerId;
  final bool Function() isSessionActive;
  final bool Function() isForceRelay;
  final bool Function() isForegrounded;
  final bool Function() hasFrame;
  final bool Function() hasActiveTransferOrVoice;
  final bool Function() hasOpenDialog;
  final Future<void> Function() performSilentReconnect;
  final void Function(bool guarded) onInputGuardChanged;
  final int Function()? getRenderedFrameSeq;
  final VoidCallback? onHandoffTimedOutWithoutFrame;
  final Duration guardTimeout;
  final bool _observeAppLifecycle;

  AppLifecycleState _lifecycleState = AppLifecycleState.resumed;
  AdaptiveP2pUpgradeState _state = AdaptiveP2pUpgradeState.idle;
  final Set<int> _handledRounds = <int>{};
  int _activeRound = 0;
  int _minAcceptedRound = 0;
  int _highestRoundSeen = 0;
  bool _awaitingReconnectTiming = false;
  bool _inputGuarded = false;
  bool _postReconnectConnected = false;
  int _postReconnectBaselineFrameSeq = 0;
  bool _upgradedToDirect = false;
  int _upgradeAttemptCount = 0;
  Timer? _guardTimer;
  bool _disposed = false;

  AdaptiveP2pUpgradeState get state => _state;
  int get activeRound => _activeRound;
  bool get isUpgrading => _state == AdaptiveP2pUpgradeState.upgrading;
  bool get isInputGuarded => _inputGuarded;
  bool get upgradedToDirect => _upgradedToDirect;
  int get upgradeAttemptCount => _upgradeAttemptCount;

  /// Invalidates queued older-round upgrade events immediately whenever a
  /// non-upgrade reconnect begins (before the replacement round's
  /// `connect_timing_stages` arrives).
  void onReconnectStarted() {
    if (_disposed) return;
    _guardTimer?.cancel();
    _guardTimer = null;
    _state = AdaptiveP2pUpgradeState.idle;
    _postReconnectConnected = false;
    _upgradedToDirect = false;
    _setInputGuarded(false);
    _awaitingReconnectTiming = true;
    if (_activeRound > 0 && _activeRound + 1 > _minAcceptedRound) {
      _minAcceptedRound = _activeRound + 1;
    }
  }

  /// Tracks the latest session connection round from Rust (e.g. via
  /// `connect_timing_stages`), ensuring delayed upgrade events from earlier
  /// rounds are rejected even if those earlier rounds never triggered an upgrade.
  void onActiveRoundChanged(int round) {
    if (_disposed || round <= 0) return;
    if (round > _activeRound) {
      _activeRound = round;
      if (_state == AdaptiveP2pUpgradeState.completed) {
        _state = AdaptiveP2pUpgradeState.idle;
      }
    }
    if (_awaitingReconnectTiming && round >= _minAcceptedRound) {
      _awaitingReconnectTiming = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycleState = state;
  }

  bool _isEffectivelyForegrounded() {
    if (!isForegrounded()) return false;
    if (_observeAppLifecycle && _lifecycleState != AppLifecycleState.resumed) {
      return false;
    }
    return true;
  }

  /// Evaluates all safety guardrails and, if permitted, performs a silent
  /// frame-preserving reconnect so the newly persisted `Direct` route takes over.
  bool handleUpgradeReadyEvent(Map<String, dynamic> evt) {
    if (_disposed ||
        _state != AdaptiveP2pUpgradeState.idle ||
        _awaitingReconnectTiming) {
      return false;
    }
    final parsed = AdaptiveP2pUpgradeEvent.tryParse(evt);
    if (parsed == null) {
      return false;
    }
    if (parsed.peer.isNotEmpty && parsed.peer != peerId) {
      return false;
    }
    if (_minAcceptedRound > 0 && parsed.round < _minAcceptedRound) {
      return false;
    }
    if (_activeRound > 0 && parsed.round != _activeRound) {
      return false;
    }
    if (parsed.round > 0) {
      if (_handledRounds.contains(parsed.round) ||
          parsed.round < _highestRoundSeen) {
        return false;
      }
    }
    if (!isSessionActive() ||
        isForceRelay() ||
        !_isEffectivelyForegrounded() ||
        !hasFrame() ||
        hasActiveTransferOrVoice() ||
        hasOpenDialog()) {
      return false;
    }

    if (parsed.round > 0) {
      _handledRounds.add(parsed.round);
      _highestRoundSeen = parsed.round;
      if (parsed.round > _activeRound) {
        _activeRound = parsed.round;
      }
    }
    _state = AdaptiveP2pUpgradeState.upgrading;
    _postReconnectConnected = false;
    _postReconnectBaselineFrameSeq = getRenderedFrameSeq?.call() ?? 0;
    _upgradedToDirect = false;
    _upgradeAttemptCount++;
    _setInputGuarded(true);
    _guardTimer?.cancel();
    _guardTimer = Timer(guardTimeout, _onGuardTimeout);
    unawaited(performSilentReconnect());
    return true;
  }

  /// Notified when `connect_timing_stages` / `connection_ready` arrives.
  void onConnectionReady({required bool direct, int? round}) {
    if (_disposed) return;
    if (round != null && round > 0) {
      onActiveRoundChanged(round);
    }
    if (_state != AdaptiveP2pUpgradeState.upgrading) return;
    _postReconnectConnected = true;
    _upgradedToDirect = direct;
    // If the replacement round's first RGBA frame already finished rendering
    // while connect_timing_stages was queued in controlEventChain, complete
    // immediately instead of overwriting the baseline and timing out at 4s on
    // a static desktop.
    final currentSeq = getRenderedFrameSeq?.call();
    if (currentSeq != null && currentSeq > _postReconnectBaselineFrameSeq) {
      onVideoFrameRendered(renderedFrameSeq: currentSeq);
    }
  }

  /// Notified when a decoded video frame/texture actually renders on Flutter.
  ///
  /// When [getRenderedFrameSeq] or [renderedFrameSeq] is supplied, requires the
  /// rendered frame sequence to strictly advance past the post-reconnect
  /// baseline so layout-only notifications or pre-decode packets never unlock
  /// input over a frozen frame.
  void onVideoFrameRendered({int? renderedFrameSeq}) {
    if (_disposed || _state != AdaptiveP2pUpgradeState.upgrading) return;
    if (!_postReconnectConnected) return;
    final currentSeq = renderedFrameSeq ?? getRenderedFrameSeq?.call();
    if (currentSeq != null && currentSeq <= _postReconnectBaselineFrameSeq) {
      return;
    }
    _guardTimer?.cancel();
    _guardTimer = null;
    _state = AdaptiveP2pUpgradeState.completed;
    _setInputGuarded(false);
  }

  /// Releases input guard immediately if an interactive dialog/error appears.
  void onDialogOrErrorShown() {
    if (_disposed || _state != AdaptiveP2pUpgradeState.upgrading) return;
    _guardTimer?.cancel();
    _guardTimer = null;
    _state = AdaptiveP2pUpgradeState.idle;
    _postReconnectConnected = false;
    _upgradedToDirect = false;
    _setInputGuarded(false);
  }

  void _onGuardTimeout() {
    _guardTimer = null;
    if (_disposed || _state != AdaptiveP2pUpgradeState.upgrading) return;
    // Zero frames arrived from the replacement round within the guard window:
    // never mark completed and silently unlock over a frozen stale frame.
    // Cancel the silent handoff and let the caller restore waiting/recovery UI.
    _state = AdaptiveP2pUpgradeState.idle;
    _postReconnectConnected = false;
    _upgradedToDirect = false;
    _setInputGuarded(false);
    onHandoffTimedOutWithoutFrame?.call();
  }

  void _setInputGuarded(bool guarded) {
    if (_inputGuarded == guarded) return;
    _inputGuarded = guarded;
    onInputGuardChanged(guarded);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _guardTimer?.cancel();
    _guardTimer = null;
    if (_inputGuarded) {
      _inputGuarded = false;
      onInputGuardChanged(false);
    }
    if (_observeAppLifecycle) {
      WidgetsBinding.instance.removeObserver(this);
    }
  }
}

/// Handles `FfiModel.waitForFirstImage` state transitions on mobile `RemotePage`.
///
/// Intentionally does NOT advance `ImageModel`'s decode epoch here: `handlePeerInfo`
/// can transition `waitForFirstImage` back to `true` while the current round's first
/// Android RGBA frame is already decoding in flight. Departing-round decode epoch
/// invalidation happens strictly at reconnect initiation boundaries instead.
void handleMobileWaitForFirstImageChanged({
  required bool waiting,
  required FirstFrameTimeoutRecoveryController? firstFrameRecovery,
  required AdaptiveP2pUpgradeCoordinator? adaptiveP2pUpgrade,
  required Stopwatch connectStopwatch,
  required VoidCallback onBeginConnectRound,
  required bool waitForImageDialogShow,
  required bool hasFrame,
}) {
  if (!waiting) {
    firstFrameRecovery?.onFirstFrameArrived();
    return;
  }
  adaptiveP2pUpgrade?.onReconnectStarted();
  if (firstFrameRecovery?.phase == FirstFrameRecoveryPhase.completed) {
    firstFrameRecovery?.resetForNewRound();
  }
  if (!connectStopwatch.isRunning) {
    connectStopwatch
      ..reset()
      ..start();
  }
  onBeginConnectRound();
  if (waitForImageDialogShow && !hasFrame) {
    firstFrameRecovery?.onWaitingForImageShown();
  }
}

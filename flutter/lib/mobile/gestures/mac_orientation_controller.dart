import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/common/kapi_resolution_matcher.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/models/model.dart';

/// Physical orientation reported by the native gravity / accelerometer sensor.
enum PhysicalDeviceOrientation {
  portrait,
  landscapeLeft,
  landscapeRight,
}

extension PhysicalDeviceOrientationX on PhysicalDeviceOrientation {
  bool get isLandscape => this != PhysicalDeviceOrientation.portrait;

  Orientation get uiOrientation =>
      isLandscape ? Orientation.landscape : Orientation.portrait;

  DeviceOrientation get deviceOrientation {
    switch (this) {
      case PhysicalDeviceOrientation.portrait:
        return DeviceOrientation.portraitUp;
      case PhysicalDeviceOrientation.landscapeLeft:
        return DeviceOrientation.landscapeLeft;
      case PhysicalDeviceOrientation.landscapeRight:
        return DeviceOrientation.landscapeRight;
    }
  }
}

PhysicalDeviceOrientation? parsePhysicalDeviceOrientation(String? raw) {
  switch (raw) {
    case 'portrait':
      return PhysicalDeviceOrientation.portrait;
    case 'landscapeLeft':
      return PhysicalDeviceOrientation.landscapeLeft;
    case 'landscapeRight':
      return PhysicalDeviceOrientation.landscapeRight;
    default:
      return null;
  }
}

typedef PreferredOrientationsApplier = Future<void> Function(
  List<DeviceOrientation> orientations,
);

/// Mobile remote rotation controller that respects OS rotation lock by default.
///
/// Key capabilities:
/// 1. `followSystem` (default): defers orientation to the OS (`const []`) and
///    never activates hardware gravity/accelerometer bypass sensors, so iOS
///    Portrait Orientation Lock and Android Auto-Rotate OFF are strictly obeyed.
/// 2. Non-trapping one-shot manual rotation: tapping the "旋转" button in
///    `followSystem` applies a temporary override (showing a subtle `临时横屏` /
///    `临时竖屏` badge) so users can rotate on demand even with OS rotation lock
///    enabled. Tapping "旋转" again (or tapping the temporary badge) actively
///    rotates back to the previous orientation and then hands control back to
///    the OS (`const []`) after a brief settle delay.
/// 3. Explicit `lockLandscape` / `lockPortrait` policies for users who prefer a
///    fixed screen orientation.
class MacOrientationController extends ChangeNotifier {
  static const MethodChannel _defaultChannel =
      MethodChannel('com.orbilume.lumedesk/device_orientation');
  static const Duration _defaultReleaseSettleDelay =
      Duration(milliseconds: 350);
  static MacOrientationController? _activeDefaultOwner;

  final MethodChannel _channel;
  final PreferredOrientationsApplier _applyPreferredOrientations;
  final bool _enableNativeSensor;
  final bool _usesDefaultChannel;
  final Duration _releaseSettleDelay;

  MacOrientationPolicy _policy;
  Orientation? _temporaryManualOverride;
  Orientation? _overrideOriginUi;
  Orientation? _pendingReleaseTarget;
  Timer? _releaseSettleTimer;
  List<DeviceOrientation>? _lastApplied;
  bool _started = false;
  bool _disposed = false;
  bool _superDisposed = false;
  int _opGen = 0;

  MacOrientationController({
    MacOrientationPolicy initialPolicy = MacOrientationPolicy.followSystem,
    MethodChannel? channel,
    PreferredOrientationsApplier? applyPreferredOrientations,
    bool? enableNativeSensor,
    Duration releaseSettleDelay = _defaultReleaseSettleDelay,
  })  : _policy = initialPolicy,
        _channel = channel ?? _defaultChannel,
        _usesDefaultChannel = channel == null,
        _applyPreferredOrientations =
            applyPreferredOrientations ?? SystemChrome.setPreferredOrientations,
        _enableNativeSensor =
            enableNativeSensor ?? (!kIsWeb && (Platform.isIOS || Platform.isAndroid)),
        _releaseSettleDelay = releaseSettleDelay;

  bool get _ownsChannel =>
      !_usesDefaultChannel || identical(_activeDefaultOwner, this);

  MacOrientationPolicy get policy => _policy;
  Orientation? get temporaryManualOverride => _temporaryManualOverride;
  bool get hasTemporaryOverride => _temporaryManualOverride != null;
  bool get isStarted => _started;

  String? get temporaryOverrideLabel {
    final override = _temporaryManualOverride;
    if (override == null) return null;
    return override == Orientation.landscape ? '临时横屏' : '临时竖屏';
  }

  String get policyLabel {
    switch (_policy) {
      case MacOrientationPolicy.followSystem:
        return '跟随系统';
      case MacOrientationPolicy.lockLandscape:
        return '锁定横屏';
      case MacOrientationPolicy.lockPortrait:
        return '锁定竖屏';
    }
  }

  /// Ensures any legacy native gravity sensor is stopped and enforces the
  /// initial preferred orientations.
  Future<void> start() async {
    if (_disposed || _started) return;
    _started = true;
    final gen = ++_opGen;
    _cancelReleaseSettleTimer();
    if (_usesDefaultChannel) {
      _activeDefaultOwner = this;
    }
    await _ensureNativeSensorStopped();
    if (_disposed || gen != _opGen || !_ownsChannel) return;
    await _applyCurrentEffectiveOrientations(force: true, expectedGen: gen);
  }

  /// Updates the user-selected rotation policy.
  Future<void> setPolicy(MacOrientationPolicy next) async {
    if (_disposed) return;
    final gen = ++_opGen;
    _cancelReleaseSettleTimer();
    final restoreUi =
        next == MacOrientationPolicy.followSystem && _temporaryManualOverride != null
            ? _overrideOriginUi
            : null;
    final changed = _policy != next || _temporaryManualOverride != null;
    _policy = next;
    _temporaryManualOverride = null;
    _overrideOriginUi = null;
    if (changed) {
      notifyListeners();
    }
    if (restoreUi != null) {
      await _releaseToSystemViaNudge(restoreUi, expectedGen: gen);
      return;
    }
    await _applyCurrentEffectiveOrientations(expectedGen: gen);
  }

  /// Clears any active one-shot manual override, rotates back to the pre-override
  /// orientation if known (so iOS/Android with OS rotation lock enabled do not
  /// remain stranded in landscape), and hands orientation control back to OS.
  Future<void> clearTemporaryOverride() async {
    if (_disposed || _temporaryManualOverride == null) return;
    final gen = ++_opGen;
    _cancelReleaseSettleTimer();
    final restoreUi = _overrideOriginUi;
    _temporaryManualOverride = null;
    _overrideOriginUi = null;
    notifyListeners();
    if (restoreUi != null) {
      await _releaseToSystemViaNudge(restoreUi, expectedGen: gen);
      return;
    }
    await _applyCurrentEffectiveOrientations(expectedGen: gen);
  }

  /// Handles tapping the quick "旋转" button on the portrait dock or landscape
  /// quick rail without trapping the user in a permanent lock.
  ///
  /// - In `followSystem`: toggles a one-shot temporary override against the
  ///   effective orientation; tapping again to return to the pre-override
  ///   orientation actively rotates back and releases control to the OS.
  /// - In `lockLandscape` / `lockPortrait`: flips between the two locked modes
  ///   and returns the newly active [MacOrientationPolicy] so the caller can
  ///   persist it if desired.
  Future<MacOrientationPolicy> triggerManualRotate(
    Orientation currentUiOrientation,
  ) async {
    if (_disposed) return _policy;
    if (_policy == MacOrientationPolicy.lockLandscape) {
      await setPolicy(MacOrientationPolicy.lockPortrait);
      return _policy;
    }
    if (_policy == MacOrientationPolicy.lockPortrait) {
      await setPolicy(MacOrientationPolicy.lockLandscape);
      return _policy;
    }

    final gen = ++_opGen;
    final pendingRelease = _pendingReleaseTarget;
    _cancelReleaseSettleTimer();
    final effectiveCurrent =
        _temporaryManualOverride ?? pendingRelease ?? currentUiOrientation;
    final target = effectiveCurrent == Orientation.portrait
        ? Orientation.landscape
        : Orientation.portrait;
    if (_temporaryManualOverride != null && _overrideOriginUi == target) {
      _temporaryManualOverride = null;
      _overrideOriginUi = null;
      notifyListeners();
      await _releaseToSystemViaNudge(target, expectedGen: gen);
      return _policy;
    }

    _temporaryManualOverride = target;
    _overrideOriginUi = pendingRelease ?? currentUiOrientation;
    notifyListeners();
    await _applyCurrentEffectiveOrientations(expectedGen: gen);
    return _policy;
  }

  /// Legacy no-op hook retained only for compatibility; physical gravity sensor
  /// events must never override OS rotation lock.
  @visibleForTesting
  Future<void> handlePhysicalOrientationChanged(
    PhysicalDeviceOrientation next,
  ) async {
    // Intentionally ignored so iOS Portrait Orientation Lock and Android
    // Auto-Rotate OFF are strictly respected.
  }

  /// Computes the target [DeviceOrientation] list for the current state.
  @visibleForTesting
  List<DeviceOrientation> computePreferredOrientations() {
    switch (_policy) {
      case MacOrientationPolicy.lockLandscape:
        return const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ];
      case MacOrientationPolicy.lockPortrait:
        return const [
          DeviceOrientation.portraitUp,
        ];
      case MacOrientationPolicy.followSystem:
        final override = _temporaryManualOverride;
        if (override == Orientation.landscape) {
          return const [
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ];
        }
        if (override == Orientation.portrait) {
          return const [
            DeviceOrientation.portraitUp,
          ];
        }
        return const [];
    }
  }

  List<DeviceOrientation> _orientationsForUi(Orientation ui) {
    return ui == Orientation.landscape
        ? const [
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ]
        : const [
            DeviceOrientation.portraitUp,
          ];
  }

  void _cancelReleaseSettleTimer() {
    _releaseSettleTimer?.cancel();
    _releaseSettleTimer = null;
    _pendingReleaseTarget = null;
  }

  Future<void> _releaseToSystemViaNudge(
    Orientation targetUi, {
    required int expectedGen,
  }) async {
    if (_disposed || expectedGen != _opGen || !_ownsChannel) return;
    _pendingReleaseTarget = targetUi;
    final nudge = _orientationsForUi(targetUi);
    _lastApplied = List<DeviceOrientation>.unmodifiable(nudge);
    try {
      await _applyPreferredOrientations(nudge);
    } catch (_) {
      // Ignore platform orientation failures in headless/test environments.
    }
    if (_disposed || expectedGen != _opGen || !_ownsChannel) {
      if (expectedGen == _opGen && _pendingReleaseTarget == targetUi) {
        _pendingReleaseTarget = null;
      }
      return;
    }
    if (_releaseSettleDelay <= Duration.zero) {
      _pendingReleaseTarget = null;
      await _applyCurrentEffectiveOrientations(expectedGen: expectedGen);
      return;
    }
    _releaseSettleTimer = Timer(_releaseSettleDelay, () {
      _releaseSettleTimer = null;
      _pendingReleaseTarget = null;
      if (_disposed || expectedGen != _opGen || !_ownsChannel) return;
      unawaited(_applyCurrentEffectiveOrientations(expectedGen: expectedGen));
    });
  }

  Future<void> _ensureNativeSensorStopped() async {
    if (!_started || !_enableNativeSensor || _disposed || !_ownsChannel) return;
    _channel.setMethodCallHandler(null);
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {
      // Gracefully ignore when channel is unavailable (desktop/tests/simulators).
    }
  }

  Future<void> _applyCurrentEffectiveOrientations({
    bool force = false,
    int? expectedGen,
  }) async {
    if (_disposed || !_ownsChannel) return;
    if (expectedGen != null && expectedGen != _opGen) return;
    final desired = computePreferredOrientations();
    if (!force && listEquals(_lastApplied, desired)) {
      return;
    }
    _lastApplied = List<DeviceOrientation>.unmodifiable(desired);
    try {
      await _applyPreferredOrientations(desired);
    } catch (_) {
      // Ignore platform orientation failures in headless/test environments.
    }
  }

  /// Stops orientation overrides and optionally restores unrestricted system
  /// orientations when the owning remote session closes.
  Future<void> stopAndDispose({bool restoreSystemOrientations = true}) async {
    if (_disposed) return;
    _disposed = true;
    _opGen++;
    final restoreOrigin =
        _temporaryManualOverride != null ? _overrideOriginUi : null;
    _cancelReleaseSettleTimer();
    final hadOwnership = _ownsChannel;
    if (_usesDefaultChannel && hadOwnership) {
      _activeDefaultOwner = null;
    }
    await _stopInternal(
      restoreSystemOrientations: restoreSystemOrientations && hadOwnership,
      restoreOriginUi: restoreOrigin,
      hadOwnership: hadOwnership,
    );
    _disposeSuperOnce();
  }

  Future<void> _stopInternal({
    required bool restoreSystemOrientations,
    Orientation? restoreOriginUi,
    required bool hadOwnership,
  }) async {
    final wasStarted = _started;
    _started = false;
    if (_enableNativeSensor && wasStarted && hadOwnership) {
      _channel.setMethodCallHandler(null);
      try {
        await _channel.invokeMethod<void>('stop');
      } catch (_) {}
    }
    if (restoreSystemOrientations &&
        (!_usesDefaultChannel || _activeDefaultOwner == null)) {
      if (restoreOriginUi != null) {
        try {
          await _applyPreferredOrientations(_orientationsForUi(restoreOriginUi));
        } catch (_) {}
      }
      if (!_usesDefaultChannel || _activeDefaultOwner == null) {
        try {
          await _applyPreferredOrientations(const []);
        } catch (_) {}
      }
    }
  }

  void _disposeSuperOnce() {
    if (_superDisposed) return;
    _superDisposed = true;
    super.dispose();
  }

  @override
  void dispose() {
    if (!_disposed) {
      _disposed = true;
      _opGen++;
      _cancelReleaseSettleTimer();
      final hadOwnership = _ownsChannel;
      if (_usesDefaultChannel && hadOwnership) {
        _activeDefaultOwner = null;
      }
      unawaited(_stopInternal(
        restoreSystemOrientations: false,
        hadOwnership: hadOwnership,
      ));
    }
    _disposeSuperOnce();
  }
}

/// Bridges mobile remote audio mute state to iOS `AVAudioSession` so remote
/// sound plays even when the hardware silent switch is muted, while restoring
/// `.ambient` once muted or disconnected.
class MobileAudioSessionBridge {
  static const MethodChannel _channel =
      MethodChannel('com.orbilume.lumedesk/audio_session');

  static bool? _desiredActive;
  static int _callSeq = 0;

  static Future<void> setRemoteAudioActive(bool active) async {
    if (kIsWeb || !Platform.isIOS) return;
    if (_desiredActive == active) return;
    _desiredActive = active;
    final seq = ++_callSeq;
    try {
      final ok = await _channel.invokeMethod<bool>('setRemoteAudioActive', {
        'active': active,
      });
      if (seq != _callSeq) return;
      if (ok != true) {
        _desiredActive = null;
      }
    } catch (_) {
      if (seq == _callSeq) {
        _desiredActive = null;
      }
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _desiredActive = null;
    _callSeq = 0;
  }
}

/// Computes an optional auto-fit target resolution for a mobile client viewing a
/// desktop host. Only triggers in landscape orientation (phones in portrait have
/// ~9:19.5 aspect ratios that should not shrink a desktop monitor) and allows a
/// wider mobile aspect tolerance (22%) when matching standard 16:9/16:10 displays.
Resolution? computeMobileAutoFitResolution({
  required Size logicalScreenSize,
  required double devicePixelRatio,
  required List<Resolution> candidates,
  required bool peerIsMacOS,
  required bool isVirtualDisplay,
  required double hostScale,
}) {
  if (logicalScreenSize.width <= logicalScreenSize.height ||
      logicalScreenSize.width <= 0 ||
      logicalScreenSize.height <= 0) {
    return null;
  }
  final dpr = devicePixelRatio > 0 ? devicePixelRatio : 1.0;
  final metrics = KapiLocalDisplayMetrics(
    physicalWidth: (logicalScreenSize.width * dpr).round(),
    physicalHeight: (logicalScreenSize.height * dpr).round(),
    devicePixelRatio: dpr,
  );
  return KapiResolutionMatcher.pickBestFit(
    local: metrics,
    candidates: candidates,
    isVirtualDisplay: isVirtualDisplay,
    peerIsMacOS: peerIsMacOS,
    hostScale: hostScale,
    maxAspectError: 0.22,
  );
}

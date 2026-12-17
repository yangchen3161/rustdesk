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

/// UU-aligned mobile rotation controller.
///
/// Key capabilities:
/// 1. `autoGravity`: tracks the native accelerometer/orientation sensor so the
///    remote session smoothly rotates into landscape even when iOS/Android OS
///    Portrait Orientation Lock is turned on.
/// 2. Non-trapping one-shot manual rotation: tapping the "旋转" button in
///    `autoGravity` applies a temporary override (showing a subtle `临时横屏` /
///    `临时竖屏` badge) that automatically releases as soon as the user
///    physically rotates the device into a different orientation, or when the
///    user taps "旋转" again.
/// 3. Explicit `lockLandscape` / `lockPortrait` policies for users who prefer a
///    fixed screen orientation.
class MacOrientationController extends ChangeNotifier {
  static const MethodChannel _defaultChannel =
      MethodChannel('com.orbilume.lumedesk/device_orientation');
  static MacOrientationController? _activeDefaultOwner;

  final MethodChannel _channel;
  final PreferredOrientationsApplier _applyPreferredOrientations;
  final bool _enableNativeSensor;
  final bool _usesDefaultChannel;

  MacOrientationPolicy _policy;
  PhysicalDeviceOrientation? _physicalOrientation;
  Orientation? _temporaryManualOverride;
  PhysicalDeviceOrientation? _overrideOriginPhysical;
  List<DeviceOrientation>? _lastApplied;
  bool _started = false;
  bool _disposed = false;
  bool _superDisposed = false;
  int _opGen = 0;

  MacOrientationController({
    MacOrientationPolicy initialPolicy = MacOrientationPolicy.autoGravity,
    MethodChannel? channel,
    PreferredOrientationsApplier? applyPreferredOrientations,
    bool? enableNativeSensor,
  })  : _policy = initialPolicy,
        _channel = channel ?? _defaultChannel,
        _usesDefaultChannel = channel == null,
        _applyPreferredOrientations =
            applyPreferredOrientations ?? SystemChrome.setPreferredOrientations,
        _enableNativeSensor =
            enableNativeSensor ?? (!kIsWeb && (Platform.isIOS || Platform.isAndroid));

  bool get _ownsChannel =>
      !_usesDefaultChannel || identical(_activeDefaultOwner, this);

  MacOrientationPolicy get policy => _policy;
  PhysicalDeviceOrientation? get physicalOrientation => _physicalOrientation;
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
      case MacOrientationPolicy.autoGravity:
        return '自动重力';
      case MacOrientationPolicy.lockLandscape:
        return '锁定横屏';
      case MacOrientationPolicy.lockPortrait:
        return '锁定竖屏';
    }
  }

  /// Starts native sensor listening (when in `autoGravity`) and enforces the
  /// initial preferred orientations.
  Future<void> start() async {
    if (_disposed || _started) return;
    _started = true;
    final gen = ++_opGen;
    if (_usesDefaultChannel) {
      _activeDefaultOwner = this;
    }
    if (_enableNativeSensor) {
      _channel.setMethodCallHandler(_handleNativeCall);
    }
    await _syncNativeSensorState(gen);
    if (_disposed || gen != _opGen || !_ownsChannel) return;
    await _applyCurrentEffectiveOrientations(force: true, expectedGen: gen);
  }

  /// Updates the user-selected rotation policy.
  Future<void> setPolicy(MacOrientationPolicy next) async {
    if (_disposed) return;
    final gen = ++_opGen;
    final changed = _policy != next || _temporaryManualOverride != null;
    _policy = next;
    _temporaryManualOverride = null;
    _overrideOriginPhysical = null;
    if (next != MacOrientationPolicy.autoGravity) {
      _physicalOrientation = null;
    }
    if (changed) {
      notifyListeners();
    }
    await _syncNativeSensorState(gen);
    if (_disposed || gen != _opGen || !_ownsChannel) return;
    await _applyCurrentEffectiveOrientations(expectedGen: gen);
  }

  /// Clears any active one-shot manual override and returns immediately to
  /// following physical gravity.
  Future<void> clearTemporaryOverride() async {
    if (_disposed || _temporaryManualOverride == null) return;
    final gen = ++_opGen;
    _temporaryManualOverride = null;
    _overrideOriginPhysical = null;
    notifyListeners();
    await _applyCurrentEffectiveOrientations(expectedGen: gen);
  }

  /// Handles tapping the quick "旋转" button on the portrait dock or landscape
  /// quick rail without trapping the user in a permanent lock.
  ///
  /// - In `autoGravity`: toggles a one-shot temporary override against
  ///   [currentUiOrientation]; tapping again when returning toward the device's
  ///   confirmed physical orientation releases the override completely. When
  ///   the device is flat (`_physicalOrientation == null`), enforces [target]
  ///   actively so the screen actually rotates back instead of staying stuck.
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
    // autoGravity: one-shot temporary manual override.
    final target = currentUiOrientation == Orientation.portrait
        ? Orientation.landscape
        : Orientation.portrait;
    final physicalUi = _physicalOrientation?.uiOrientation;
    if (_temporaryManualOverride != null &&
        physicalUi != null &&
        physicalUi == target) {
      _temporaryManualOverride = null;
      _overrideOriginPhysical = null;
    } else {
      _temporaryManualOverride = target;
      _overrideOriginPhysical = _physicalOrientation;
    }
    notifyListeners();
    await _applyCurrentEffectiveOrientations(expectedGen: gen);
    return _policy;
  }

  /// Processes a confirmed physical orientation event from the native sensor
  /// (also exposed for direct unit testing).
  @visibleForTesting
  Future<void> handlePhysicalOrientationChanged(
    PhysicalDeviceOrientation next,
  ) async {
    if (_disposed) return;
    final previousPhysical = _physicalOrientation;
    _physicalOrientation = next;

    if (_policy != MacOrientationPolicy.autoGravity) {
      if (previousPhysical != next) {
        notifyListeners();
      }
      return;
    }

    var stateChanged = previousPhysical != next;
    if (_temporaryManualOverride != null) {
      // Auto-release the temporary manual override as soon as the physical
      // device meaningfully rotates away from the origin orientation (or aligns
      // with the overridden axis after rotating physically).
      final origin = _overrideOriginPhysical;
      final movedAwayFromOrigin = origin != null && next != origin;
      final alignedWithoutOrigin =
          origin == null && next.uiOrientation == _temporaryManualOverride;
      if (movedAwayFromOrigin || alignedWithoutOrigin) {
        _temporaryManualOverride = null;
        _overrideOriginPhysical = null;
        stateChanged = true;
      }
    }

    if (stateChanged) {
      notifyListeners();
    }
    await _applyCurrentEffectiveOrientations();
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
      case MacOrientationPolicy.autoGravity:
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
        final physical = _physicalOrientation;
        if (physical == null) {
          return const [];
        }
        return [physical.deviceOrientation];
    }
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (_disposed) return null;
    if (call.method == 'onOrientationChanged') {
      final args = call.arguments;
      final raw = args is Map ? args['orientation']?.toString() : null;
      final parsed = parsePhysicalDeviceOrientation(raw);
      if (parsed != null) {
        await handlePhysicalOrientationChanged(parsed);
      }
    }
    return null;
  }

  Future<void> _syncNativeSensorState(int expectedGen) async {
    if (!_started || !_enableNativeSensor || _disposed || !_ownsChannel) return;
    try {
      if (_policy == MacOrientationPolicy.autoGravity) {
        await _channel.invokeMethod<bool>('start');
        if (_disposed || expectedGen != _opGen || !_ownsChannel) return;
        final raw = await _channel.invokeMethod<String>('getLastOrientation');
        if (_disposed || expectedGen != _opGen || !_ownsChannel) return;
        final parsed = parsePhysicalDeviceOrientation(raw);
        if (parsed != null) {
          _physicalOrientation = parsed;
        }
      } else {
        await _channel.invokeMethod<void>('stop');
      }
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

  /// Stops native sensor updates and optionally restores unrestricted system
  /// orientations when the owning remote session closes.
  Future<void> stopAndDispose({bool restoreSystemOrientations = true}) async {
    if (_disposed) return;
    _disposed = true;
    _opGen++;
    final hadOwnership = _ownsChannel;
    if (_usesDefaultChannel && hadOwnership) {
      _activeDefaultOwner = null;
    }
    await _stopInternal(
      restoreSystemOrientations: restoreSystemOrientations && hadOwnership,
      hadOwnership: hadOwnership,
    );
    _disposeSuperOnce();
  }

  Future<void> _stopInternal({
    required bool restoreSystemOrientations,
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
      try {
        await _applyPreferredOrientations(const []);
      } catch (_) {}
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

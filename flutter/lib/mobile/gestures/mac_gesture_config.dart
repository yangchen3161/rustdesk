import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';

enum RemoteDesktopPlatform {
  macos,
  windows,
  linux,
}

/// Resolves a RustDesk peer platform string into a desktop platform category.
RemoteDesktopPlatform resolveDesktopPlatform(String peerPlatform) {
  if (peerPlatform == kPeerPlatformWindows) {
    return RemoteDesktopPlatform.windows;
  }
  if (peerPlatform == kPeerPlatformLinux) {
    return RemoteDesktopPlatform.linux;
  }
  return RemoteDesktopPlatform.macos;
}

/// Returns whether [peerPlatform] is a supported desktop target (macOS/Win/Linux).
bool isDesktopPeerPlatform(String peerPlatform) {
  return peerPlatform == kPeerPlatformMacOS ||
      peerPlatform == kPeerPlatformWindows ||
      peerPlatform == kPeerPlatformLinux;
}

/// Converts screen-pixel scroll deltas into the server's expected `trackpad`
/// scroll unit per desktop OS (see `src/server/input_service.rs`):
/// - macOS: 1 unit = 1 pixel (smooth trackpad scrolling).
/// - Windows: passed directly to `MOUSEEVENTF_WHEEL` (120 = 1 notch ≈ 38px).
/// - Linux: 1 unit = 1 wheel notch (accumulate ~22px per notch).
double scrollScaleForPlatform(String peerPlatform) {
  switch (resolveDesktopPlatform(peerPlatform)) {
    case RemoteDesktopPlatform.macos:
      return 1.0;
    case RemoteDesktopPlatform.windows:
      return 3.2;
    case RemoteDesktopPlatform.linux:
      return 1.0 / 22.0;
  }
}

enum MacGesturePreset {
  /// Direct touch mode (tap = click at touch point). Single-finger / two-finger
  /// pan vs scroll division is configured via [DirectTouchScrollLayout].
  directTouchScroll,

  /// Single-finger drag = accelerated cursor move (with cursor-edge auto-pan),
  /// two-finger drag = smooth inertial scroll, two-finger pinch = pure zoom.
  enhancedTrackpad,
}

/// Division of single-finger drag vs two-finger parallel drag in direct touch mode.
/// Two-finger pinch is always dedicated to pure in-place zoom in both modes.
enum DirectTouchScrollLayout {
  /// Single-finger drag = pan canvas (locked when unzoomed);
  /// two-finger parallel drag = bidirectional inertial remote scroll.
  singleFingerPanTwoFingerScroll,

  /// Single-finger drag = bidirectional inertial remote scroll;
  /// two-finger parallel drag = pure canvas pan (locked when unzoomed, never zooms).
  singleFingerScrollTwoFingerPan,
}

enum TwoFingerIntent {
  undecided,
  pinch,
  parallelDrag,
}

/// Strict vector-angle two-finger intent classifier shared by all modes.
///
/// Prevents two common real-device false pinches during parallel scrolling or panning:
/// 1. Single-finger head start (one finger starts moving 15-20ms before the other).
/// 2. Natural slight finger spread/convergence while dragging two fingers together.
TwoFingerIntent classifyTwoFingerIntent({
  required Offset d1,
  required Offset d2,
  required double initialSpan,
  required double currentSpan,
  required double totalFocalDist,
}) {
  final len1 = d1.distance;
  final len2 = d2.distance;
  final minLen = math.min(len1, len2);
  final spanDiff = (currentSpan - initialSpan).abs();
  final spanRatio =
      initialSpan > 1.0 ? ((currentSpan / initialSpan) - 1.0).abs() : 0.0;

  // Guard against one-finger head start: wait for the second finger unless
  // this is an unmistakable anchored-finger wide pinch or large drag.
  if (minLen < 6.0) {
    final slowerFingerSameDirection = minLen >= 2.0 &&
        ((d1.dx * d2.dx + d1.dy * d2.dy) / (len1 * len2)) > 0.30;
    if (!slowerFingerSameDirection &&
        spanDiff >= 32.0 &&
        spanRatio >= 0.24 &&
        spanDiff >= totalFocalDist * 1.45) {
      return TwoFingerIntent.pinch;
    }
    if (totalFocalDist >= 22.0 && spanDiff < totalFocalDist * 0.60) {
      return TwoFingerIntent.parallelDrag;
    }
    return TwoFingerIntent.undecided;
  }

  final cosTheta = (d1.dx * d2.dx + d1.dy * d2.dy) / (len1 * len2);

  // Strongly parallel same-direction drag (angle <= 60 deg): lock to scroll/pan
  // even when fingers naturally drift apart slightly while dragging.
  if (cosTheta >= 0.50 &&
      totalFocalDist >= 14.0 &&
      spanDiff < totalFocalDist * 0.65) {
    return TwoFingerIntent.parallelDrag;
  }

  // Same-direction differential-speed drag (angle <= ~45 deg): prevents false
  // pinch on horizontal two-finger swipes when one finger leads faster.
  if (cosTheta >= 0.70 &&
      totalFocalDist >= 16.0 &&
      spanDiff <= totalFocalDist * 1.35) {
    return TwoFingerIntent.parallelDrag;
  }

  // Clear opposing/divergent two-finger pinch (angle >= ~75 deg).
  if (minLen >= 8.0 &&
      cosTheta <= 0.25 &&
      spanDiff >= 18.0 &&
      spanRatio >= 0.12) {
    return TwoFingerIntent.pinch;
  }

  // Fallback for large sustained gestures in the intermediate angle zone.
  if (totalFocalDist >= 24.0 &&
      cosTheta >= 0.35 &&
      spanDiff < totalFocalDist * 0.75) {
    return TwoFingerIntent.parallelDrag;
  }
  if (cosTheta <= 0.30 &&
      spanDiff >= 24.0 &&
      spanRatio >= 0.16 &&
      spanDiff >= totalFocalDist * 1.15) {
    return TwoFingerIntent.pinch;
  }

  return TwoFingerIntent.undecided;
}

enum MacCursorVisibilityMode {
  /// Hide PC mouse arrow in direct-touch mode; fade in an iPadOS-style dot
  /// reticle only when precision-tuning, using capsule trackpad, or in trackpad preset.
  smartAuto,

  /// Never draw a persistent cursor; only show touch ripples and hold rings.
  alwaysHidden,

  /// Always render the classic remote macOS arrow cursor.
  alwaysVisible,
}

/// Mobile remote screen rotation policy.
enum MacOrientationPolicy {
  /// Follow OS orientation and strictly respect iOS/Android system rotation lock.
  followSystem,

  /// Always hold landscape (supports both left/right landscape sides).
  lockLandscape,

  /// Always hold portrait.
  lockPortrait,
}

/// Configurable mobile background keepalive timeout tier.
enum MobileKeepaliveMode {
  seconds30,
  minutes3,
  continuous,
}

extension MobileKeepaliveModeDuration on MobileKeepaliveMode {
  Duration get duration {
    switch (this) {
      case MobileKeepaliveMode.seconds30:
        return const Duration(seconds: 30);
      case MobileKeepaliveMode.minutes3:
        return const Duration(minutes: 3);
      case MobileKeepaliveMode.continuous:
        return const Duration(minutes: 30);
    }
  }

  String get label {
    switch (this) {
      case MobileKeepaliveMode.seconds30:
        return '30 秒';
      case MobileKeepaliveMode.minutes3:
        return '3 分钟';
      case MobileKeepaliveMode.continuous:
        return '持续保活';
    }
  }
}

class MacGestureConfig {
  final bool? enabledOverride;
  final MacGesturePreset preset;
  final DirectTouchScrollLayout directTouchLayout;
  final MacCursorVisibilityMode cursorVisibility;
  final bool precisionAutoClickOnRelease;
  final bool naturalScroll;
  final double scrollSensitivity;
  final double trackpadSensitivity;
  final double precisionCursorFactor;
  final bool backGestureToMacBack;
  final bool useCmdBracketForNav;
  final bool showFloatingCapsule;
  final bool enableThreeFingerHorizontal;
  final bool enableThreeFingerSwipeUp;
  // Disabled by default on Android to avoid colliding with OEM 3-finger screenshot gestures.
  final bool enableThreeFingerSwipeDown;
  // Optional floating Left/Right virtual mouse buttons (default off).
  final bool showVirtualMouseButtons;
  // Optional two-stage HD hold magnifier in direct-touch mode (default off so
  // long-press + drag immediately holds left mouse button to drag windows).
  final bool enableDirectTouchMagnifier;
  // Optional auto-copy (⌘C) right after magnifier drag-select releases on macOS peers (default off).
  final bool autoCopyOnMagnifierSelectMacOs;
  // UU-aligned mobile experience settings.
  final MacOrientationPolicy orientationPolicy;
  final bool hapticsEnabled;
  final bool showPerfCapsule;
  final bool showFloatingMacros;
  final bool swapCtrlCmd;
  final bool autoFitRemoteResolution;
  final bool landscapeHandleOnLeft;
  final double landscapeHandleVerticalRatio;
  final MobileKeepaliveMode keepaliveMode;
  final bool gestureGuideSeen;
  final bool pureHoverOnMagnifierRelease;
  final bool simultaneousPinchPan;

  const MacGestureConfig({
    this.enabledOverride,
    this.preset = MacGesturePreset.directTouchScroll,
    this.directTouchLayout =
        DirectTouchScrollLayout.singleFingerPanTwoFingerScroll,
    this.cursorVisibility = MacCursorVisibilityMode.smartAuto,
    this.precisionAutoClickOnRelease = false,
    this.naturalScroll = true,
    this.scrollSensitivity = 1.0,
    this.trackpadSensitivity = 1.2,
    this.precisionCursorFactor = 0.35,
    this.backGestureToMacBack = true,
    this.useCmdBracketForNav = true,
    this.showFloatingCapsule = true,
    this.enableThreeFingerHorizontal = true,
    this.enableThreeFingerSwipeUp = true,
    this.enableThreeFingerSwipeDown = false,
    this.showVirtualMouseButtons = false,
    this.enableDirectTouchMagnifier = false,
    this.autoCopyOnMagnifierSelectMacOs = false,
    this.orientationPolicy = MacOrientationPolicy.followSystem,
    this.hapticsEnabled = true,
    this.showPerfCapsule = true,
    this.showFloatingMacros = false,
    this.swapCtrlCmd = false,
    this.autoFitRemoteResolution = false,
    this.landscapeHandleOnLeft = false,
    this.landscapeHandleVerticalRatio = 0.5,
    this.keepaliveMode = MobileKeepaliveMode.seconds30,
    this.gestureGuideSeen = false,
    this.pureHoverOnMagnifierRelease = false,
    this.simultaneousPinchPan = false,
  });

  /// Human-readable summary of the active control mode for Settings/Drawer UI.
  String get modeSummaryLabel {
    if (preset == MacGesturePreset.enhancedTrackpad) {
      return '增强妙控板';
    }
    return directTouchLayout ==
            DirectTouchScrollLayout.singleFingerPanTwoFingerScroll
        ? '直觉触屏（单指移屏 · 双指滚动）'
        : '直觉触屏（单指滚动 · 双指移屏）';
  }

  /// Resolves whether enhanced gestures & unified mobile UI are active for a
  /// remote peer platform. Activates automatically for all desktop peers
  /// (macOS, Windows, Linux) unless explicitly overridden.
  bool isEffectiveForPeer(String peerPlatform) {
    if (enabledOverride != null) {
      return enabledOverride!;
    }
    return isDesktopPeerPlatform(peerPlatform);
  }

  /// Whether the legacy PC mouse arrow [CursorPaint] should be hidden.
  bool get shouldHideLegacyArrow =>
      cursorVisibility != MacCursorVisibilityMode.alwaysVisible;

  /// Whether the two-stage HD hold magnifier is active for the current config.
  bool get isDirectTouchMagnifierActive =>
      preset == MacGesturePreset.directTouchScroll &&
      enableDirectTouchMagnifier;

  MacGestureConfig copyWith({
    bool? enabledOverride,
    bool clearEnabledOverride = false,
    MacGesturePreset? preset,
    DirectTouchScrollLayout? directTouchLayout,
    MacCursorVisibilityMode? cursorVisibility,
    bool? precisionAutoClickOnRelease,
    bool? naturalScroll,
    double? scrollSensitivity,
    double? trackpadSensitivity,
    double? precisionCursorFactor,
    bool? backGestureToMacBack,
    bool? useCmdBracketForNav,
    bool? showFloatingCapsule,
    bool? enableThreeFingerHorizontal,
    bool? enableThreeFingerSwipeUp,
    bool? enableThreeFingerSwipeDown,
    bool? showVirtualMouseButtons,
    bool? enableDirectTouchMagnifier,
    bool? autoCopyOnMagnifierSelectMacOs,
    MacOrientationPolicy? orientationPolicy,
    bool? hapticsEnabled,
    bool? showPerfCapsule,
    bool? showFloatingMacros,
    bool? swapCtrlCmd,
    bool? autoFitRemoteResolution,
    bool? landscapeHandleOnLeft,
    double? landscapeHandleVerticalRatio,
    MobileKeepaliveMode? keepaliveMode,
    bool? gestureGuideSeen,
    bool? pureHoverOnMagnifierRelease,
    bool? simultaneousPinchPan,
  }) {
    return MacGestureConfig(
      enabledOverride: clearEnabledOverride
          ? null
          : (enabledOverride ?? this.enabledOverride),
      preset: preset ?? this.preset,
      directTouchLayout: directTouchLayout ?? this.directTouchLayout,
      cursorVisibility: cursorVisibility ?? this.cursorVisibility,
      precisionAutoClickOnRelease:
          precisionAutoClickOnRelease ?? this.precisionAutoClickOnRelease,
      naturalScroll: naturalScroll ?? this.naturalScroll,
      scrollSensitivity:
          _toDouble(scrollSensitivity, this.scrollSensitivity, 0.4, 3.0),
      trackpadSensitivity:
          _toDouble(trackpadSensitivity, this.trackpadSensitivity, 0.4, 3.0),
      precisionCursorFactor: _toDouble(
          precisionCursorFactor, this.precisionCursorFactor, 0.15, 0.8),
      backGestureToMacBack: backGestureToMacBack ?? this.backGestureToMacBack,
      useCmdBracketForNav: useCmdBracketForNav ?? this.useCmdBracketForNav,
      showFloatingCapsule: showFloatingCapsule ?? this.showFloatingCapsule,
      enableThreeFingerHorizontal:
          enableThreeFingerHorizontal ?? this.enableThreeFingerHorizontal,
      enableThreeFingerSwipeUp:
          enableThreeFingerSwipeUp ?? this.enableThreeFingerSwipeUp,
      enableThreeFingerSwipeDown:
          enableThreeFingerSwipeDown ?? this.enableThreeFingerSwipeDown,
      showVirtualMouseButtons:
          showVirtualMouseButtons ?? this.showVirtualMouseButtons,
      enableDirectTouchMagnifier:
          enableDirectTouchMagnifier ?? this.enableDirectTouchMagnifier,
      autoCopyOnMagnifierSelectMacOs:
          autoCopyOnMagnifierSelectMacOs ?? this.autoCopyOnMagnifierSelectMacOs,
      orientationPolicy: orientationPolicy ?? this.orientationPolicy,
      hapticsEnabled: hapticsEnabled ?? this.hapticsEnabled,
      showPerfCapsule: showPerfCapsule ?? this.showPerfCapsule,
      showFloatingMacros: showFloatingMacros ?? this.showFloatingMacros,
      swapCtrlCmd: swapCtrlCmd ?? this.swapCtrlCmd,
      autoFitRemoteResolution:
          autoFitRemoteResolution ?? this.autoFitRemoteResolution,
      landscapeHandleOnLeft:
          landscapeHandleOnLeft ?? this.landscapeHandleOnLeft,
      landscapeHandleVerticalRatio: _toDouble(
        landscapeHandleVerticalRatio,
        this.landscapeHandleVerticalRatio,
        0.15,
        0.85,
      ),
      keepaliveMode: keepaliveMode ?? this.keepaliveMode,
      gestureGuideSeen: gestureGuideSeen ?? this.gestureGuideSeen,
      pureHoverOnMagnifierRelease:
          pureHoverOnMagnifierRelease ?? this.pureHoverOnMagnifierRelease,
      simultaneousPinchPan: simultaneousPinchPan ?? this.simultaneousPinchPan,
    );
  }

  Map<String, dynamic> toJson() => {
        if (enabledOverride != null) 'enabledOverride': enabledOverride,
        'preset': preset.name,
        'directTouchLayout': directTouchLayout.name,
        'cursorVisibility': cursorVisibility.name,
        'precisionAutoClickOnRelease': precisionAutoClickOnRelease,
        'naturalScroll': naturalScroll,
        'scrollSensitivity': scrollSensitivity,
        'trackpadSensitivity': trackpadSensitivity,
        'precisionCursorFactor': precisionCursorFactor,
        'backGestureToMacBack': backGestureToMacBack,
        'useCmdBracketForNav': useCmdBracketForNav,
        'showFloatingCapsule': showFloatingCapsule,
        'enableThreeFingerHorizontal': enableThreeFingerHorizontal,
        'enableThreeFingerSwipeUp': enableThreeFingerSwipeUp,
        'enableThreeFingerSwipeDown': enableThreeFingerSwipeDown,
        'showVirtualMouseButtons': showVirtualMouseButtons,
        'enableDirectTouchMagnifier': enableDirectTouchMagnifier,
        'autoCopyOnMagnifierSelectMacOs': autoCopyOnMagnifierSelectMacOs,
        'orientationPolicy': orientationPolicy.name,
        'hapticsEnabled': hapticsEnabled,
        'showPerfCapsule': showPerfCapsule,
        'showFloatingMacros': showFloatingMacros,
        'swapCtrlCmd': swapCtrlCmd,
        'autoFitRemoteResolution': autoFitRemoteResolution,
        'landscapeHandleOnLeft': landscapeHandleOnLeft,
        'landscapeHandleVerticalRatio': landscapeHandleVerticalRatio,
        'keepaliveMode': keepaliveMode.name,
        'gestureGuideSeen': gestureGuideSeen,
        'pureHoverOnMagnifierRelease': pureHoverOnMagnifierRelease,
        'simultaneousPinchPan': simultaneousPinchPan,
      };

  static MacGestureConfig fromJson(Map<String, dynamic> json) {
    final presetName = json['preset'];
    final preset = MacGesturePreset.values.firstWhere(
      (e) => e.name == presetName,
      orElse: () => MacGesturePreset.directTouchScroll,
    );
    final layoutName = json['directTouchLayout'];
    final directTouchLayout = DirectTouchScrollLayout.values.firstWhere(
      (e) => e.name == layoutName,
      orElse: () => DirectTouchScrollLayout.singleFingerPanTwoFingerScroll,
    );
    final visName = json['cursorVisibility'];
    final cursorVisibility = MacCursorVisibilityMode.values.firstWhere(
      (e) => e.name == visName,
      orElse: () => MacCursorVisibilityMode.smartAuto,
    );
    final policyName = json['orientationPolicy'];
    // Legacy `autoGravity` configs automatically migrate to `followSystem` so
    // existing users respect the OS rotation lock immediately.
    final orientationPolicy = MacOrientationPolicy.values.firstWhere(
      (e) => e.name == policyName,
      orElse: () => MacOrientationPolicy.followSystem,
    );
    final keepaliveName = json['keepaliveMode'];
    final keepaliveMode = MobileKeepaliveMode.values.firstWhere(
      (e) => e.name == keepaliveName,
      orElse: () => MobileKeepaliveMode.seconds30,
    );
    return MacGestureConfig(
      enabledOverride: json['enabledOverride'] is bool
          ? json['enabledOverride'] as bool
          : null,
      preset: preset,
      directTouchLayout: directTouchLayout,
      cursorVisibility: cursorVisibility,
      precisionAutoClickOnRelease: json['precisionAutoClickOnRelease'] is bool
          ? json['precisionAutoClickOnRelease'] as bool
          : false,
      naturalScroll: json['naturalScroll'] is bool
          ? json['naturalScroll'] as bool
          : true,
      scrollSensitivity: _toDouble(json['scrollSensitivity'], 1.0, 0.4, 3.0),
      trackpadSensitivity:
          _toDouble(json['trackpadSensitivity'], 1.2, 0.4, 3.0),
      precisionCursorFactor:
          _toDouble(json['precisionCursorFactor'], 0.35, 0.15, 0.8),
      backGestureToMacBack: json['backGestureToMacBack'] is bool
          ? json['backGestureToMacBack'] as bool
          : true,
      useCmdBracketForNav: json['useCmdBracketForNav'] is bool
          ? json['useCmdBracketForNav'] as bool
          : true,
      showFloatingCapsule: json['showFloatingCapsule'] is bool
          ? json['showFloatingCapsule'] as bool
          : true,
      enableThreeFingerHorizontal: json['enableThreeFingerHorizontal'] is bool
          ? json['enableThreeFingerHorizontal'] as bool
          : true,
      enableThreeFingerSwipeUp: json['enableThreeFingerSwipeUp'] is bool
          ? json['enableThreeFingerSwipeUp'] as bool
          : true,
      enableThreeFingerSwipeDown: json['enableThreeFingerSwipeDown'] is bool
          ? json['enableThreeFingerSwipeDown'] as bool
          : false,
      showVirtualMouseButtons: json['showVirtualMouseButtons'] is bool
          ? json['showVirtualMouseButtons'] as bool
          : false,
      enableDirectTouchMagnifier: json['enableDirectTouchMagnifier'] is bool
          ? json['enableDirectTouchMagnifier'] as bool
          : false,
      autoCopyOnMagnifierSelectMacOs:
          json['autoCopyOnMagnifierSelectMacOs'] is bool
              ? json['autoCopyOnMagnifierSelectMacOs'] as bool
              : false,
      orientationPolicy: orientationPolicy,
      hapticsEnabled: json['hapticsEnabled'] is bool
          ? json['hapticsEnabled'] as bool
          : true,
      showPerfCapsule: json['showPerfCapsule'] is bool
          ? json['showPerfCapsule'] as bool
          : true,
      showFloatingMacros: json['showFloatingMacros'] is bool
          ? json['showFloatingMacros'] as bool
          : false,
      swapCtrlCmd: json['swapCtrlCmd'] is bool
          ? json['swapCtrlCmd'] as bool
          : false,
      autoFitRemoteResolution: json['autoFitRemoteResolution'] is bool
          ? json['autoFitRemoteResolution'] as bool
          : false,
      landscapeHandleOnLeft: json['landscapeHandleOnLeft'] is bool
          ? json['landscapeHandleOnLeft'] as bool
          : false,
      landscapeHandleVerticalRatio:
          _toDouble(json['landscapeHandleVerticalRatio'], 0.5, 0.15, 0.85),
      keepaliveMode: keepaliveMode,
      gestureGuideSeen: json['gestureGuideSeen'] is bool
          ? json['gestureGuideSeen'] as bool
          : false,
      pureHoverOnMagnifierRelease: json['pureHoverOnMagnifierRelease'] is bool
          ? json['pureHoverOnMagnifierRelease'] as bool
          : false,
      simultaneousPinchPan: json['simultaneousPinchPan'] is bool
          ? json['simultaneousPinchPan'] as bool
          : false,
    );
  }

  static MacGestureConfig fromJsonString(String raw) {
    if (raw.trim().isEmpty) return const MacGestureConfig();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return fromJson(decoded);
      }
    } catch (_) {
      // Fall back to defaults on malformed config.
    }
    return const MacGestureConfig();
  }

  static double _toDouble(
      dynamic value, double fallback, double minVal, double maxVal) {
    if (value is num && value.isFinite) {
      return value.toDouble().clamp(minVal, maxVal).toDouble();
    }
    return fallback;
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is MacGestureConfig &&
            other.enabledOverride == enabledOverride &&
            other.preset == preset &&
            other.directTouchLayout == directTouchLayout &&
            other.cursorVisibility == cursorVisibility &&
            other.precisionAutoClickOnRelease == precisionAutoClickOnRelease &&
            other.naturalScroll == naturalScroll &&
            other.scrollSensitivity == scrollSensitivity &&
            other.trackpadSensitivity == trackpadSensitivity &&
            other.precisionCursorFactor == precisionCursorFactor &&
            other.backGestureToMacBack == backGestureToMacBack &&
            other.useCmdBracketForNav == useCmdBracketForNav &&
            other.showFloatingCapsule == showFloatingCapsule &&
            other.enableThreeFingerHorizontal == enableThreeFingerHorizontal &&
            other.enableThreeFingerSwipeUp == enableThreeFingerSwipeUp &&
            other.enableThreeFingerSwipeDown == enableThreeFingerSwipeDown &&
            other.showVirtualMouseButtons == showVirtualMouseButtons &&
            other.enableDirectTouchMagnifier == enableDirectTouchMagnifier &&
            other.autoCopyOnMagnifierSelectMacOs ==
                autoCopyOnMagnifierSelectMacOs &&
            other.orientationPolicy == orientationPolicy &&
            other.hapticsEnabled == hapticsEnabled &&
            other.showPerfCapsule == showPerfCapsule &&
            other.showFloatingMacros == showFloatingMacros &&
            other.swapCtrlCmd == swapCtrlCmd &&
            other.autoFitRemoteResolution == autoFitRemoteResolution &&
            other.landscapeHandleOnLeft == landscapeHandleOnLeft &&
            other.landscapeHandleVerticalRatio ==
                landscapeHandleVerticalRatio &&
            other.keepaliveMode == keepaliveMode &&
            other.gestureGuideSeen == gestureGuideSeen &&
            other.pureHoverOnMagnifierRelease == pureHoverOnMagnifierRelease &&
            other.simultaneousPinchPan == simultaneousPinchPan);
  }

  @override
  int get hashCode => Object.hashAll([
        enabledOverride,
        preset,
        directTouchLayout,
        cursorVisibility,
        precisionAutoClickOnRelease,
        naturalScroll,
        scrollSensitivity,
        trackpadSensitivity,
        precisionCursorFactor,
        backGestureToMacBack,
        useCmdBracketForNav,
        showFloatingCapsule,
        enableThreeFingerHorizontal,
        enableThreeFingerSwipeUp,
        enableThreeFingerSwipeDown,
        showVirtualMouseButtons,
        enableDirectTouchMagnifier,
        autoCopyOnMagnifierSelectMacOs,
        orientationPolicy,
        hapticsEnabled,
        showPerfCapsule,
        showFloatingMacros,
        swapCtrlCmd,
        autoFitRemoteResolution,
        landscapeHandleOnLeft,
        landscapeHandleVerticalRatio,
        keepaliveMode,
        gestureGuideSeen,
        pureHoverOnMagnifierRelease,
        simultaneousPinchPan,
      ]);
}

class MacGestureConfigStore extends ChangeNotifier {
  static final MacGestureConfigStore instance = MacGestureConfigStore._();

  MacGestureConfigStore._();

  MacGestureConfig _config = const MacGestureConfig();
  bool _loaded = false;

  MacGestureConfig get config {
    if (!_loaded) {
      load();
    }
    return _config;
  }

  void load() {
    _loaded = true;
    try {
      final raw = bind.mainGetLocalOption(key: kOptionMacGestureConfig);
      _config = MacGestureConfig.fromJsonString(raw);
    } catch (_) {
      _config = const MacGestureConfig();
    }
  }

  Future<void> update(MacGestureConfig next) async {
    _loaded = true;
    if (_config == next) return;
    _config = next;
    notifyListeners();
    try {
      await bind.mainSetLocalOption(
        key: kOptionMacGestureConfig,
        value: jsonEncode(next.toJson()),
      );
    } catch (_) {
      // Ignore persistence failures when running without native bridge (e.g. unit tests).
    }
  }

  Future<void> togglePreset() {
    final nextPreset = config.preset == MacGesturePreset.directTouchScroll
        ? MacGesturePreset.enhancedTrackpad
        : MacGesturePreset.directTouchScroll;
    return update(config.copyWith(preset: nextPreset));
  }
}

enum MacBackDecision {
  /// Single back press was consumed and mapped to macOS Navigate Back.
  navigateMacBack,

  /// Second back press within [exitConfirmWindow] allows closing the session.
  allowSessionClose,
}

/// Converts Android edge-back gestures into macOS Back navigation on first swipe,
/// while letting a rapid double-back close the remote session as usual.
class MacBackNavigationGuard {
  final Duration exitConfirmWindow;
  DateTime? _lastBackAt;

  MacBackNavigationGuard({
    this.exitConfirmWindow = const Duration(milliseconds: 1800),
  });

  MacBackDecision onSystemBack({DateTime? now}) {
    final ts = now ?? DateTime.now();
    if (_lastBackAt != null && ts.difference(_lastBackAt!) <= exitConfirmWindow) {
      _lastBackAt = null;
      return MacBackDecision.allowSessionClose;
    }
    _lastBackAt = ts;
    return MacBackDecision.navigateMacBack;
  }

  void reset() {
    _lastBackAt = null;
  }
}

/// Computes the updated canvas vertical offset ([currentCanvasY]) when the
/// mobile soft keyboard opens, preserving horizontal offset and scale so the
/// user's carefully positioned viewport does not jump sideways.
///
/// - When the entire scaled remote screen fits above the keyboard
///   (`displayHeight * scale <= visibleHeight`, e.g. unzoomed portrait),
///   lifts the whole frame so its bottom edge clears the keyboard/tab bar
///   instead of wasting empty black letterbox space above it.
/// - When zoomed in (`displayHeight * scale > visibleHeight`), only shifts
///   vertically if the cursor falls outside `[topMargin, visibleHeight - bottomMargin]`.
double computeKeyboardAvoidanceOffsetY({
  required double currentCanvasY,
  required double cursorY,
  required double scale,
  required double visibleHeight,
  required double displayHeight,
  double topMargin = 28.0,
  double bottomMargin = 48.0,
  double bottomOverscroll = 0.0,
}) {
  if (visibleHeight <= 0 || scale <= 0 || displayHeight <= 0) {
    return currentCanvasY;
  }

  final overscroll =
      bottomOverscroll > 0 && bottomOverscroll.isFinite ? bottomOverscroll : 0.0;
  final scaledDisplayHeight = displayHeight * scale;
  final boundA = 0.0;
  final boundB = visibleHeight - scaledDisplayHeight - overscroll;
  final lowerBound = math.min(boundA, boundB);
  final upperBound = math.max(boundA, boundB);

  // Unzoomed remote screen fits completely above the keyboard: ensure the whole
  // frame (including bottom input boxes) stays visible above the keyboard bar.
  if (scaledDisplayHeight <= visibleHeight) {
    if (currentCanvasY >= lowerBound && currentCanvasY <= upperBound) {
      return currentCanvasY;
    }
    return currentCanvasY.clamp(lowerBound, upperBound).toDouble();
  }

  final effectiveTop = math.min(topMargin, visibleHeight * 0.25);
  final effectiveBottom = math.min(bottomMargin, visibleHeight * 0.35);

  final cursorScreenY = cursorY * scale + currentCanvasY;
  final minVisibleY = effectiveTop;
  final maxVisibleY = math.max(minVisibleY, visibleHeight - effectiveBottom);

  if (cursorScreenY >= minVisibleY && cursorScreenY <= maxVisibleY) {
    return currentCanvasY;
  }

  final targetCursorY =
      cursorScreenY > maxVisibleY ? maxVisibleY : minVisibleY;
  final desiredCanvasY = targetCursorY - cursorY * scale;

  return desiredCanvasY.clamp(lowerBound, upperBound).toDouble();
}

/// Formats connection route and transport protocol for the QualityMonitor HUD,
/// e.g. `P2P (IPv6+UDP)`, `P2P (IPv4+UDP)`, `P2P (TCP)`, `Relay (TCP)`, `P2P (WebRTC)`.
({String label, bool isDirect})? formatConnectionRoute({
  required bool? direct,
  required String streamType,
}) {
  final raw = streamType.trim();
  if (direct == null && raw.isEmpty) {
    return null;
  }
  final isDirect = direct == true;
  final mode = isDirect ? 'P2P' : 'Relay';
  final proto = switch (raw) {
    'Relay' => 'TCP',
    'IPv6' => 'IPv6+UDP',
    'UDP' => 'IPv4+UDP',
    'WebRTC/IPv6' => 'IPv6+WebRTC',
    _ => raw,
  };
  final label = proto.isEmpty ? mode : '$mode ($proto)';
  return (label: label, isDirect: isDirect);
}

/// Extra manual upward pan allowance in IME mode to uncover up to 2 under-reported
/// third-party IME toolbar/candidate rows (e.g. WeChat IME).
const double kMobileImeBottomOverscrollPortrait = 88.0;
const double kMobileImeBottomOverscrollLandscape = 72.0;

/// Extra vertical breathing clearance above the floating landscape PC keyboard
/// so the remote desktop's bottom-most row (Dock / Taskbar / terminal prompt)
/// lifts cleanly clear of the keyboard top edge.
const double kMobileLandscapeKeyboardBottomClearance = 28.0;

/// Resolves the allowed vertical bottom overscroll for the current keyboard state.
///
/// In portrait mode this is only active on the system IME tab (since the PC
/// keyboard shrinks the viewport directly). In landscape overlay mode, when
/// [landscapeOverlayHeight] > 0, the remote canvas stays full-height beneath the
/// floating keyboard/IME bar so the overscroll unlocks panning up clear of the
/// overlaid height with extra breathing clearance for the bottom-most row.
double mobileKeyboardBottomOverscroll({
  required bool isKeyboardPanelOpen,
  required bool isImeTab,
  required bool isLandscape,
  double landscapeOverlayHeight = 0.0,
}) {
  if (!isKeyboardPanelOpen) {
    return 0.0;
  }
  if (isLandscape && landscapeOverlayHeight > 0.0) {
    return isImeTab
        ? landscapeOverlayHeight + kMobileImeBottomOverscrollLandscape
        : landscapeOverlayHeight + kMobileLandscapeKeyboardBottomClearance;
  }
  if (!isImeTab) {
    return 0.0;
  }
  return isLandscape
      ? kMobileImeBottomOverscrollLandscape
      : kMobileImeBottomOverscrollPortrait;
}

/// Computes the clamped canvas offset after single-finger panning by [delta].
///
/// - Zoomed axes (`scaledDisplay > viewport`) pan freely within
///   `[viewport - scaledDisplay, 0]` (extended downward by [bottomOverscroll]
///   on Y when positive) so the remote screen never drifts into empty space.
/// - Unzoomed axes (`scaledDisplay <= viewport`) stay locked in place unless
///   [bottomOverscroll] > 0 on Y (IME mode), in which case vertical panning
///   unlocks within `[min(0, viewportH - scaledH - bottomOverscroll), max(0, viewportH - scaledH)]`.
Offset clampCanvasPanOffset({
  required Offset currentOffset,
  required Offset delta,
  required Size viewportSize,
  required Size scaledDisplaySize,
  double bottomOverscroll = 0.0,
}) {
  final overscroll =
      bottomOverscroll > 0 && bottomOverscroll.isFinite ? bottomOverscroll : 0.0;
  var nextX = currentOffset.dx;
  if (scaledDisplaySize.width > viewportSize.width + 0.5) {
    final minX = viewportSize.width - scaledDisplaySize.width;
    nextX = (currentOffset.dx + delta.dx).clamp(minX, 0.0).toDouble();
  }
  var nextY = currentOffset.dy;
  if (scaledDisplaySize.height > viewportSize.height + 0.5) {
    final minY = viewportSize.height - scaledDisplaySize.height - overscroll;
    nextY = (currentOffset.dy + delta.dy).clamp(minY, 0.0).toDouble();
  } else if (overscroll > 0) {
    final minY = math.min(
      0.0,
      viewportSize.height - scaledDisplaySize.height - overscroll,
    );
    final maxY = math.max(0.0, viewportSize.height - scaledDisplaySize.height);
    nextY = (currentOffset.dy + delta.dy).clamp(minY, maxY).toDouble();
  }
  return Offset(nextX, nextY);
}

/// Clamps an existing mobile canvas offset to [viewportSize], honoring
/// [bottomOverscroll] when positive and snapping back cleanly when `0.0`.
Offset clampMobileCanvasOffset({
  required Offset currentOffset,
  required Size viewportSize,
  required Size scaledDisplaySize,
  double bottomOverscroll = 0.0,
  bool recenterUnzoomed = false,
}) {
  final overscroll =
      bottomOverscroll > 0 && bottomOverscroll.isFinite ? bottomOverscroll : 0.0;

  final double nextX;
  if (scaledDisplaySize.width > viewportSize.width + 0.5) {
    final minX = viewportSize.width - scaledDisplaySize.width;
    nextX = currentOffset.dx.clamp(minX, 0.0).toDouble();
  } else if (recenterUnzoomed) {
    nextX = (viewportSize.width - scaledDisplaySize.width) / 2.0;
  } else {
    final maxX = math.max(0.0, viewportSize.width - scaledDisplaySize.width);
    nextX = currentOffset.dx.clamp(0.0, maxX).toDouble();
  }

  final double nextY;
  if (scaledDisplaySize.height > viewportSize.height + 0.5) {
    final minY = viewportSize.height - scaledDisplaySize.height - overscroll;
    nextY = currentOffset.dy.clamp(minY, 0.0).toDouble();
  } else if (overscroll > 0) {
    final minY = math.min(
      0.0,
      viewportSize.height - scaledDisplaySize.height - overscroll,
    );
    final maxY = math.max(0.0, viewportSize.height - scaledDisplaySize.height);
    nextY = currentOffset.dy.clamp(minY, maxY).toDouble();
  } else if (recenterUnzoomed) {
    nextY = (viewportSize.height - scaledDisplaySize.height) / 2.0;
  } else {
    final maxY = math.max(0.0, viewportSize.height - scaledDisplaySize.height);
    nextY = currentOffset.dy.clamp(0.0, maxY).toDouble();
  }

  return Offset(nextX, nextY);
}

/// Keeps the remote frame cleanly bounded after a pure pinch-to-zoom step:
/// zoomed axes clamp to `[viewport - scaledDisplay, 0]`, while axes that shrink
/// back within the viewport gently recenter so the frame never strands off-center.
Offset clampCanvasAfterScale({
  required Offset currentOffset,
  required Size viewportSize,
  required Size scaledDisplaySize,
  double bottomOverscroll = 0.0,
}) {
  return clampMobileCanvasOffset(
    currentOffset: currentOffset,
    viewportSize: viewportSize,
    scaledDisplaySize: scaledDisplaySize,
    bottomOverscroll: bottomOverscroll,
    recenterUnzoomed: true,
  );
}

/// Returns whether the mobile app should initialize the global user-default
/// `disable_audio` option to muted (`'Y'`) on first launch of this build.
bool shouldInitializeDefaultMute({
  required String initFlag,
  required String currentUserDefault,
}) {
  return initFlag != 'Y' && currentUserDefault.isEmpty;
}

/// Parses a comma-separated list of peer IDs that have already gone through the
/// one-time default-mute migration.
Set<String> parseMigratedAudioPeerIds(String csv) {
  if (csv.trim().isEmpty) return <String>{};
  return csv
      .split(',')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toSet();
}

/// Returns an updated comma-separated peer ID list containing [peerId].
String addMigratedAudioPeerId(String csv, String peerId) {
  final id = peerId.trim();
  if (id.isEmpty) return csv;
  final ids = parseMigratedAudioPeerIds(csv)..add(id);
  return ids.join(',');
}

/// Returns whether an existing peer session should be muted once so upgraded
/// saved peers also default to muted while respecting later manual unmutes.
bool shouldMigratePeerToDefaultMute({
  required String peerId,
  required String migratedPeersCsv,
  required String currentUserDefault,
  required bool currentlyMuted,
}) {
  final id = peerId.trim();
  if (id.isEmpty) return false;
  return currentUserDefault == 'Y' &&
      !currentlyMuted &&
      !parseMigratedAudioPeerIds(migratedPeersCsv).contains(id);
}

/// Ensures mobile builds default to muted audio (`disable_audio = 'Y'`) on
/// first launch without overriding an explicit later user preference.
Future<void> ensureMobileDefaultAudioMuted() async {
  try {
    final initFlag = bind.mainGetLocalOption(key: kOptionMacDefaultMuteInit);
    if (initFlag == 'Y') return;
    final currentDefault =
        bind.mainGetUserDefaultOption(key: kOptionDisableAudio);
    if (shouldInitializeDefaultMute(
      initFlag: initFlag,
      currentUserDefault: currentDefault,
    )) {
      await bind.mainSetUserDefaultOption(
        key: kOptionDisableAudio,
        value: 'Y',
      );
    }
    await bind.mainSetLocalOption(
      key: kOptionMacDefaultMuteInit,
      value: 'Y',
    );
  } catch (_) {
    // Ignore when native FFI bridge is unavailable (e.g. unit tests).
  }
}

/// Applies the one-time default mute to a peer session on first connection
/// after upgrading, while allowing the user to manually unmute afterwards.
Future<bool> ensureSessionPeerDefaultAudioMuted({
  required String peerId,
  required bool currentlyMuted,
  required bool Function() isStillActive,
  required bool Function() verifyMuted,
  required Future<void> Function() toggleDisableAudio,
}) async {
  final id = peerId.trim();
  if (id.isEmpty || !isStillActive()) return false;
  try {
    await ensureMobileDefaultAudioMuted();
    if (!isStillActive()) return false;
    final migratedCsv =
        bind.mainGetLocalOption(key: kOptionMacAudioMigratedPeers);
    if (parseMigratedAudioPeerIds(migratedCsv).contains(id)) return true;
    final currentDefault =
        bind.mainGetUserDefaultOption(key: kOptionDisableAudio);
    if (shouldMigratePeerToDefaultMute(
      peerId: id,
      migratedPeersCsv: migratedCsv,
      currentUserDefault: currentDefault,
      currentlyMuted: currentlyMuted,
    )) {
      if (!isStillActive()) return false;
      await toggleDisableAudio();
    }
    if (!isStillActive() || (currentDefault == 'Y' && !verifyMuted())) {
      return false;
    }
    final migrated = bind.mainGetLocalOption(key: kOptionMacAudioMigratedPeers);
    await bind.mainSetLocalOption(
      key: kOptionMacAudioMigratedPeers,
      value: addMigratedAudioPeerId(migrated, id),
    );
    return isStillActive();
  } catch (_) {
    return false;
  }
}

/// Returns whether the remote desktop peer supports server-side `OSLogin`
/// lock-screen detection (macOS or Windows running RustDesk >= 1.5.1).
bool isSafeOsLoginPeer(String peerPlatform, String peerVersion) {
  if (peerPlatform != kPeerPlatformMacOS &&
      peerPlatform != kPeerPlatformWindows) {
    return false;
  }
  final clean = peerVersion.trim().split('-').first;
  if (clean.isEmpty) return false;
  final parts = clean.split('.');
  final major = parts.isNotEmpty ? (int.tryParse(parts[0]) ?? 0) : 0;
  final minor = parts.length > 1 ? (int.tryParse(parts[1]) ?? 0) : 0;
  final patch = parts.length > 2 ? (int.tryParse(parts[2]) ?? 0) : 0;
  if (major != 1) return major > 1;
  if (minor != 5) return minor > 5;
  return patch >= 1;
}

/// Formats the compact status summary shown on the Level-1 "安全" menu row.
String formatSecurityDrawerSummary({
  bool isPrivacyOn = false,
  bool isViewOnly = false,
}) {
  if (isPrivacyOn && isViewOnly) return '防窥中 · 仅观看';
  if (isPrivacyOn) return '防窥保护中';
  if (isViewOnly) return '仅观看中';
  return '锁屏 · 仅观看';
}

/// Lightweight `(width, height)` resolution descriptor decoupled from FFI models.
class RemoteResolutionPair {
  final int width;
  final int height;

  const RemoteResolutionPair(this.width, this.height);

  String get key => '${width}x$height';
  String get label => '$width×$height';

  @override
  bool operator ==(Object other) =>
      other is RemoteResolutionPair &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(width, height);
}

/// Resolved active display resolution accounting for macOS Retina HiDPI scaling.
class EffectiveDisplayResolution {
  final int width;
  final int height;
  final int physicalWidth;
  final int physicalHeight;
  final double scale;
  final bool isHiDpi;

  const EffectiveDisplayResolution({
    required this.width,
    required this.height,
    required this.physicalWidth,
    required this.physicalHeight,
    required this.scale,
    required this.isHiDpi,
  });

  String get key => '${width}x$height';
  String get label => '$width×$height';

  String get summaryLabel {
    if (!isHiDpi) return label;
    final scaleStr = scale == scale.roundToDouble()
        ? '${scale.round()}x'
        : '${scale.toStringAsFixed(1)}x';
    return '$width×$height（Retina $scaleStr · 物理 $physicalWidth×$physicalHeight）';
  }
}

/// Resolves the active display's logical resolution so macOS Retina (2x)
/// displays match their HiDPI mode (e.g. `1512x982`) instead of falsely
/// highlighting the 1x physical mode (`3024x1964`).
EffectiveDisplayResolution resolveEffectiveDisplayResolution({
  required int width,
  required int height,
  required double scale,
  required String peerPlatform,
  List<RemoteResolutionPair> supportedResolutions = const [],
}) {
  if (peerPlatform == kPeerPlatformMacOS &&
      scale > 1.05 &&
      width > 0 &&
      height > 0) {
    final logicalW = (width / scale).round();
    final logicalH = (height / scale).round();
    final logicalSupported = supportedResolutions.isEmpty ||
        supportedResolutions
            .any((r) => r.width == logicalW && r.height == logicalH);
    final physicalSupported = supportedResolutions
        .any((r) => r.width == width && r.height == height);
    if (logicalSupported || !physicalSupported) {
      return EffectiveDisplayResolution(
        width: logicalW,
        height: logicalH,
        physicalWidth: width,
        physicalHeight: height,
        scale: scale,
        isHiDpi: true,
      );
    }
  }
  return EffectiveDisplayResolution(
    width: width,
    height: height,
    physicalWidth: width,
    physicalHeight: height,
    scale: scale > 0 ? scale : 1.0,
    isHiDpi: false,
  );
}

/// Single resolution entry classified for display in the resolution picker.
class ClassifiedResolutionOption {
  final int width;
  final int height;
  final bool isHiDpi;
  final bool isPhysical1x;
  final bool isCurrent;
  final bool isOriginal;

  const ClassifiedResolutionOption({
    required this.width,
    required this.height,
    required this.isHiDpi,
    required this.isPhysical1x,
    required this.isCurrent,
    required this.isOriginal,
  });

  String get key => '${width}x$height';
  String get label => '$width×$height';
}

/// Classifies remote display resolutions into clean UI entries.
///
/// On macOS Retina displays where `MacGetModes` returns both HiDPI logical
/// modes (`1512x982`, `1280x800`, ...) and 1x physical modes (`3024x1964`,
/// `2560x1600`, ...), this separates them cleanly so users never confuse a
/// logical HiDPI mode with its 2x physical counterpart.
List<ClassifiedResolutionOption> classifyResolutionOptions({
  required List<RemoteResolutionPair> resolutions,
  required String peerPlatform,
  required EffectiveDisplayResolution current,
  int originalWidth = -1,
  int originalHeight = -1,
}) {
  final unique = <RemoteResolutionPair>[];
  final keySet = <String>{};
  for (final r in resolutions) {
    if (r.width <= 0 || r.height <= 0) continue;
    if (keySet.add(r.key)) {
      unique.add(r);
    }
  }
  unique.sort((a, b) {
    if (b.width != a.width) return b.width - a.width;
    return b.height - a.height;
  });

  final isMac = peerPlatform == kPeerPlatformMacOS;
  var hasHiDpiSplit = false;
  // Only split Retina HiDPI vs 1x physical modes when the active display is
  // actually running at a HiDPI backing scale (> 1x); non-HiDPI 1x monitors
  // (e.g. 2560x1440 @ 1x with 1280x720) must remain unsplit.
  if (isMac && current.isHiDpi) {
    for (final r in unique) {
      if (r.width.isEven &&
          r.height.isEven &&
          keySet.contains('${r.width ~/ 2}x${r.height ~/ 2}')) {
        hasHiDpiSplit = true;
        break;
      }
    }
  }

  return unique.map((r) {
    final isPhysical1x = isMac &&
        hasHiDpiSplit &&
        r.width.isEven &&
        r.height.isEven &&
        keySet.contains('${r.width ~/ 2}x${r.height ~/ 2}');
    final isHiDpi = isMac && hasHiDpiSplit && !isPhysical1x;
    final isCurrent = r.width == current.width && r.height == current.height;
    final isOriginal = originalWidth > 0 &&
        originalHeight > 0 &&
        r.width == originalWidth &&
        r.height == originalHeight;
    return ClassifiedResolutionOption(
      width: r.width,
      height: r.height,
      isHiDpi: isHiDpi,
      isPhysical1x: isPhysical1x,
      isCurrent: isCurrent,
      isOriginal: isOriginal,
    );
  }).toList(growable: false);
}

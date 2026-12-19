import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/kapi_resolution_matcher.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_remote_pip.dart';
import 'package:flutter_hbb/desktop/widgets/kb_layout_type_chooser.dart';
import 'package:flutter_hbb/desktop/widgets/remote_toolbar.dart';
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/utils/scale.dart';
import 'package:get/get.dart';

/// Signal quality tiers derived purely from real RTT delay (ms).
enum KapiSignalLevel {
  unknown,
  excellent,
  good,
  fair,
  poor,
}

/// Parses RustDesk's `QualityMonitorData.delay` string (e.g. `"18"`, `"18ms"`, `"18.4"`)
/// into a non-negative integer millisecond value, or `null` if unavailable.
int? parseKapiDelayMs(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed == '-') return null;
  final match = RegExp(r'(\d+(?:\.\d+)?)').firstMatch(trimmed);
  if (match == null) return null;
  final parsed = double.tryParse(match.group(1)!);
  if (parsed == null || !parsed.isFinite || parsed < 0) return null;
  return parsed.round();
}

/// Maps real RTT delay in milliseconds to a 4-bar visual signal tier.
KapiSignalLevel resolveKapiSignalLevel(int? delayMs) {
  if (delayMs == null) return KapiSignalLevel.unknown;
  if (delayMs <= 35) return KapiSignalLevel.excellent;
  if (delayMs <= 80) return KapiSignalLevel.good;
  if (delayMs <= 160) return KapiSignalLevel.fair;
  return KapiSignalLevel.poor;
}

int signalBarsForLevel(KapiSignalLevel level) {
  switch (level) {
    case KapiSignalLevel.excellent:
      return 4;
    case KapiSignalLevel.good:
      return 3;
    case KapiSignalLevel.fair:
      return 2;
    case KapiSignalLevel.poor:
      return 1;
    case KapiSignalLevel.unknown:
      return 0;
  }
}

/// Resolves a single canonical integer RTT delay (ms) shared by both
/// [KapiSessionSignalPill] and [KapiQualityMonitorHud] so they never disagree
/// or emit malformed units like `"18msms"` / `"-ms"`.
int? resolveKapiDisplayDelayMs(QualityMonitorData data) =>
    parseKapiDelayMs(data.delay);

Color signalColorForLevel(
  KapiSignalLevel level,
  KapiDesktopPalette p, {
  bool forText = false,
}) {
  switch (level) {
    case KapiSignalLevel.excellent:
    case KapiSignalLevel.good:
      // Ensure >= 4.5:1 contrast for small green RTT text on Light surfaces.
      if (forText && identical(p, KapiDesktopPalette.light)) {
        return const Color(0xFF047857);
      }
      return p.green;
    case KapiSignalLevel.fair:
      if (forText && identical(p, KapiDesktopPalette.light)) {
        return const Color(0xFFB45309);
      }
      return p.amber;
    case KapiSignalLevel.poor:
      return p.danger;
    case KapiSignalLevel.unknown:
      return p.textMuted;
  }
}

/// Immutable display tab descriptor for the UU multi-monitor top bar.
@immutable
class KapiRemoteDisplayTabItem {
  final int displayIndex;
  final String label;
  final String shortLabel;
  final String? resolutionText;
  final bool isAllDisplays;
  final bool isVirtual;
  final bool isActive;
  final bool closable;

  const KapiRemoteDisplayTabItem({
    required this.displayIndex,
    required this.label,
    required this.shortLabel,
    required this.resolutionText,
    required this.isAllDisplays,
    required this.isVirtual,
    required this.isActive,
    required this.closable,
  });

  @override
  bool operator ==(Object other) =>
      other is KapiRemoteDisplayTabItem &&
      other.displayIndex == displayIndex &&
      other.label == label &&
      other.shortLabel == shortLabel &&
      other.resolutionText == resolutionText &&
      other.isAllDisplays == isAllDisplays &&
      other.isVirtual == isVirtual &&
      other.isActive == isActive &&
      other.closable == closable;

  @override
  int get hashCode => Object.hash(
        displayIndex,
        label,
        shortLabel,
        resolutionText,
        isAllDisplays,
        isVirtual,
        isActive,
        closable,
      );
}

/// Pure display-tab list builder aligned with UU Remote:
/// - Shows all visible physical & virtual displays directly in the top bar.
/// - Shows the merged "All Displays" (`kAllDisplayValue`) tab ON-DEMAND only
///   (when explicitly opened via `+` / Control Center, or when `currentDisplay == kAllDisplayValue`).
/// - Never lets all display tabs disappear: if all displays were somehow hidden,
///   falls back to showing the active (or first) display.
List<KapiRemoteDisplayTabItem> buildKapiDisplayTabItems({
  required List<Display> displays,
  required int currentDisplay,
  required Set<int> hiddenDisplays,
  required bool showAllDisplaysTab,
  required bool isSupportMultiDisplay,
  required bool isMultiDevice,
  required bool isZh,
}) {
  if (displays.isEmpty) {
    return const [];
  }
  final visibleIndices = <int>[];
  for (var i = 0; i < displays.length; i++) {
    if (!hiddenDisplays.contains(i) || i == currentDisplay) {
      visibleIndices.add(i);
    }
  }
  if (visibleIndices.isEmpty) {
    final fallback =
        (currentDisplay >= 0 && currentDisplay < displays.length) ? currentDisplay : 0;
    visibleIndices.add(fallback);
  }

  final includeAllTab = isSupportMultiDisplay &&
      displays.length > 1 &&
      (showAllDisplaysTab || currentDisplay == kAllDisplayValue);
  final totalTabs = visibleIndices.length + (includeAllTab ? 1 : 0);

  final items = <KapiRemoteDisplayTabItem>[];
  int virtualSeq = 0;
  int physicalSeq = 0;
  for (var i = 0; i < displays.length; i++) {
    final d = displays[i];
    final isVirtual = d.isVirtualDisplayResolution;
    final seq = isVirtual ? ++virtualSeq : ++physicalSeq;
    if (!visibleIndices.contains(i)) continue;
    final resText =
        (d.width > 0 && d.height > 0) ? '${d.width}×${d.height}' : null;
    final baseLabel = isVirtual
        ? (isZh ? '虚拟屏 $seq' : 'Virtual $seq')
        : (isZh ? '显示屏 $seq' : 'Display $seq');
    final shortLabel = isVirtual
        ? (isZh ? '虚 $seq' : 'V$seq')
        : (isZh ? '屏 $seq' : 'D$seq');
    items.add(KapiRemoteDisplayTabItem(
      displayIndex: i,
      label: isMultiDevice ? shortLabel : baseLabel,
      shortLabel: shortLabel,
      resolutionText: isMultiDevice ? null : resText,
      isAllDisplays: false,
      isVirtual: isVirtual,
      isActive: currentDisplay == i,
      closable: totalTabs > 1,
    ));
  }

  if (includeAllTab) {
    items.add(KapiRemoteDisplayTabItem(
      displayIndex: kAllDisplayValue,
      label: isZh ? '全部屏幕' : 'All Displays',
      shortLabel: isZh ? '全屏合显' : 'All',
      resolutionText: null,
      isAllDisplays: true,
      isVirtual: false,
      isActive: currentDisplay == kAllDisplayValue,
      closable: true,
    ));
  }

  return items;
}

/// Per-peer UI state tracking on-demand "All Displays" tab and locally closed
/// display tabs (purely presentation state; never disconnects a session).
class KapiRemoteDisplayTabsState extends ChangeNotifier {
  final Set<int> _hiddenDisplays = <int>{};
  bool _showAllDisplaysTab = false;

  Set<int> get hiddenDisplays => Set<int>.unmodifiable(_hiddenDisplays);
  bool get showAllDisplaysTab => _showAllDisplaysTab;

  void openAllDisplaysTab() {
    if (_showAllDisplaysTab) return;
    _showAllDisplaysTab = true;
    notifyListeners();
  }

  void closeAllDisplaysTab() {
    if (!_showAllDisplaysTab) return;
    _showAllDisplaysTab = false;
    notifyListeners();
  }

  void hideDisplayTab(int displayIndex) {
    if (displayIndex < 0) return;
    if (_hiddenDisplays.add(displayIndex)) {
      notifyListeners();
    }
  }

  void showDisplayTab(int displayIndex) {
    if (_hiddenDisplays.remove(displayIndex)) {
      notifyListeners();
    }
  }

  /// Drops out-of-range hidden indices after hot-unplugging monitors.
  void pruneForDisplayCount(int count, {bool notify = true}) {
    final before = _hiddenDisplays.length;
    _hiddenDisplays.removeWhere((idx) => idx < 0 || idx >= count);
    var changed = _hiddenDisplays.length != before;
    if (count <= 1 && _showAllDisplaysTab) {
      _showAllDisplaysTab = false;
      changed = true;
    }
    if (changed && notify) notifyListeners();
  }

  bool get isObserved => hasListeners;

  /// Resolves the next fallback single display index when closing an active display tab.
  int resolveFallbackDisplay({
    required int closingDisplay,
    required int displayCount,
  }) {
    for (var i = 0; i < displayCount; i++) {
      if (i != closingDisplay && !_hiddenDisplays.contains(i)) {
        return i;
      }
    }
    return 0;
  }
}

/// Global registry keyed by `peerId` so top bar, Control Center, and fullscreen
/// capsule share the exact same display-tab visibility state per remote session.
class KapiRemoteDisplayTabsRegistry {
  static final Map<String, KapiRemoteDisplayTabsState> _states = {};

  static KapiRemoteDisplayTabsState of(String peerId) {
    return _states.putIfAbsent(peerId, () => KapiRemoteDisplayTabsState());
  }

  static void remove(String peerId) {
    final removed = _states.remove(peerId);
    if (removed == null) return;
    if (!removed.isObserved) {
      removed.dispose();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!removed.isObserved) {
        removed.dispose();
      }
    });
  }
  /// Whether the session can switch displays right now (checks privacy mode).
  static bool canSwitchDisplay(String peerId, FFI ffi) {
    if (ffi.closed) return false;
    final pi = ffi.ffiModel.pi;
    final privacyModeState = PrivacyModeState.find(peerId);
    return privacyModeState.isEmpty ||
        allowDisplaySwitchInPrivacyMode(pi, privacyModeState.value);
  }
}

/// Switches a remote session to [displayIndex] cleanly, syncing local display-tab
/// visibility and guarding privacy-mode single-display restrictions.
/// Returns `true` when the switch was accepted (not blocked by privacy mode).
bool switchKapiRemoteDisplay({
  required String peerId,
  required FFI ffi,
  required int displayIndex,
  bool openAllTabIfMerged = true,
}) {
  if (ffi.closed) return false;
  final pi = ffi.ffiModel.pi;
  final privacyModeState = PrivacyModeState.find(peerId);
  if (privacyModeState.isNotEmpty &&
      !allowDisplaySwitchInPrivacyMode(pi, privacyModeState.value)) {
    return false;
  }
  final tabState = KapiRemoteDisplayTabsRegistry.of(peerId);
  if (displayIndex == kAllDisplayValue) {
    if (!pi.isSupportMultiDisplay || pi.displays.length < 2) return false;
    if (openAllTabIfMerged) {
      tabState.openAllDisplaysTab();
    }
  } else if (displayIndex >= 0 && displayIndex < pi.displays.length) {
    tabState.showDisplayTab(displayIndex);
  } else {
    return false;
  }
  if (CurrentDisplayState.find(peerId).value != displayIndex) {
    openMonitorInTheSameTab(displayIndex, ffi, pi, updateCursorPos: false);
  }
  return true;
}

/// Switches to the next physical/virtual display in cycle order.
void cycleKapiRemoteDisplay({required String peerId, required FFI ffi}) {
  final pi = ffi.ffiModel.pi;
  final total = pi.displays.length;
  if (total < 2) return;
  final cur = CurrentDisplayState.find(peerId).value;
  final from = (cur >= 0 && cur < total) ? cur : -1;
  final target = (from + 1) % total;
  switchKapiRemoteDisplay(peerId: peerId, ffi: ffi, displayIndex: target);
}

/// Isolated 4-bar signal + live session duration pill.
/// Listens ONLY to [qualityMonitorModel] and its own 1s timer so parent bars
/// and the remote desktop canvas NEVER rebuild on network/clock ticks.
class KapiSessionSignalPill extends StatefulWidget {
  final QualityMonitorModel qualityMonitorModel;
  final DateTime startedAt;
  final VoidCallback onTap;
  final bool darkSurface;
  final bool compact;

  const KapiSessionSignalPill({
    Key? key,
    required this.qualityMonitorModel,
    required this.startedAt,
    required this.onTap,
    this.darkSurface = false,
    this.compact = false,
  }) : super(key: key);

  @override
  State<KapiSessionSignalPill> createState() => _KapiSessionSignalPillState();
}

class _KapiSessionSignalPillState extends State<KapiSessionSignalPill> {
  Timer? _clockTimer;
  final ValueNotifier<Duration> _elapsed = ValueNotifier(Duration.zero);
  bool _hovered = false;

  @override
  void initState() {
    super.initState();
    _syncElapsed();
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || widget.compact) return;
      final next = DateTime.now().difference(widget.startedAt);
      final clamped = next.isNegative ? Duration.zero : next;
      if (clamped.inSeconds != _elapsed.value.inSeconds) {
        _elapsed.value = clamped;
      }
    });
  }

  @override
  void didUpdateWidget(covariant KapiSessionSignalPill oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.startedAt != widget.startedAt ||
        (oldWidget.compact && !widget.compact)) {
      _syncElapsed();
    }
  }

  void _syncElapsed() {
    final diff = DateTime.now().difference(widget.startedAt);
    _elapsed.value = diff.isNegative ? Duration.zero : diff;
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    _elapsed.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.darkSurface
        ? KapiDesktopPalette.dark
        : KapiDesktopPalette.of(context);
    final isZh = kapiTranslate('Login') == '登录';

    return AnimatedBuilder(
      animation: widget.qualityMonitorModel,
      builder: (context, _) {
        final data = widget.qualityMonitorModel.data;
        final delayMs = resolveKapiDisplayDelayMs(data);
        final level = resolveKapiSignalLevel(delayMs);
        final bars = signalBarsForLevel(level);
        final barColor = signalColorForLevel(level, p);
        final textColor = signalColorForLevel(level, p, forText: true);
        final hudOpen = widget.qualityMonitorModel.show;
        final delayText = delayMs != null ? '${delayMs}ms' : '--';
        final tooltip = isZh
            ? '网络延迟 $delayText · 点击${hudOpen ? '隐藏' : '显示'}画质浮窗'
            : 'RTT $delayText · Click to ${hudOpen ? 'hide' : 'show'} stats HUD';

        return Tooltip(
          message: tooltip,
          waitDuration: const Duration(milliseconds: 450),
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() => _hovered = false),
            child: GestureDetector(
              key: const Key('kapi_remote_signal_pill'),
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              child: Container(
                height: 24,
                padding: EdgeInsets.symmetric(horizontal: widget.compact ? 6 : 8),
                decoration: BoxDecoration(
                  color: hudOpen
                      ? p.accentSoft
                      : (_hovered ? p.subtle : Colors.transparent),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: hudOpen
                        ? p.accent.withOpacity(0.45)
                        : (_hovered ? p.border : Colors.transparent),
                    width: 0.8,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _KapiSignalBars(
                      activeBars: bars,
                      activeColor: barColor,
                      inactiveColor: p.textMuted.withOpacity(0.32),
                    ),
                    const SizedBox(width: 5),
                    Text(
                      delayText,
                      maxLines: 1,
                      softWrap: false,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: level == KapiSignalLevel.unknown
                            ? p.textSecondary
                            : textColor,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    if (!widget.compact) ...[
                      Container(
                        width: 1,
                        height: 10,
                        margin: const EdgeInsets.symmetric(horizontal: 6),
                        color: p.borderStrong,
                      ),
                      ValueListenableBuilder<Duration>(
                        valueListenable: _elapsed,
                        builder: (_, elapsed, __) => Text(
                          formatDurationToTime(elapsed),
                          maxLines: 1,
                          softWrap: false,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            color: p.textSecondary,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _KapiSignalBars extends StatelessWidget {
  final int activeBars;
  final Color activeColor;
  final Color inactiveColor;

  const _KapiSignalBars({
    required this.activeBars,
    required this.activeColor,
    required this.inactiveColor,
  });

  @override
  Widget build(BuildContext context) {
    const heights = [4.0, 6.5, 9.0, 11.5];
    return SizedBox(
      height: 12,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          for (var i = 0; i < heights.length; i++) ...[
            if (i > 0) const SizedBox(width: 1.5),
            Container(
              width: 2.3,
              height: heights[i],
              decoration: BoxDecoration(
                color: i < activeBars ? activeColor : inactiveColor,
                borderRadius: BorderRadius.circular(1),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Bottom-right UU translucent dark HUD showing ONLY real [QualityMonitorData]
/// metrics (zero synthetic/fake fields).
class KapiQualityMonitorHud extends StatelessWidget {
  final QualityMonitorModel qualityMonitorModel;

  const KapiQualityMonitorHud({
    Key? key,
    required this.qualityMonitorModel,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final isZh = kapiTranslate('Login') == '登录';
    return AnimatedBuilder(
      animation: qualityMonitorModel,
      builder: (context, _) {
        if (!qualityMonitorModel.show) {
          return const SizedBox.shrink();
        }
        final data = qualityMonitorModel.data;
        final route = qualityMonitorModel.connectionRoute;
        final delayMs = resolveKapiDisplayDelayMs(data);
        final delayDisplay = delayMs == null ? '-' : '${delayMs}ms';
        final delayColor = signalColorForLevel(
          resolveKapiSignalLevel(delayMs),
          KapiDesktopPalette.dark,
        );

        final rows = <({String label, String value, Color? color})>[
          (label: isZh ? '延迟' : 'RTT', value: delayDisplay, color: delayColor),
          (label: 'FPS', value: data.fps ?? '-', color: null),
          (label: isZh ? '速率' : 'Speed', value: data.speed ?? '-', color: null),
          (
            label: isZh ? '码率' : 'Bitrate',
            value: data.targetBitrate != null ? '${data.targetBitrate} kb' : '-',
            color: null,
          ),
          (
            label: isZh ? '编码' : 'Codec',
            value: [
              if (data.codecFormat != null) data.codecFormat!,
              if (data.chroma != null && data.chroma!.isNotEmpty) data.chroma!,
            ].join(' · ').ifEmpty('-'),
            color: null,
          ),
          if (data.decodeMode != null)
            (
              label: isZh ? '解码' : 'Decode',
              value: data.decodeMs != null
                  ? '${data.decodeMode} (${data.decodeMs}ms)'
                  : data.decodeMode!,
              color: data.decodeMode!.startsWith('HW')
                  ? KapiDesktopPalette.dark.green
                  : KapiDesktopPalette.dark.accentText,
            ),
          if (route != null)
            (
              label: isZh ? '链路' : 'Route',
              value: route.label,
              color: route.isDirect
                  ? KapiDesktopPalette.dark.green
                  : KapiDesktopPalette.dark.amber,
            ),
        ];

        return IgnorePointer(
          child: Container(
            key: const Key('kapi_quality_monitor_hud'),
            width: 214,
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
            decoration: BoxDecoration(
              color: const Color(0xD611141C),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: Colors.white.withOpacity(0.12),
                width: 0.8,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withOpacity(0.32),
                  blurRadius: 16,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < rows.length; i++) ...[
                  if (i > 0) const SizedBox(height: 4),
                  Row(
                    children: [
                      SizedBox(
                        width: 48,
                        child: Text(
                          rows[i].label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11,
                            color: Color(0xFF94A3B8),
                            fontWeight: FontWeight.w500,
                            decoration: TextDecoration.none,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          rows[i].value,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.right,
                          style: TextStyle(
                            fontSize: 11,
                            color: rows[i].color ?? const Color(0xFFF1F5F9),
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            decoration: TextDecoration.none,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

extension _KapiEmptyStringFallback on String {
  String ifEmpty(String fallback) => trim().isEmpty ? fallback : this;
}

/// UU-style Control Center primary category identifiers.
enum KapiControlCategory {
  displays,
  quality,
  window,
  audio,
  security,
  input,
  tools,
}

/// Entry descriptor for a single row inside a Control Center submenu.
@immutable
class KapiMenuActionItem {
  final String label;
  final String? subtitle;
  final IconData? icon;
  final bool? checked;
  final bool isRadio;
  final bool enabled;
  final bool isDanger;
  final bool isDivider;
  final bool closeOnTap;
  final VoidCallback? onTap;

  const KapiMenuActionItem({
    this.label = '',
    this.subtitle,
    this.icon,
    this.checked,
    this.isRadio = false,
    this.enabled = true,
    this.isDanger = false,
    this.isDivider = false,
    this.closeOnTap = true,
    this.onTap,
  });

  const KapiMenuActionItem.divider() : this(isDivider: true);
}

/// Snapshot of async session options loaded once when the Control Center opens
/// so hovering categories cascades with 0ms UI jank and zero repeated FFI calls.
class _KapiControlCenterSnapshot {
  final List<TRadioMenu<String>> viewStyles;
  final List<TRadioMenu<String>> imageQualities;
  final List<TRadioMenu<String>> codecs;
  final List<TToggleMenu> cursorToggles;
  final List<TToggleMenu> displayToggles;
  final List<TToggleMenu> keyboardToggles;
  final List<TTextMenu> controlActions;
  final String viewStyle;
  final int customScalePercent;
  final String keyboardMode;
  final List<String> supportedKeyboardModes;
  final String scrollStyle;
  final bool showScrollStyle;
  final bool autoFitLocalResolution;
  final bool muteAudio;
  final bool isScreenshotSupported;
  final bool hideRecordingButton;
  final ScreenAdjustor? screenAdjustor;
  final bool canAdjustWindow;
  final int customFps;

  const _KapiControlCenterSnapshot({
    this.viewStyles = const [],
    this.imageQualities = const [],
    this.codecs = const [],
    this.cursorToggles = const [],
    this.displayToggles = const [],
    this.keyboardToggles = const [],
    this.controlActions = const [],
    this.viewStyle = '',
    this.customScalePercent = 100,
    this.keyboardMode = kKeyLegacyMode,
    this.supportedKeyboardModes = const [],
    this.scrollStyle = '',
    this.showScrollStyle = false,
    this.autoFitLocalResolution = false,
    this.muteAudio = false,
    this.isScreenshotSupported = false,
    this.hideRecordingButton = false,
    this.screenAdjustor,
    this.canAdjustWindow = false,
    this.customFps = 30,
  });
}

/// Opens the UU-aligned 2-level left-cascading Control Center overlay anchored
/// below [anchorRect]. Returns a dismiss handle so callers can tear down the
/// root overlay immediately on dispose, tab switch, or fullscreen changes.
///
/// Focus & keyboard-grab safety: the overlay installs an autofocused
/// [FocusScope] (handling `Escape`) and an opaque backdrop, so `RemotePage`'s
/// own focus handler releases and restores native keyboard grab cleanly on
/// both macOS and Windows without desyncing `_rawKeyFocusNode`.
VoidCallback showKapiControlCenterMenu({
  required BuildContext context,
  required Rect anchorRect,
  required String peerId,
  required FFI ffi,
  required VoidCallback onToggleFullscreen,
  VoidCallback? onCloseSession,
  VoidCallback? onMenuOpened,
  VoidCallback? onMenuClosed,
}) {
  if (ffi.closed) return () {};
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return () {};

  onMenuOpened?.call();

  OverlayEntry? entry;
  var closed = false;

  void dismiss() {
    if (closed) return;
    closed = true;
    final removed = entry;
    entry = null;
    try {
      removed?.remove();
    } catch (_) {}
    try {
      removed?.dispose();
    } catch (_) {}
    if (!ffi.closed) {
      try {
        ffi.inputModel.refreshMousePos();
      } catch (_) {}
    }
    onMenuClosed?.call();
  }

  entry = OverlayEntry(
    builder: (overlayCtx) => _KapiControlCenterOverlay(
      callerContext: context,
      anchorRect: anchorRect,
      peerId: peerId,
      ffi: ffi,
      onToggleFullscreen: onToggleFullscreen,
      onCloseSession: onCloseSession ?? () => closeConnection(id: peerId),
      onDismiss: dismiss,
    ),
  );
  overlay.insert(entry!);
  return dismiss;
}

class _KapiControlCenterOverlay extends StatefulWidget {
  final BuildContext callerContext;
  final Rect anchorRect;
  final String peerId;
  final FFI ffi;
  final VoidCallback onToggleFullscreen;
  final VoidCallback onCloseSession;
  final VoidCallback onDismiss;

  const _KapiControlCenterOverlay({
    required this.callerContext,
    required this.anchorRect,
    required this.peerId,
    required this.ffi,
    required this.onToggleFullscreen,
    required this.onCloseSession,
    required this.onDismiss,
  });

  @override
  State<_KapiControlCenterOverlay> createState() =>
      _KapiControlCenterOverlayState();
}

class _KapiControlCenterOverlayState extends State<_KapiControlCenterOverlay> {
  static const double _kPrimaryWidth = 212.0;
  static const double _kSubmenuWidth = 236.0;
  static const double _kPanelGap = 6.0;

  final FocusScopeNode _focusScopeNode =
      FocusScopeNode(debugLabel: 'kapiControlCenterScope');
  KapiControlCategory? _activeCategory;
  _KapiControlCenterSnapshot _snapshot = const _KapiControlCenterSnapshot();
  bool _loaded = false;
  int _loadSeq = 0;
  Timer? _hoverTimer;
  Worker? _relativeMouseWorker;
  Worker? _privacyWorker;

  FFI get ffi => widget.ffi;
  PeerInfo get pi => ffi.ffiModel.pi;
  bool get isZh => kapiTranslate('Login') == '登录';

  @override
  void initState() {
    super.initState();
    ffi.ffiModel.addListener(_onFfiModelChanged);
    _relativeMouseWorker = ever<bool>(ffi.inputModel.relativeMouseMode, (on) {
      if (on && mounted) {
        widget.onDismiss();
      }
    });
    try {
      _privacyWorker = ever<String>(PrivacyModeState.find(widget.peerId), (_) {
        if (mounted && !ffi.closed) {
          setState(() {});
        }
      });
    } catch (_) {}
    // Explicitly request focus on root-overlay mount because Flutter's
    // `autofocus: true` is discarded when `rootScope.focusedChild != null`.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_focusScopeNode.hasFocus) {
        _focusScopeNode.requestFocus();
      }
    });
    unawaited(_loadSnapshot());
  }

  @override
  void dispose() {
    _hoverTimer?.cancel();
    _relativeMouseWorker?.dispose();
    _privacyWorker?.dispose();
    ffi.ffiModel.removeListener(_onFfiModelChanged);
    _focusScopeNode.dispose();
    super.dispose();
  }

  void _onFfiModelChanged() {
    if (!mounted) return;
    if (ffi.closed) {
      widget.onDismiss();
      return;
    }
    setState(() {});
    unawaited(_loadSnapshot());
  }

  Future<void> _loadSnapshot() async {
    if (ffi.closed) return;
    final seq = ++_loadSeq;
    try {
      final adjustor = ScreenAdjustor(
        id: widget.peerId,
        ffi: ffi,
        cbExitFullscreen: () => stateGlobal.setFullscreen(false),
      );
      final results = await Future.wait<dynamic>([
        toolbarViewStyle(context, widget.peerId, ffi),
        toolbarImageQuality(context, widget.peerId, ffi),
        toolbarCodec(context, widget.peerId, ffi),
        toolbarCursor(context, widget.peerId, ffi),
        toolbarDisplayToggle(context, widget.peerId, ffi),
        bind.sessionGetKeyboardMode(sessionId: ffi.sessionId),
        bind.sessionGetViewStyle(sessionId: ffi.sessionId),
        bind.sessionGetScrollStyle(sessionId: ffi.sessionId),
        getSessionCustomScalePercent(ffi.sessionId),
        adjustor.isWindowCanBeAdjusted(context),
        bind.sessionGetOption(sessionId: ffi.sessionId, arg: 'custom-fps'),
      ]);
      if (!mounted || ffi.closed || seq != _loadSeq) return;
      final imageQualities = results[1] as List<TRadioMenu<String>>;
      final viewStyle = (results[6] as String?) ?? '';
      final scrollStyle = (results[7] as String?) ?? '';
      final customScalePercent = results[8] as int;
      final canAdjustWindow = results[9] == true;
      final activeImageQuality = imageQualities.isNotEmpty
          ? imageQualities.first.groupValue
          : kRemoteImageQualityBalanced;
      final customFps = resolveEffectiveSessionFps(
        imageQuality: activeImageQuality,
        customFpsOption: results[10] as String?,
        liveSessionFps: ffi.ffiModel.sessionLiveCustomFps,
      );
      final showScrollStyle = viewStyle == kRemoteViewStyleOriginal ||
          viewStyle == kRemoteViewStyleCustom ||
          viewStyle == kRemoteViewStyleFill;
      final autoFit = bind
              .mainGetPeerOptionSync(
                id: widget.peerId,
                key: kOptionKapiAutoFitResolution,
              )
              .trim()
              .toUpperCase() ==
          'Y';
      final muteAudio = bind.sessionGetToggleOptionSync(
        sessionId: ffi.sessionId,
        arg: 'disable-audio',
      );
      final isScreenshotSupported = bind.sessionGetCommonSync(
            sessionId: ffi.sessionId,
            key: 'is_screenshot_supported',
            param: '',
          ) ==
          'true';
      final hideRecordingButton =
          bind.mainGetLocalOption(key: kOptionHideRecordingButton) == 'Y';

      // Precompute supported keyboard modes once (respecting Input Source 2
      // single-mode filter on desktop and Wayland map-only constraint).
      String? modeOnly;
      if (isInputSourceFlutter && isDesktop) {
        if (bind.sessionIsKeyboardModeSupported(
            sessionId: ffi.sessionId, mode: kKeyMapMode)) {
          modeOnly = kKeyMapMode;
        } else if (bind.sessionIsKeyboardModeSupported(
            sessionId: ffi.sessionId, mode: kKeyLegacyMode)) {
          modeOnly = kKeyLegacyMode;
        }
      }
      final supportedModes = <String>[];
      for (final m in const [kKeyLegacyMode, kKeyMapMode, kKeyTranslateMode]) {
        if (modeOnly != null && m != modeOnly) continue;
        if (!bind.sessionIsKeyboardModeSupported(
            sessionId: ffi.sessionId, mode: m)) {
          continue;
        }
        if (pi.isWayland && m != kKeyMapMode) continue;
        supportedModes.add(m);
      }

      setState(() {
        _snapshot = _KapiControlCenterSnapshot(
          viewStyles: results[0] as List<TRadioMenu<String>>,
          imageQualities: results[1] as List<TRadioMenu<String>>,
          codecs: results[2] as List<TRadioMenu<String>>,
          cursorToggles: results[3] as List<TToggleMenu>,
          displayToggles: results[4] as List<TToggleMenu>,
          keyboardToggles: toolbarKeyboardToggles(ffi),
          controlActions: toolbarControls(context, widget.peerId, ffi),
          viewStyle: viewStyle,
          customScalePercent: customScalePercent,
          keyboardMode: (results[5] as String?) ?? kKeyLegacyMode,
          supportedKeyboardModes: supportedModes,
          scrollStyle: scrollStyle,
          showScrollStyle: showScrollStyle,
          autoFitLocalResolution: autoFit,
          muteAudio: muteAudio,
          isScreenshotSupported: isScreenshotSupported,
          hideRecordingButton: hideRecordingButton,
          screenAdjustor: adjustor,
          canAdjustWindow: canAdjustWindow,
          customFps: customFps,
        );
        _loaded = true;
      });
    } catch (e) {
      debugPrint('Failed to load Control Center options: $e');
      if (mounted && seq == _loadSeq) {
        setState(() => _loaded = true);
      }
    }
  }

  Future<void> _invokeToggleAndReload(TToggleMenu t) async {
    if (ffi.closed) return;
    // Upstream `toolbar.dart` fires `bind.sessionToggleOption` without awaiting
    // on 4 toggles; await those directly so `_loadSnapshot()` reads committed state.
    switch (t.actionId) {
      case kShortcutActionToggleEnableFileCopyPaste:
        await bind.sessionToggleOption(
          sessionId: ffi.sessionId,
          value: kOptionEnableFileCopyPaste,
        );
        break;
      case kShortcutActionToggleDisableClipboard:
        await bind.sessionToggleOption(
          sessionId: ffi.sessionId,
          value: 'disable-clipboard',
        );
        if (!ffi.closed) {
          ffi.ffiModel.onClipboardPermissionChanged?.call();
        }
        break;
      case kShortcutActionToggleSwapCtrlCmd:
        await bind.sessionToggleOption(
          sessionId: ffi.sessionId,
          value: 'allow_swap_key',
        );
        break;
      case kShortcutActionToggleSwapLeftRightMouse:
        await bind.sessionToggleOption(
          sessionId: ffi.sessionId,
          value: 'swap-left-right-mouse',
        );
        break;
      default:
        final dynamic fn = t.onChanged;
        if (fn == null) return;
        final res = fn(!t.value);
        if (res is Future) {
          await res;
        }
        break;
    }
    if (mounted && !ffi.closed) {
      await _loadSnapshot();
    }
  }

  Future<void> _applyCustomScalePercent(int percent) async {
    if (ffi.closed) return;
    final clamped = clampCustomScalePercent(percent);
    await bind.sessionSetFlutterOption(
      sessionId: ffi.sessionId,
      k: kCustomScalePercentKey,
      v: clamped.toString(),
    );
    if (ffi.closed) return;
    final curStyle = await bind.sessionGetViewStyle(sessionId: ffi.sessionId);
    if (curStyle != kRemoteViewStyleCustom) {
      await bind.sessionSetViewStyle(
        sessionId: ffi.sessionId,
        value: kRemoteViewStyleCustom,
      );
    }
    await ffi.canvasModel.updateViewStyle();
    if (mounted && !ffi.closed) {
      await _loadSnapshot();
    }
  }

  Future<void> _setAutoFitAndApply(bool enabled) async {
    if (ffi.closed) return;
    await bind.mainSetPeerOption(
      id: widget.peerId,
      key: kOptionKapiAutoFitResolution,
      value: enabled ? 'Y' : 'N',
    );
    if (ffi.closed || pi.currentDisplay == kAllDisplayValue) {
      if (mounted && !ffi.closed) unawaited(_loadSnapshot());
      return;
    }
    final ffiModel = ffi.ffiModel;
    if (enabled) {
      final local = KapiResolutionMatcher.detectLocalDisplay(
        mounted ? context : null,
        mainDisplayJsonProvider: isWeb ? null : () => bind.mainGetMainDisplay(),
        isWeb: isWeb,
      );
      if (local != null) {
        final hostScale = pi.scaleOfDisplay(pi.currentDisplay);
        final best = KapiResolutionMatcher.pickBestFit(
          local: local,
          candidates: pi.resolutions,
          isVirtualDisplay: ffiModel.isVirtualDisplayResolution,
          peerIsMacOS: pi.platform == kPeerPlatformMacOS,
          hostScale: hostScale,
        );
        if (best != null) {
          final rawRect = ffiModel.rect;
          final already = rawRect != null &&
              KapiResolutionMatcher.isDisplayAlreadyAtResolution(
                displayWidth: rawRect.width.round(),
                displayHeight: rawRect.height.round(),
                hostScale: hostScale,
                target: best,
              );
          if (!already) {
            await bind.sessionChangeResolution(
              sessionId: ffi.sessionId,
              display: pi.currentDisplay,
              width: best.width,
              height: best.height,
            );
          }
        } else {
          showToast(kapiTranslate('resolution_fit_no_match_tip'));
        }
      }
    } else if (!ffiModel.isVirtualDisplayResolution &&
        ffiModel.isOriginalResolutionSet &&
        !ffiModel.isOriginalResolution) {
      final disp = pi.tryGetDisplayIfNotAllDisplay();
      if (disp != null && disp.originalWidth > 0 && disp.originalHeight > 0) {
        await bind.sessionChangeResolution(
          sessionId: ffi.sessionId,
          display: pi.currentDisplay,
          width: disp.originalWidth,
          height: disp.originalHeight,
        );
      }
    }
    if (mounted && !ffi.closed) {
      await _loadSnapshot();
    }
  }

  Future<void> _changeManualResolution(int w, int h) async {
    if (ffi.closed || pi.currentDisplay == kAllDisplayValue) return;
    if (_snapshot.autoFitLocalResolution) {
      await bind.mainSetPeerOption(
        id: widget.peerId,
        key: kOptionKapiAutoFitResolution,
        value: 'N',
      );
    }
    if (ffi.closed) return;
    stateGlobal.setLastResolutionGroupValue(
      widget.peerId,
      pi.currentDisplay,
      '${w}x$h',
    );
    await bind.sessionChangeResolution(
      sessionId: ffi.sessionId,
      display: pi.currentDisplay,
      width: w,
      height: h,
    );
  }

  String _privacyModeValueSafe() {
    if (ffi.closed) return '';
    try {
      return PrivacyModeState.find(widget.peerId).value;
    } catch (_) {
      return '';
    }
  }

  void _selectCategoryHover(KapiControlCategory category) {
    _hoverTimer?.cancel();
    if (_activeCategory == category) return;
    _hoverTimer = Timer(const Duration(milliseconds: 55), () {
      if (mounted) {
        setState(() => _activeCategory = category);
      }
    });
  }

  void _selectCategoryImmediate(KapiControlCategory category) {
    _hoverTimer?.cancel();
    setState(() => _activeCategory = category);
  }

  String _extractLabel(Widget widget) {
    if (widget is Text && widget.data != null) return widget.data!;
    return '';
  }

  List<KapiMenuActionItem> _buildSubmenuItems(KapiControlCategory category) {
    final ffiModel = ffi.ffiModel;
    final perms = ffiModel.permissions;
    final privacyModeState = PrivacyModeState.find(widget.peerId);
    final isMerged = pi.currentDisplay == kAllDisplayValue;
    final canSwitchDisplay = privacyModeState.isEmpty ||
        allowDisplaySwitchInPrivacyMode(pi, privacyModeState.value);

    switch (category) {
      case KapiControlCategory.displays:
        final items = <KapiMenuActionItem>[];
        if (pi.displays.length > 1) {
          items.add(KapiMenuActionItem(
            label: isZh ? '切换下一个屏幕' : 'Next Display',
            icon: Icons.swap_horiz_rounded,
            enabled: canSwitchDisplay,
            onTap: () => cycleKapiRemoteDisplay(peerId: widget.peerId, ffi: ffi),
          ));
          items.add(const KapiMenuActionItem.divider());
        }
        int pSeq = 0;
        int vSeq = 0;
        for (var i = 0; i < pi.displays.length; i++) {
          final d = pi.displays[i];
          final isVirt = d.isVirtualDisplayResolution;
          final seq = isVirt ? ++vSeq : ++pSeq;
          final title = isVirt
              ? (isZh ? '虚拟屏 $seq' : 'Virtual $seq')
              : (isZh ? '显示屏 $seq' : 'Display $seq');
          final res =
              (d.width > 0 && d.height > 0) ? '${d.width}×${d.height}' : null;
          items.add(KapiMenuActionItem(
            label: title,
            subtitle: res,
            isRadio: true,
            checked: pi.currentDisplay == i,
            enabled: canSwitchDisplay,
            onTap: () => switchKapiRemoteDisplay(
              peerId: widget.peerId,
              ffi: ffi,
              displayIndex: i,
            ),
          ));
        }
        if (pi.isSupportMultiDisplay && pi.displays.length > 1) {
          items.add(const KapiMenuActionItem.divider());
          items.add(KapiMenuActionItem(
            label: isZh ? '全部屏幕（并排平铺）' : 'All Displays (Side-by-Side)',
            icon: Icons.view_column_outlined,
            checked: isMerged,
            enabled: canSwitchDisplay,
            onTap: () => switchKapiRemoteDisplay(
              peerId: widget.peerId,
              ffi: ffi,
              displayIndex: kAllDisplayValue,
            ),
          ));
          if (!isMerged) {
            items.add(KapiMenuActionItem(
              label: isZh ? '在独立窗口打开当前屏' : 'Open Display in New Window',
              icon: Icons.open_in_new_rounded,
              enabled: canSwitchDisplay,
              onTap: () => openMonitorInNewTabOrWindow(
                pi.currentDisplay,
                widget.peerId,
                pi,
              ),
            ));
          }
        }
        if (showVirtualDisplayMenu(ffi)) {
          if (pi.isRustDeskIdd) {
            items.add(const KapiMenuActionItem.divider());
            for (var i = 0; i < kMaxVirtualDisplayCount; i++) {
              final idx = i + 1;
              final active = pi.RustDeskVirtualDisplays.contains(idx);
              items.add(KapiMenuActionItem(
                label: isZh ? '虚拟屏 $idx' : 'Virtual Display $idx',
                checked: active,
                enabled: privacyModeState.isEmpty,
                closeOnTap: false,
                onTap: () {
                  if (ffi.closed) return;
                  bind.sessionToggleVirtualDisplay(
                    sessionId: ffi.sessionId,
                    index: idx,
                    on: !active,
                  );
                },
              ));
            }
            if (pi.RustDeskVirtualDisplays.isNotEmpty) {
              items.add(KapiMenuActionItem(
                label: isZh ? '拔出全部虚拟屏' : kapiTranslate('Plug out all'),
                icon: Icons.eject_rounded,
                enabled: privacyModeState.isEmpty,
                closeOnTap: false,
                onTap: () {
                  if (ffi.closed) return;
                  bind.sessionToggleVirtualDisplay(
                    sessionId: ffi.sessionId,
                    index: kAllVirtualDisplay,
                    on: false,
                  );
                },
              ));
            }
          } else if (pi.isAmyuniIdd) {
            final count = pi.amyuniVirtualDisplayCount;
            items.add(const KapiMenuActionItem.divider());
            items.add(KapiMenuActionItem(
              label: isZh ? '添加虚拟屏（当前 $count 个）' : 'Add Virtual Display ($count)',
              icon: Icons.add_to_queue_rounded,
              enabled: privacyModeState.isEmpty && count < 4,
              closeOnTap: false,
              onTap: () {
                if (ffi.closed) return;
                bind.sessionToggleVirtualDisplay(
                  sessionId: ffi.sessionId,
                  index: 0,
                  on: true,
                );
              },
            ));
            if (count > 0) {
              items.add(KapiMenuActionItem(
                label: isZh ? '移除一个虚拟屏' : 'Remove Virtual Display',
                icon: Icons.remove_from_queue_rounded,
                enabled: privacyModeState.isEmpty,
                closeOnTap: false,
                onTap: () {
                  if (ffi.closed) return;
                  bind.sessionToggleVirtualDisplay(
                    sessionId: ffi.sessionId,
                    index: 0,
                    on: false,
                  );
                },
              ));
              items.add(KapiMenuActionItem(
                label: isZh ? '拔出全部虚拟屏' : kapiTranslate('Plug out all'),
                icon: Icons.eject_rounded,
                enabled: privacyModeState.isEmpty,
                closeOnTap: false,
                onTap: () {
                  if (ffi.closed) return;
                  bind.sessionToggleVirtualDisplay(
                    sessionId: ffi.sessionId,
                    index: kAllVirtualDisplay,
                    on: false,
                  );
                },
              ));
            }
          }
        }
        return items;

      case KapiControlCategory.quality:
        final items = <KapiMenuActionItem>[];
        for (final q in _snapshot.imageQualities) {
          items.add(KapiMenuActionItem(
            label: _extractLabel(q.child),
            isRadio: true,
            checked: q.value == q.groupValue,
            enabled: q.onChanged != null,
            onTap: () {
              if (q.value == kRemoteImageQualityCustom) {
                widget.ffi.ffiModel.sessionLiveCustomFps = null;
              } else {
                widget.ffi.ffiModel.sessionLiveCustomFps = kDefaultFps.toInt();
              }
              q.onChanged?.call(q.value);
            },
          ));
        }
        if (_snapshot.codecs.isNotEmpty) {
          items.add(const KapiMenuActionItem.divider());
          for (final c in _snapshot.codecs) {
            items.add(KapiMenuActionItem(
              label: _extractLabel(c.child),
              isRadio: true,
              checked: c.value == c.groupValue,
              enabled: c.onChanged != null,
              onTap: () => c.onChanged?.call(c.value),
            ));
          }
        }
        final trueColorToggle = _snapshot.displayToggles.firstWhereOrNull(
          (t) => t.actionId == kShortcutActionToggleTrueColor,
        );
        if (trueColorToggle != null) {
          items.add(const KapiMenuActionItem.divider());
          items.add(KapiMenuActionItem(
            label: _extractLabel(trueColorToggle.child),
            checked: trueColorToggle.value,
            enabled: trueColorToggle.onChanged != null,
            closeOnTap: false,
            onTap: () => unawaited(_invokeToggleAndReload(trueColorToggle)),
          ));
        }
        // Resolution section (explicitly guarded in merged All Displays mode).
        if (ffiModel.keyboard &&
            (ffiModel.isVirtualDisplayResolution || pi.resolutions.length > 1)) {
          items.add(const KapiMenuActionItem.divider());
          if (isMerged) {
            items.add(KapiMenuActionItem(
              label: isZh ? '调整远程分辨率' : 'Remote Resolution',
              subtitle: isZh ? '切到单屏可用' : 'Single display only',
              icon: Icons.aspect_ratio_rounded,
              enabled: false,
            ));
          } else {
            items.add(KapiMenuActionItem(
              label: isZh ? '自动适配本机分辨率' : 'Auto-fit local resolution',
              checked: _snapshot.autoFitLocalResolution,
              closeOnTap: false,
              onTap: () =>
                  unawaited(_setAutoFitAndApply(!_snapshot.autoFitLocalResolution)),
            ));
            final activeDisp = pi.tryGetDisplayIfNotAllDisplay();
            final canRestoreOriginal = activeDisp != null &&
                !ffiModel.isVirtualDisplayResolution &&
                ffiModel.isOriginalResolutionSet &&
                !ffiModel.isOriginalResolution &&
                activeDisp.originalWidth > 0 &&
                activeDisp.originalHeight > 0 &&
                pi.resolutions.any((e) =>
                    e.width == activeDisp.originalWidth &&
                    e.height == activeDisp.originalHeight);
            if (canRestoreOriginal) {
              items.add(KapiMenuActionItem(
                label: isZh
                    ? '恢复原始分辨率 (${activeDisp.originalWidth}×${activeDisp.originalHeight})'
                    : '${kapiTranslate('resolution_original_tip')} ${activeDisp.originalWidth}x${activeDisp.originalHeight}',
                icon: Icons.settings_backup_restore_rounded,
                onTap: () => unawaited(_changeManualResolution(
                  activeDisp.originalWidth,
                  activeDisp.originalHeight,
                )),
              ));
            }
            final curW = ((ffiModel.rect?.width ?? 0) /
                    pi.scaleOfDisplay(pi.currentDisplay))
                .round();
            final curH = ((ffiModel.rect?.height ?? 0) /
                    pi.scaleOfDisplay(pi.currentDisplay))
                .round();
            for (final r in pi.resolutions) {
              final selected = r.width == curW && r.height == curH;
              items.add(KapiMenuActionItem(
                label: '${r.width} × ${r.height}',
                isRadio: true,
                checked: selected,
                onTap: () => unawaited(_changeManualResolution(r.width, r.height)),
              ));
            }
          }
        }
        return items;

      case KapiControlCategory.window:
        final items = <KapiMenuActionItem>[];
        for (final v in _snapshot.viewStyles) {
          final isCustom = v.value == kRemoteViewStyleCustom;
          final keepOpen = isCustom && v.groupValue != kRemoteViewStyleCustom;
          items.add(KapiMenuActionItem(
            label: isCustom
                ? kapiTranslate('Scale custom')
                : _extractLabel(v.child),
            isRadio: true,
            checked: v.value == v.groupValue,
            enabled: v.onChanged != null,
            closeOnTap: !keepOpen,
            onTap: () {
              if (isCustom && keepOpen) {
                // `toolbarViewStyle` does not await `sessionSetViewStyle`, so
                // await directly before reloading to reveal the scale stepper.
                unawaited(() async {
                  if (ffi.closed) return;
                  await bind.sessionSetViewStyle(
                    sessionId: ffi.sessionId,
                    value: kRemoteViewStyleCustom,
                  );
                  if (ffi.closed) return;
                  await ffi.canvasModel.updateViewStyle();
                  if (mounted && !ffi.closed) {
                    await _loadSnapshot();
                  }
                }());
              } else {
                v.onChanged?.call(v.value);
              }
            },
          ));
        }
        if (_snapshot.showScrollStyle) {
          items.add(const KapiMenuActionItem.divider());
          final overflow = ffi.canvasModel.imageOverflow.value;
          for (final entry in [
            (kRemoteScrollStyleAuto, kapiTranslate('ScrollAuto')),
            (kRemoteScrollStyleBar, kapiTranslate('Scrollbar')),
            if (!isWeb) (kRemoteScrollStyleEdge, kapiTranslate('ScrollEdge')),
          ]) {
            items.add(KapiMenuActionItem(
              label: entry.$2,
              isRadio: true,
              checked: _snapshot.scrollStyle == entry.$1,
              enabled: overflow,
              onTap: () async {
                if (ffi.closed) return;
                await bind.sessionSetScrollStyle(
                  sessionId: ffi.sessionId,
                  value: entry.$1,
                );
                ffi.canvasModel.updateScrollStyle();
              },
            ));
          }
        }
        items.add(const KapiMenuActionItem.divider());
        items.add(KapiMenuActionItem(
          label: isZh ? '调整窗口适配画面' : kapiTranslate('Adjust Window'),
          icon: Icons.fit_screen_rounded,
          enabled: _snapshot.canAdjustWindow && _snapshot.screenAdjustor != null,
          onTap: () {
            if (ffi.closed) return;
            // Omit disposed overlay context so ScreenAdjustor uses views.first.
            _snapshot.screenAdjustor?.doAdjustWindow();
          },
        ));
        items.add(KapiMenuActionItem(
          label: isZh ? '网络与画质浮窗' : kapiTranslate('Show quality monitor'),
          checked: ffi.qualityMonitorModel.show,
          closeOnTap: false,
          onTap: () async {
            if (ffi.closed) return;
            await bind.sessionToggleOption(
              sessionId: ffi.sessionId,
              value: 'show-quality-monitor',
            );
            if (ffi.closed) return;
            await ffi.qualityMonitorModel.checkShowQualityMonitor(ffi.sessionId);
            if (mounted) setState(() {});
          },
        ));
        return items;

      case KapiControlCategory.audio:
        final items = <KapiMenuActionItem>[];
        if (perms['audio'] != false) {
          items.add(KapiMenuActionItem(
            label: isZh ? '静音被控端声音' : kapiTranslate('Mute'),
            icon: _snapshot.muteAudio
                ? Icons.volume_off_rounded
                : Icons.volume_up_rounded,
            checked: _snapshot.muteAudio,
            closeOnTap: false,
            onTap: () async {
              if (ffi.closed) return;
              await bind.sessionToggleOption(
                sessionId: ffi.sessionId,
                value: 'disable-audio',
              );
              if (mounted && !ffi.closed) {
                unawaited(_loadSnapshot());
              }
            },
          ));
        }
        items.add(KapiMenuActionItem(
          label: isZh ? '聊天消息' : kapiTranslate('Text chat'),
          icon: Icons.chat_bubble_outline_rounded,
          onTap: () {
            ffi.chatModel.changeCurrentKey(
              MessageKey(widget.peerId, ChatModel.clientModeID),
            );
            ffi.chatModel.toggleChatOverlay();
          },
        ));
        if (!isWeb) {
          final inCall =
              ffi.chatModel.voiceCallStatus.value == VoiceCallStatus.connected ||
                  ffi.chatModel.voiceCallStatus.value ==
                      VoiceCallStatus.waitingForResponse;
          items.add(KapiMenuActionItem(
            label: inCall
                ? (isZh ? '结束语音通话' : kapiTranslate('End call'))
                : (isZh ? '语音通话' : kapiTranslate('Voice call')),
            icon: inCall ? Icons.call_end_rounded : Icons.call_outlined,
            isDanger: inCall,
            onTap: () {
              if (inCall) {
                bind.sessionCloseVoiceCall(sessionId: ffi.sessionId);
              } else {
                bind.sessionRequestVoiceCall(sessionId: ffi.sessionId);
              }
            },
          ));
        }
        return items;

      case KapiControlCategory.security:
        final items = <KapiMenuActionItem>[];
        final privacyItems = toolbarPrivacyMode(
          privacyModeState,
          context,
          widget.peerId,
          ffi,
        );
        for (final item in privacyItems) {
          items.add(KapiMenuActionItem(
            label: _extractLabel(item.child).ifEmpty(
              isZh ? '隐私防窥模式' : 'Privacy Mode',
            ),
            icon: item.value
                ? Icons.visibility_off_rounded
                : Icons.visibility_outlined,
            checked: item.value,
            enabled: item.onChanged != null,
            onTap: () => item.onChanged?.call(!item.value),
          ));
        }
        if (versionCmp(pi.version, '1.2.0') >= 0 && ffiModel.keyboard) {
          items.add(KapiMenuActionItem(
            label: isZh ? '仅观看模式' : kapiTranslate('View Mode'),
            icon: Icons.remove_red_eye_outlined,
            checked: ffiModel.viewOnly,
            onTap: () async {
              if (ffi.closed) return;
              final next = !ffiModel.viewOnly;
              await bind.sessionToggleOption(
                sessionId: ffi.sessionId,
                value: kOptionToggleViewOnly,
              );
              if (ffi.closed) return;
              final viewOnly = await bind.sessionGetToggleOption(
                sessionId: ffi.sessionId,
                arg: kOptionToggleViewOnly,
              );
              ffiModel.setViewOnly(widget.peerId, viewOnly ?? next);
              final showMyCursor = await bind.sessionGetToggleOption(
                sessionId: ffi.sessionId,
                arg: kOptionToggleShowMyCursor,
              );
              ffiModel.setShowMyCursor(showMyCursor ?? next);
            },
          ));
        }
        if (ffiModel.keyboard && !ffiModel.viewOnly) {
          items.add(const KapiMenuActionItem.divider());
          items.add(KapiMenuActionItem(
            label: isZh ? '锁定被控端屏幕' : kapiTranslate('Insert Lock'),
            icon: Icons.lock_outline_rounded,
            onTap: () => bind.sessionLockScreen(sessionId: ffi.sessionId),
          ));
          if (perms['block_input'] != false &&
              pi.platform == kPeerPlatformWindows) {
            final blocked = BlockInputState.find(widget.peerId).value;
            items.add(KapiMenuActionItem(
              label: blocked
                  ? (isZh ? '解除屏蔽键鼠输入' : kapiTranslate('Unblock user input'))
                  : (isZh ? '屏蔽被控端键鼠' : kapiTranslate('Block user input')),
              icon: Icons.block_rounded,
              checked: blocked,
              onTap: () {
                final st = BlockInputState.find(widget.peerId);
                bind.sessionToggleOption(
                  sessionId: ffi.sessionId,
                  value: '${st.value ? 'un' : ''}block-input',
                );
                st.value = !st.value;
              },
            ));
          }
          if (pi.platform == kPeerPlatformLinux || pi.sasEnabled) {
            items.add(KapiMenuActionItem(
              label: isZh ? '发送 Ctrl + Alt + Del' : 'Ctrl + Alt + Del',
              icon: Icons.keyboard_command_key_rounded,
              onTap: () => bind.sessionCtrlAltDel(sessionId: ffi.sessionId),
            ));
          }
        }
        if (perms['restart'] != false &&
            (pi.platform == kPeerPlatformLinux ||
                pi.platform == kPeerPlatformWindows ||
                pi.platform == kPeerPlatformMacOS)) {
          items.add(const KapiMenuActionItem.divider());
          items.add(KapiMenuActionItem(
            label: isZh ? '重启远程设备' : kapiTranslate('Restart remote device'),
            icon: Icons.restart_alt_rounded,
            isDanger: true,
            onTap: () => showRestartRemoteDevice(
              pi,
              widget.peerId,
              ffi.sessionId,
              ffi.dialogManager,
            ),
          ));
        }
        return items;

      case KapiControlCategory.input:
        final items = <KapiMenuActionItem>[];
        if (ffiModel.keyboard) {
          final enabled = !ffiModel.viewOnly;
          for (final mode in const [
            (kKeyLegacyMode, 'Legacy mode', '传统键盘模式'),
            (kKeyMapMode, 'Map mode', '键位映射模式'),
            (kKeyTranslateMode, 'Translate mode', '字符转换模式'),
          ]) {
            if (!_snapshot.supportedKeyboardModes.contains(mode.$1)) {
              continue;
            }
            items.add(KapiMenuActionItem(
              label: isZh ? mode.$3 : kapiTranslate(mode.$2),
              isRadio: true,
              checked: _snapshot.keyboardMode == mode.$1,
              enabled: enabled,
              onTap: () async {
                if (ffi.closed) return;
                await bind.sessionSetKeyboardMode(
                  sessionId: ffi.sessionId,
                  value: mode.$1,
                );
                await ffi.inputModel.updateKeyboardMode();
              },
            ));
          }
          final localKbPlatform = getLocalPlatformForKBLayoutType(pi.platform);
          if (localKbPlatform.isNotEmpty) {
            items.add(KapiMenuActionItem(
              label: isZh
                  ? '本地键盘布局 (${KBLayoutType.value})'
                  : '${kapiTranslate('Local keyboard type')}: ${KBLayoutType.value}',
              icon: Icons.keyboard_alt_outlined,
              enabled: enabled,
              onTap: () =>
                  showKBLayoutTypeChooser(localKbPlatform, ffi.dialogManager),
            ));
          }
        }
        if (_snapshot.cursorToggles.isNotEmpty) {
          items.add(const KapiMenuActionItem.divider());
          for (final t in _snapshot.cursorToggles) {
            items.add(KapiMenuActionItem(
              label: _extractLabel(t.child),
              checked: t.value,
              enabled: t.onChanged != null,
              closeOnTap: false,
              onTap: () => unawaited(_invokeToggleAndReload(t)),
            ));
          }
        }
        if (_snapshot.keyboardToggles.isNotEmpty) {
          items.add(const KapiMenuActionItem.divider());
          final relLabel = translate('Relative mouse mode');
          for (final t in _snapshot.keyboardToggles) {
            var label = _extractLabel(t.child);
            if (t.actionId == kShortcutActionToggleSwapCtrlCmd) {
              if (isWindows && pi.platform == kPeerPlatformMacOS) {
                label = isZh
                    ? (t.value
                        ? '交换 Control / Command（当前 Ctrl+C/V 复制粘贴）'
                        : '交换 Control / Command（当前 Win+C/V 复制粘贴）')
                    : (t.value
                        ? '$label (Ctrl+C/V copies)'
                        : '$label (Win+C/V copies)');
              } else if (isMacOS && pi.platform != kPeerPlatformMacOS) {
                label = isZh
                    ? (t.value
                        ? '交换 Control / Command（当前 Cmd+C/V 复制粘贴）'
                        : '交换 Control / Command（当前 Ctrl+C/V 复制粘贴）')
                    : (t.value
                        ? '$label (Cmd+C/V copies)'
                        : '$label (Ctrl+C/V copies)');
              }
            }
            final isRelativeMouse =
                label == relLabel || label == kapiTranslate('Relative mouse mode');
            items.add(KapiMenuActionItem(
              label: label,
              checked: t.value,
              enabled: t.onChanged != null,
              // Enabling relative mouse mode locks the OS cursor — always dismiss menu.
              closeOnTap: isRelativeMouse,
              onTap: () => unawaited(_invokeToggleAndReload(t)),
            ));
          }
        }
        // Clipboard & file copy-paste toggles from displayToggles.
        final extraToggles = _snapshot.displayToggles.where((t) =>
            t.actionId == kShortcutActionToggleDisableClipboard ||
            t.actionId == kShortcutActionToggleEnableFileCopyPaste);
        if (extraToggles.isNotEmpty) {
          items.add(const KapiMenuActionItem.divider());
          for (final t in extraToggles) {
            items.add(KapiMenuActionItem(
              label: _extractLabel(t.child),
              checked: t.value,
              enabled: t.onChanged != null,
              closeOnTap: false,
              onTap: () => unawaited(_invokeToggleAndReload(t)),
            ));
          }
        }
        if (ffiModel.keyboard && !ffiModel.viewOnly) {
          items.add(const KapiMenuActionItem.divider());
          items.add(KapiMenuActionItem(
            label: isZh ? '触控板滚轮速度...' : kapiTranslate('Trackpad speed'),
            icon: Icons.speed_rounded,
            onTap: () => trackpadSpeedDialog(ffi.sessionId, ffi),
          ));
        }
        return items;

      case KapiControlCategory.tools:
        final items = <KapiMenuActionItem>[];
        items.add(KapiMenuActionItem(
          label: isZh ? '文件传输' : kapiTranslate('Transfer file'),
          icon: Icons.folder_open_rounded,
          onTap: () {
            if (ffi.closed) return;
            final connToken = bind.sessionGetConnToken(sessionId: ffi.sessionId);
            connect(
              widget.callerContext,
              widget.peerId,
              loginMethod: bind.sessionGetCommonSync(
                    sessionId: ffi.sessionId,
                    key: 'login_method',
                    param: '',
                  ) ??
                  '',
              isFileTransfer: true,
              connToken: connToken,
            );
          },
        ));
        if (_snapshot.isScreenshotSupported) {
          final coolingDown = ffiModel.timerScreenshot != null;
          items.add(KapiMenuActionItem(
            label: coolingDown
                ? (isZh ? '正在截图...' : kapiTranslate('Taking screenshot'))
                : (isZh ? '截图' : kapiTranslate('Take screenshot')),
            subtitle: isMerged
                ? (isZh ? '切到单屏可用' : 'Single display only')
                : null,
            icon: Icons.camera_alt_outlined,
            enabled: !coolingDown && !isMerged,
            onTap: () {
              if (ffi.closed ||
                  ffiModel.timerScreenshot != null ||
                  pi.currentDisplay == kAllDisplayValue) {
                return;
              }
              bind.sessionTakeScreenshot(
                sessionId: ffi.sessionId,
                display: pi.currentDisplay,
              );
              ffiModel.timerScreenshot = Timer(const Duration(seconds: 30), () {
                ffiModel.timerScreenshot = null;
              });
            },
          ));
        }
        if (!_snapshot.hideRecordingButton &&
            (ffi.recordingModel.start || perms['recording'] != false)) {
          final rec = ffi.recordingModel.start;
          items.add(KapiMenuActionItem(
            label: rec
                ? (isZh ? '停止录屏' : kapiTranslate('Stop session recording'))
                : (isZh ? '开始录屏' : kapiTranslate('Start session recording')),
            icon: rec
                ? Icons.stop_circle_outlined
                : Icons.fiber_manual_record_rounded,
            isDanger: rec,
            onTap: () {
              if (!ffi.closed) ffi.recordingModel.toggle();
            },
          ));
        }
        if (pi.version.isNotEmpty) {
          items.add(KapiMenuActionItem(
            label: isZh ? '刷新画面' : kapiTranslate('Refresh'),
            icon: Icons.refresh_rounded,
            onTap: () => sessionRefreshVideo(ffi.sessionId, pi),
          ));
        }
        final pasteKeystrokes = _snapshot.controlActions.firstWhereOrNull(
          (a) => a.actionId == kShortcutActionSendClipboardKeystrokes,
        );
        if (pasteKeystrokes != null) {
          items.add(KapiMenuActionItem(
            label: isZh
                ? '以按键方式粘贴剪贴板'
                : kapiTranslate('Paste clipboard as keystrokes'),
            icon: Icons.content_paste_go_rounded,
            enabled: pasteKeystrokes.onPressed != null,
            onTap: pasteKeystrokes.onPressed,
          ));
        }
        if (ffiModel.keyboard && !ffiModel.viewOnly) {
          final quickShortcuts = buildKapiCrossOsQuickShortcuts(
            peerPlatform: pi.platform,
            isZh: isZh,
            sasEnabled: pi.sasEnabled,
          );
          if (quickShortcuts.isNotEmpty) {
            items.add(const KapiMenuActionItem.divider());
            for (final spec in quickShortcuts) {
              items.add(KapiMenuActionItem(
                label: spec.label,
                subtitle: spec.shortcutHint,
                icon: spec.icon,
                onTap: () => unawaited(dispatchKapiCrossOsShortcut(ffi, spec)),
              ));
            }
          }
        }
        return items;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (ffi.closed) {
      return const SizedBox.shrink();
    }
    final p = KapiDesktopPalette.of(context);
    final media = MediaQuery.of(context).size;
    final top = math.min(
      widget.anchorRect.bottom + 4,
      math.max(8.0, media.height - 340),
    );
    final primaryLeft = (widget.anchorRect.right - _kPrimaryWidth)
        .clamp(8.0, math.max(8.0, media.width - _kPrimaryWidth - 8.0))
        .toDouble();
    final canCascadeLeft = primaryLeft - _kPanelGap - _kSubmenuWidth >= 8.0;
    final canCascadeRight =
        primaryLeft + _kPrimaryWidth + _kPanelGap + _kSubmenuWidth + 8.0 <=
            media.width;
    final narrowDrillDown = !canCascadeLeft && !canCascadeRight;
    final submenuLeft = canCascadeLeft
        ? primaryLeft - _kPanelGap - _kSubmenuWidth
        : narrowDrillDown
            ? (widget.anchorRect.right - _kSubmenuWidth)
                .clamp(8.0, math.max(8.0, media.width - _kSubmenuWidth - 8.0))
                .toDouble()
            : primaryLeft + _kPrimaryWidth + _kPanelGap;

    final activeDisplayLabel = pi.currentDisplay == kAllDisplayValue
        ? (isZh ? '全部屏幕' : 'All Displays')
        : (isZh
            ? '显示屏 ${pi.currentDisplay + 1}'
            : 'Display ${pi.currentDisplay + 1}');

    final privacyValue = _privacyModeValueSafe();
    final categories = <({
      KapiControlCategory cat,
      IconData icon,
      String title,
      String? badge,
    })>[
      (
        cat: KapiControlCategory.displays,
        icon: Icons.desktop_windows_outlined,
        title: isZh ? '屏幕切换' : 'Displays',
        badge: pi.displays.length > 1 ? activeDisplayLabel : null,
      ),
      (
        cat: KapiControlCategory.quality,
        icon: Icons.high_quality_outlined,
        title: isZh ? '画质与分辨率' : 'Quality & Resolution',
        badge: null,
      ),
      (
        cat: KapiControlCategory.window,
        icon: Icons.aspect_ratio_rounded,
        title: isZh ? '窗口与缩放' : 'Window & Scale',
        badge: null,
      ),
      (
        cat: KapiControlCategory.audio,
        icon: Icons.volume_up_outlined,
        title: isZh ? '声音与通信' : 'Audio & Chat',
        badge: _snapshot.muteAudio ? (isZh ? '已静音' : 'Muted') : null,
      ),
      (
        cat: KapiControlCategory.security,
        icon: Icons.shield_outlined,
        title: isZh ? '安全与隐私' : 'Security & Privacy',
        badge: privacyValue.isNotEmpty ? (isZh ? '防窥中' : 'On') : null,
      ),
      (
        cat: KapiControlCategory.input,
        icon: Icons.keyboard_outlined,
        title: isZh ? '键鼠与外设' : 'Keyboard & Mouse',
        badge: null,
      ),
      (
        cat: KapiControlCategory.tools,
        icon: Icons.build_outlined,
        title: isZh ? '实用工具' : 'Tools',
        badge: null,
      ),
    ];

    final submenuItems = _activeCategory == null
        ? const <KapiMenuActionItem>[]
        : _buildSubmenuItems(_activeCategory!);
    final activeCatTitle = _activeCategory == null
        ? ''
        : (categories.firstWhereOrNull((c) => c.cat == _activeCategory)?.title ??
            '');
    final showCustomScaleRow = _activeCategory == KapiControlCategory.window &&
        _snapshot.viewStyle == kRemoteViewStyleCustom;
    final showQuickFpsRow = _activeCategory == KapiControlCategory.quality;

    return FocusScope(
      node: _focusScopeNode,
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape) {
          if (narrowDrillDown && _activeCategory != null) {
            setState(() => _activeCategory = null);
          } else {
            widget.onDismiss();
          }
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerHover: (e) {
          if (!ffi.closed) {
            ffi.inputModel.lastMousePos = e.position;
          }
        },
        child: Stack(
          children: [
            // Opaque backdrop absorbs all hover/click events outside the menu
            // so nothing leaks into RemotePage's RawPointerMouseRegion.
            Positioned.fill(
              child: MouseRegion(
                opaque: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onDismiss,
                  onSecondaryTap: widget.onDismiss,
                  child: const SizedBox.expand(),
                ),
              ),
            ),
            // Primary Level 1 Control Center panel (hidden in narrow drill-down when Level 2 is active)
            if (!narrowDrillDown || _activeCategory == null)
              Positioned(
                left: primaryLeft,
                top: top,
                child: _KapiMenuSurface(
                  key: const Key('kapi_control_center_menu'),
                  width: _kPrimaryWidth,
                  maxHeight: math.max(240.0, media.height - top - 16),
                  palette: p,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final entry in categories)
                        _KapiPrimaryCategoryRow(
                          icon: entry.icon,
                          title: entry.title,
                          badge: entry.badge,
                          active: _activeCategory == entry.cat,
                          cascadeLeft: canCascadeLeft,
                          palette: p,
                          onHover: narrowDrillDown
                              ? () {}
                              : () => _selectCategoryHover(entry.cat),
                          onTap: () => _selectCategoryImmediate(entry.cat),
                        ),
                      Divider(height: 9, thickness: 0.7, color: p.border),
                      Obx(() {
                        final isFs = stateGlobal.fullscreen.isTrue;
                        return _KapiSubmenuRow(
                          item: KapiMenuActionItem(
                            label: isFs
                                ? (isZh
                                    ? '退出全屏'
                                    : kapiTranslate('Exit Fullscreen'))
                                : (isZh
                                    ? '进入全屏'
                                    : kapiTranslate('Fullscreen')),
                            icon: isFs
                                ? Icons.fullscreen_exit_rounded
                                : Icons.fullscreen_rounded,
                            onTap: widget.onToggleFullscreen,
                          ),
                          palette: p,
                          onActivated: () {
                            widget.onDismiss();
                            widget.onToggleFullscreen();
                          },
                        );
                      }),
                      _KapiSubmenuRow(
                        item: KapiMenuActionItem(
                          label: isZh ? '退出远控' : kapiTranslate('Close'),
                          icon: Icons.power_settings_new_rounded,
                          isDanger: true,
                          onTap: widget.onCloseSession,
                        ),
                        palette: p,
                        onActivated: () {
                          widget.onDismiss();
                          widget.onCloseSession();
                        },
                      ),
                    ],
                  ),
                ),
              ),
            // Level 2 submenu (cascades left on normal widths; replaces Level 1 cleanly on narrow widths)
            if (_activeCategory != null &&
                (!_loaded || submenuItems.isNotEmpty || narrowDrillDown))
              Positioned(
                left: submenuLeft,
                top: top,
                child: _KapiMenuSurface(
                  key: const Key('kapi_control_center_submenu'),
                  width: math.min(_kSubmenuWidth, math.max(180.0, media.width - 16)),
                  maxHeight: math.max(180.0, media.height - top - 16),
                  palette: p,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (narrowDrillDown) ...[
                        _KapiSubmenuRow(
                          item: KapiMenuActionItem(
                            label: isZh
                                ? '返回 · $activeCatTitle'
                                : 'Back · $activeCatTitle',
                            icon: Icons.arrow_back_rounded,
                            closeOnTap: false,
                            onTap: () =>
                                setState(() => _activeCategory = null),
                          ),
                          palette: p,
                          onActivated: () =>
                              setState(() => _activeCategory = null),
                        ),
                        Divider(height: 9, thickness: 0.7, color: p.border),
                      ],
                      if (!_loaded)
                        const Padding(
                          padding: EdgeInsets.all(16),
                          child: Center(
                            child: SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ),
                        )
                      else if (submenuItems.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 14,
                          ),
                          child: Text(
                            isZh ? '暂无可用选项' : 'No options available',
                            style: TextStyle(fontSize: 12, color: p.textMuted),
                          ),
                        )
                      else ...[
                        if (showQuickFpsRow) ...[
                          _KapiQuickFpsSelector(
                            currentFps: _snapshot.customFps,
                            isZh: isZh,
                            palette: p,
                            onSelectFps: (fps) {
                              if (ffi.closed) return;
                              final clamped =
                                  fps.clamp(kMinFps.toInt(), kMaxFps.toInt());
                              ffi.ffiModel.sessionLiveCustomFps = clamped;
                              unawaited(() async {
                                await bind.sessionSetCustomFps(
                                  sessionId: ffi.sessionId,
                                  fps: clamped,
                                );
                                await _loadSnapshot();
                              }());
                            },
                          ),
                          Divider(height: 9, thickness: 0.7, color: p.border),
                        ],
                        for (final item in submenuItems)
                          if (item.isDivider)
                            Divider(height: 9, thickness: 0.7, color: p.border)
                          else
                            _KapiSubmenuRow(
                              item: item,
                              palette: p,
                              onActivated: () {
                                // Dismiss BEFORE running item.onTap so dialogs
                                // opened by the action are not robbed of focus
                                // when the overlay FocusScope detaches.
                                if (item.closeOnTap) {
                                  widget.onDismiss();
                                }
                                item.onTap?.call();
                              },
                            ),
                        if (showCustomScaleRow) ...[
                          Divider(height: 9, thickness: 0.7, color: p.border),
                          _KapiCustomScaleStepper(
                            percent: _snapshot.customScalePercent,
                            palette: p,
                            onChanged: (next) =>
                                unawaited(_applyCustomScalePercent(next)),
                          ),
                        ],
                      ],
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _KapiQuickFpsSelector extends StatelessWidget {
  final int currentFps;
  final bool isZh;
  final KapiDesktopPalette palette;
  final ValueChanged<int> onSelectFps;

  const _KapiQuickFpsSelector({
    required this.currentFps,
    required this.isZh,
    required this.palette,
    required this.onSelectFps,
  });

  @override
  Widget build(BuildContext context) {
    final p = palette;
    return Padding(
      key: const Key('kapi_desktop_quick_fps_row'),
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            isZh ? '帧率上限' : 'Target FPS',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w500,
              color: p.textMuted,
            ),
          ),
          const SizedBox(height: 5),
          Row(
            children: [
              for (final fps in kDesktopQuickFpsPresets)
                Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(
                      right: fps == kDesktopQuickFpsPresets.last ? 0 : 4,
                    ),
                    child: Material(
                      color: currentFps == fps ? p.accent : p.subtle,
                      borderRadius: BorderRadius.circular(5),
                      child: InkWell(
                        key: Key('kapi_desktop_fps_$fps'),
                        borderRadius: BorderRadius.circular(5),
                        onTap: () => onSelectFps(fps),
                        child: Container(
                          height: 24,
                          alignment: Alignment.center,
                          child: Text(
                            '$fps',
                            maxLines: 1,
                            softWrap: false,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: currentFps == fps
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: currentFps == fps
                                  ? Colors.white
                                  : p.textPrimary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _KapiCustomScaleStepper extends StatelessWidget {
  final int percent;
  final KapiDesktopPalette palette;
  final ValueChanged<int> onChanged;

  const _KapiCustomScaleStepper({
    required this.percent,
    required this.palette,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final p = palette;
    final canDec = percent > kScaleCustomMinPercent;
    final canInc = percent < kScaleCustomMaxPercent;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      child: Row(
        children: [
          _stepBtn(
            icon: Icons.remove_rounded,
            enabled: canDec,
            p: p,
            onTap: () => onChanged(percent - 10),
          ),
          Expanded(
            child: Center(
              child: Text(
                '$percent%',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
          _stepBtn(
            icon: Icons.add_rounded,
            enabled: canInc,
            p: p,
            onTap: () => onChanged(percent + 10),
          ),
        ],
      ),
    );
  }

  Widget _stepBtn({
    required IconData icon,
    required bool enabled,
    required KapiDesktopPalette p,
    required VoidCallback onTap,
  }) {
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onTap : null,
        child: Container(
          width: 26,
          height: 24,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: p.subtle,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: p.border, width: 0.7),
          ),
          child: Icon(
            icon,
            size: 14,
            color: enabled ? p.textPrimary : p.textMuted.withOpacity(0.45),
          ),
        ),
      ),
    );
  }
}

class _KapiMenuSurface extends StatelessWidget {
  final double width;
  final double maxHeight;
  final KapiDesktopPalette palette;
  final Widget child;

  const _KapiMenuSurface({
    Key? key,
    required this.width,
    required this.maxHeight,
    required this.palette,
    required this.child,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: Container(
        width: width,
        constraints: BoxConstraints(maxHeight: maxHeight),
        padding: const EdgeInsets.symmetric(vertical: 5),
        decoration: BoxDecoration(
          color: palette.surface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: palette.borderStrong, width: 0.9),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(0.24),
              blurRadius: 22,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: SingleChildScrollView(
          child: child,
        ),
      ),
    );
  }
}

class _KapiPrimaryCategoryRow extends StatefulWidget {
  final IconData icon;
  final String title;
  final String? badge;
  final bool active;
  final bool cascadeLeft;
  final KapiDesktopPalette palette;
  final VoidCallback onHover;
  final VoidCallback onTap;

  const _KapiPrimaryCategoryRow({
    required this.icon,
    required this.title,
    required this.badge,
    required this.active,
    required this.cascadeLeft,
    required this.palette,
    required this.onHover,
    required this.onTap,
  });

  @override
  State<_KapiPrimaryCategoryRow> createState() =>
      _KapiPrimaryCategoryRowState();
}

class _KapiPrimaryCategoryRowState extends State<_KapiPrimaryCategoryRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final highlighted = widget.active || _hovered;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) {
        setState(() => _hovered = true);
        widget.onHover();
      },
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Container(
          height: 32,
          margin: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: highlighted ? p.accentSoft : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            children: [
              if (widget.cascadeLeft)
                Icon(
                  Icons.chevron_left_rounded,
                  size: 15,
                  color: highlighted ? p.accent : p.textMuted,
                ),
              if (widget.cascadeLeft) const SizedBox(width: 4),
              Icon(
                widget.icon,
                size: 15,
                color: highlighted ? p.accent : p.textSecondary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: highlighted ? FontWeight.w600 : FontWeight.w500,
                    color: highlighted ? p.accentText : p.textPrimary,
                  ),
                ),
              ),
              if (widget.badge != null && widget.badge!.isNotEmpty) ...[
                const SizedBox(width: 6),
                Text(
                  widget.badge!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: highlighted ? p.accent : p.textMuted,
                  ),
                ),
              ],
              if (!widget.cascadeLeft) ...[
                const SizedBox(width: 4),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 15,
                  color: highlighted ? p.accent : p.textMuted,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _KapiSubmenuRow extends StatefulWidget {
  final KapiMenuActionItem item;
  final KapiDesktopPalette palette;
  final VoidCallback onActivated;

  const _KapiSubmenuRow({
    required this.item,
    required this.palette,
    required this.onActivated,
  });

  @override
  State<_KapiSubmenuRow> createState() => _KapiSubmenuRowState();
}

class _KapiSubmenuRowState extends State<_KapiSubmenuRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final item = widget.item;
    final enabled = item.enabled && item.onTap != null;
    final bg = !enabled
        ? Colors.transparent
        : (_hovered
            ? (item.isDanger ? p.dangerSoft : p.subtle)
            : Colors.transparent);
    final fg = !enabled
        ? p.textMuted
        : (item.isDanger
            ? p.danger
            : (item.checked == true ? p.accentText : p.textPrimary));

    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? widget.onActivated : null,
        child: Container(
          constraints: const BoxConstraints(minHeight: 30),
          margin: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            children: [
              SizedBox(
                width: 18,
                child: item.checked != null
                    ? Icon(
                        item.isRadio
                            ? (item.checked!
                                ? Icons.radio_button_checked_rounded
                                : Icons.radio_button_unchecked_rounded)
                            : (item.checked!
                                ? Icons.check_box_rounded
                                : Icons.check_box_outline_blank_rounded),
                        size: 14,
                        color: item.checked! ? p.accent : p.textMuted,
                      )
                    : (item.icon != null
                        ? Icon(
                            item.icon,
                            size: 14,
                            color: item.isDanger
                                ? p.danger
                                : (enabled ? p.textSecondary : p.textMuted),
                          )
                        : const SizedBox.shrink()),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      item.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: item.checked == true
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: fg,
                      ),
                    ),
                    if (item.subtitle != null && item.subtitle!.isNotEmpty)
                      Text(
                        item.subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10.5,
                          color: p.textMuted,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Auto-hiding UU top-edge floating capsule shown ONLY in fullscreen mode on
/// desktop (macOS/Windows) when relative mouse mode is inactive.
/// Hover the top 6px edge to slide down; auto-hides 1.6s after mouse leaves
/// unless pinned or Control Center is open.
class KapiRemoteFullscreenBar extends StatefulWidget {
  final String peerId;
  final FFI ffi;
  final DateTime startedAt;
  final VoidCallback onExitFullscreen;
  final VoidCallback? onCloseSession;

  const KapiRemoteFullscreenBar({
    Key? key,
    required this.peerId,
    required this.ffi,
    required this.startedAt,
    required this.onExitFullscreen,
    this.onCloseSession,
  }) : super(key: key);

  @override
  State<KapiRemoteFullscreenBar> createState() =>
      _KapiRemoteFullscreenBarState();
}

class _KapiRemoteFullscreenBarState extends State<KapiRemoteFullscreenBar> {
  static const Duration _kAutoHideDelay = Duration(milliseconds: 1600);
  static const Duration _kHoverDwellDelay = Duration(milliseconds: 80);

  bool _visible = true;
  bool _pinned = false;
  bool _triggerHovered = false;
  bool _capsuleHovered = false;
  bool _menuOpen = false;
  Timer? _hideTimer;
  Timer? _dwellTimer;
  VoidCallback? _dismissActiveOverlay;
  final GlobalKey _controlCenterBtnKey = GlobalKey();

  bool get _hovered => _triggerHovered || _capsuleHovered;

  @override
  void initState() {
    super.initState();
    _scheduleAutoHide();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _dwellTimer?.cancel();
    final dismiss = _dismissActiveOverlay;
    _dismissActiveOverlay = null;
    dismiss?.call();
    super.dispose();
  }

  void _reveal() {
    _hideTimer?.cancel();
    _dwellTimer?.cancel();
    if (!_visible && mounted) {
      setState(() => _visible = true);
    }
  }

  void _scheduleAutoHide() {
    _hideTimer?.cancel();
    if (!mounted || _pinned || _hovered || _menuOpen) return;
    _hideTimer = Timer(_kAutoHideDelay, () {
      if (!mounted || _pinned || _hovered || _menuOpen) return;
      setState(() => _visible = false);
    });
  }

  void _openControlCenter() {
    if (widget.ffi.closed || widget.ffi.ffiModel.pi.isSet.isFalse) return;
    _dismissActiveOverlay?.call();
    _dismissActiveOverlay = null;
    final renderBox =
        _controlCenterBtnKey.currentContext?.findRenderObject() as RenderBox?;
    final Rect anchorRect;
    if (renderBox != null) {
      final pos = renderBox.localToGlobal(Offset.zero);
      anchorRect = pos & renderBox.size;
    } else {
      final size = MediaQuery.of(context).size;
      anchorRect = Rect.fromLTWH(size.width / 2, isMacOS ? 70 : 46, 92, 26);
    }
    _dismissActiveOverlay = showKapiControlCenterMenu(
      context: context,
      anchorRect: anchorRect,
      peerId: widget.peerId,
      ffi: widget.ffi,
      onToggleFullscreen: widget.onExitFullscreen,
      onCloseSession: widget.onCloseSession,
      onMenuOpened: () {
        if (!mounted) return;
        setState(() => _menuOpen = true);
        _reveal();
      },
      onMenuClosed: () {
        _dismissActiveOverlay = null;
        if (!mounted) return;
        setState(() => _menuOpen = false);
        _scheduleAutoHide();
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.dark;
    final isZh = kapiTranslate('Login') == '登录';
    final pi = widget.ffi.ffiModel.pi;
    final screenW = MediaQuery.sizeOf(context).width;
    // On macOS native fullscreen, hovering y=0 reveals the ~28-32px system
    // menu bar; offset the floating capsule cleanly below it AND extend the
    // centered hover hot-zone down to y=38px with a brief 80ms dwell so hovering
    // right below the macOS menu bar reveals the capsule without fighting the
    // OS menu bar or popping open on fast pointer pass-through.
    final revealedTop = isMacOS ? 36.0 : 10.0;
    final hiddenTriggerHeight = isMacOS ? 38.0 : 16.0;

    return Stack(
      children: [
        // Top-edge hover hot-zone with brief dwell + subtle grabber pill when hidden.
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: Center(
            child: MouseRegion(
              key: const Key('kapi_fullscreen_hover_trigger'),
              opaque: false,
              onEnter: (_) {
                _triggerHovered = true;
                _hideTimer?.cancel();
                if (!_visible) {
                  _dwellTimer?.cancel();
                  _dwellTimer = Timer(_kHoverDwellDelay, () {
                    if (mounted && _triggerHovered) {
                      _reveal();
                    }
                  });
                }
              },
              onHover: (_) {
                // Recover seamlessly if macOS native fullscreen menu bar animation
                // temporarily swallowed the initial `onEnter` event at y=0.
                _triggerHovered = true;
                _hideTimer?.cancel();
                if (!_visible &&
                    (_dwellTimer == null || !_dwellTimer!.isActive)) {
                  _dwellTimer = Timer(_kHoverDwellDelay, () {
                    if (mounted && _triggerHovered) {
                      _reveal();
                    }
                  });
                }
              },
              onExit: (_) {
                _triggerHovered = false;
                _dwellTimer?.cancel();
                _scheduleAutoHide();
              },
              child: Container(
                width: 240,
                height: _visible ? revealedTop : hiddenTriggerHeight,
                alignment: Alignment.topCenter,
                padding: const EdgeInsets.only(top: 4),
                child: IgnorePointer(
                  ignoring: _visible,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _reveal,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 3,
                      ),
                      child: AnimatedOpacity(
                        duration: const Duration(milliseconds: 160),
                        opacity: _visible ? 0.0 : 0.65,
                        child: Container(
                          width: 48,
                          height: 4,
                          decoration: BoxDecoration(
                            color: Colors.white.withOpacity(0.6),
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        AnimatedPositioned(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          top: _visible ? revealedTop : -48,
          left: 0,
          right: 0,
          child: Center(
            child: IgnorePointer(
              ignoring: !_visible,
              child: MouseRegion(
                onEnter: (_) {
                  _capsuleHovered = true;
                  _reveal();
                },
                onExit: (_) {
                  _capsuleHovered = false;
                  _scheduleAutoHide();
                },
                child: Material(
                  color: Colors.transparent,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: math.max(220.0, screenW - 24.0),
                    ),
                    child: Container(
                      key: const Key('kapi_fullscreen_floating_capsule'),
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: const Color(0xEB151821),
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(
                          color: Colors.white.withOpacity(0.14),
                          width: 0.9,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withOpacity(0.42),
                            blurRadius: 20,
                            offset: const Offset(0, 6),
                          ),
                        ],
                      ),
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Obx(() {
                          if (widget.ffi.closed) {
                            return const SizedBox.shrink();
                          }
                          final curDisplay =
                              CurrentDisplayState.find(widget.peerId).value;
                          final displayCount = pi.displays.length;
                          final privacyOn =
                              PrivacyModeState.find(widget.peerId).isNotEmpty;
                          return Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (displayCount > 1) ...[
                                for (var i = 0; i < displayCount; i++) ...[
                                  _FullscreenPillChip(
                                    label: isZh ? '屏 ${i + 1}' : 'D${i + 1}',
                                    active: curDisplay == i,
                                    onTap: () => switchKapiRemoteDisplay(
                                      peerId: widget.peerId,
                                      ffi: widget.ffi,
                                      displayIndex: i,
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                ],
                                if (pi.isSupportMultiDisplay) ...[
                                  _FullscreenPillChip(
                                    label: isZh ? '全屏合显' : 'All',
                                    active: curDisplay == kAllDisplayValue,
                                    onTap: () => switchKapiRemoteDisplay(
                                      peerId: widget.peerId,
                                      ffi: widget.ffi,
                                      displayIndex: kAllDisplayValue,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                Container(
                                  width: 1,
                                  height: 14,
                                  color: Colors.white.withOpacity(0.14),
                                ),
                                const SizedBox(width: 6),
                              ],
                              KapiSessionSignalPill(
                                qualityMonitorModel:
                                    widget.ffi.qualityMonitorModel,
                                startedAt: widget.startedAt,
                                darkSurface: true,
                                onTap: () async {
                                  if (widget.ffi.closed) return;
                                  await bind.sessionToggleOption(
                                    sessionId: widget.ffi.sessionId,
                                    value: 'show-quality-monitor',
                                  );
                                  if (widget.ffi.closed) return;
                                  await widget.ffi.qualityMonitorModel
                                      .checkShowQualityMonitor(
                                          widget.ffi.sessionId);
                                },
                              ),
                              const SizedBox(width: 4),
                              if (privacyOn)
                                Container(
                                  margin: const EdgeInsets.only(right: 4),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: p.dangerSoft,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.visibility_off_rounded,
                                        size: 12,
                                        color: p.danger,
                                      ),
                                      const SizedBox(width: 3),
                                      Text(
                                        isZh ? '防窥' : 'Privacy',
                                        maxLines: 1,
                                        softWrap: false,
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w600,
                                          color: p.danger,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              _FullscreenPillButton(
                                key: _controlCenterBtnKey,
                                icon: Icons.tune_rounded,
                                label: isZh ? '控制中心' : 'Control',
                                highlighted: _menuOpen,
                                onTap: _openControlCenter,
                              ),
                              const SizedBox(width: 4),
                              _FullscreenIconToggle(
                                tooltip: _pinned
                                    ? (isZh ? '取消固定悬浮条' : 'Unpin bar')
                                    : (isZh ? '固定悬浮条' : 'Pin bar'),
                                icon: _pinned
                                    ? Icons.push_pin_rounded
                                    : Icons.push_pin_outlined,
                                active: _pinned,
                                onTap: () {
                                  setState(() => _pinned = !_pinned);
                                  if (!_pinned) _scheduleAutoHide();
                                },
                              ),
                              const SizedBox(width: 2),
                              _FullscreenIconToggle(
                                tooltip: isZh
                                    ? '退出全屏'
                                    : kapiTranslate('Exit Fullscreen'),
                                icon: Icons.fullscreen_exit_rounded,
                                active: false,
                                onTap: widget.onExitFullscreen,
                              ),
                            ],
                          );
                        }),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _FullscreenPillChip extends StatelessWidget {
  final String label;
  final bool active;
  final VoidCallback onTap;

  const _FullscreenPillChip({
    required this.label,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          height: 24,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active
                ? const Color(0xFF3B82F6)
                : Colors.white.withOpacity(0.08),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            label,
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              fontSize: 11,
              fontWeight: active ? FontWeight.w600 : FontWeight.w500,
              color: active ? Colors.white : const Color(0xFFCBD5E1),
            ),
          ),
        ),
      ),
    );
  }
}

class _FullscreenPillButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool highlighted;
  final VoidCallback onTap;

  const _FullscreenPillButton({
    Key? key,
    required this.icon,
    required this.label,
    required this.highlighted,
    required this.onTap,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          height: 24,
          padding: const EdgeInsets.symmetric(horizontal: 9),
          decoration: BoxDecoration(
            color: highlighted
                ? const Color(0xFF3B82F6)
                : Colors.white.withOpacity(0.10),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13, color: Colors.white),
              const SizedBox(width: 4),
              Text(
                label,
                maxLines: 1,
                softWrap: false,
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FullscreenIconToggle extends StatelessWidget {
  final String tooltip;
  final IconData icon;
  final bool active;
  final VoidCallback onTap;

  const _FullscreenIconToggle({
    required this.tooltip,
    required this.icon,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            width: 24,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: active
                  ? const Color(0xFF3B82F6).withOpacity(0.28)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              icon,
              size: 14,
              color: active
                  ? const Color(0xFF93C5FD)
                  : const Color(0xFFCBD5E1),
            ),
          ),
        ),
      ),
    );
  }
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_orientation_controller.dart';
import 'package:flutter_hbb/models/model.dart';

/// Supported mobile quick-FPS presets (bounded by server `video_qos::MAX_FPS = 120`).
const List<int> kMobileQuickFpsPresets = <int>[30, 60, 120];

/// Snapshot of compact performance metrics for [MacPerfCapsule].
class MacPerfCapsuleMetrics {
  final int? rttMs;
  final String? fpsText;
  final String? codec;
  final String? speed;
  final String? routeLabel;
  final bool? isDirect;
  final int targetFps;
  final String viewStyle;

  const MacPerfCapsuleMetrics({
    this.rttMs,
    this.fpsText,
    this.codec,
    this.speed,
    this.routeLabel,
    this.isDirect,
    this.targetFps = 60,
    this.viewStyle = kRemoteViewStyleAdaptive,
  });

  factory MacPerfCapsuleMetrics.fromQualityMonitor(
    QualityMonitorModel model, {
    int targetFps = 60,
    String viewStyle = kRemoteViewStyleAdaptive,
  }) {
    final data = model.data;
    final rttRaw = data.delay?.trim() ?? '';
    final rttMatch = RegExp(r'\d+').firstMatch(rttRaw);
    final rttMs = rttMatch != null ? int.tryParse(rttMatch.group(0)!) : null;

    final fpsRaw = data.fps?.trim() ?? '';
    final fpsFirst = fpsRaw.isEmpty ? null : fpsRaw.split(RegExp(r'\s+')).first;
    final route = model.connectionRoute;

    return MacPerfCapsuleMetrics(
      rttMs: rttMs,
      fpsText: fpsFirst,
      codec: data.codecFormat?.trim().isNotEmpty == true ? data.codecFormat : null,
      speed: data.speed?.trim().isNotEmpty == true ? data.speed : null,
      routeLabel: route?.label,
      isDirect: route?.isDirect,
      targetFps: targetFps,
      viewStyle: viewStyle,
    );
  }

  Color get indicatorColor {
    final ms = rttMs;
    if (ms == null) return const Color(0xFF4ADE80);
    if (ms <= 45) return const Color(0xFF22C55E);
    if (ms <= 110) return const Color(0xFFF59E0B);
    return const Color(0xFFEF4444);
  }

  String get compactLabel {
    final rttPart = rttMs != null ? '${rttMs}ms' : '--ms';
    final fpsPart = (fpsText != null && fpsText!.isNotEmpty)
        ? '${fpsText}fps'
        : '${targetFps}fps';
    return '$rttPart · $fpsPart';
  }
}

/// Compact UU-style top-right latency/FPS capsule with optional temporary
/// orientation override badge and 1-tap popover for quick `30 / 60 / 120 fps`
/// and full-screen view switching.
class MacPerfCapsule extends StatefulWidget {
  final MacPerfCapsuleMetrics metrics;
  final MacOrientationController? orientationController;
  final ValueChanged<int>? onSelectFps;
  final ValueChanged<String>? onSelectViewStyle;
  final VoidCallback? onToggleDetailedMonitor;
  final bool detailedMonitorVisible;
  final double topOffset;
  final MacGestureActionSink? sink;

  const MacPerfCapsule({
    super.key,
    required this.metrics,
    this.orientationController,
    this.onSelectFps,
    this.onSelectViewStyle,
    this.onToggleDetailedMonitor,
    this.detailedMonitorVisible = false,
    this.topOffset = 8.0,
    this.sink,
  });

  @override
  State<MacPerfCapsule> createState() => _MacPerfCapsuleState();
}

class _MacPerfCapsuleState extends State<MacPerfCapsule> {
  bool _expanded = false;

  void _toggleExpanded() {
    widget.sink?.triggerHaptic(MacHapticType.selection);
    setState(() => _expanded = !_expanded);
  }

  void _closePopover() {
    if (_expanded) {
      setState(() => _expanded = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final oriCtrl = widget.orientationController;
    final overrideLabel = oriCtrl?.temporaryOverrideLabel;

    return Stack(
      fit: StackFit.expand,
      children: [
        if (_expanded)
          Positioned.fill(
            child: GestureDetector(
              key: const ValueKey('mac-perf-capsule-backdrop'),
              behavior: HitTestBehavior.opaque,
              onTap: _closePopover,
            ),
          ),
        Positioned(
          top: widget.topOffset,
          right: 10,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (overrideLabel != null)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: Material(
                        color: const Color(0xD92B2111),
                        shape: StadiumBorder(
                          side: BorderSide(
                            color: const Color(0xFFF59E0B).withOpacity(0.55),
                            width: 0.8,
                          ),
                        ),
                        child: InkWell(
                          key: const ValueKey('mac-temp-orientation-badge'),
                          onTap: () {
                            widget.sink?.triggerHaptic(MacHapticType.selection);
                            unawaited(oriCtrl?.clearTemporaryOverride());
                          },
                          customBorder: const StadiumBorder(),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.screen_rotation_rounded,
                                  size: 11,
                                  color: Color(0xFFFBBF24),
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  overrideLabel,
                                  style: const TextStyle(
                                    color: Color(0xFFFDE68A),
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    height: 1.1,
                                  ),
                                ),
                                const SizedBox(width: 3),
                                const Icon(
                                  Icons.close_rounded,
                                  size: 11,
                                  color: Color(0xFFFBBF24),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  Material(
                    color: const Color(0xB80E1118),
                    shape: StadiumBorder(
                      side: BorderSide(
                        color: Colors.white.withOpacity(0.14),
                        width: 0.8,
                      ),
                    ),
                    child: InkWell(
                      key: const ValueKey('mac-perf-capsule-pill'),
                      onTap: _toggleExpanded,
                      customBorder: const StadiumBorder(),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 4.5,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 6.5,
                              height: 6.5,
                              decoration: BoxDecoration(
                                color: widget.metrics.indicatorColor,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Text(
                              widget.metrics.compactLabel,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                fontFeatures: [FontFeature.tabularFigures()],
                                height: 1.1,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              if (_expanded)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: _buildPopover(),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPopover() {
    final m = widget.metrics;
    return Material(
      key: const ValueKey('mac-perf-capsule-popover'),
      color: const Color(0xEB151923),
      borderRadius: BorderRadius.circular(12),
      elevation: 10,
      child: Container(
        width: 232,
        padding: const EdgeInsets.all(11),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: Colors.white.withOpacity(0.12),
            width: 0.8,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Text(
                  m.routeLabel ?? '远控链路',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.92),
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                if (m.codec != null)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: const Color(0xFF23293A),
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      m.codec!,
                      style: const TextStyle(
                        color: Color(0xFF93C5FD),
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
              ],
            ),
            if (m.speed != null) ...[
              const SizedBox(height: 4),
              Text(
                '码率 ${m.speed}',
                style: TextStyle(
                  color: Colors.white.withOpacity(0.6),
                  fontSize: 11,
                ),
              ),
            ],
            if (widget.onSelectFps != null) ...[
              const SizedBox(height: 9),
              Text(
                '目标帧率',
                style: TextStyle(
                  color: Colors.white.withOpacity(0.68),
                  fontSize: 11,
                ),
              ),
              const SizedBox(height: 5),
              Row(
                children: [
                  for (final fps in kMobileQuickFpsPresets)
                    Expanded(
                      child: Padding(
                        padding: EdgeInsets.only(
                          right: fps == kMobileQuickFpsPresets.last ? 0 : 6,
                        ),
                        child: _pillButton(
                          key: ValueKey('mac-perf-fps-$fps'),
                          label: '${fps}fps',
                          selected: m.targetFps == fps,
                          onTap: () {
                            widget.sink?.triggerHaptic(MacHapticType.selection);
                            widget.onSelectFps!(fps);
                            _closePopover();
                          },
                        ),
                      ),
                    ),
                ],
              ),
            ],
            if (widget.onSelectViewStyle != null) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: _pillButton(
                      key: const ValueKey('mac-perf-style-adaptive'),
                      label: '自适应',
                      selected: m.viewStyle == kRemoteViewStyleAdaptive,
                      onTap: () {
                        widget.sink?.triggerHaptic(MacHapticType.selection);
                        widget.onSelectViewStyle!(kRemoteViewStyleAdaptive);
                        _closePopover();
                      },
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: _pillButton(
                      key: const ValueKey('mac-perf-style-fill'),
                      label: '满屏铺满',
                      selected: m.viewStyle == kRemoteViewStyleFill,
                      onTap: () {
                        widget.sink?.triggerHaptic(MacHapticType.selection);
                        widget.onSelectViewStyle!(kRemoteViewStyleFill);
                        _closePopover();
                      },
                    ),
                  ),
                ],
              ),
            ],
            if (widget.onToggleDetailedMonitor != null) ...[
              const SizedBox(height: 8),
              InkWell(
                key: const ValueKey('mac-perf-toggle-detailed'),
                onTap: () {
                  widget.sink?.triggerHaptic(MacHapticType.selection);
                  widget.onToggleDetailedMonitor!();
                  _closePopover();
                },
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Icon(
                        widget.detailedMonitorVisible
                            ? Icons.visibility_off_outlined
                            : Icons.analytics_outlined,
                        size: 14,
                        color: Colors.white.withOpacity(0.72),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        widget.detailedMonitorVisible
                            ? '隐藏详细诊断面板'
                            : '展开详细诊断面板',
                        style: TextStyle(
                          color: Colors.white.withOpacity(0.78),
                          fontSize: 11.5,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _pillButton({
    Key? key,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Material(
      color: selected ? const Color(0xFF3370FF) : const Color(0xFF232836),
      borderRadius: BorderRadius.circular(7),
      child: InkWell(
        key: key,
        onTap: onTap,
        borderRadius: BorderRadius.circular(7),
        child: Container(
          height: 28,
          alignment: Alignment.center,
          child: Text(
            label,
            style: TextStyle(
              color: selected ? Colors.white : Colors.white.withOpacity(0.84),
              fontSize: 11.5,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}

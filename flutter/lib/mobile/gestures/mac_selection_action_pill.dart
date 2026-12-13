import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';

/// Pure layout placement for the floating selection action pill.
@immutable
class MacSelectionPillPlacement {
  final Offset topLeft;
  final bool placedAbove;
  final double pointerOffsetX;

  const MacSelectionPillPlacement({
    required this.topLeft,
    required this.placedAbove,
    required this.pointerOffsetX,
  });
}

/// Computes a safe screen-local position for [MacSelectionActionPill] centered
/// horizontally over the selection midpoint and placed above [selectionTopY]
/// (flipping below [selectionBottomY] when there is not enough vertical room).
MacSelectionPillPlacement computeSelectionPillPlacement({
  required Offset anchor,
  required double selectionTopY,
  required double selectionBottomY,
  required Size viewportSize,
  required EdgeInsets safePadding,
  required Size pillSize,
  double verticalGap = 14.0,
  double edgeMargin = 10.0,
  double pointerEdgeInset = 18.0,
}) {
  final minX = safePadding.left + edgeMargin;
  final maxX = math.max(
    minX,
    viewportSize.width - safePadding.right - edgeMargin - pillSize.width,
  );
  final minY = safePadding.top + edgeMargin;
  final maxY = math.max(
    minY,
    viewportSize.height - safePadding.bottom - edgeMargin - pillSize.height,
  );

  final idealLeft = anchor.dx - pillSize.width / 2;
  final left = idealLeft.clamp(minX, maxX).toDouble();

  final aboveTop = selectionTopY - verticalGap - pillSize.height;
  final belowTop = selectionBottomY + verticalGap;

  bool placedAbove;
  double top;
  if (aboveTop >= minY) {
    placedAbove = true;
    top = aboveTop.clamp(minY, maxY).toDouble();
  } else if (belowTop <= maxY) {
    placedAbove = false;
    top = belowTop.clamp(minY, maxY).toDouble();
  } else {
    // Tight viewport fallback: pick whichever side clips less.
    final aboveClip = (minY - aboveTop).abs();
    final belowClip = (belowTop - maxY).abs();
    placedAbove = aboveClip <= belowClip;
    top = (placedAbove ? aboveTop : belowTop).clamp(minY, maxY).toDouble();
  }

  final maxArrowX = math.max(pointerEdgeInset, pillSize.width - pointerEdgeInset);
  final pointerOffsetX =
      (anchor.dx - left).clamp(pointerEdgeInset, maxArrowX).toDouble();

  return MacSelectionPillPlacement(
    topLeft: Offset(left, top),
    placedAbove: placedAbove,
    pointerOffsetX: pointerOffsetX,
  );
}

/// Compact iOS-style floating action pill rendered right above a completed
/// magnifier text selection.
///
/// Only the pill box itself intercepts touch events; taps anywhere outside pass
/// straight through to the remote canvas and immediately dismiss the pill.
class MacSelectionActionPill extends StatefulWidget {
  static const double kPillHeight = 40.0;
  static const double kArrowHeight = 7.0;
  static const double kArrowWidth = 14.0;
  static const double kNormalPillWidth = 248.0;
  static const double kAutoCopiedPillWidth = 236.0;

  final MacSelectionActionMenuState menu;
  final Offset resolvedAnchor;
  final VoidCallback onCopy;
  final VoidCallback onPaste;
  final VoidCallback onCut;
  final VoidCallback onRightClick;
  final VoidCallback? onAutoDismiss;

  const MacSelectionActionPill({
    super.key,
    required this.menu,
    required this.resolvedAnchor,
    required this.onCopy,
    required this.onPaste,
    required this.onCut,
    required this.onRightClick,
    this.onAutoDismiss,
  });

  @override
  State<MacSelectionActionPill> createState() => _MacSelectionActionPillState();
}

class _MacSelectionActionPillState extends State<MacSelectionActionPill> {
  Timer? _dismissTimer;

  @override
  void initState() {
    super.initState();
    _scheduleDismiss();
  }

  @override
  void didUpdateWidget(covariant MacSelectionActionPill oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.menu, widget.menu) && oldWidget.menu != widget.menu) {
      _scheduleDismiss();
    }
  }

  void _scheduleDismiss() {
    _dismissTimer?.cancel();
    _dismissTimer = null;
    final cb = widget.onAutoDismiss;
    final delay = widget.menu.autoDismiss;
    if (cb != null && delay > Duration.zero) {
      _dismissTimer = Timer(delay, () {
        if (mounted) cb();
      });
    }
  }

  @override
  void dispose() {
    _dismissTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final menu = widget.menu;
    final resolvedAnchor = widget.resolvedAnchor;
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = Size(constraints.maxWidth, constraints.maxHeight);
        final safePad = MediaQuery.paddingOf(context);
        final pillWidth = menu.autoCopied
            ? MacSelectionActionPill.kAutoCopiedPillWidth
            : MacSelectionActionPill.kNormalPillWidth;
        final totalSize = Size(
          pillWidth,
          MacSelectionActionPill.kPillHeight +
              MacSelectionActionPill.kArrowHeight,
        );
        final topY = menu.selectionTopY ?? resolvedAnchor.dy;
        final bottomY = menu.selectionBottomY ?? resolvedAnchor.dy;

        final placement = computeSelectionPillPlacement(
          anchor: resolvedAnchor,
          selectionTopY: topY,
          selectionBottomY: bottomY,
          viewportSize: viewport,
          safePadding: safePad,
          pillSize: totalSize,
        );

        final pillBody = _buildPillBody(pillWidth);
        final arrow = CustomPaint(
          size: const Size(
            MacSelectionActionPill.kArrowWidth,
            MacSelectionActionPill.kArrowHeight,
          ),
          painter: _SelectionPillArrowPainter(
            pointingDown: placement.placedAbove,
            fillColor: const Color(0xEB181B24),
            borderColor: const Color(0x3DFFFFFF),
          ),
        );

        return Stack(
          fit: StackFit.expand,
          children: [
            Positioned(
              left: placement.topLeft.dx,
              top: placement.topLeft.dy,
              width: pillWidth,
              height: totalSize.height,
              child: Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: (_) {},
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (!placement.placedAbove)
                      Padding(
                        padding: EdgeInsets.only(
                          left: (placement.pointerOffsetX -
                                  MacSelectionActionPill.kArrowWidth / 2)
                              .clamp(
                            10.0,
                            pillWidth -
                                MacSelectionActionPill.kArrowWidth -
                                10.0,
                          ),
                        ),
                        child: arrow,
                      ),
                    pillBody,
                    if (placement.placedAbove)
                      Padding(
                        padding: EdgeInsets.only(
                          left: (placement.pointerOffsetX -
                                  MacSelectionActionPill.kArrowWidth / 2)
                              .clamp(
                            10.0,
                            pillWidth -
                                MacSelectionActionPill.kArrowWidth -
                                10.0,
                          ),
                        ),
                        child: arrow,
                      ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildPillBody(double width) {
    final menu = widget.menu;
    return Container(
      key: const ValueKey('mac-selection-action-pill'),
      width: width,
      height: MacSelectionActionPill.kPillHeight,
      padding: const EdgeInsets.symmetric(horizontal: 5),
      decoration: BoxDecoration(
        color: const Color(0xEB181B24),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(
          color: const Color(0x3DFFFFFF),
          width: 1,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.42),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Row(
        children: menu.autoCopied
            ? [
                _AutoCopiedBadge(
                  key: const ValueKey('mac-selection-action-auto-copied'),
                  onTap: widget.onCopy,
                ),
                _divider(),
                Expanded(
                  child: _PillActionButton(
                    key: const ValueKey('mac-selection-action-paste'),
                    label: '粘贴',
                    onTap: widget.onPaste,
                  ),
                ),
                _divider(),
                Expanded(
                  child: _PillActionButton(
                    key: const ValueKey('mac-selection-action-right-click'),
                    label: '右键',
                    onTap: widget.onRightClick,
                  ),
                ),
              ]
            : [
                _PrimaryCopyButton(
                  key: const ValueKey('mac-selection-action-copy'),
                  onTap: widget.onCopy,
                ),
                const SizedBox(width: 2),
                Expanded(
                  child: _PillActionButton(
                    key: const ValueKey('mac-selection-action-paste'),
                    label: '粘贴',
                    onTap: widget.onPaste,
                  ),
                ),
                _divider(),
                Expanded(
                  child: _PillActionButton(
                    key: const ValueKey('mac-selection-action-cut'),
                    label: '剪切',
                    onTap: widget.onCut,
                  ),
                ),
                _divider(),
                Expanded(
                  child: _PillActionButton(
                    key: const ValueKey('mac-selection-action-right-click'),
                    label: '右键',
                    onTap: widget.onRightClick,
                  ),
                ),
              ],
      ),
    );
  }

  Widget _divider() {
    return Container(
      width: 0.8,
      height: 16,
      color: const Color(0x26FFFFFF),
    );
  }
}

class _PrimaryCopyButton extends StatelessWidget {
  final VoidCallback onTap;

  const _PrimaryCopyButton({super.key, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 11),
        decoration: BoxDecoration(
          color: const Color(0xFF2563EB),
          borderRadius: BorderRadius.circular(9),
        ),
        alignment: Alignment.center,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: const [
            Icon(
              Icons.content_copy_rounded,
              size: 13.5,
              color: Colors.white,
            ),
            SizedBox(width: 4),
            Text(
              '复制',
              style: TextStyle(
                color: Colors.white,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                decoration: TextDecoration.none,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AutoCopiedBadge extends StatelessWidget {
  final VoidCallback onTap;

  const _AutoCopiedBadge({super.key, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: const Color(0x2E10B981),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
            color: const Color(0x6610B981),
            width: 0.9,
          ),
        ),
        alignment: Alignment.center,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: const [
            Icon(
              Icons.check_rounded,
              size: 14,
              color: Color(0xFF34D399),
            ),
            SizedBox(width: 4),
            Text(
              '已复制',
              style: TextStyle(
                color: Color(0xFF6EE7B7),
                fontSize: 12,
                fontWeight: FontWeight.w600,
                decoration: TextDecoration.none,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PillActionButton extends StatelessWidget {
  final String label;
  final VoidCallback onTap;

  const _PillActionButton({
    super.key,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: 32,
        alignment: Alignment.center,
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Color(0xFFF1F5F9),
            fontSize: 12.5,
            fontWeight: FontWeight.w500,
            decoration: TextDecoration.none,
          ),
        ),
      ),
    );
  }
}

class _SelectionPillArrowPainter extends CustomPainter {
  final bool pointingDown;
  final Color fillColor;
  final Color borderColor;

  const _SelectionPillArrowPainter({
    required this.pointingDown,
    required this.fillColor,
    required this.borderColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path();
    if (pointingDown) {
      path
        ..moveTo(0, 0)
        ..lineTo(size.width / 2, size.height)
        ..lineTo(size.width, 0)
        ..close();
    } else {
      path
        ..moveTo(0, size.height)
        ..lineTo(size.width / 2, 0)
        ..lineTo(size.width, size.height)
        ..close();
    }
    canvas.drawPath(path, Paint()..color = fillColor);

    final edgePath = Path();
    if (pointingDown) {
      edgePath
        ..moveTo(0.5, 0)
        ..lineTo(size.width / 2, size.height - 0.5)
        ..lineTo(size.width - 0.5, 0);
    } else {
      edgePath
        ..moveTo(0.5, size.height)
        ..lineTo(size.width / 2, 0.5)
        ..lineTo(size.width - 0.5, size.height);
    }
    canvas.drawPath(
      edgePath,
      Paint()
        ..color = borderColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0,
    );
  }

  @override
  bool shouldRepaint(covariant _SelectionPillArrowPainter oldDelegate) =>
      oldDelegate.pointingDown != pointingDown ||
      oldDelegate.fillColor != fillColor ||
      oldDelegate.borderColor != borderColor;
}

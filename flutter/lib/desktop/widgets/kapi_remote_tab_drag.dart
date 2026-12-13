import 'dart:ui';

import 'package:flutter_hbb/consts.dart';

/// Describes another active remote-desktop window's screen-space frame and tab bar metadata
/// so a dragged remote tab can hit-test and re-dock (merge) into it.
class RemoteWindowTabBarTarget {
  final int windowId;
  final Rect windowFrame;
  final double tabBarHeight;
  final int tabCount;
  final String title;

  const RemoteWindowTabBarTarget({
    required this.windowId,
    required this.windowFrame,
    this.tabBarHeight = kDesktopRemoteTabBarHeight,
    required this.tabCount,
    this.title = '',
  });

  /// Returns the screen-space drop-zone rect for this window's top tab bar.
  ///
  /// [coordinateScale] is `devicePixelRatio` on Windows (where `getFrame()` returns
  /// physical pixels) and `1.0` on macOS/Linux (logical points).
  Rect dropZoneRect({
    double coordinateScale = 1.0,
    double verticalTolerance = 28.0,
  }) {
    final scaledTolerance = verticalTolerance * coordinateScale;
    final scaledTabHeight = tabBarHeight * coordinateScale;
    return Rect.fromLTRB(
      windowFrame.left,
      windowFrame.top - scaledTolerance,
      windowFrame.right,
      windowFrame.top + scaledTabHeight + scaledTolerance,
    );
  }

  Map<String, dynamic> toJson() => {
        'window_id': windowId,
        'left': windowFrame.left,
        'top': windowFrame.top,
        'width': windowFrame.width,
        'height': windowFrame.height,
        'tab_bar_height': tabBarHeight,
        'tab_count': tabCount,
        'title': title,
      };

  static RemoteWindowTabBarTarget? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final windowId = raw['window_id'];
    final left = raw['left'];
    final top = raw['top'];
    final width = raw['width'];
    final height = raw['height'];
    if (windowId is! int ||
        left is! num ||
        top is! num ||
        width is! num ||
        height is! num) {
      return null;
    }
    final tabBarHeight = raw['tab_bar_height'] is num
        ? (raw['tab_bar_height'] as num).toDouble()
        : kDesktopRemoteTabBarHeight;
    final tabCount = raw['tab_count'] is int ? raw['tab_count'] as int : 0;
    final title = (raw['title'] ?? '').toString();
    return RemoteWindowTabBarTarget(
      windowId: windowId,
      windowFrame: Rect.fromLTWH(
        left.toDouble(),
        top.toDouble(),
        width.toDouble(),
        height.toDouble(),
      ),
      tabBarHeight: tabBarHeight,
      tabCount: tabCount,
      title: title,
    );
  }
}

enum RemoteTabDropActionType {
  none,
  reorder,
  detachToNewWindow,
  mergeIntoWindow,
}

class RemoteTabDropAction {
  final RemoteTabDropActionType type;
  final int? targetWindowId;
  final String? targetWindowTitle;
  final int? targetTabIndex;

  const RemoteTabDropAction._({
    required this.type,
    this.targetWindowId,
    this.targetWindowTitle,
    this.targetTabIndex,
  });

  const RemoteTabDropAction.none()
      : this._(type: RemoteTabDropActionType.none);

  const RemoteTabDropAction.reorder(int targetTabIndex)
      : this._(
          type: RemoteTabDropActionType.reorder,
          targetTabIndex: targetTabIndex,
        );

  const RemoteTabDropAction.detachToNewWindow()
      : this._(type: RemoteTabDropActionType.detachToNewWindow);

  const RemoteTabDropAction.mergeIntoWindow({
    required int targetWindowId,
    String? targetWindowTitle,
  }) : this._(
          type: RemoteTabDropActionType.mergeIntoWindow,
          targetWindowId: targetWindowId,
          targetWindowTitle: targetWindowTitle,
        );

  @override
  bool operator ==(Object other) =>
      other is RemoteTabDropAction &&
      other.type == type &&
      other.targetWindowId == targetWindowId &&
      other.targetWindowTitle == targetWindowTitle &&
      other.targetTabIndex == targetTabIndex;

  @override
  int get hashCode => Object.hash(
        type,
        targetWindowId,
        targetWindowTitle,
        targetTabIndex,
      );

  @override
  String toString() =>
      'RemoteTabDropAction($type, targetWindowId: $targetWindowId, targetTabIndex: $targetTabIndex)';
}

/// Converts a pointer coordinate inside the source Flutter window into OS screen-frame units.
Offset mapWindowLocalPointerToScreenFrame({
  required Offset pointerInWindow,
  required Rect sourceWindowFrame,
  double coordinateScale = 1.0,
}) {
  return Offset(
    sourceWindowFrame.left + pointerInWindow.dx * coordinateScale,
    sourceWindowFrame.top + pointerInWindow.dy * coordinateScale,
  );
}

/// Resolves what happens when dragging a remote desktop tab.
///
/// Priority order:
/// 1. If pointer hovers over another active remote window's tab bar drop zone -> merge into it
///    (works for both multi-tab windows and detached single-tab windows!).
/// 2. Else if dragged vertically outside the current tab bar (`dy > detachVerticalThreshold`)
///    and the current window has > 1 tabs -> detach into a new independent window.
/// 3. Else if dragged horizontally inside the current tab bar with > 1 tabs -> reorder tab.
/// 4. Else -> no-op.
RemoteTabDropAction resolveRemoteTabDropAction({
  required int sourceWindowId,
  required int sourceTabCount,
  required int sourceTabIndex,
  required Offset dragStartLocal,
  required Offset dragCurrentLocal,
  required Rect? sourceWindowFrame,
  required List<RemoteWindowTabBarTarget> otherTargets,
  double coordinateScale = 1.0,
  double detachVerticalThreshold = 42.0,
  double reorderTabStride = 148.0,
  double dropVerticalTolerance = 28.0,
}) {
  if (sourceWindowFrame != null && otherTargets.isNotEmpty) {
    final screenPointer = mapWindowLocalPointerToScreenFrame(
      pointerInWindow: dragCurrentLocal,
      sourceWindowFrame: sourceWindowFrame,
      coordinateScale: coordinateScale,
    );
    for (final target in otherTargets) {
      if (target.windowId == sourceWindowId) continue;
      final zone = target.dropZoneRect(
        coordinateScale: coordinateScale,
        verticalTolerance: dropVerticalTolerance,
      );
      if (zone.contains(screenPointer)) {
        return RemoteTabDropAction.mergeIntoWindow(
          targetWindowId: target.windowId,
          targetWindowTitle: target.title,
        );
      }
    }
  }

  final dx = dragCurrentLocal.dx - dragStartLocal.dx;
  final dy = (dragCurrentLocal.dy - dragStartLocal.dy).abs();

  if (dy > detachVerticalThreshold) {
    if (sourceTabCount > 1) {
      return const RemoteTabDropAction.detachToNewWindow();
    }
    return const RemoteTabDropAction.none();
  }

  if (sourceTabCount > 1 && dx.abs() >= reorderTabStride * 0.45) {
    final rawSteps = (dx / reorderTabStride).round();
    final steps = rawSteps == 0 ? (dx > 0 ? 1 : -1) : rawSteps;
    final targetIndex = (sourceTabIndex + steps).clamp(0, sourceTabCount - 1);
    if (targetIndex != sourceTabIndex) {
      return RemoteTabDropAction.reorder(targetIndex);
    }
  }

  return const RemoteTabDropAction.none();
}

/// Callback contract injected by `RemoteTabPage` into `DesktopTab` for bidirectional
/// remote tab drag (reorder, tear-off to new window, and re-dock/merge into another window).
class RemoteTabDragHandler {
  final int Function() getWindowId;
  final Future<Rect?> Function() getOwnWindowFrame;
  final Future<List<RemoteWindowTabBarTarget>> Function() getOtherTargets;
  final Future<void> Function(int targetWindowId, bool active)
      setTargetDropHighlight;
  final void Function(int oldIndex, int newIndex) onReorderTab;
  final Future<void> Function(String peerId) onDetachTab;
  final Future<void> Function(String peerId, int targetWindowId)
      onMergeTabToWindow;

  const RemoteTabDragHandler({
    required this.getWindowId,
    required this.getOwnWindowFrame,
    required this.getOtherTargets,
    required this.setTargetDropHighlight,
    required this.onReorderTab,
    required this.onDetachTab,
    required this.onMergeTabToWindow,
  });
}

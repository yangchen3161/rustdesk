import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/desktop/widgets/kapi_remote_tab_drag.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';

void main() {
  group('RemoteWindowTabBarTarget & resolveRemoteTabDropAction', () {
    test('JSON round-trip preserves frame, tab bar height, count, and title',
        () {
      const target = RemoteWindowTabBarTarget(
        windowId: 7,
        windowFrame: Rect.fromLTWH(120, 80, 1280, 760),
        tabBarHeight: 36,
        tabCount: 2,
        title: 'MacBook Pro +1',
      );
      final parsed = RemoteWindowTabBarTarget.fromJson(target.toJson());
      expect(parsed, isNotNull);
      expect(parsed!.windowId, 7);
      expect(parsed.windowFrame, const Rect.fromLTWH(120, 80, 1280, 760));
      expect(parsed.tabBarHeight, 36);
      expect(parsed.tabCount, 2);
      expect(parsed.title, 'MacBook Pro +1');
    });

    test('detaches tab into new window when dragged vertically from multi-tab bar',
        () {
      final action = resolveRemoteTabDropAction(
        sourceWindowId: 1,
        sourceTabCount: 2,
        sourceTabIndex: 1,
        dragStartLocal: const Offset(220, 18),
        dragCurrentLocal: const Offset(230, 96),
        sourceWindowFrame: const Rect.fromLTWH(100, 100, 1200, 800),
        otherTargets: const [],
      );
      expect(action, const RemoteTabDropAction.detachToNewWindow());
    });

    test('does not detach a single-tab window when dropped into empty space',
        () {
      final action = resolveRemoteTabDropAction(
        sourceWindowId: 2,
        sourceTabCount: 1,
        sourceTabIndex: 0,
        dragStartLocal: const Offset(150, 18),
        dragCurrentLocal: const Offset(160, 110),
        sourceWindowFrame: const Rect.fromLTWH(600, 200, 1000, 700),
        otherTargets: const [],
      );
      expect(action, const RemoteTabDropAction.none());
    });

    test('merges detached single-tab window back into another remote tab bar',
        () {
      const targetWindow = RemoteWindowTabBarTarget(
        windowId: 1,
        windowFrame: Rect.fromLTWH(100, 100, 1200, 800),
        tabBarHeight: 35,
        tabCount: 2,
        title: '研发 Mac mini +1',
      );
      // Source window is positioned to the right at x=900, y=300.
      // Pointer moved left/up to local (-400, -185) => screen (500, 115), inside target's tab bar!
      final action = resolveRemoteTabDropAction(
        sourceWindowId: 2,
        sourceTabCount: 1,
        sourceTabIndex: 0,
        dragStartLocal: const Offset(140, 18),
        dragCurrentLocal: const Offset(-400, -185),
        sourceWindowFrame: const Rect.fromLTWH(900, 300, 960, 640),
        otherTargets: const [targetWindow],
      );
      expect(
        action,
        const RemoteTabDropAction.mergeIntoWindow(
          targetWindowId: 1,
          targetWindowTitle: '研发 Mac mini +1',
        ),
      );
    });

    test(
        'prioritizes merge over detach when dragging from a multi-tab window onto another remote tab bar',
        () {
      const targetWindow = RemoteWindowTabBarTarget(
        windowId: 3,
        windowFrame: Rect.fromLTWH(100, 400, 1200, 700),
        tabBarHeight: 35,
        tabCount: 1,
        title: 'Windows 工作站',
      );
      // Dragged straight down into targetWindow's top tab bar (screen y = 415).
      final action = resolveRemoteTabDropAction(
        sourceWindowId: 1,
        sourceTabCount: 3,
        sourceTabIndex: 2,
        dragStartLocal: const Offset(300, 18),
        dragCurrentLocal: const Offset(300, 315),
        sourceWindowFrame: const Rect.fromLTWH(100, 100, 1200, 700),
        otherTargets: const [targetWindow],
      );
      expect(
        action,
        const RemoteTabDropAction.mergeIntoWindow(
          targetWindowId: 3,
          targetWindowTitle: 'Windows 工作站',
        ),
      );
    });

    test('handles Windows high-DPI physical frame coordinates via coordinateScale',
        () {
      // Windows 200% scaling: window frames are in physical px, pointer is logical px.
      const targetWindow = RemoteWindowTabBarTarget(
        windowId: 4,
        windowFrame: Rect.fromLTWH(200, 200, 2400, 1400),
        tabBarHeight: 35,
        tabCount: 1,
        title: 'Win11-GPU',
      );
      // Source window at physical (1000, 600). Logical pointer (-200, -185) * 2.0 =>
      // screen (1000 - 400, 600 - 370) = (600, 230), inside target top tab bar [200..270+56].
      final action = resolveRemoteTabDropAction(
        sourceWindowId: 5,
        sourceTabCount: 1,
        sourceTabIndex: 0,
        dragStartLocal: const Offset(100, 18),
        dragCurrentLocal: const Offset(-200, -185),
        sourceWindowFrame: const Rect.fromLTWH(1000, 600, 1600, 1000),
        otherTargets: const [targetWindow],
        coordinateScale: 2.0,
      );
      expect(
        action,
        const RemoteTabDropAction.mergeIntoWindow(
          targetWindowId: 4,
          targetWindowTitle: 'Win11-GPU',
        ),
      );
    });

    test('reorders tabs horizontally inside the tab bar', () {
      final moveRight = resolveRemoteTabDropAction(
        sourceWindowId: 1,
        sourceTabCount: 3,
        sourceTabIndex: 0,
        dragStartLocal: const Offset(80, 18),
        dragCurrentLocal: const Offset(240, 22),
        sourceWindowFrame: const Rect.fromLTWH(100, 100, 1200, 800),
        otherTargets: const [],
      );
      expect(moveRight, const RemoteTabDropAction.reorder(1));

      final moveLeft = resolveRemoteTabDropAction(
        sourceWindowId: 1,
        sourceTabCount: 3,
        sourceTabIndex: 2,
        dragStartLocal: const Offset(400, 18),
        dragCurrentLocal: const Offset(90, 16),
        sourceWindowFrame: const Rect.fromLTWH(100, 100, 1200, 800),
        otherTargets: const [],
      );
      expect(moveLeft, const RemoteTabDropAction.reorder(0));
    });
  });

  group('DesktopTabController reorder & insertIndex', () {
    TabInfo makeTab(String key) => TabInfo(
          key: key,
          label: key,
          page: SizedBox(key: ValueKey(key)),
        );

    test('add supports insertIndex and reorder preserves active tab selection',
        () {
      final controller =
          DesktopTabController(tabType: DesktopTabType.remoteScreen);
      controller.add(makeTab('peer-a'));
      controller.add(makeTab('peer-b'));
      controller.add(makeTab('peer-c'), insertIndex: 1);

      expect(
        controller.state.value.tabs.map((e) => e.key).toList(),
        ['peer-a', 'peer-c', 'peer-b'],
      );
      expect(controller.state.value.selected, 1);
      expect(controller.state.value.selectedTabInfo.key, 'peer-c');

      // Reorder active tab 'peer-c' from index 1 -> 2.
      expect(controller.reorder(1, 2), isTrue);
      expect(
        controller.state.value.tabs.map((e) => e.key).toList(),
        ['peer-a', 'peer-b', 'peer-c'],
      );
      expect(controller.state.value.selected, 2);
      expect(controller.state.value.selectedTabInfo.key, 'peer-c');

      // Reorder non-active tab 'peer-a' from 0 -> 2; selected tab 'peer-c' shifts to index 1.
      expect(controller.reorder(0, 2), isTrue);
      expect(
        controller.state.value.tabs.map((e) => e.key).toList(),
        ['peer-b', 'peer-c', 'peer-a'],
      );
      expect(controller.state.value.selected, 1);
      expect(controller.state.value.selectedTabInfo.key, 'peer-c');

      // Invalid reorders return false cleanly.
      expect(controller.reorder(-1, 1), isFalse);
      expect(controller.reorder(0, 5), isFalse);
      expect(controller.reorder(1, 1), isFalse);
    });
  });
}

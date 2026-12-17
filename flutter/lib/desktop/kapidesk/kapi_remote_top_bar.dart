import 'dart:async';
import 'dart:math' as math;

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_remote_control_center.dart';
import 'package:flutter_hbb/desktop/pages/remote_page.dart';
import 'package:flutter_hbb/desktop/widgets/kapi_remote_tab_drag.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:get/get.dart';

/// UU-aligned 38px desktop remote window top tab bar.
///
/// Renders:
/// - Left macOS traffic-light clearance (or Windows app icon) + active device badge + security shield tooltip
/// - Curved browser-style multi-monitor tabs for the active device (plus on-demand All Displays tab)
/// - Compact tabs for additional connected devices in the same window (with drag reorder/detach/merge)
/// - `+` on-demand menu (All Displays, restore hidden displays, Windows virtual displays, merge, new device)
/// - Draggable window title spacer (drag to move, double-click to maximize)
/// - Fixed right cluster: relative mouse badge, live RTT signal + session timer pill, quick privacy & mute toggles,
///   `[控制中心]` button, and Windows window buttons.
class KapiRemoteTopBar extends StatefulWidget {
  final DesktopTabController tabController;
  final RemoteTabDragHandler? remoteTabDragHandler;
  final RxInt otherRemoteWindowsCount;
  final List<RemoteWindowTabBarTarget> Function() getCachedOtherTargets;
  final Future<void> Function(String key, int targetWindowId) onMergeTabToWindow;
  final Future<void> Function() onMergeAllRemoteTabsHere;
  final Future<bool> Function()? onWindowCloseButton;
  final DateTime Function(String peerId) getSessionStartTime;
  final bool isPipActive;
  final VoidCallback? onTogglePip;

  const KapiRemoteTopBar({
    Key? key,
    required this.tabController,
    required this.otherRemoteWindowsCount,
    required this.getCachedOtherTargets,
    required this.onMergeTabToWindow,
    required this.onMergeAllRemoteTabsHere,
    required this.getSessionStartTime,
    this.remoteTabDragHandler,
    this.onWindowCloseButton,
    this.isPipActive = false,
    this.onTogglePip,
  }) : super(key: key);

  @override
  State<KapiRemoteTopBar> createState() => _KapiRemoteTopBarState();
}

class _KapiRemoteTopBarState extends State<KapiRemoteTopBar> {
  final ScrollController _tabsScrollController = ScrollController();
  final GlobalKey _addBtnKey = GlobalKey();
  final GlobalKey _controlCenterBtnKey = GlobalKey();
  final Map<String, String> _peerLabelCache = {};
  int _lastDoubleTapMs = 0;
  bool _controlMenuOpen = false;
  bool _muteAudioLocal = false;
  String? _lastSyncedMutePeerId;
  VoidCallback? _dismissActiveOverlay;
  Worker? _fullscreenWorker;
  StreamSubscription<DesktopTabState>? _tabSub;
  String? _lastActivePeerId;

  bool get isZh => kapiTranslate('Login') == '登录';

  @override
  void initState() {
    super.initState();
    _fullscreenWorker = ever<bool>(stateGlobal.fullscreen, (_) {
      _dismissOverlays();
    });
    _tabSub = widget.tabController.state.listen((tabState) {
      final active = _activeRemotePage(tabState)?.id;
      if (active != _lastActivePeerId) {
        _lastActivePeerId = active;
        _dismissOverlays();
      }
      // Prune label cache for removed tabs so pooled windows don't accumulate entries.
      final validKeys = tabState.tabs.map((t) => t.key).toSet();
      _peerLabelCache.removeWhere((k, _) => !validKeys.contains(k));
    });
  }

  @override
  void dispose() {
    _dismissOverlays();
    _fullscreenWorker?.dispose();
    _tabSub?.cancel();
    _tabsScrollController.dispose();
    super.dispose();
  }

  void _dismissOverlays() {
    final dismiss = _dismissActiveOverlay;
    _dismissActiveOverlay = null;
    dismiss?.call();
  }

  String _cachedPeerLabel(String peerId) {
    return _peerLabelCache.putIfAbsent(peerId, () {
      try {
        final alias = bind.mainGetPeerOptionSync(id: peerId, key: 'alias');
        return getDesktopTabLabel(peerId, alias);
      } catch (_) {
        return peerId;
      }
    });
  }

  RemotePage? _activeRemotePage(DesktopTabState tabState) {
    if (tabState.tabs.isEmpty) return null;
    final idx = tabState.selected.clamp(0, tabState.tabs.length - 1);
    final page = tabState.tabs[idx].page;
    return page is RemotePage ? page : null;
  }

  void _syncMuteForFfi(String peerId, FFI? ffi) {
    if (ffi == null || ffi.closed) return;
    if (_lastSyncedMutePeerId == peerId) return;
    try {
      final muted = bind.sessionGetToggleOptionSync(
        sessionId: ffi.sessionId,
        arg: 'disable-audio',
      );
      _muteAudioLocal = muted;
      _lastSyncedMutePeerId = peerId;
    } catch (_) {}
  }

  void _handleTitleDoubleTap() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final elapsed = now - _lastDoubleTapMs;
    _lastDoubleTapMs = now;
    if (elapsed < bind.getDoubleClickTime()) {
      toggleMaximize(false).then((v) => stateGlobal.setMaximized(v));
    }
  }

  void _openControlCenter(RemotePage remotePage, FFI ffi) {
    if (ffi.closed || ffi.ffiModel.pi.isSet.isFalse) return;
    _dismissOverlays();
    final box =
        _controlCenterBtnKey.currentContext?.findRenderObject() as RenderBox?;
    final Rect anchorRect;
    if (box != null) {
      final pos = box.localToGlobal(Offset.zero);
      anchorRect = pos & box.size;
    } else {
      final size = MediaQuery.of(context).size;
      anchorRect = Rect.fromLTWH(size.width - 120, kKapiRemoteTabBarHeight, 100, 0);
    }
    _dismissActiveOverlay = showKapiControlCenterMenu(
      context: context,
      anchorRect: anchorRect,
      peerId: remotePage.id,
      ffi: ffi,
      onToggleFullscreen: () {
        stateGlobal.setFullscreen(!stateGlobal.fullscreen.value);
      },
      onCloseSession: () {
        final tab = widget.tabController.state.value.tabs
            .firstWhereOrNull((t) => t.key == remotePage.id);
        if (tab?.onTabCloseButton != null) {
          tab!.onTabCloseButton!();
        } else {
          widget.tabController.closeBy(remotePage.id);
        }
      },
      onMenuOpened: () {
        if (mounted) setState(() => _controlMenuOpen = true);
      },
      onMenuClosed: () {
        _dismissActiveOverlay = null;
        if (mounted) {
          setState(() {
            _controlMenuOpen = false;
            _lastSyncedMutePeerId = null;
          });
        }
      },
    );
  }

  void _openAddMenu(RemotePage? remotePage) {
    _dismissOverlays();
    final box = _addBtnKey.currentContext?.findRenderObject() as RenderBox?;
    final Offset anchor;
    if (box != null) {
      final pos = box.localToGlobal(Offset.zero);
      anchor = Offset(pos.dx, pos.dy + box.size.height + 4);
    } else {
      anchor = const Offset(240, kKapiRemoteTabBarHeight + 4);
    }
    final items = <KapiMenuActionItem>[];
    final ffi = remotePage?.ffiOrNull;
    if (remotePage != null &&
        ffi != null &&
        !ffi.closed &&
        ffi.ffiModel.pi.isSet.isTrue) {
      final pi = ffi.ffiModel.pi;
      final peerId = remotePage.id;
      final tabState = KapiRemoteDisplayTabsRegistry.of(peerId);
      final privacyState = PrivacyModeState.find(peerId);
      final canSwitch = privacyState.isEmpty ||
          allowDisplaySwitchInPrivacyMode(pi, privacyState.value);

      // On-demand All Displays (side-by-side merged view).
      if (pi.isSupportMultiDisplay && pi.displays.length > 1) {
        final isMerged = pi.currentDisplay == kAllDisplayValue;
        items.add(KapiMenuActionItem(
          label: isZh ? '全部屏幕（并排平铺）' : 'All Displays (Side-by-Side)',
          icon: Icons.view_column_outlined,
          checked: tabState.showAllDisplaysTab || isMerged,
          enabled: canSwitch,
          onTap: () => switchKapiRemoteDisplay(
            peerId: peerId,
            ffi: ffi,
            displayIndex: kAllDisplayValue,
          ),
        ));
      }

      // Restore any display tabs the user previously hid via ×.
      final hidden = tabState.hiddenDisplays.toList()..sort();
      for (final idx in hidden) {
        if (idx < 0 || idx >= pi.displays.length) continue;
        final d = pi.displays[idx];
        final label = d.isVirtualDisplayResolution
            ? (isZh ? '显示 虚拟屏 ${idx + 1}' : 'Show Virtual ${idx + 1}')
            : (isZh ? '显示 显示屏 ${idx + 1}' : 'Show Display ${idx + 1}');
        items.add(KapiMenuActionItem(
          label: label,
          subtitle:
              (d.width > 0 && d.height > 0) ? '${d.width}×${d.height}' : null,
          icon: Icons.desktop_windows_outlined,
          enabled: canSwitch,
          onTap: () => switchKapiRemoteDisplay(
            peerId: peerId,
            ffi: ffi,
            displayIndex: idx,
          ),
        ));
      }

      // Windows IDD virtual displays (RustDesk IDD & Amyuni IDD).
      if (showVirtualDisplayMenu(ffi)) {
        if (pi.isRustDeskIdd) {
          if (items.isNotEmpty) items.add(const KapiMenuActionItem.divider());
          for (var i = 0; i < kMaxVirtualDisplayCount; i++) {
            final vIdx = i + 1;
            final active = pi.RustDeskVirtualDisplays.contains(vIdx);
            items.add(KapiMenuActionItem(
              label: isZh ? '添加/切换 虚拟屏 $vIdx' : 'Virtual Display $vIdx',
              checked: active,
              enabled: privacyState.isEmpty,
              onTap: () {
                if (ffi.closed) return;
                bind.sessionToggleVirtualDisplay(
                  sessionId: ffi.sessionId,
                  index: vIdx,
                  on: !active,
                );
              },
            ));
          }
          if (pi.RustDeskVirtualDisplays.isNotEmpty) {
            items.add(KapiMenuActionItem(
              label: isZh ? '拔出全部虚拟屏' : kapiTranslate('Plug out all'),
              icon: Icons.eject_rounded,
              enabled: privacyState.isEmpty,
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
          if (items.isNotEmpty) items.add(const KapiMenuActionItem.divider());
          items.add(KapiMenuActionItem(
            label: isZh ? '添加虚拟屏（当前 $count 个）' : 'Add Virtual Display ($count)',
            icon: Icons.add_to_queue_rounded,
            enabled: privacyState.isEmpty && count < 4,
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
              label: isZh ? '拔出全部虚拟屏' : kapiTranslate('Plug out all'),
              icon: Icons.eject_rounded,
              enabled: privacyState.isEmpty,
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
    }

    if (widget.otherRemoteWindowsCount.value > 0) {
      if (items.isNotEmpty) items.add(const KapiMenuActionItem.divider());
      items.add(KapiMenuActionItem(
        label: isZh ? '合并所有远控标签到此窗口' : 'Merge all remote tabs here',
        icon: Icons.call_merge_rounded,
        onTap: () => unawaited(widget.onMergeAllRemoteTabsHere()),
      ));
    }

    if (items.isNotEmpty) items.add(const KapiMenuActionItem.divider());
    items.add(KapiMenuActionItem(
      label: isZh ? '连接新设备...' : 'Connect new device...',
      icon: Icons.add_to_queue_rounded,
      onTap: () {
        rustDeskWinManager.call(
          WindowType.Main,
          kWindowMainWindowOnTop,
          '',
        );
      },
    ));

    _showCompactPopoverMenu(
      anchor: anchor,
      ffi: ffi,
      items: items,
    );
  }

  void _openDisplayContextMenu({
    required Offset globalPos,
    required RemotePage remotePage,
    required FFI ffi,
    required KapiRemoteDisplayTabItem item,
  }) {
    if (ffi.closed || ffi.ffiModel.pi.isSet.isFalse) return;
    _dismissOverlays();
    final pi = ffi.ffiModel.pi;
    final peerId = remotePage.id;
    final tabState = KapiRemoteDisplayTabsRegistry.of(peerId);
    final privacyState = PrivacyModeState.find(peerId);
    final canSwitch = privacyState.isEmpty ||
        allowDisplaySwitchInPrivacyMode(pi, privacyState.value);

    final items = <KapiMenuActionItem>[];
    if (!item.isAllDisplays && pi.isSupportMultiDisplay) {
      items.add(KapiMenuActionItem(
        label: isZh ? '在独立窗口打开此屏幕' : 'Open Display in New Window',
        icon: Icons.open_in_new_rounded,
        enabled: canSwitch,
        onTap: () => openMonitorInNewTabOrWindow(item.displayIndex, peerId, pi),
      ));
    }
    if (pi.isSupportMultiDisplay &&
        pi.displays.length > 1 &&
        !item.isAllDisplays &&
        !tabState.showAllDisplaysTab) {
      items.add(KapiMenuActionItem(
        label: isZh ? '全部屏幕（并排平铺）' : 'All Displays (Side-by-Side)',
        icon: Icons.view_column_outlined,
        enabled: canSwitch,
        onTap: () => switchKapiRemoteDisplay(
          peerId: peerId,
          ffi: ffi,
          displayIndex: kAllDisplayValue,
        ),
      ));
    }
    if (widget.tabController.state.value.tabs.length > 1) {
      items.add(KapiMenuActionItem(
        label: isZh ? '移至独立窗口' : kapiTranslate('Move tab to new window'),
        icon: Icons.tab_unselected_rounded,
        onTap: () => unawaited(widget.remoteTabDragHandler?.onDetachTab(peerId)),
      ));
    }
    final otherTargets = widget.getCachedOtherTargets();
    if (otherTargets.isNotEmpty) {
      for (final target in otherTargets.take(3)) {
        final label = target.title.isNotEmpty ? target.title : '#${target.windowId}';
        items.add(KapiMenuActionItem(
          label: isZh ? '合并到「$label」' : 'Merge into "$label"',
          icon: Icons.call_merge_rounded,
          onTap: () =>
              unawaited(widget.onMergeTabToWindow(peerId, target.windowId)),
        ));
      }
    }
    items.add(KapiMenuActionItem(
      label: isZh ? '刷新画面' : kapiTranslate('Refresh'),
      icon: Icons.refresh_rounded,
      onTap: () {
        if (!ffi.closed) sessionRefreshVideo(ffi.sessionId, pi);
      },
    ));
    if (item.closable) {
      items.add(KapiMenuActionItem(
        label: item.isAllDisplays
            ? (isZh ? '关闭合屏标签' : 'Close All Displays tab')
            : (isZh ? '隐藏此屏幕标签' : 'Hide display tab'),
        icon: Icons.visibility_off_outlined,
        onTap: () => _handleCloseDisplayTab(remotePage, ffi, item),
      ));
    }
    items.add(const KapiMenuActionItem.divider());
    items.add(KapiMenuActionItem(
      label: isZh ? '断开此设备' : kapiTranslate('Close'),
      icon: Icons.power_settings_new_rounded,
      isDanger: true,
      onTap: () {
        final tab = widget.tabController.state.value.tabs
            .firstWhereOrNull((t) => t.key == peerId);
        if (tab?.onTabCloseButton != null) {
          tab!.onTabCloseButton!();
        } else {
          widget.tabController.closeBy(peerId);
        }
      },
    ));

    _showCompactPopoverMenu(anchor: globalPos, ffi: ffi, items: items);
  }

  void _handleCloseDisplayTab(
    RemotePage remotePage,
    FFI ffi,
    KapiRemoteDisplayTabItem item,
  ) {
    if (ffi.closed) return;
    final peerId = remotePage.id;
    final pi = ffi.ffiModel.pi;
    final tabState = KapiRemoteDisplayTabsRegistry.of(peerId);

    if (!item.closable) {
      final tab = widget.tabController.state.value.tabs
          .firstWhereOrNull((t) => t.key == peerId);
      if (tab?.onTabCloseButton != null) {
        tab!.onTabCloseButton!();
      } else {
        widget.tabController.closeBy(peerId);
      }
      return;
    }

    if (item.isAllDisplays) {
      if (pi.currentDisplay == kAllDisplayValue && pi.displays.isNotEmpty) {
        final fallback = tabState.resolveFallbackDisplay(
          closingDisplay: kAllDisplayValue,
          displayCount: pi.displays.length,
        );
        final switched = switchKapiRemoteDisplay(
          peerId: peerId,
          ffi: ffi,
          displayIndex: fallback,
        );
        if (!switched) return;
      }
      tabState.closeAllDisplaysTab();
      return;
    }

    if (pi.currentDisplay == item.displayIndex && pi.displays.isNotEmpty) {
      final fallback = tabState.resolveFallbackDisplay(
        closingDisplay: item.displayIndex,
        displayCount: pi.displays.length,
      );
      final switched = switchKapiRemoteDisplay(
        peerId: peerId,
        ffi: ffi,
        displayIndex: fallback,
      );
      if (!switched) return;
    }
    tabState.hideDisplayTab(item.displayIndex);
  }

  void _showCompactPopoverMenu({
    required Offset anchor,
    required FFI? ffi,
    required List<KapiMenuActionItem> items,
  }) {
    if (items.isEmpty) return;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;
    _dismissOverlays();

    OverlayEntry? entry;
    var dismissed = false;
    void dismiss() {
      if (dismissed) return;
      dismissed = true;
      if (identical(_dismissActiveOverlay, dismiss)) {
        _dismissActiveOverlay = null;
      }
      final removed = entry;
      entry = null;
      try {
        removed?.remove();
      } catch (_) {}
      try {
        removed?.dispose();
      } catch (_) {}
      if (ffi != null && !ffi.closed) {
        try {
          ffi.inputModel.refreshMousePos();
        } catch (_) {}
      }
    }

    _dismissActiveOverlay = dismiss;
    entry = OverlayEntry(
      builder: (ctx) => _KapiCompactPopoverOverlay(
        anchor: anchor,
        ffi: ffi,
        items: items,
        onDismiss: dismiss,
      ),
    );
    overlay.insert(entry!);
  }

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    return Container(
      key: const Key('kapi_remote_top_bar'),
      height: kKapiRemoteTabBarHeight,
      decoration: BoxDecoration(
        color: p.windowBg,
        border: Border(bottom: BorderSide(color: p.border, width: 0.9)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final barWidth = constraints.maxWidth;

          return Obx(() {
            final tabState = widget.tabController.state.value;
            final tabs = tabState.tabs;
            final activeIdx = tabs.isEmpty
                ? 0
                : tabState.selected.clamp(0, tabs.length - 1);
            final activePage = _activeRemotePage(tabState);
            final isMultiDevice = tabs.length > 1;
            final relMouseActive = activePage != null &&
                (stateGlobal.relativeMouseModeState[activePage.id] ?? false);

            // Compute exact remaining horizontal budget after fixed OS chrome
            // and active relative-mouse badge so RenderFlex overflow is
            // impossible across all widths >= 300px on macOS and Windows.
            final leadingW = isMacOS
                ? 78.0
                : (!kUseCompatibleUiMode ? 34.0 : 8.0);
            final trailingChromeW =
                (!isMacOS && !kUseCompatibleUiMode) ? 119.0 : 8.0;
            final relChipIconOnly = barWidth < 560;
            final relChipW =
                relMouseActive ? (relChipIconOnly ? 32.0 : 84.0) : 0.0;
            final effectiveW = barWidth - leadingW - trailingChromeW - relChipW;
            final compactControlBtn = effectiveW < 150;
            final hideSignalPill = effectiveW < 210;
            final hideQuickIcons = effectiveW < 360;
            final compactSignal = effectiveW < 430;
            final narrowBadge = effectiveW < 520;
            final maxBadgeLabelW = effectiveW < 620 ? 86.0 : 126.0;
            final dragHandleGap = effectiveW < 300 ? 4.0 : 16.0;

            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Leading drag area (macOS traffic lights / Windows app icon)
                _DesktopPanGestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: _handleTitleDoubleTap,
                  onPanStart: (_) => startDragging(false),
                  onPanCancel: () {
                    if (isMacOS) setMovable(false, false);
                  },
                  onPanEnd: (_) {
                    if (isMacOS) setMovable(false, false);
                  },
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (isMacOS)
                        const SizedBox(width: 78)
                      else if (!kUseCompatibleUiMode)
                        Padding(
                          padding: const EdgeInsets.only(left: 10, right: 8),
                          child: loadIcon(16),
                        )
                      else
                        const SizedBox(width: 8),
                    ],
                  ),
                ),

                // Active device identity badge (single-device mode; draggable across windows)
                if (activePage != null && !isMultiDevice && !narrowBadge)
                  _KapiRemoteTabDragWrapper(
                    tabKey: activePage.id,
                    tabIndex: activeIdx,
                    tabCount: tabs.length,
                    dragHandler: widget.remoteTabDragHandler,
                    child: _ActiveDeviceBadge(
                      peerId: activePage.id,
                      label: _cachedPeerLabel(activePage.id),
                      palette: p,
                      maxLabelWidth: maxBadgeLabelW,
                    ),
                  ),

                // Middle region: scrollable curved tab strip + `+` button + draggable empty space.
                Expanded(
                  child: _DesktopPanGestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: _handleTitleDoubleTap,
                    onPanStart: (_) => startDragging(false),
                    onPanCancel: () {
                      if (isMacOS) setMovable(false, false);
                    },
                    onPanEnd: (_) {
                      if (isMacOS) setMovable(false, false);
                    },
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Flexible(
                          child: Listener(
                            onPointerSignal: (event) {
                              if (event is PointerScrollEvent &&
                                  _tabsScrollController.hasClients) {
                                final next = (_tabsScrollController.offset +
                                        event.scrollDelta.dy)
                                    .clamp(
                                      0.0,
                                      _tabsScrollController
                                          .position.maxScrollExtent,
                                    )
                                    .toDouble();
                                _tabsScrollController.jumpTo(next);
                              }
                            },
                            child: ScrollConfiguration(
                              behavior: ScrollConfiguration.of(context).copyWith(
                                dragDevices: const {PointerDeviceKind.trackpad},
                                scrollbars: false,
                              ),
                              child: SingleChildScrollView(
                                controller: _tabsScrollController,
                                scrollDirection: Axis.horizontal,
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    // Render in true `tabs` index order so visual slot
                                    // matches `tabIndex` 1:1 for drag-to-reorder.
                                    for (var i = 0; i < tabs.length; i++)
                                      if (i == activeIdx && activePage != null)
                                        ValueListenableBuilder<FFI?>(
                                          valueListenable:
                                              activePage.ffiNotifier,
                                          builder: (context, ffi, _) {
                                            final showBadgeInside =
                                                isMultiDevice || narrowBadge;
                                            return _ActiveDeviceDisplayTabs(
                                              remotePage: activePage,
                                              ffi: ffi,
                                              peerLabel: _cachedPeerLabel(
                                                  activePage.id),
                                              isMultiDevice: isMultiDevice,
                                              showBadgeInside: showBadgeInside,
                                              tabIndex: activeIdx,
                                              tabCount: tabs.length,
                                              dragHandler:
                                                  widget.remoteTabDragHandler,
                                              palette: p,
                                              onSelectDisplay: (displayIdx) {
                                                if (ffi == null) return;
                                                switchKapiRemoteDisplay(
                                                  peerId: activePage.id,
                                                  ffi: ffi,
                                                  displayIndex: displayIdx,
                                                );
                                              },
                                              onCloseDisplay: (item) {
                                                if (ffi == null) return;
                                                _handleCloseDisplayTab(
                                                  activePage,
                                                  ffi,
                                                  item,
                                                );
                                              },
                                              onContextMenu: (pos, item) {
                                                if (ffi == null) return;
                                                _openDisplayContextMenu(
                                                  globalPos: pos,
                                                  remotePage: activePage,
                                                  ffi: ffi,
                                                  item: item,
                                                );
                                              },
                                              onDetachDisplay: (displayIdx) {
                                                if (ffi == null || ffi.closed) {
                                                  return;
                                                }
                                                final pi = ffi.ffiModel.pi;
                                                if (pi.isSupportMultiDisplay &&
                                                    pi.displays.length > 1) {
                                                  openMonitorInNewTabOrWindow(
                                                    displayIdx,
                                                    activePage.id,
                                                    pi,
                                                  );
                                                }
                                              },
                                              onCloseSession: () {
                                                final tab =
                                                    tabs.firstWhereOrNull(
                                                  (t) => t.key == activePage.id,
                                                );
                                                if (tab?.onTabCloseButton !=
                                                    null) {
                                                  tab!.onTabCloseButton!();
                                                } else {
                                                  widget.tabController
                                                      .closeBy(activePage.id);
                                                }
                                              },
                                            );
                                          },
                                        )
                                      else
                                        _InactiveDeviceTab(
                                          tab: tabs[i],
                                          label: _cachedPeerLabel(tabs[i].key),
                                          tabIndex: i,
                                          tabCount: tabs.length,
                                          palette: p,
                                          dragHandler:
                                              widget.remoteTabDragHandler,
                                          onSelect: () =>
                                              widget.tabController.jumpTo(i),
                                          onClose: () {
                                            if (tabs[i].onTabCloseButton !=
                                                null) {
                                              tabs[i].onTabCloseButton!();
                                            } else {
                                              widget.tabController
                                                  .closeBy(tabs[i].key);
                                            }
                                          },
                                        ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                        // `+` On-demand menu button right next to tabs
                        Center(
                          child: _TopBarIconBtn(
                            key: _addBtnKey,
                            tooltip: isZh
                                ? '更多屏幕 / 新建连接'
                                : 'More displays / New session',
                            icon: Icons.add_rounded,
                            iconSize: 17,
                            palette: p,
                            onTap: () => _openAddMenu(activePage),
                          ),
                        ),
                        SizedBox(width: dragHandleGap),
                      ],
                    ),
                  ),
                ),

                // Fixed right status & action cluster (never clipped inside tab strip)
                if (activePage != null) ...[
                  if (relMouseActive)
                    _buildRelativeMouseChip(
                      p,
                      iconOnly: relChipIconOnly,
                    ),
                  Center(
                    child: ValueListenableBuilder<FFI?>(
                      valueListenable: activePage.ffiNotifier,
                      builder: (context, ffi, _) =>
                          _buildSignalAndQuickControls(
                        activePage,
                        ffi,
                        p,
                        hideSignalPill: hideSignalPill,
                        compactSignal: compactSignal,
                        hideQuickIcons: hideQuickIcons,
                        compactControlBtn: compactControlBtn,
                      ),
                    ),
                  ),
                ],

                // Windows native-style window controls (full bar height for top-right corner hit target)
                if (!isMacOS && !kUseCompatibleUiMode) ...[
                  const SizedBox(width: 4),
                  _WindowsWindowControls(
                    onClose: widget.onWindowCloseButton,
                    palette: p,
                  ),
                ] else
                  const SizedBox(width: 8),
              ],
            );
          });
        },
      ),
    );
  }

  Widget _buildRelativeMouseChip(
    KapiDesktopPalette p, {
    required bool iconOnly,
  }) {
    final shortcut = isMacOS ? 'Cmd+G' : 'Ctrl+Alt';
    final fullTip = kapiTranslate('rel-mouse-exit-{$shortcut}-tip');
    return Center(
      child: Tooltip(
        message: fullTip,
        child: Container(
          margin: const EdgeInsets.only(right: 6),
          padding: EdgeInsets.symmetric(
            horizontal: iconOnly ? 5 : 7,
            vertical: 3,
          ),
          decoration: BoxDecoration(
            color: p.amberSoft,
            borderRadius: BorderRadius.circular(5),
            border: Border.all(color: p.amberBorder, width: 0.8),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.mouse_outlined, size: 12, color: p.amber),
              if (!iconOnly) ...[
                const SizedBox(width: 4),
                Text(
                  shortcut,
                  maxLines: 1,
                  softWrap: false,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: p.amber,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSignalAndQuickControls(
    RemotePage remotePage,
    FFI? currentFfi,
    KapiDesktopPalette p, {
    required bool hideSignalPill,
    required bool compactSignal,
    required bool hideQuickIcons,
    required bool compactControlBtn,
  }) {
    if (currentFfi == null || currentFfi.closed) {
      return const SizedBox.shrink();
    }
    final peerId = remotePage.id;
    final privacyState = PrivacyModeState.find(peerId);
    _syncMuteForFfi(peerId, currentFfi);

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!hideSignalPill)
          KapiSessionSignalPill(
            qualityMonitorModel: currentFfi.qualityMonitorModel,
            startedAt: widget.getSessionStartTime(peerId),
            compact: compactSignal,
            onTap: () async {
              if (currentFfi.closed) return;
              await bind.sessionToggleOption(
                sessionId: currentFfi.sessionId,
                value: 'show-quality-monitor',
              );
              if (currentFfi.closed) return;
              await currentFfi.qualityMonitorModel
                  .checkShowQualityMonitor(currentFfi.sessionId);
            },
          ),
        if (!hideQuickIcons) ...[
          const SizedBox(width: 3),
          // Quick Privacy Mode toggle (reacts to BOTH PrivacyModeState & ffiModel permissions/viewOnly)
          ListenableBuilder(
            listenable: currentFfi.ffiModel,
            builder: (context, _) {
              return Obx(() {
                if (currentFfi.closed) return const SizedBox.shrink();
                final isOn = privacyState.isNotEmpty;
                final pi = currentFfi.ffiModel.pi;
                final canShow = pi.isSet.isTrue &&
                    (pi.features.privacyMode || isOn) &&
                    (currentFfi.ffiModel.keyboard || isOn);
                if (!canShow) return const SizedBox.shrink();
                final items =
                    toolbarPrivacyMode(privacyState, context, peerId, currentFfi);
                if (items.isEmpty) return const SizedBox.shrink();
                final activeItem = isOn
                    ? items.firstWhere((e) => e.value, orElse: () => items.first)
                    : items.first;
                return _TopBarIconBtn(
                  key: const Key('kapi_topbar_privacy_btn'),
                  tooltip: isOn
                      ? (isZh ? '退出隐私防窥' : kapiTranslate('Exit privacy mode'))
                      : (isZh ? '开启隐私防窥' : kapiTranslate('Enter privacy mode')),
                  icon: isOn
                      ? Icons.visibility_off_rounded
                      : Icons.visibility_outlined,
                  iconSize: 15,
                  active: isOn,
                  dangerActive: isOn,
                  palette: p,
                  onTap: activeItem.onChanged == null
                      ? null
                      : () => activeItem.onChanged!(!isOn),
                );
              });
            },
          ),
          // Quick Mute Audio toggle
          ListenableBuilder(
            listenable: currentFfi.ffiModel,
            builder: (context, _) {
              if (currentFfi.closed ||
                  currentFfi.ffiModel.pi.isSet.isFalse ||
                  currentFfi.ffiModel.permissions['audio'] == false) {
                return const SizedBox.shrink();
              }
              return _TopBarIconBtn(
                key: const Key('kapi_topbar_mute_btn'),
                tooltip: _muteAudioLocal
                    ? (isZh ? '取消静音' : 'Unmute')
                    : (isZh ? '静音被控端' : kapiTranslate('Mute')),
                icon: _muteAudioLocal
                    ? Icons.volume_off_rounded
                    : Icons.volume_up_outlined,
                iconSize: 15,
                active: _muteAudioLocal,
                palette: p,
                onTap: () async {
                  if (currentFfi.closed) return;
                  await bind.sessionToggleOption(
                    sessionId: currentFfi.sessionId,
                    value: 'disable-audio',
                  );
                  if (!mounted || currentFfi.closed) return;
                  setState(() {
                    _muteAudioLocal = bind.sessionGetToggleOptionSync(
                      sessionId: currentFfi.sessionId,
                      arg: 'disable-audio',
                    );
                  });
                },
              );
            },
          ),
          if (widget.onTogglePip != null)
            _TopBarIconBtn(
              key: const Key('kapi_topbar_pip_btn'),
              tooltip: widget.isPipActive
                  ? (isZh ? '退出置顶小窗' : 'Exit Picture-in-Picture')
                  : (isZh ? '置顶画中画小窗' : 'Picture-in-Picture'),
              icon: Icons.picture_in_picture_alt_rounded,
              iconSize: 15,
              active: widget.isPipActive,
              palette: p,
              onTap: widget.onTogglePip,
            ),
        ],
        const SizedBox(width: 4),
        // UU Control Center button (enabled once session peer info is ready)
        Obx(() {
          final ready =
              !currentFfi.closed && currentFfi.ffiModel.pi.isSet.isTrue;
          return _ControlCenterTriggerButton(
            key: _controlCenterBtnKey,
            label: isZh ? '控制中心' : 'Control',
            open: _controlMenuOpen,
            enabled: ready,
            compact: compactControlBtn,
            palette: p,
            onTap: ready ? () => _openControlCenter(remotePage, currentFfi) : null,
          );
        }),
      ],
    );
  }
}

class _ActiveDeviceBadge extends StatelessWidget {
  final String peerId;
  final String label;
  final KapiDesktopPalette palette;
  final double maxLabelWidth;

  const _ActiveDeviceBadge({
    required this.peerId,
    required this.label,
    required this.palette,
    this.maxLabelWidth = 126,
  });

  @override
  Widget build(BuildContext context) {
    final connectionType = ConnectionTypeState.find(peerId);
    final unread = UnreadChatCountState.find(peerId);

    return Obx(() {
      String? shieldTooltip;
      String? shieldAsset;
      if (connectionType.isValid()) {
        final secure = connectionType.secure.value == ConnectionType.strSecure;
        final direct = connectionType.direct.value == ConnectionType.strDirect;
        final connText =
            getConnectionText(secure, direct, connectionType.stream_type.value);
        final fp = FingerprintState.find(peerId).value;
        shieldTooltip =
            '$connText\n${kapiTranslate('Fingerprint')}: ${fp.isEmpty ? 'N/A' : fp}';
        shieldAsset =
            'assets/${connectionType.secure.value}${connectionType.direct.value}.svg';
      }

      return Container(
        margin: const EdgeInsets.only(right: 6),
        padding: const EdgeInsets.symmetric(horizontal: 6),
        alignment: Alignment.center,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (shieldAsset != null)
              Tooltip(
                message: shieldTooltip ?? '',
                child: Padding(
                  padding: const EdgeInsets.only(right: 5),
                  child: SvgPicture.asset(
                    shieldAsset,
                    width: 14,
                    height: 14,
                  ),
                ),
              ),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxLabelWidth),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: palette.textPrimary,
                ),
              ),
            ),
            if (unread.value > 0)
              Container(
                margin: const EdgeInsets.only(left: 5),
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: palette.danger,
                  shape: BoxShape.circle,
                ),
              ),
            Container(
              width: 1,
              height: 14,
              margin: const EdgeInsets.only(left: 8),
              color: palette.borderStrong,
            ),
          ],
        ),
      );
    });
  }
}

class _ActiveDeviceDisplayTabs extends StatefulWidget {
  final RemotePage remotePage;
  final FFI? ffi;
  final String peerLabel;
  final bool isMultiDevice;
  final bool showBadgeInside;
  final int tabIndex;
  final int tabCount;
  final RemoteTabDragHandler? dragHandler;
  final KapiDesktopPalette palette;
  final ValueChanged<int> onSelectDisplay;
  final ValueChanged<KapiRemoteDisplayTabItem> onCloseDisplay;
  final void Function(Offset globalPos, KapiRemoteDisplayTabItem item)
      onContextMenu;
  final ValueChanged<int> onDetachDisplay;
  final VoidCallback onCloseSession;

  const _ActiveDeviceDisplayTabs({
    required this.remotePage,
    required this.ffi,
    required this.peerLabel,
    required this.isMultiDevice,
    required this.showBadgeInside,
    required this.tabIndex,
    required this.tabCount,
    required this.dragHandler,
    required this.palette,
    required this.onSelectDisplay,
    required this.onCloseDisplay,
    required this.onContextMenu,
    required this.onDetachDisplay,
    required this.onCloseSession,
  });

  @override
  State<_ActiveDeviceDisplayTabs> createState() =>
      _ActiveDeviceDisplayTabsState();
}

class _ActiveDeviceDisplayTabsState extends State<_ActiveDeviceDisplayTabs> {
  FfiModel? _attachedFfiModel;
  KapiRemoteDisplayTabsState? _attachedTabState;

  @override
  void initState() {
    super.initState();
    _syncListeners();
  }

  @override
  void didUpdateWidget(covariant _ActiveDeviceDisplayTabs oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ffi != widget.ffi ||
        oldWidget.remotePage.id != widget.remotePage.id) {
      _syncListeners();
    }
  }

  @override
  void dispose() {
    _detachListeners();
    super.dispose();
  }

  void _detachListeners() {
    _attachedFfiModel?.removeListener(_onFfiModelChanged);
    _attachedFfiModel = null;
    _attachedTabState?.removeListener(_onTabStateChanged);
    _attachedTabState = null;
  }

  void _syncListeners() {
    _detachListeners();
    final ffi = widget.ffi;
    if (ffi == null || ffi.closed) return;
    _attachedFfiModel = ffi.ffiModel;
    _attachedFfiModel!.addListener(_onFfiModelChanged);
    _attachedTabState = KapiRemoteDisplayTabsRegistry.of(widget.remotePage.id);
    _attachedTabState!.addListener(_onTabStateChanged);
    _pruneDisplayTabs(ffi, notify: false);
  }

  void _pruneDisplayTabs(FFI ffi, {bool notify = true}) {
    if (ffi.closed) return;
    final pi = ffi.ffiModel.pi;
    if (pi.isSet.isFalse) return;
    _attachedTabState?.pruneForDisplayCount(pi.displays.length, notify: notify);
  }

  void _onFfiModelChanged() {
    final ffi = widget.ffi;
    if (ffi != null && !ffi.closed) {
      _pruneDisplayTabs(ffi);
    }
    if (mounted) setState(() {});
  }

  void _onTabStateChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final isZh = kapiTranslate('Login') == '登录';
    final ffi = widget.ffi;
    if (ffi == null || ffi.closed) {
      return _buildConnectingTab(isZh);
    }
    final peerId = widget.remotePage.id;
    final displayTabState =
        _attachedTabState ?? KapiRemoteDisplayTabsRegistry.of(peerId);

    return Obx(() {
      if (ffi.closed) {
        return _buildConnectingTab(isZh);
      }
      final pi = ffi.ffiModel.pi;
      final curDisplay = CurrentDisplayState.find(peerId).value;
      final displays = pi.displays.toList();
      if (pi.isSet.isFalse || displays.isEmpty) {
        return _buildConnectingTab(isZh);
      }

      final items = buildKapiDisplayTabItems(
        displays: displays,
        currentDisplay: curDisplay,
        hiddenDisplays: displayTabState.hiddenDisplays,
        showAllDisplaysTab: displayTabState.showAllDisplaysTab,
        isSupportMultiDisplay: pi.isSupportMultiDisplay,
        isMultiDevice: widget.isMultiDevice,
        isZh: isZh,
      );

      return Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.showBadgeInside)
            _KapiRemoteTabDragWrapper(
              tabKey: peerId,
              tabIndex: widget.tabIndex,
              tabCount: widget.tabCount,
              dragHandler: widget.dragHandler,
              child: _ActiveDeviceBadge(
                peerId: peerId,
                label: widget.peerLabel,
                palette: widget.palette,
                maxLabelWidth: 96,
              ),
            ),
          for (var i = 0; i < items.length; i++)
            _CurvedDisplayTab(
              key: Key('kapi_display_tab_${peerId}_${items[i].displayIndex}'),
              item: items[i],
              palette: widget.palette,
              canDetach: !items[i].isAllDisplays &&
                  pi.isSupportMultiDisplay &&
                  displays.length > 1,
              onTap: () => widget.onSelectDisplay(items[i].displayIndex),
              onClose: () => widget.onCloseDisplay(items[i]),
              onSecondaryTap: (pos) => widget.onContextMenu(pos, items[i]),
              onDetach: () => widget.onDetachDisplay(items[i].displayIndex),
            ),
        ],
      );
    });
  }

  Widget _buildConnectingTab(bool isZh) {
    final label = widget.peerLabel;
    return _CurvedDisplayTab(
      item: KapiRemoteDisplayTabItem(
        displayIndex: 0,
        label: widget.isMultiDevice ? label : (isZh ? '显示屏 1' : 'Display 1'),
        shortLabel: label,
        resolutionText: null,
        isAllDisplays: false,
        isVirtual: false,
        isActive: true,
        closable: false,
      ),
      palette: widget.palette,
      canDetach: false,
      onTap: () {},
      onClose: widget.onCloseSession,
      onSecondaryTap: (_) {},
      onDetach: () {},
    );
  }
}

class _CurvedDisplayTab extends StatefulWidget {
  final KapiRemoteDisplayTabItem item;
  final KapiDesktopPalette palette;
  final bool canDetach;
  final VoidCallback onTap;
  final VoidCallback onClose;
  final ValueChanged<Offset> onSecondaryTap;
  final VoidCallback onDetach;

  const _CurvedDisplayTab({
    Key? key,
    required this.item,
    required this.palette,
    required this.canDetach,
    required this.onTap,
    required this.onClose,
    required this.onSecondaryTap,
    required this.onDetach,
  }) : super(key: key);

  @override
  State<_CurvedDisplayTab> createState() => _CurvedDisplayTabState();
}

class _CurvedDisplayTabState extends State<_CurvedDisplayTab> {
  bool _hovered = false;
  Offset? _dragStart;

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final item = widget.item;
    final active = item.isActive;
    final showClose = active || _hovered;
    final iconData = item.isAllDisplays
        ? Icons.view_column_outlined
        : (item.isVirtual
            ? Icons.layers_outlined
            : Icons.desktop_windows_outlined);

    return Listener(
      onPointerDown: (e) {
        if (e.buttons == kSecondaryMouseButton) {
          widget.onSecondaryTap(e.position);
        }
      },
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: _DesktopPanGestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          onPanStart: widget.canDetach
              ? (details) => _dragStart = details.globalPosition
              : null,
          onPanEnd: widget.canDetach
              ? (_) => _dragStart = null
              : null,
          onPanCancel: widget.canDetach
              ? () => _dragStart = null
              : null,
          onPanUpdate: widget.canDetach
              ? (details) {
                  final start = _dragStart;
                  if (start == null) return;
                  if ((details.globalPosition.dy - start.dy).abs() > 42.0) {
                    _dragStart = null;
                    widget.onDetach();
                  }
                }
              : null,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 110),
            height: 31,
            margin: const EdgeInsets.only(right: 2),
            padding: const EdgeInsets.only(left: 10, right: 6),
            decoration: BoxDecoration(
              color: active
                  ? p.surface
                  : (_hovered ? p.subtle : Colors.transparent),
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(8),
              ),
              border: active
                  ? Border(
                      top: BorderSide(color: p.borderStrong, width: 0.9),
                      left: BorderSide(color: p.borderStrong, width: 0.9),
                      right: BorderSide(color: p.borderStrong, width: 0.9),
                    )
                  : null,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  iconData,
                  size: 13.5,
                  color: active ? p.accent : p.textSecondary,
                ),
                const SizedBox(width: 6),
                Text(
                  item.label,
                  maxLines: 1,
                  softWrap: false,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                    color: active ? p.textPrimary : p.textSecondary,
                  ),
                ),
                if (item.resolutionText != null) ...[
                  const SizedBox(width: 5),
                  Text(
                    item.resolutionText!,
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(
                      fontSize: 10.5,
                      color: p.textMuted,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
                const SizedBox(width: 4),
                AnimatedOpacity(
                  duration: const Duration(milliseconds: 90),
                  opacity: showClose ? 1.0 : 0.0,
                  child: IgnorePointer(
                    ignoring: !showClose,
                    child: InkWell(
                      key: Key('kapi_display_tab_close_${item.displayIndex}'),
                      borderRadius: BorderRadius.circular(4),
                      onTap: widget.onClose,
                      child: Padding(
                        padding: const EdgeInsets.all(2),
                        child: Icon(
                          Icons.close_rounded,
                          size: 12.5,
                          color: p.textMuted,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Reusable drag-to-merge / detach / reorder gesture wrapper shared by both
/// active device badges (single- or multi-device) and inactive device tabs.
class _KapiRemoteTabDragWrapper extends StatefulWidget {
  final String tabKey;
  final int tabIndex;
  final int tabCount;
  final RemoteTabDragHandler? dragHandler;
  final VoidCallback? onTap;
  final Widget child;

  const _KapiRemoteTabDragWrapper({
    required this.tabKey,
    required this.tabIndex,
    required this.tabCount,
    required this.dragHandler,
    required this.child,
    this.onTap,
  });

  @override
  State<_KapiRemoteTabDragWrapper> createState() =>
      _KapiRemoteTabDragWrapperState();
}

class _KapiRemoteTabDragWrapperState extends State<_KapiRemoteTabDragWrapper> {
  bool _dragging = false;
  Offset? _dragStartLocal;
  Offset? _dragLastLocal;
  Rect? _ownFrame;
  List<RemoteWindowTabBarTarget> _otherTargets = const [];
  int? _highlightedTargetId;

  @override
  void dispose() {
    _clearHighlight();
    super.dispose();
  }

  void _clearHighlight() {
    final targetId = _highlightedTargetId;
    final handler = widget.dragHandler;
    _highlightedTargetId = null;
    if (targetId != null && handler != null) {
      unawaited(handler.setTargetDropHighlight(targetId, false));
    }
  }

  Future<void> _onDragStart(DragStartDetails details) async {
    final handler = widget.dragHandler;
    if (handler == null) return;
    _dragging = true;
    _dragStartLocal = details.globalPosition;
    _dragLastLocal = details.globalPosition;
    _ownFrame = null;
    _otherTargets = const [];
    final results = await Future.wait<dynamic>([
      handler.getOwnWindowFrame(),
      handler.getOtherTargets(),
    ]);
    if (!mounted || !_dragging) return;
    _ownFrame = results[0] as Rect?;
    _otherTargets = results[1] as List<RemoteWindowTabBarTarget>;
  }

  void _onDragUpdate(DragUpdateDetails details) {
    final handler = widget.dragHandler;
    if (handler == null || !_dragging || _dragStartLocal == null) return;
    _dragLastLocal = details.globalPosition;
    final scale = isWindows ? MediaQuery.of(context).devicePixelRatio : 1.0;
    final action = resolveRemoteTabDropAction(
      sourceWindowId: handler.getWindowId(),
      sourceTabCount: widget.tabCount,
      sourceTabIndex: widget.tabIndex,
      dragStartLocal: _dragStartLocal!,
      dragCurrentLocal: _dragLastLocal!,
      sourceWindowFrame: _ownFrame,
      otherTargets: _otherTargets,
      coordinateScale: scale,
    );
    final nextHighlight = action.type == RemoteTabDropActionType.mergeIntoWindow
        ? action.targetWindowId
        : null;
    if (nextHighlight != _highlightedTargetId) {
      _clearHighlight();
      _highlightedTargetId = nextHighlight;
      if (nextHighlight != null) {
        unawaited(handler.setTargetDropHighlight(nextHighlight, true));
      }
    }
  }

  void _onDragCancel() {
    _dragging = false;
    _dragStartLocal = null;
    _dragLastLocal = null;
    _clearHighlight();
  }

  Future<void> _onDragEnd() async {
    final handler = widget.dragHandler;
    final start = _dragStartLocal;
    final end = _dragLastLocal;
    final wasDragging = _dragging;
    _dragging = false;
    _dragStartLocal = null;
    _dragLastLocal = null;
    _clearHighlight();
    if (!wasDragging || handler == null || start == null || end == null) return;
    final scale = isWindows ? MediaQuery.of(context).devicePixelRatio : 1.0;
    final action = resolveRemoteTabDropAction(
      sourceWindowId: handler.getWindowId(),
      sourceTabCount: widget.tabCount,
      sourceTabIndex: widget.tabIndex,
      dragStartLocal: start,
      dragCurrentLocal: end,
      sourceWindowFrame: _ownFrame,
      otherTargets: _otherTargets,
      coordinateScale: scale,
    );
    switch (action.type) {
      case RemoteTabDropActionType.mergeIntoWindow:
        if (action.targetWindowId != null) {
          await handler.onMergeTabToWindow(
            widget.tabKey,
            action.targetWindowId!,
          );
        }
        break;
      case RemoteTabDropActionType.detachToNewWindow:
        await handler.onDetachTab(widget.tabKey);
        break;
      case RemoteTabDropActionType.reorder:
        if (action.targetTabIndex != null) {
          handler.onReorderTab(widget.tabIndex, action.targetTabIndex!);
        }
        break;
      case RemoteTabDropActionType.none:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    return _DesktopPanGestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      onPanStart: widget.dragHandler != null
          ? (d) => unawaited(_onDragStart(d))
          : null,
      onPanUpdate: widget.dragHandler != null ? _onDragUpdate : null,
      onPanEnd:
          widget.dragHandler != null ? (_) => unawaited(_onDragEnd()) : null,
      onPanCancel: widget.dragHandler != null ? _onDragCancel : null,
      child: widget.child,
    );
  }
}

/// Pan/tap detector that excludes [PointerDeviceKind.trackpad] from pan
/// recognition so two-finger macOS trackpad scrolling never triggers tab/display
/// detach or window drag.
class _DesktopPanGestureDetector extends StatelessWidget {
  static const Set<PointerDeviceKind> _kDragDevices = {
    PointerDeviceKind.mouse,
    PointerDeviceKind.touch,
    PointerDeviceKind.stylus,
    PointerDeviceKind.invertedStylus,
  };

  final HitTestBehavior behavior;
  final GestureTapCallback? onTap;
  final GestureDragStartCallback? onPanStart;
  final GestureDragUpdateCallback? onPanUpdate;
  final GestureDragEndCallback? onPanEnd;
  final GestureDragCancelCallback? onPanCancel;
  final Widget child;

  const _DesktopPanGestureDetector({
    required this.child,
    this.behavior = HitTestBehavior.deferToChild,
    this.onTap,
    this.onPanStart,
    this.onPanUpdate,
    this.onPanEnd,
    this.onPanCancel,
  });

  @override
  Widget build(BuildContext context) {
    final hasPan = onPanStart != null ||
        onPanUpdate != null ||
        onPanEnd != null ||
        onPanCancel != null;
    return RawGestureDetector(
      behavior: behavior,
      gestures: <Type, GestureRecognizerFactory>{
        if (onTap != null)
          TapGestureRecognizer:
              GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
            () => TapGestureRecognizer(),
            (TapGestureRecognizer instance) {
              instance.onTap = onTap;
            },
          ),
        if (hasPan)
          PanGestureRecognizer:
              GestureRecognizerFactoryWithHandlers<PanGestureRecognizer>(
            () => PanGestureRecognizer(supportedDevices: _kDragDevices),
            (PanGestureRecognizer instance) {
              instance.onStart = onPanStart;
              instance.onUpdate = onPanUpdate;
              instance.onEnd = onPanEnd;
              instance.onCancel = onPanCancel;
            },
          ),
      },
      child: child,
    );
  }
}

class _KapiCompactPopoverOverlay extends StatefulWidget {
  final Offset anchor;
  final FFI? ffi;
  final List<KapiMenuActionItem> items;
  final VoidCallback onDismiss;

  const _KapiCompactPopoverOverlay({
    required this.anchor,
    required this.ffi,
    required this.items,
    required this.onDismiss,
  });

  @override
  State<_KapiCompactPopoverOverlay> createState() =>
      _KapiCompactPopoverOverlayState();
}

class _KapiCompactPopoverOverlayState extends State<_KapiCompactPopoverOverlay> {
  final FocusScopeNode _focusScopeNode =
      FocusScopeNode(debugLabel: 'kapiCompactPopoverScope');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_focusScopeNode.hasFocus) {
        _focusScopeNode.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _focusScopeNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    final media = MediaQuery.of(context).size;
    const menuW = 224.0;
    final left = widget.anchor.dx
        .clamp(8.0, math.max(8.0, media.width - menuW - 8.0))
        .toDouble();
    final top = widget.anchor.dy
        .clamp(8.0, math.max(8.0, media.height - 260.0))
        .toDouble();
    return FocusScope(
      node: _focusScopeNode,
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape) {
          widget.onDismiss();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerHover: (e) {
          final ffi = widget.ffi;
          if (ffi != null && !ffi.closed) {
            ffi.inputModel.lastMousePos = e.position;
          }
        },
        child: Stack(
          children: [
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
            Positioned(
              left: left,
              top: top,
              child: Material(
                color: Colors.transparent,
                child: Container(
                  width: menuW,
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  decoration: BoxDecoration(
                    color: p.surface,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: p.borderStrong, width: 0.9),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withOpacity(0.24),
                        blurRadius: 20,
                        offset: const Offset(0, 8),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final item in widget.items)
                        if (item.isDivider)
                          Divider(height: 9, thickness: 0.7, color: p.border)
                        else
                          _CompactPopoverRow(
                            item: item,
                            palette: p,
                            onTap: () {
                              widget.onDismiss();
                              item.onTap?.call();
                            },
                          ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _InactiveDeviceTab extends StatefulWidget {
  final TabInfo tab;
  final String label;
  final int tabIndex;
  final int tabCount;
  final KapiDesktopPalette palette;
  final RemoteTabDragHandler? dragHandler;
  final VoidCallback onSelect;
  final VoidCallback onClose;

  const _InactiveDeviceTab({
    required this.tab,
    required this.label,
    required this.tabIndex,
    required this.tabCount,
    required this.palette,
    required this.dragHandler,
    required this.onSelect,
    required this.onClose,
  });

  @override
  State<_InactiveDeviceTab> createState() => _InactiveDeviceTabState();
}

class _InactiveDeviceTabState extends State<_InactiveDeviceTab> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final unread = UnreadChatCountState.find(widget.tab.key);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: _KapiRemoteTabDragWrapper(
        tabKey: widget.tab.key,
        tabIndex: widget.tabIndex,
        tabCount: widget.tabCount,
        dragHandler: widget.dragHandler,
        onTap: widget.onSelect,
        child: Container(
          height: 31,
          margin: const EdgeInsets.only(left: 4, right: 2),
          padding: const EdgeInsets.only(left: 9, right: 6),
          decoration: BoxDecoration(
            color: _hovered ? p.subtle : Colors.transparent,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.computer_outlined, size: 13, color: p.textMuted),
              const SizedBox(width: 5),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 112),
                child: Text(
                  widget.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: p.textSecondary,
                  ),
                ),
              ),
              Obx(() => unread.value > 0
                  ? Container(
                      margin: const EdgeInsets.only(left: 4),
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: p.danger,
                        shape: BoxShape.circle,
                      ),
                    )
                  : const SizedBox.shrink()),
              if (_hovered) ...[
                const SizedBox(width: 4),
                InkWell(
                  borderRadius: BorderRadius.circular(4),
                  onTap: widget.onClose,
                  child: Padding(
                    padding: const EdgeInsets.all(2),
                    child: Icon(Icons.close_rounded, size: 12, color: p.textMuted),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _ControlCenterTriggerButton extends StatefulWidget {
  final String label;
  final bool open;
  final bool enabled;
  final bool compact;
  final KapiDesktopPalette palette;
  final VoidCallback? onTap;

  const _ControlCenterTriggerButton({
    Key? key,
    required this.label,
    required this.open,
    required this.palette,
    required this.onTap,
    this.enabled = true,
    this.compact = false,
  }) : super(key: key);

  @override
  State<_ControlCenterTriggerButton> createState() =>
      _ControlCenterTriggerButtonState();
}

class _ControlCenterTriggerButtonState
    extends State<_ControlCenterTriggerButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final enabled = widget.enabled && widget.onTap != null;
    final active = widget.open && enabled;
    final btn = MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        key: const Key('kapi_remote_control_center_btn'),
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? widget.onTap : null,
        child: Opacity(
          opacity: enabled ? 1.0 : 0.48,
          child: Container(
            height: 25,
            padding: EdgeInsets.symmetric(horizontal: widget.compact ? 7 : 9),
            decoration: BoxDecoration(
              color: active
                  ? p.accent
                  : (_hovered && enabled ? p.accentSoft : p.surface),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: active ? p.accent : p.borderStrong,
                width: 0.85,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.tune_rounded,
                  size: 13,
                  color: active ? Colors.white : p.accent,
                ),
                if (!widget.compact) ...[
                  const SizedBox(width: 5),
                  Text(
                    widget.label,
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: active ? Colors.white : p.textPrimary,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    return widget.compact ? Tooltip(message: widget.label, child: btn) : btn;
  }
}

class _TopBarIconBtn extends StatefulWidget {
  final String tooltip;
  final IconData icon;
  final double iconSize;
  final bool active;
  final bool dangerActive;
  final KapiDesktopPalette palette;
  final VoidCallback? onTap;

  const _TopBarIconBtn({
    Key? key,
    required this.tooltip,
    required this.icon,
    required this.iconSize,
    required this.palette,
    required this.onTap,
    this.active = false,
    this.dangerActive = false,
  }) : super(key: key);

  @override
  State<_TopBarIconBtn> createState() => _TopBarIconBtnState();
}

class _TopBarIconBtnState extends State<_TopBarIconBtn> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final enabled = widget.onTap != null;
    final bg = widget.active
        ? (widget.dangerActive ? p.dangerSoft : p.accentSoft)
        : (_hovered && enabled ? p.subtle : Colors.transparent);
    final fg = !enabled
        ? p.textMuted.withOpacity(0.5)
        : (widget.active
            ? (widget.dangerActive ? p.danger : p.accent)
            : p.textSecondary);

    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: Container(
            width: 26,
            height: 24,
            margin: const EdgeInsets.symmetric(horizontal: 1),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Icon(widget.icon, size: widget.iconSize, color: fg),
          ),
        ),
      ),
    );
  }
}

class _WindowsWindowControls extends StatelessWidget {
  final Future<bool> Function()? onClose;
  final KapiDesktopPalette palette;

  const _WindowsWindowControls({
    required this.onClose,
    required this.palette,
  });

  @override
  Widget build(BuildContext context) {
    const captionBoxSize = kKapiRemoteTabBarHeight - 1;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ActionIcon(
          message: 'Minimize',
          icon: IconFont.min,
          boxSize: captionBoxSize,
          onTap: () =>
              WindowController.fromWindowId(stateGlobal.windowId).minimize(),
          isClose: false,
        ),
        Obx(() => ActionIcon(
              message:
                  stateGlobal.isMaximized.isTrue ? 'Restore' : 'Maximize',
              icon: stateGlobal.isMaximized.isTrue
                  ? IconFont.restore
                  : IconFont.max,
              boxSize: captionBoxSize,
              onTap: () {
                toggleMaximize(false)
                    .then((v) => stateGlobal.setMaximized(v));
              },
              isClose: false,
            )),
        ActionIcon(
          message: 'Close',
          icon: IconFont.close,
          boxSize: captionBoxSize,
          onTap: () async {
            final res = await onClose?.call() ?? true;
            if (res) {
              Future.delayed(Duration.zero, () async {
                await WindowController.fromWindowId(stateGlobal.windowId)
                    .close();
              });
            }
          },
          isClose: true,
        ),
      ],
    );
  }
}

class _CompactPopoverRow extends StatefulWidget {
  final KapiMenuActionItem item;
  final KapiDesktopPalette palette;
  final VoidCallback onTap;

  const _CompactPopoverRow({
    required this.item,
    required this.palette,
    required this.onTap,
  });

  @override
  State<_CompactPopoverRow> createState() => _CompactPopoverRowState();
}

class _CompactPopoverRowState extends State<_CompactPopoverRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final item = widget.item;
    final enabled = item.enabled && item.onTap != null;
    final bg = !enabled
        ? Colors.transparent
        : (_hovered ? (item.isDanger ? p.dangerSoft : p.subtle) : Colors.transparent);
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
        onTap: enabled ? widget.onTap : null,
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
                        item.checked!
                            ? Icons.check_rounded
                            : (item.icon ?? Icons.circle_outlined),
                        size: 14,
                        color: item.checked! ? p.accent : p.textSecondary,
                      )
                    : (item.icon != null
                        ? Icon(
                            item.icon,
                            size: 14,
                            color: item.isDanger ? p.danger : p.textSecondary,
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
                            : FontWeight.w500,
                        color: fg,
                      ),
                    ),
                    if (item.subtitle != null && item.subtitle!.isNotEmpty)
                      Text(
                        item.subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 10.5, color: p.textMuted),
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

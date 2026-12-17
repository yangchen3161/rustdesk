import 'dart:convert';
import 'dart:async';
import 'dart:ui' as ui;

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_remote_control_center.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_remote_pip.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_remote_top_bar.dart';
import 'package:flutter_hbb/desktop/pages/remote_page.dart';
import 'package:flutter_hbb/desktop/widgets/kapi_remote_tab_drag.dart';
import 'package:flutter_hbb/desktop/widgets/remote_toolbar.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/desktop/widgets/material_mod_popup_menu.dart'
    as mod_menu;
import 'package:flutter_hbb/desktop/widgets/popup_menu.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:get/get.dart';
import 'package:bot_toast/bot_toast.dart';

import '../../common/widgets/dialog.dart';
import '../../models/platform_model.dart';

class _MenuTheme {
  static const Color blueColor = MyTheme.button;
  // kMinInteractiveDimension
  static const double height = 20.0;
  static const double dividerHeight = 12.0;
}

class ConnectionTabPage extends StatefulWidget {
  final Map<String, dynamic> params;

  const ConnectionTabPage({Key? key, required this.params}) : super(key: key);

  @override
  State<ConnectionTabPage> createState() => _ConnectionTabPageState(params);
}

class _ConnectionTabPageState extends State<ConnectionTabPage> {
  final tabController =
      Get.put(DesktopTabController(tabType: DesktopTabType.remoteScreen));
  final contentKey = UniqueKey();
  static const IconData selectedIcon = Icons.desktop_windows_sharp;
  static const IconData unselectedIcon = Icons.desktop_windows_outlined;

  String? peerId;
  bool _isScreenRectSet = false;
  int? _display;
  final RxBool _dropHighlight = false.obs;
  final RxInt _otherRemoteWindowsCount = 0.obs;
  List<RemoteWindowTabBarTarget> _cachedOtherTargets = const [];
  bool _pipActive = false;
  bool _pipTransitioning = false;
  bool _suppressWindowFrameSave = false;
  Rect? _prePipFrame;
  Worker? _fullscreenPipWorker;

  Future<void> _exitPipIfActive({bool restoreFrame = false}) async {
    if (!_pipActive) return;
    final savedFrame = _prePipFrame;
    _prePipFrame = null;
    if (mounted) {
      setState(() => _pipActive = false);
    } else {
      _pipActive = false;
    }
    await KapiDesktopHostWindowBridge.setAlwaysOnTop(
      false,
      hideTitleBarButtons: false,
    );
    if (isMacOS) {
      try {
        await WindowController.fromWindowId(windowId()).setMovable(false);
      } catch (_) {}
    }
    if (restoreFrame) {
      if (savedFrame != null) {
        try {
          await WindowController.fromWindowId(windowId()).setFrame(savedFrame);
        } catch (_) {}
      }
      if (mounted) {
        setState(() => _suppressWindowFrameSave = false);
      } else {
        _suppressWindowFrameSave = false;
      }
    }
  }

  Future<void> _togglePipMode() async {
    if (_pipTransitioning) return;
    _pipTransitioning = true;
    try {
      if (_pipActive) {
        await _exitPipIfActive(restoreFrame: true);
        return;
      }
      final wc = WindowController.fromWindowId(windowId());
      final wasFullScreen =
          stateGlobal.fullscreen.isTrue || (isMacOS && await wc.isFullScreen());
      if (wasFullScreen) {
        await wc.setFullscreen(false);
        stateGlobal.setFullscreen(false, procWnd: false);
        if (isMacOS) {
          for (var i = 0; i < 30; i++) {
            if (!mounted) return;
            try {
              if (!await wc.isFullScreen()) break;
            } catch (_) {
              break;
            }
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        }
      }
      if (!mounted) return;
      Rect? currentFrame;
      try {
        currentFrame = await wc.getFrame();
      } catch (_) {}
      _prePipFrame = currentFrame;
      _dropHighlight.value = false;
      final dpr = isWindows ? MediaQuery.devicePixelRatioOf(context) : 1.0;
      final chromeInset = (isWindows && !kUseCompatibleUiMode)
          ? const Size(16.0, 8.0)
          : Size.zero;
      final pipFrame = KapiDesktopHostWindowBridge.computePipWindowFrame(
        currentFrame,
        devicePixelRatio: dpr,
        chromeInset: chromeInset,
      );
      if (mounted) {
        setState(() {
          _suppressWindowFrameSave = true;
          _pipActive = true;
        });
      } else {
        _suppressWindowFrameSave = true;
        _pipActive = true;
      }
      await KapiDesktopHostWindowBridge.setAlwaysOnTop(
        true,
        hideTitleBarButtons: true,
      );
      try {
        await wc.setFrame(pipFrame);
      } catch (_) {}
    } finally {
      _pipTransitioning = false;
    }
  }

  RemotePage? _selectedRemotePage() {
    final tabs = tabController.state.value.tabs;
    if (tabs.isEmpty) return null;
    final idx = tabController.state.value.selected.clamp(0, tabs.length - 1);
    final page = tabs[idx].page;
    return page is RemotePage ? page : null;
  }

  @override
  void dispose() {
    _fullscreenPipWorker?.dispose();
    _fullscreenPipWorker = null;
    if (_pipActive) {
      _pipActive = false;
      _prePipFrame = null;
      unawaited(KapiDesktopHostWindowBridge.setAlwaysOnTop(
        false,
        hideTitleBarButtons: false,
      ));
      if (isMacOS) {
        disableWindowMovable(windowId());
      }
    }
    super.dispose();
  }

  DateTime _sessionStartTimeFor(String id) {
    final page = tabController.widget(id);
    if (page is RemotePage) return page.sessionStartedAt;
    return DateTime.now();
  }

  void _clearAllTabs() {
    if (_pipActive) {
      unawaited(_exitPipIfActive(restoreFrame: false));
    }
    for (final tab in List<TabInfo>.from(tabController.state.value.tabs)) {
      KapiRemoteDisplayTabsRegistry.remove(tab.key);
    }
    tabController.clear();
  }

  var connectionMap = RxList<Widget>.empty(growable: true);

  _ConnectionTabPageState(Map<String, dynamic> params) {
    RemoteCountState.init();
    peerId = params['id'];
    final sessionId = params['session_id'];
    final tabWindowId = params['tab_window_id'];
    final display = params['display'];
    final displays = params['displays'];
    final screenRect = parseParamScreenRect(params);
    _isScreenRectSet = screenRect != null;
    _display = display as int?;
    tryMoveToScreenAndSetFullscreen(screenRect);
    if (peerId != null) {
      ConnectionTypeState.init(peerId!);
      tabController.onSelected = (id) {
        final remotePage = tabController.widget(id);
        if (remotePage is RemotePage) {
          final ffi = remotePage.ffi;
          bind.setCurSessionId(sessionId: ffi.sessionId);
        }
        WindowController.fromWindowId(params['windowId'])
            .setTitle(getWindowNameWithId(id));
        UnreadChatCountState.find(id).value = 0;
      };
      tabController.add(TabInfo(
        key: peerId!,
        label: peerId!,
        selectedIcon: selectedIcon,
        unselectedIcon: unselectedIcon,
        onTabCloseButton: () async {
          if (await desktopTryShowTabAuditDialogCloseCancelled(
            id: peerId!,
            tabController: tabController,
          )) {
            return;
          }
          tabController.closeBy(peerId!);
        },
        page: RemotePage(
          key: ValueKey(peerId),
          id: peerId!,
          sessionId: sessionId == null ? null : SessionID(sessionId),
          tabWindowId: tabWindowId,
          display: display,
          displays: displays?.cast<int>(),
          password: params['password'],
          loginMethod: params['loginMethod'] ?? '',
          toolbarState: ToolbarState(),
          tabController: tabController,
          switchUuid: params['switch_uuid'],
          forceRelay: params['forceRelay'],
          isSharedPassword: params['isSharedPassword'],
          kapiJoinMode: params['kapiJoinMode'] as String?,
          kapiForceTakeover: params['kapiForceTakeover'] == true,
        ),
      ));
      _update_remote_count();
    }
    tabController.onRemoved = (_, id) => onRemoveId(id);
    rustDeskWinManager.setMethodHandler(_remoteMethodHandler);
  }

  @override
  void initState() {
    super.initState();
    _fullscreenPipWorker = ever<bool>(stateGlobal.fullscreen, (isFs) {
      if (isFs && _pipActive) {
        unawaited(_exitPipIfActive(restoreFrame: false));
      } else if (!isFs && !_pipActive && _suppressWindowFrameSave) {
        if (mounted) {
          setState(() => _suppressWindowFrameSave = false);
        } else {
          _suppressWindowFrameSave = false;
        }
      }
    });

    unawaited(_refreshOtherRemoteTargets());

    if (!_isScreenRectSet) {
      Future.delayed(Duration.zero, () {
        restoreWindowPosition(
          WindowType.RemoteDesktop,
          windowId: windowId(),
          peerId: tabController.state.value.tabs.isEmpty
              ? null
              : tabController.state.value.tabs[0].key,
          display: _display,
        );
      });
    }
  }

  Future<List<RemoteWindowTabBarTarget>> _refreshOtherRemoteTargets() async {
    try {
      final raw = await DesktopMultiWindow.invokeMethod(
        kMainWindowId,
        kWindowEventGetRemoteWindowTabBarRects,
        windowId().toString(),
      );
      if (raw is String && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          final parsed = decoded
              .map(RemoteWindowTabBarTarget.fromJson)
              .whereType<RemoteWindowTabBarTarget>()
              .toList();
          _cachedOtherTargets = parsed;
          _otherRemoteWindowsCount.value = parsed.length;
          return parsed;
        }
      }
    } catch (e) {
      debugPrint('Failed to fetch other remote window targets: $e');
    }
    _cachedOtherTargets = const [];
    _otherRemoteWindowsCount.value = 0;
    return const [];
  }

  RemotePage? _findRemotePageByKey(String key) {
    final tab = tabController.state.value.tabs
        .firstWhereOrNull((element) => element.key == key);
    if (tab?.page is RemotePage) {
      return tab!.page as RemotePage;
    }
    return null;
  }

  Future<void> _detachTabByKey(String key) async {
    if (tabController.state.value.tabs.length <= 1) return;
    final remotePage = _findRemotePageByKey(key);
    if (remotePage == null || !remotePage.ffi.ffiModel.pi.isSet.isTrue) return;
    await DesktopMultiWindow.invokeMethod(
      kMainWindowId,
      kWindowEventMoveTabToNewWindow,
      '${windowId()},$key,${remotePage.ffi.sessionId},RemoteDesktop',
    );
  }

  Future<void> _mergeTabToWindow(String key, int targetWindowId) async {
    final remotePage = _findRemotePageByKey(key);
    if (remotePage == null || !remotePage.ffi.ffiModel.pi.isSet.isTrue) return;
    await DesktopMultiWindow.invokeMethod(
      kMainWindowId,
      kWindowEventMoveTabToWindow,
      jsonEncode({
        'source_window_id': windowId(),
        'target_window_id': targetWindowId,
        'peer_id': key,
        'session_id': remotePage.ffi.sessionId.toString(),
        'window_type': 'RemoteDesktop',
      }),
    );
  }

  Future<void> _mergeAllRemoteTabsHere() async {
    await DesktopMultiWindow.invokeMethod(
      kMainWindowId,
      kWindowEventMergeAllRemoteTabs,
      windowId().toString(),
    );
    await _refreshOtherRemoteTargets();
  }

  late final RemoteTabDragHandler _remoteTabDragHandler = RemoteTabDragHandler(
    getWindowId: windowId,
    getOwnWindowFrame: () async {
      try {
        return await WindowController.fromWindowId(windowId()).getFrame();
      } catch (_) {
        return null;
      }
    },
    getOtherTargets: _refreshOtherRemoteTargets,
    setTargetDropHighlight: (targetWindowId, active) async {
      try {
        await DesktopMultiWindow.invokeMethod(
          kMainWindowId,
          kWindowEventSetTabDropHighlight,
          jsonEncode({
            'target_window_id': targetWindowId,
            'active': active,
          }),
        );
      } catch (_) {}
    },
    onReorderTab: (oldIndex, newIndex) {
      tabController.reorder(oldIndex, newIndex);
    },
    onDetachTab: _detachTabByKey,
    onMergeTabToWindow: _mergeTabToWindow,
  );

  @override
  Widget build(BuildContext context) {
    final useKapiUi = shouldUseKapiMacDesktopUi();
    final isZh = translate('Login') == '登录';

    final desktopTab = DesktopTab(
      controller: tabController,
      onWindowCloseButton: handleWindowCloseButton,
      remoteTabDragHandler: _remoteTabDragHandler,
      dropHighlight: _dropHighlight,
      hideTabBar: _pipActive && useKapiUi,
      suppressSaveFrame: _pipActive || _suppressWindowFrameSave,
      customBarHeight: useKapiUi ? kKapiRemoteTabBarHeight : null,
      customBarBuilder: useKapiUi
          ? (_) => KapiRemoteTopBar(
                tabController: tabController,
                remoteTabDragHandler: _remoteTabDragHandler,
                otherRemoteWindowsCount: _otherRemoteWindowsCount,
                getCachedOtherTargets: () => _cachedOtherTargets,
                onMergeTabToWindow: _mergeTabToWindow,
                onMergeAllRemoteTabsHere: _mergeAllRemoteTabsHere,
                onWindowCloseButton: handleWindowCloseButton,
                getSessionStartTime: _sessionStartTimeFor,
                isPipActive: _pipActive,
                onTogglePip: () => unawaited(_togglePipMode()),
              )
          : null,
        tail: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _RelativeMouseModeHint(tabController: tabController),
            Obx(() {
              if (_otherRemoteWindowsCount.value <= 0) {
                return const SizedBox.shrink();
              }
              final isZh = translate('Login') == '登录';
              return ActionIcon(
                message: isZh
                    ? '合并所有远控标签到此窗口'
                    : 'Merge all remote tabs into this window',
                icon: Icons.call_merge_rounded,
                iconSize: 15,
                onTap: () => unawaited(_mergeAllRemoteTabsHere()),
                isClose: false,
              );
            }),
            const AddButton(),
          ],
        ),
        selectedBorderColor: MyTheme.accent,
        pageViewBuilder: (pageView) => pageView,
        labelGetter: DesktopTab.tablabelGetter,
        tabBuilder: (key, icon, label, themeConf) => Obx(() {
          final connectionType = ConnectionTypeState.find(key);
          if (!connectionType.isValid()) {
            return Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                icon,
                label,
              ],
            );
          } else {
            bool secure =
                connectionType.secure.value == ConnectionType.strSecure;
            bool direct =
                connectionType.direct.value == ConnectionType.strDirect;
            String msgConn = getConnectionText(
                secure, direct, connectionType.stream_type.value);
            var msgFingerprint = '${translate('Fingerprint')}:\n';
            var fingerprint = FingerprintState.find(key).value;
            if (fingerprint.isEmpty) {
              fingerprint = 'N/A';
            }
            if (fingerprint.length > 5 * 8) {
              var first = fingerprint.substring(0, 39);
              var second = fingerprint.substring(40);
              msgFingerprint += '$first\n$second';
            } else {
              msgFingerprint += fingerprint;
            }

            final tab = Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                icon,
                Tooltip(
                  message: '$msgConn\n$msgFingerprint',
                  child: SvgPicture.asset(
                    'assets/${connectionType.secure.value}${connectionType.direct.value}.svg',
                    width: themeConf.iconSize,
                    height: themeConf.iconSize,
                  ).paddingOnly(right: 5),
                ),
                label,
                unreadMessageCountBuilder(UnreadChatCountState.find(key))
                    .marginOnly(left: 4),
              ],
            );

            return Listener(
              onPointerDown: (e) {
                if (e.kind != ui.PointerDeviceKind.mouse) {
                  return;
                }
                final remotePage = tabController.state.value.tabs
                    .firstWhere((tab) => tab.key == key)
                    .page as RemotePage;
                if (remotePage.ffi.ffiModel.pi.isSet.isTrue && e.buttons == 2) {
                  showRightMenu(
                    (CancelFunc cancelFunc) {
                      return _tabMenuBuilder(key, cancelFunc);
                    },
                    target: e.position,
                  );
                }
              },
              child: tab,
            );
          }
        }),
      );
    void handlePipToggleMute() {
      final ffi = _selectedRemotePage()?.ffiOrNull;
      if (ffi == null || ffi.closed) return;
      unawaited(bind
          .sessionToggleOption(
              sessionId: ffi.sessionId, value: 'disable-audio')
          .then((_) {
        if (mounted) setState(() {});
      }));
    }

    Future<void> handlePipClose() async {
      // When closing multiple tabs with confirmation enabled, restore the
      // pre-PiP frame first so the confirm dialog is readable and cancelling
      // leaves a normal restorable window with frame saving re-enabled.
      final needsMultiTabConfirm = tabController.length > 1 &&
          option2bool(
            kOptionEnableConfirmClosingTabs,
            bind.mainGetLocalOption(key: kOptionEnableConfirmClosingTabs),
          );
      if (needsMultiTabConfirm) {
        await _exitPipIfActive(restoreFrame: true);
        if (await handleWindowCloseButton()) {
          await WindowController.fromWindowId(windowId()).close();
        }
        return;
      }
      // For single-tab or unconfirmed close, validate close BEFORE exiting PiP
      // so cancelling an audit dialog never traps the window at 380x236 with
      // `_prePipFrame == null` and `_suppressWindowFrameSave == true`.
      if (await handleWindowCloseButton()) {
        await _exitPipIfActive(restoreFrame: false);
        await WindowController.fromWindowId(windowId()).close();
      }
    }

    void handlePipStartDrag() {
      unawaited(WindowController.fromWindowId(windowId()).startDragging());
    }

    void handlePipEndDrag() {
      if (isMacOS) {
        disableWindowMovable(windowId());
      }
    }

    Widget buildLivePipHoverBar(BuildContext context, bool hovered) {
      return Obx(() {
        final activePage = _selectedRemotePage();
        final activeFfi = activePage?.ffiOrNull;
        final pipTitle = activePage != null
            ? (() {
                try {
                  final alias = bind.mainGetPeerOptionSync(
                      id: activePage.id, key: 'alias');
                  return getDesktopTabLabel(activePage.id, alias);
                } catch (_) {
                  return activePage.id;
                }
              })()
            : '';

        Widget buildBar() {
          final pipMuted = activeFfi != null && !activeFfi.closed
              ? bind.sessionGetToggleOptionSync(
                  sessionId: activeFfi.sessionId,
                  arg: 'disable-audio',
                )
              : false;
          final showMuteBtn = activeFfi != null &&
              !activeFfi.closed &&
              activeFfi.ffiModel.permissions['audio'] != false;
          final pipDelayMs = activeFfi != null
              ? parseKapiDelayMs(activeFfi.qualityMonitorModel.data.delay)
              : null;
          return KapiRemotePipHoverBar(
            hovered: hovered,
            title: pipTitle,
            rttLabel: pipDelayMs != null ? '${pipDelayMs}ms' : null,
            isMuted: pipMuted,
            showMuteButton: showMuteBtn,
            isZh: isZh,
            onToggleMute: handlePipToggleMute,
            onExitPip: () => unawaited(_exitPipIfActive(restoreFrame: true)),
            onClose: () => unawaited(handlePipClose()),
            onStartWindowDrag: handlePipStartDrag,
            onEndWindowDrag: handlePipEndDrag,
          );
        }

        if (activeFfi == null) {
          return buildBar();
        }
        return ListenableBuilder(
          listenable: Listenable.merge([
            activeFfi.ffiModel,
            activeFfi.qualityMonitorModel,
          ]),
          builder: (_, __) => buildBar(),
        );
      });
    }

    // Keep `KapiRemotePipOverlay` permanently mounted around `desktopTab` at an
    // invariant tree depth so toggling `_pipActive` never unmounts `DesktopTab`
    // or kills active `RemotePage` FFI sessions.
    final child = Scaffold(
      backgroundColor: Theme.of(context).colorScheme.background,
      body: KapiRemotePipOverlay(
        active: _pipActive && useKapiUi,
        title: '',
        isZh: isZh,
        onToggleMute: handlePipToggleMute,
        onExitPip: () => unawaited(_exitPipIfActive(restoreFrame: true)),
        onClose: () => unawaited(handlePipClose()),
        onStartWindowDrag: handlePipStartDrag,
        onEndWindowDrag: handlePipEndDrag,
        hoverBarBuilder: buildLivePipHoverBar,
        child: desktopTab,
      ),
    );
    final tabWidget = isLinux
        ? buildVirtualWindowFrame(context, child)
        : workaroundWindowBorder(
            context,
            Obx(() => Container(
                  decoration: BoxDecoration(
                    border: Border.all(
                        color: MyTheme.color(context).border!,
                        width: stateGlobal.windowBorderWidth.value),
                  ),
                  child: child,
                )));
    return isMacOS || kUseCompatibleUiMode
        ? tabWidget
        : Obx(() => SubWindowDragToResizeArea(
              key: contentKey,
              child: tabWidget,
              // Specially configured for a better resize area and remote control.
              childPadding: kDragToResizeAreaPadding,
              resizeEdgeSize: stateGlobal.resizeEdgeSize.value,
              enableResizeEdges: subWindowManagerEnableResizeEdges,
              windowId: stateGlobal.windowId,
            ));
  }

  // Note: Some dup code to ../widgets/remote_toolbar
  Widget _tabMenuBuilder(String key, CancelFunc cancelFunc) {
    final List<MenuEntryBase<String>> menu = [];
    const EdgeInsets padding = EdgeInsets.only(left: 8.0, right: 5.0);
    final remotePage = tabController.state.value.tabs
        .firstWhere((tab) => tab.key == key)
        .page as RemotePage;
    final ffi = remotePage.ffi;
    final pi = ffi.ffiModel.pi;
    final perms = ffi.ffiModel.permissions;
    final sessionId = ffi.sessionId;
    final toolbarState = remotePage.toolbarState;
    menu.addAll([
      MenuEntryButton<String>(
        childBuilder: (TextStyle? style) => Obx(() => Text(
              translate(
                  toolbarState.hide.isTrue ? 'Show Toolbar' : 'Hide Toolbar'),
              style: style,
            )),
        proc: () {
          toolbarState.switchHide(sessionId);
          cancelFunc();
        },
        padding: padding,
      ),
    ]);

    final isZh = translate('Login') == '登录';
    int insertAt = 1;
    if (tabController.state.value.tabs.length > 1) {
      final splitAction = MenuEntryButton<String>(
        childBuilder: (TextStyle? style) => Text(
          translate('Move tab to new window'),
          style: style,
        ),
        proc: () async {
          await DesktopMultiWindow.invokeMethod(
              kMainWindowId,
              kWindowEventMoveTabToNewWindow,
              '${windowId()},$key,$sessionId,RemoteDesktop');
          cancelFunc();
        },
        padding: padding,
      );
      menu.insert(insertAt++, splitAction);
    }

    if (_otherRemoteWindowsCount.value > 0) {
      for (final target in _cachedOtherTargets.take(4)) {
        final label = target.title.isNotEmpty
            ? target.title
            : '#${target.windowId}';
        menu.insert(
          insertAt++,
          MenuEntryButton<String>(
            childBuilder: (TextStyle? style) => Text(
              isZh ? '合并到「$label」' : 'Merge into "$label"',
              style: style,
            ),
            proc: () async {
              await _mergeTabToWindow(key, target.windowId);
              cancelFunc();
            },
            padding: padding,
          ),
        );
      }
      menu.insert(
        insertAt++,
        MenuEntryButton<String>(
          childBuilder: (TextStyle? style) => Text(
            isZh ? '合并所有远控标签到此窗口' : 'Merge all remote tabs here',
            style: style,
          ),
          proc: () async {
            await _mergeAllRemoteTabsHere();
            cancelFunc();
          },
          padding: padding,
        ),
      );
    }

    if (perms['restart'] != false &&
        (pi.platform == kPeerPlatformLinux ||
            pi.platform == kPeerPlatformWindows ||
            pi.platform == kPeerPlatformMacOS)) {
      menu.add(MenuEntryButton<String>(
        childBuilder: (TextStyle? style) => Text(
          translate('Restart remote device'),
          style: style,
        ),
        proc: () => showRestartRemoteDevice(
            pi, peerId ?? '', sessionId, ffi.dialogManager),
        padding: padding,
        dismissOnClicked: true,
        dismissCallback: cancelFunc,
      ));
    }

    if (perms['keyboard'] != false && !ffi.ffiModel.viewOnly) {
      menu.add(RemoteMenuEntry.insertLock(sessionId, padding,
          dismissFunc: cancelFunc));

      if (pi.platform == kPeerPlatformLinux || pi.sasEnabled) {
        menu.add(RemoteMenuEntry.insertCtrlAltDel(sessionId, padding,
            dismissFunc: cancelFunc));
      }
    }

    menu.addAll([
      MenuEntryDivider<String>(),
      MenuEntryButton<String>(
        childBuilder: (TextStyle? style) => Text(
          translate('Close'),
          style: style,
        ),
        proc: () {
          tabController.closeBy(key);
          cancelFunc();
        },
        padding: padding,
      )
    ]);

    return mod_menu.PopupMenu<String>(
      items: menu
          .map((entry) => entry.build(
              context,
              const MenuConfig(
                commonColor: _MenuTheme.blueColor,
                height: _MenuTheme.height,
                dividerHeight: _MenuTheme.dividerHeight,
              )))
          .expand((i) => i)
          .toList(),
    );
  }

  void onRemoveId(String id) async {
    if (tabController.state.value.tabs.isEmpty) {
      // Clear PiP z-order / macOS traffic lights BEFORE hiding pooled window
      // (while keeping `_suppressWindowFrameSave = true` so the 380×236 PiP
      // frame never overwrites persisted window bounds on close).
      if (_pipActive) {
        await _exitPipIfActive(restoreFrame: false);
      }
      // Keep calling until the window status is hidden.
      //
      // Workaround for Windows:
      // If you click other buttons and close in msgbox within a very short period of time, the close may fail.
      // `await WindowController.fromWindowId(windowId()).close();`.
      Future<void> loopCloseWindow() async {
        int c = 0;
        final windowController = WindowController.fromWindowId(windowId());
        while (c < 20 &&
            tabController.state.value.tabs.isEmpty &&
            (!await windowController.isHidden())) {
          await windowController.close();
          await Future.delayed(Duration(milliseconds: 100));
          c++;
        }
      }

      loopCloseWindow();
    }
    ConnectionTypeState.delete(id);
    // Clean up relative mouse mode state for this peer.
    stateGlobal.relativeMouseModeState.remove(id);
    KapiRemoteDisplayTabsRegistry.remove(id);
    _update_remote_count();
  }

  int windowId() {
    return widget.params["windowId"];
  }

  Future<bool> handleWindowCloseButton() async {
    final connLength = tabController.length;
    if (connLength == 1) {
      if (await desktopTryShowTabAuditDialogCloseCancelled(
        id: tabController.state.value.tabs[0].key,
        tabController: tabController,
      )) {
        return false;
      }
    }
    if (connLength <= 1) {
      _clearAllTabs();
      return true;
    } else {
      final bool res;
      if (!option2bool(kOptionEnableConfirmClosingTabs,
          bind.mainGetLocalOption(key: kOptionEnableConfirmClosingTabs))) {
        res = true;
      } else {
        res = await closeConfirmDialog();
      }
      if (res) {
        _clearAllTabs();
      }
      return res;
    }
  }

  _update_remote_count() =>
      RemoteCountState.find().value = tabController.length;

  Future<dynamic> _remoteMethodHandler(call, fromWindowId) async {
    debugPrint(
        "[Remote Page] call ${call.method} with args ${call.arguments} from window $fromWindowId");

    dynamic returnValue;
    // for simplify, just replace connectionId
    if (call.method == kWindowEventNewRemoteDesktop) {
      final args = jsonDecode(call.arguments);
      final id = args['id'];
      final switchUuid = args['switch_uuid'];
      final sessionId = args['session_id'];
      final tabWindowId = args['tab_window_id'];
      final display = args['display'];
      final displays = args['displays'];
      final insertIndex = args['insert_index'] as int?;
      final skipWindowResize = args['skip_window_resize'] == true;
      final screenRect = parseParamScreenRect(args);
      final prePeerCount = tabController.length;
      final wasInPip = _pipActive;
      Future.delayed(Duration.zero, () async {
        if (_pipActive) {
          await _exitPipIfActive(restoreFrame: false);
        }
        if (stateGlobal.fullscreen.isTrue) {
          await WindowController.fromWindowId(windowId()).setFullscreen(false);
          stateGlobal.setFullscreen(false, procWnd: false);
        }
        if (!(skipWindowResize && prePeerCount > 0) || wasInPip) {
          await setNewConnectWindowFrame(windowId(), id!, prePeerCount,
              WindowType.RemoteDesktop, display, screenRect);
        }
        if (!_pipActive && _suppressWindowFrameSave) {
          if (mounted) {
            setState(() => _suppressWindowFrameSave = false);
          } else {
            _suppressWindowFrameSave = false;
          }
        }
        Future.delayed(Duration(milliseconds: isWindows ? 100 : 0), () async {
          await windowOnTop(windowId());
        });
      });
      ConnectionTypeState.init(id);
      tabController.add(
        TabInfo(
          key: id,
          label: id,
          selectedIcon: selectedIcon,
          unselectedIcon: unselectedIcon,
          onTabCloseButton: () async {
            if (await desktopTryShowTabAuditDialogCloseCancelled(
              id: id,
              tabController: tabController,
            )) {
              return;
            }
            tabController.closeBy(id);
          },
          page: RemotePage(
            key: ValueKey(id),
            id: id,
            sessionId: sessionId == null ? null : SessionID(sessionId),
            tabWindowId: tabWindowId,
            display: display,
            displays: displays?.cast<int>(),
            password: args['password'],
            loginMethod: args['loginMethod'] ?? '',
            toolbarState: ToolbarState(),
            tabController: tabController,
            switchUuid: switchUuid,
            forceRelay: args['forceRelay'],
            isSharedPassword: args['isSharedPassword'],
            kapiJoinMode: args['kapiJoinMode'] as String?,
            kapiForceTakeover: args['kapiForceTakeover'] == true,
          ),
        ),
        insertIndex: insertIndex,
      );
    } else if (call.method == kWindowDisableGrabKeyboard) {
      // ???
    } else if (call.method == "onDestroy") {
      _clearAllTabs();
    } else if (call.method == kWindowActionRebuild) {
      reloadCurrentWindow();
    } else if (call.method == kWindowEventActiveSession) {
      final jumpOk = tabController.jumpToByKey(call.arguments);
      if (jumpOk) {
        windowOnTop(windowId());
      }
      return jumpOk;
    } else if (call.method == kWindowEventActiveDisplaySession) {
      final args = jsonDecode(call.arguments);
      final id = args['id'];
      final display = args['display'];
      final jumpOk = tabController.jumpToByKeyAndDisplay(id, display);
      if (jumpOk) {
        windowOnTop(windowId());
      }
      return jumpOk;
    } else if (call.method == kWindowEventGetRemoteList) {
      return tabController.state.value.tabs
          .map((e) => e.key)
          .toList()
          .join(',');
    } else if (call.method == kWindowEventGetSessionIdList) {
      return tabController.state.value.tabs
          .map((e) => '${e.key},${(e.page as RemotePage).ffi.sessionId}')
          .toList()
          .join(';');
    } else if (call.method == kWindowEventGetCachedSessionData) {
      // Ready to show new window and close old tab.
      final args = jsonDecode(call.arguments);
      final id = args['id'];
      final close = args['close'];
      RemotePage? remotePage;
      try {
        remotePage = tabController.state.value.tabs
            .firstWhere((tab) => tab.key == id)
            .page as RemotePage;
        returnValue = remotePage.ffi.ffiModel.cachedPeerData.toString();
      } catch (e) {
        debugPrint('Failed to get cached session data: $e');
      }
      if (close && returnValue != null && remotePage != null) {
        remotePage.releaseMacOSInputForTabTransfer();
        closeSessionOnDispose[id] = false;
        tabController.closeBy(id);
      }
    } else if (call.method == kWindowEventRemoteWindowCoords) {
      final remotePage =
          tabController.state.value.selectedTabInfo.page as RemotePage;
      final ffi = remotePage.ffi;
      final displayRect = ffi.ffiModel.displaysRect();
      if (displayRect != null) {
        final wc = WindowController.fromWindowId(windowId());
        Rect? frame;
        try {
          frame = await wc.getFrame();
        } catch (e) {
          debugPrint(
              "Failed to get frame of window $windowId, it may be hidden");
        }
        if (frame != null) {
          ffi.cursorModel.moveLocal(0, 0);
          final coords = RemoteWindowCoords(
              frame,
              CanvasCoords.fromCanvasModel(ffi.canvasModel),
              CursorCoords.fromCursorModel(ffi.cursorModel),
              displayRect);
          returnValue = jsonEncode(coords.toJson());
        }
      }
    } else if (call.method == kWindowEventSetFullscreen) {
      final enteringFs = call.arguments == 'true';
      if (enteringFs && _pipActive) {
        unawaited(_exitPipIfActive(restoreFrame: false));
      }
      stateGlobal.setFullscreen(enteringFs);
    } else if (call.method == kWindowEventSetTabDropHighlight) {
      _dropHighlight.value = !_pipActive && call.arguments.toString() == '1';
    } else if (call.method == kWindowEventRemoteWindowCountChanged) {
      final total = int.tryParse(call.arguments.toString()) ?? 1;
      _otherRemoteWindowsCount.value = total > 1 ? total - 1 : 0;
      if (total > 1) {
        unawaited(_refreshOtherRemoteTargets());
      } else {
        _cachedOtherTargets = const [];
      }
    }
    _update_remote_count();
    return returnValue;
  }
}

/// A widget that displays a hint in the tab bar when relative mouse mode is active.
/// This helps users remember how to exit relative mouse mode.
class _RelativeMouseModeHint extends StatelessWidget {
  final DesktopTabController tabController;

  const _RelativeMouseModeHint({Key? key, required this.tabController})
      : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      // Check if there are any tabs
      if (tabController.state.value.tabs.isEmpty) {
        return const SizedBox.shrink();
      }

      // Get current selected tab's RemotePage
      final selectedTabInfo = tabController.state.value.selectedTabInfo;
      if (selectedTabInfo.page is! RemotePage) {
        return const SizedBox.shrink();
      }

      final remotePage = selectedTabInfo.page as RemotePage;
      final String peerId = remotePage.id;

      // Use global state to check relative mouse mode (synced from InputModel).
      // This avoids timing issues with FFI registration.
      final isRelativeMouseMode =
          stateGlobal.relativeMouseModeState[peerId] ?? false;

      if (!isRelativeMouseMode) {
        return const SizedBox.shrink();
      }

      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        margin: const EdgeInsets.only(right: 8),
        decoration: BoxDecoration(
          color: Colors.orange.withOpacity(0.2),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: Colors.orange.withOpacity(0.5)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.mouse,
              size: 14,
              color: Colors.orange[700],
            ),
            const SizedBox(width: 4),
            Text(
              translate(
                  'rel-mouse-exit-{${isMacOS ? "Cmd+G" : "Ctrl+Alt"}}-tip'),
              style: TextStyle(
                fontSize: 11,
                color: Colors.orange[700],
              ),
            ),
          ],
        ),
      );
    });
  }
}

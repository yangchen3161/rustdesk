import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bot_toast/bot_toast.dart';
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/overlay.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_home_view.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_peers_panel.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_server_card.dart';
import 'package:flutter_hbb/desktop/pages/desktop_tab_page.dart';
import 'package:flutter_hbb/desktop/pages/install_page.dart';
import 'package:flutter_hbb/desktop/pages/server_page.dart';
import 'package:flutter_hbb/desktop/screen/desktop_file_transfer_screen.dart';
import 'package:flutter_hbb/desktop/screen/desktop_view_camera_screen.dart';
import 'package:flutter_hbb/desktop/screen/desktop_port_forward_screen.dart';
import 'package:flutter_hbb/desktop/screen/desktop_remote_screen.dart';
import 'package:flutter_hbb/desktop/screen/desktop_terminal_screen.dart';
import 'package:flutter_hbb/desktop/widgets/refresh_wrapper.dart';
import 'package:flutter_hbb/models/kapi_peer_thumbnail_store.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:flutter_hbb/utils/platform_channel.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';

import 'common.dart';
import 'consts.dart';
import 'mobile/gestures/mac_gesture_config.dart';
import 'mobile/lume_defaults.dart';
import 'mobile/pages/home_page.dart';
import 'mobile/pages/server_page.dart';
import 'mobile/widgets/deploy_dialog.dart';
import 'models/platform_model.dart';

/// Basic window and launch properties.
int? kWindowId;
WindowType? kWindowType;
late List<String> kBootArgs;

Future<void> main(List<String> args) async {
  earlyAssert();
  WidgetsFlutterBinding.ensureInitialized();

  debugPrint("launch args: $args");
  kBootArgs = List.from(args);

  if (!isDesktop) {
    runMobileApp();
    return;
  }
  // main window
  if (args.isNotEmpty && args.first == 'multi_window') {
    kWindowId = int.parse(args[1]);
    stateGlobal.setWindowId(kWindowId!);
    if (!isMacOS) {
      WindowController.fromWindowId(kWindowId!).showTitleBar(false);
    }
    final argument = args[2].isEmpty
        ? <String, dynamic>{}
        : jsonDecode(args[2]) as Map<String, dynamic>;
    int type = argument['type'] ?? -1;
    // to-do: No need to parse window id ?
    // Because stateGlobal.windowId is a global value.
    argument['windowId'] = kWindowId;
    kWindowType = type.windowType;
    switch (kWindowType) {
      case WindowType.RemoteDesktop:
        desktopType = DesktopType.remote;
        runMultiWindow(
          argument,
          kAppTypeDesktopRemote,
        );
        break;
      case WindowType.FileTransfer:
        desktopType = DesktopType.fileTransfer;
        runMultiWindow(
          argument,
          kAppTypeDesktopFileTransfer,
        );
        break;
      case WindowType.ViewCamera:
        desktopType = DesktopType.viewCamera;
        runMultiWindow(
          argument,
          kAppTypeDesktopViewCamera,
        );
        break;
      case WindowType.PortForward:
        desktopType = DesktopType.portForward;
        runMultiWindow(
          argument,
          kAppTypeDesktopPortForward,
        );
        break;
      case WindowType.Terminal:
        desktopType = DesktopType.terminal;
        runMultiWindow(
          argument,
          kAppTypeDesktopTerminal,
        );
      default:
        break;
    }
  } else if (args.isNotEmpty && args.first == '--cm') {
    debugPrint("--cm started");
    desktopType = DesktopType.cm;
    await windowManager.ensureInitialized();
    runConnectionManagerScreen();
  } else if (args.contains('--install')) {
    runInstallPage();
  } else {
    desktopType = DesktopType.main;
    await windowManager.ensureInitialized();
    windowManager.setPreventClose(true);
    if (isMacOS) {
      disableWindowMovable(kWindowId);
    }
    runMainApp(true);
  }
}

Future<void> initEnv(String appType) async {
  // global shared preference
  await platformFFI.init(appType);
  // global FFI, use this **ONLY** for global configuration
  // for convenience, use global FFI on mobile platform
  // focus on multi-ffi on desktop first
  await initGlobalFFI();
  // await Firebase.initializeApp();
  _registerEventHandler();
  // Update the system theme.
  updateSystemWindowTheme();
}

Future<void> _warmInitialConnectStatus({
  Duration timeout = const Duration(milliseconds: 250),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    try {
      final raw = await bind.mainGetConnectStatus();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        final statusNum = decoded['status_num'] as int?;
        final videoCount = decoded['video_conn_count'];
        if (videoCount is int) {
          stateGlobal.videoConnCount.value = videoCount;
        }
        if (statusNum == 1) {
          stateGlobal.svcStatus.value = SvcStatus.ready;
          return;
        } else if (statusNum == 0) {
          stateGlobal.svcStatus.value = SvcStatus.connecting;
        }
      }
    } catch (_) {
      // Ignore transient startup IPC errors while daemon connects.
    }
    if (!DateTime.now().isBefore(deadline)) return;
    await Future.delayed(const Duration(milliseconds: 25));
  }
}

const String _kStartupPrewarmOnlineHandlerName = 'kapi_startup_prewarm_onlines';

/// Fires a bounded non-blocking online status pre-warm for cached peers before
/// revealing the main window so cold launches paint live online badges on
/// Frame 1 instead of flashing Offline -> Online across the first few seconds.
Future<void> _startInitialOnlinePrewarm() {
  final ids = <String>{};
  for (final ab in gFFI.abModel.addressbooks.values) {
    for (final peer in ab.peers) {
      final clean = trimID(peer.id);
      if (clean.isNotEmpty) ids.add(clean);
    }
  }
  for (final peer in gFFI.groupModel.peers) {
    final clean = trimID(peer.id);
    if (clean.isNotEmpty) ids.add(clean);
  }
  if (ids.isEmpty) {
    return Future<void>.value();
  }
  final completer = Completer<void>();
  platformFFI.registerEventHandler(
    'callback_query_onlines',
    _kStartupPrewarmOnlineHandlerName,
    (evt) async {
      KapiStartupOnlineCache.seedFromEvent(evt);
      if (!completer.isCompleted) {
        completer.complete();
      }
    },
    replace: true,
  );
  try {
    bind.queryOnlines(ids: ids.toList(growable: false));
  } catch (_) {
    if (!completer.isCompleted) {
      completer.complete();
    }
  }
  return completer.future;
}

void runMainApp(bool startService) async {
  // register uni links
  await initEnv(kAppTypeMain);
  checkUpdate();
  // trigger connection status updater
  await bind.mainCheckConnectStatus();
  if (startService) {
    gFFI.serverModel.startService();
  }
  await Future.wait([
    gFFI.abModel.loadCache(),
    gFFI.groupModel.loadCache(),
    gFFI.serverModel
        .fetchID()
        .catchError((_) {})
        .timeout(const Duration(milliseconds: 300), onTimeout: () {}),
    KapiPeerThumbnailStore.instance
        .ensureInitialized()
        .then((_) => KapiPeerThumbnailStore.instance.prewarmImageCache())
        .catchError((_) {})
        .timeout(const Duration(milliseconds: 250), onTimeout: () {}),
    prewarmKapiDesktopVersionMetadata()
        .catchError((_) {})
        .timeout(const Duration(milliseconds: 150), onTimeout: () {}),
    _warmInitialConnectStatus(timeout: const Duration(milliseconds: 250)),
  ]);
  final onlinePrewarm = _startInitialOnlinePrewarm();
  gFFI.userModel.refreshCurrentUser();
  runApp(App());

  bool? alwaysOnTop;
  if (isDesktop) {
    alwaysOnTop =
        bind.mainGetBuildinOption(key: "main-window-always-on-top") == 'Y';
  }

  // Set window option.
  WindowOptions windowOptions = getHiddenTitleBarWindowOptions(
      isMainWindow: true, alwaysOnTop: alwaysOnTop);
  windowManager.waitUntilReadyToShow(windowOptions, () async {
    // Restore the location and chrome of the main window before showing it so
    // Windows and macOS do not flash through style/opacity/size/content transitions while visible.
    await restoreWindowPosition(WindowType.Main);
    await windowManager.setTitle(getWindowName());
    // Do not use `windowManager.setResizable()` here.
    await setResizable(!bind.isIncomingOnly());
    try {
      await onlinePrewarm.timeout(
        const Duration(milliseconds: 250),
        onTimeout: () {},
      );
    } finally {
      platformFFI.unregisterEventHandler(
        'callback_query_onlines',
        _kStartupPrewarmOnlineHandlerName,
      );
    }
    // Check the startup argument, if we successfully handle the argument, we keep the main window hidden.
    final handledByUniLinks = await initUniLinks();
    debugPrint("handled by uni links: $handledByUniLinks");
    final headlessSmoke =
        isMacOS && Platform.environment['KAPIDESK_SMOKE_HEADLESS'] == '1';
    if (handledByUniLinks || handleUriLink(cmdArgs: kBootArgs) || headlessSmoke) {
      if (headlessSmoke) {
        // Headless release smoke mode: verify full Flutter + FFI boot without
        // revealing or activating the NSWindow onto the desktop.
        rustDeskWinManager.registerActiveWindow(kWindowMainId);
      } else {
        windowManager.hide();
      }
    } else {
      if (isWindows || isMacOS) {
        // Give Flutter a brief opportunity to rasterize a hydrated frame at the
        // restored window size before revealing the native window, avoiding
        // unpainted flashes and cold-start hydration jumps.
        WidgetsBinding.instance.scheduleFrame();
        await WidgetsBinding.instance.endOfFrame
            .timeout(const Duration(milliseconds: 250), onTimeout: () {});
      }
      await windowManager.show();
      await windowManager.focus();
      if (isMacOS) {
        await RdPlatformChannel.instance.activateMainWindow();
      }
      // Move registration of active main window here to prevent from async visible check.
      rustDeskWinManager.registerActiveWindow(kWindowMainId);
    }
    // Neither Windows nor macOS hides the main window via opacity 0; calling
    // `setOpacity(1)` after `show()` injects WS_EX_LAYERED on Windows or an
    // unnecessary alpha-layer commit on macOS, causing a post-show flash.
    if (!isWindows && !isMacOS) {
      windowManager.setOpacity(1);
    }
  });
}

void runMobileApp() async {
  await initEnv(kAppTypeMain);
  await ensureLumeDeskMobileDefaults();
  await ensureMobileDefaultAudioMuted();
  checkUpdate();
  if (isAndroid) androidChannelInit();
  if (isAndroid) platformFFI.syncAndroidServiceAppDirConfigPath();
  draggablePositions.load();
  await Future.wait([gFFI.abModel.loadCache(), gFFI.groupModel.loadCache()]);
  gFFI.userModel.refreshCurrentUser();
  runApp(App());
  await initUniLinks();
}

void runMultiWindow(
  Map<String, dynamic> argument,
  String appType,
) async {
  await initEnv(appType);
  final title = getWindowName();
  // set prevent close to true, we handle close event manually
  WindowController.fromWindowId(kWindowId!).setPreventClose(true);
  if (isMacOS) {
    disableWindowMovable(kWindowId);
  }
  late Widget widget;
  switch (appType) {
    case kAppTypeDesktopRemote:
      draggablePositions.load();
      widget = DesktopRemoteScreen(
        params: argument,
      );
      break;
    case kAppTypeDesktopFileTransfer:
      widget = DesktopFileTransferScreen(
        params: argument,
      );
      break;
    case kAppTypeDesktopViewCamera:
      draggablePositions.load();
      widget = DesktopViewCameraScreen(
        params: argument,
      );
      break;
    case kAppTypeDesktopPortForward:
      widget = DesktopPortForwardScreen(
        params: argument,
      );
      break;
    case kAppTypeDesktopTerminal:
      widget = DesktopTerminalScreen(
        params: argument,
      );
      break;
    default:
      // no such appType
      exit(0);
  }
  _runApp(
    title,
    widget,
    MyTheme.currentThemeMode(),
  );
  // we do not hide titlebar on win7 because of the frame overflow.
  if (kUseCompatibleUiMode) {
    WindowController.fromWindowId(kWindowId!).showTitleBar(true);
  }
  switch (appType) {
    case kAppTypeDesktopRemote:
      // If screen rect is set, the window will be moved to the target screen and then set fullscreen.
      if (argument['screen_rect'] == null) {
        // display can be used to control the offset of the window.
        await restoreWindowPosition(
          WindowType.RemoteDesktop,
          windowId: kWindowId!,
          peerId: argument['id'] as String?,
          display: argument['display'] as int?,
        );
      }
      break;
    case kAppTypeDesktopFileTransfer:
      await restoreWindowPosition(WindowType.FileTransfer,
          windowId: kWindowId!);
      break;
    case kAppTypeDesktopViewCamera:
      // If screen rect is set, the window will be moved to the target screen and then set fullscreen.
      if (argument['screen_rect'] == null) {
        // display can be used to control the offset of the window.
        await restoreWindowPosition(
          WindowType.ViewCamera,
          windowId: kWindowId!,
          peerId: argument['id'] as String?,
          // FIXME: fix display index.
          display: argument['display'] as int?,
        );
      }
      break;
    case kAppTypeDesktopPortForward:
      await restoreWindowPosition(WindowType.PortForward, windowId: kWindowId!);
      break;
    case kAppTypeDesktopTerminal:
      await restoreWindowPosition(WindowType.Terminal, windowId: kWindowId!);
      break;
    default:
      // no such appType
      exit(0);
  }
  // show window from hidden status
  WindowController.fromWindowId(kWindowId!).show();
}

void runConnectionManagerScreen() async {
  await initEnv(kAppTypeConnectionManager);
  _runApp(
    '',
    const DesktopServerPage(),
    MyTheme.currentThemeMode(),
  );
  final hide = await bind.cmGetConfig(name: "hide_cm") == 'true';
  gFFI.serverModel.hideCm = hide;
  if (hide) {
    await hideCmWindow(isStartup: true);
  } else {
    await showCmWindow(isStartup: true);
  }
  setResizable(false);
  // Start the uni links handler and redirect links to Native, not for Flutter.
  listenUniLinks(handleByFlutter: false);
}

bool _isCmReadyToShow = false;
bool _isCmWindowVisible = false;
bool _cmWindowShowing = false;

/// Monotonic tick incremented each time `showCmWindow` finishes native setup
/// (`waitUntilReadyToShow` + `setSizeAlignment`), letting `ConnectionManager`
/// and `KapiConnectionCard` sync macOS window buttons and auto-collapse safely
/// without racing `showCmWindow`.
final ValueNotifier<int> kapiCmWindowReadyEpoch = ValueNotifier<int>(0);

bool get isKapiCmWindowReady =>
    isTest || (_isCmReadyToShow && _isCmWindowVisible && !_cmWindowShowing);

showCmWindow({bool isStartup = false}) async {
  if (isStartup) {
    _cmWindowShowing = true;
    try {
      WindowOptions windowOptions = getHiddenTitleBarWindowOptions(
          size: kConnectionManagerWindowSizeClosedChat, alwaysOnTop: true);
      await windowManager.waitUntilReadyToShow(windowOptions, null);
      bind.mainHideDock();
      if (isWindows) {
        await RdPlatformChannel.instance.setExcludeFromCapture(true);
      }
      await Future.wait([
        windowManager.show(),
        windowManager.focus(),
        windowManager.setOpacity(1)
      ]);
      // ensure initial window size to be changed
      await windowManager.setSizeAlignment(
          kConnectionManagerWindowSizeClosedChat, Alignment.topRight);
      _isCmReadyToShow = true;
      _isCmWindowVisible = true;
    } finally {
      _cmWindowShowing = false;
      kapiCmWindowReadyEpoch.value++;
    }
  } else if (_isCmReadyToShow) {
    if (_cmWindowShowing) return;
    if (_isCmWindowVisible) {
      if (await windowManager.getOpacity() == 1) return;
      if (_cmWindowShowing) return;
    }
    _cmWindowShowing = true;
    try {
      if (await windowManager.getOpacity() != 1) {
        if (shouldUseKapiMacDesktopUi()) {
          KapiCmWindowSizeController.shared.resetTrackedState();
        }
        if (isWindows) {
          await RdPlatformChannel.instance.setExcludeFromCapture(true);
        }
        await windowManager.setOpacity(1);
        await windowManager.focus();
        await windowManager.minimize(); //needed
        await windowManager.setSizeAlignment(
            kConnectionManagerWindowSizeClosedChat, Alignment.topRight);
        windowOnTop(null);
      }
      _isCmWindowVisible = true;
    } finally {
      _cmWindowShowing = false;
      kapiCmWindowReadyEpoch.value++;
    }
  }
}

hideCmWindow({bool isStartup = false}) async {
  if (isStartup) {
    WindowOptions windowOptions = getHiddenTitleBarWindowOptions(
        size: kConnectionManagerWindowSizeClosedChat);
    windowManager.setOpacity(0);
    await windowManager.waitUntilReadyToShow(windowOptions, null);
    bind.mainHideDock();
    await windowManager.minimize();
    await windowManager.hide();
    _isCmReadyToShow = true;
    _isCmWindowVisible = false;
  } else if (_isCmReadyToShow) {
    _isCmWindowVisible = false;
    if (shouldUseKapiMacDesktopUi()) {
      KapiCmWindowSizeController.shared.resetTrackedState();
    }
    if (await windowManager.getOpacity() != 0) {
      await windowManager.setOpacity(0);
      bind.mainHideDock();
      await windowManager.minimize();
      await windowManager.hide();
    }
  }
}

void _runApp(
  String title,
  Widget home,
  ThemeMode themeMode,
) {
  final botToastBuilder = BotToastInit();
  runApp(RefreshWrapper(
    builder: (context) => GetMaterialApp(
      navigatorKey: globalKey,
      debugShowCheckedModeBanner: false,
      title: title,
      theme: MyTheme.lightTheme,
      darkTheme: MyTheme.darkTheme,
      themeMode: themeMode,
      home: home,
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: supportedLocales,
      navigatorObservers: [
        // FirebaseAnalyticsObserver(analytics: analytics),
        BotToastNavigatorObserver(),
      ],
      builder: (context, child) {
        child = _keepScaleBuilder(context, child);
        child = botToastBuilder(context, child);
        return child;
      },
    ),
  ));
}

void runInstallPage() async {
  await windowManager.ensureInitialized();
  await initEnv(kAppTypeMain);
  _runApp('', const InstallPage(), MyTheme.currentThemeMode());
  WindowOptions windowOptions =
      getHiddenTitleBarWindowOptions(size: Size(800, 600), center: true);
  windowManager.waitUntilReadyToShow(windowOptions, () async {
    windowManager.show();
    windowManager.focus();
    windowManager.setOpacity(1);
    windowManager.setAlignment(Alignment.center); // ensure
  });
}

WindowOptions getHiddenTitleBarWindowOptions(
    {bool isMainWindow = false,
    Size? size,
    bool center = false,
    bool? alwaysOnTop}) {
  var defaultTitleBarStyle = TitleBarStyle.hidden;
  // we do not hide titlebar on win7 because of the frame overflow.
  if (kUseCompatibleUiMode) {
    defaultTitleBarStyle = TitleBarStyle.normal;
  }
  return WindowOptions(
    size: size,
    center: center,
    backgroundColor:
        ((isMacOS || isWindows) && isMainWindow) ? null : Colors.transparent,
    skipTaskbar: false,
    titleBarStyle: defaultTitleBarStyle,
    alwaysOnTop: alwaysOnTop,
  );
}

class App extends StatefulWidget {
  @override
  State<App> createState() => _AppState();
}

class _AppState extends State<App> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.window.onPlatformBrightnessChanged = () {
      final userPreference = MyTheme.getThemeModePreference();
      if (userPreference != ThemeMode.system) return;
      WidgetsBinding.instance.handlePlatformBrightnessChanged();
      final systemIsDark =
          WidgetsBinding.instance.platformDispatcher.platformBrightness ==
              Brightness.dark;
      final ThemeMode to;
      if (systemIsDark) {
        to = ThemeMode.dark;
      } else {
        to = ThemeMode.light;
      }
      Get.changeThemeMode(to);
      // Synchronize the window theme of the system.
      updateSystemWindowTheme();
      if (desktopType == DesktopType.main) {
        bind.mainChangeTheme(dark: to.toShortString());
      }
    };
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _updateOrientation());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeMetrics() {
    _updateOrientation();
  }

  void _updateOrientation() {
    if (isDesktop) return;

    // Don't use `MediaQuery.of(context).orientation` in `didChangeMetrics()`,
    // my test (Flutter 3.19.6, Android 14) is always the reverse value.
    // https://github.com/flutter/flutter/issues/60899
    // stateGlobal.isPortrait.value =
    //     MediaQuery.of(context).orientation == Orientation.portrait;

    final orientation = View.of(context).physicalSize.aspectRatio > 1
        ? Orientation.landscape
        : Orientation.portrait;
    stateGlobal.isPortrait.value = orientation == Orientation.portrait;
  }

  @override
  Widget build(BuildContext context) {
    // final analytics = FirebaseAnalytics.instance;
    final botToastBuilder = BotToastInit();
    return RefreshWrapper(builder: (context) {
      return MultiProvider(
        providers: [
          // global configuration
          // use session related FFI when in remote control or file transfer page
          ChangeNotifierProvider.value(value: gFFI.ffiModel),
          ChangeNotifierProvider.value(value: gFFI.imageModel),
          ChangeNotifierProvider.value(value: gFFI.cursorModel),
          ChangeNotifierProvider.value(value: gFFI.canvasModel),
          ChangeNotifierProvider.value(value: gFFI.peerTabModel),
        ],
        child: GetMaterialApp(
          navigatorKey: globalKey,
          debugShowCheckedModeBanner: false,
          title: isWeb
              ? '${bind.mainGetAppNameSync()} Web Client V2 (Preview)'
              : bind.mainGetAppNameSync(),
          theme: MyTheme.lightTheme,
          darkTheme: MyTheme.darkTheme,
          themeMode: MyTheme.currentThemeMode(),
          home: isDesktop
              ? const DesktopTabPage()
              : isWeb
                  ? WebHomePage()
                  : HomePage(),
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: supportedLocales,
          navigatorObservers: [
            // FirebaseAnalyticsObserver(analytics: analytics),
            BotToastNavigatorObserver(),
          ],
          builder: isAndroid
              ? (context, child) {
                  child = _keepScaleBuilder(context, child);
                  child = botToastBuilder(context, child);
                  return AccessibilityListener(child: child);
                }
              : (context, child) {
                  child = _keepScaleBuilder(context, child);
                  child = botToastBuilder(context, child);
                  if ((isDesktop && desktopType == DesktopType.main) ||
                      isWebDesktop) {
                    child = keyListenerBuilder(context, child);
                  }
                  if (isLinux) {
                    return buildVirtualWindowFrame(context, child);
                  } else {
                    return workaroundWindowBorder(context, child);
                  }
                },
        ),
      );
    });
  }
}

Widget _keepScaleBuilder(BuildContext context, Widget? child) {
  return MediaQuery(
    data: MediaQuery.of(context).copyWith(
      textScaler: TextScaler.linear(1.0),
    ),
    child: child ?? Container(),
  );
}

_registerEventHandler() {
  if (isDesktop && desktopType != DesktopType.main) {
    platformFFI.registerEventHandler('theme', 'theme', (evt) async {
      String? dark = evt['dark'];
      if (dark != null) {
        await MyTheme.changeDarkMode(MyTheme.themeModeFromString(dark));
      }
    });
    platformFFI.registerEventHandler('language', 'language', (_) async {
      reloadAllWindows();
    });
  }
  if (isAndroid) {
    platformFFI.registerEventHandler(
        'android_needs_deploy', 'android_needs_deploy', (_) async {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        showDeployPromptDialog();
      });
    });
  }
}

Widget keyListenerBuilder(BuildContext context, Widget? child) {
  return _KapiShiftKeyListener(child: child ?? Container());
}

class _KapiShiftKeyListener extends StatefulWidget {
  final Widget child;

  const _KapiShiftKeyListener({required this.child});

  @override
  State<_KapiShiftKeyListener> createState() => _KapiShiftKeyListenerState();
}

class _KapiShiftKeyListenerState extends State<_KapiShiftKeyListener> {
  // `skipTraversal: isWeb` is to fix "Bad state: RenderBox was not laid out: minified:aeL#c19e4"
  late final FocusNode _focusNode = FocusNode(skipTraversal: isWeb);

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RawKeyboardListener(
      // Keep this keyboard-only wrapper from taking focus away from web inputs.
      includeSemantics: !isWeb,
      focusNode: _focusNode,
      child: widget.child,
      onKey: (RawKeyEvent event) {
        if (event.logicalKey == LogicalKeyboardKey.shiftLeft) {
          if (event is RawKeyDownEvent) {
            gFFI.peerTabModel.setShiftDown(true);
          } else if (event is RawKeyUpEvent) {
            gFFI.peerTabModel.setShiftDown(false);
          }
        }
      },
    );
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/kapi_app_updater.dart';
import 'package:flutter_hbb/common/widgets/audio_input.dart';
import 'package:flutter_hbb/common/widgets/kapi_update_widgets.dart';
import 'package:flutter_hbb/common/widgets/setting_widgets.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/pages/desktop_home_page.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/page_body.dart';
import 'package:flutter_hbb/desktop/pages/desktop_keyboard_shortcuts_page.dart';
import 'package:flutter_hbb/desktop/pages/desktop_tab_page.dart';
import 'package:flutter_hbb/desktop/widgets/remote_toolbar.dart';
import 'package:flutter_hbb/mobile/mobile_connect_warmup.dart';
import 'package:flutter_hbb/mobile/widgets/dialog.dart';
import 'package:flutter_hbb/common/widgets/kapi_auto_unlock_dialog.dart';
import 'package:flutter_hbb/models/kapi_account_trust.dart';
import 'package:flutter_hbb/models/kapi_privacy_guard.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/printer_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/models/shortcut_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../common/widgets/dialog.dart';
import '../../common/widgets/login.dart';

const double _kTabWidth = 200;
const double _kTabHeight = 42;
const double _kCardFixedWidth = 540;
const double _kCardLeftMargin = 15;
const double _kContentHMargin = 15;
const double _kContentHSubMargin = _kContentHMargin + 33;
const double _kCheckBoxLeftMargin = 10;
const double _kRadioLeftMargin = 10;
const double _kListViewBottomMargin = 15;
const double _kTitleFontSize = 20;
const double _kContentFontSize = 15;
const Color _accentColor = MyTheme.accent;
const String _kSettingPageControllerTag = 'settingPageController';
const String _kSettingPageTabKeyTag = 'settingPageTabKey';

class _TabInfo {
  late final SettingsTabKey key;
  late final String label;
  late final IconData unselected;
  late final IconData selected;
  _TabInfo(this.key, this.label, this.unselected, this.selected);
}

enum SettingsTabKey {
  general,
  safety,
  network,
  display,
  account,
  printer,
  about,
}

/// Routes desktop settings requests directly into [KapiDesktopHomeContent]'s
/// embedded right-pane settings workspace instead of spawning a separate legacy
/// RustDesk tab that replaces the KapiDesk sidebar shell.
class KapiDesktopEmbeddedSettingsRouter {
  static bool Function(SettingsTabKey tab)? onOpenEmbedded;

  static bool tryOpen(SettingsTabKey tab) {
    final handler = onOpenEmbedded;
    if (!shouldUseKapiMacDesktopUi() || handler == null) {
      return false;
    }
    return handler(tab);
  }
}

/// Inherited marker indicating that settings cards are rendered inside
/// KapiDesk's embedded right-pane workspace (using KapiDesktopPalette cards
/// and responsive width without legacy RustDesk left gutters).
class KapiEmbeddedSettingsScope extends InheritedWidget {
  final bool embedded;

  const KapiEmbeddedSettingsScope({
    super.key,
    required this.embedded,
    required super.child,
  });

  static bool isEmbedded(BuildContext context) {
    return context
            .dependOnInheritedWidgetOfExactType<KapiEmbeddedSettingsScope>()
            ?.embedded ??
        false;
  }

  @override
  bool updateShouldNotify(KapiEmbeddedSettingsScope oldWidget) =>
      embedded != oldWidget.embedded;
}

/// Embedded settings body hosted inside KapiDesk's desktop right pane so users
/// never leave the main sidebar shell when configuring Security, General, or
/// Display preferences.
class KapiEmbeddedSettingsBody extends StatefulWidget {
  final SettingsTabKey activeTab;

  const KapiEmbeddedSettingsBody({
    super.key,
    required this.activeTab,
  });

  @override
  State<KapiEmbeddedSettingsBody> createState() =>
      _KapiEmbeddedSettingsBodyState();
}

class _KapiEmbeddedSettingsBodyState extends State<KapiEmbeddedSettingsBody>
    with WidgetsBindingObserver {
  final RxBool _block = false.obs;
  final RxBool _canBeBlocked = false.obs;
  final Set<SettingsTabKey> _visitedTabs = <SettingsTabKey>{};
  Timer? _videoConnTimer;

  static const List<SettingsTabKey> _supportedTabs = [
    SettingsTabKey.safety,
    SettingsTabKey.general,
    SettingsTabKey.display,
  ];

  @override
  void initState() {
    super.initState();
    _visitedTabs.add(widget.activeTab);
    WidgetsBinding.instance.addObserver(this);
    _videoConnTimer =
        periodic_immediate(const Duration(milliseconds: 1000), () async {
      if (!mounted) return;
      final blocked = await canBeBlocked();
      if (!mounted) return;
      _canBeBlocked.value = blocked;
    });
  }

  @override
  void didUpdateWidget(covariant KapiEmbeddedSettingsBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    _visitedTabs.add(widget.activeTab);
  }

  @override
  void dispose() {
    _videoConnTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      shouldBeBlocked(_block, canBeBlocked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    final idx = _supportedTabs.indexOf(widget.activeTab);
    final safeIdx = idx >= 0 ? idx : 0;
    final activeKey = _supportedTabs[safeIdx];
    _visitedTabs.add(activeKey);

    return KapiEmbeddedSettingsScope(
      embedded: true,
      child: Obx(() {
        final videoConnBlock =
            _canBeBlocked.value && stateGlobal.videoConnCount > 0;
        return Stack(
          children: [
            buildRemoteBlock(
              block: _block,
              mask: false,
              use: canBeBlocked,
              child: preventMouseKeyBuilder(
                block: videoConnBlock,
                child: Container(
                  color: p.windowBg,
                  child: IndexedStack(
                    index: safeIdx,
                    children: [
                      _visitedTabs.contains(SettingsTabKey.safety)
                          ? const _Safety()
                          : const SizedBox.shrink(),
                      _visitedTabs.contains(SettingsTabKey.general)
                          ? const _General()
                          : const SizedBox.shrink(),
                      _visitedTabs.contains(SettingsTabKey.display)
                          ? const _Display()
                          : const SizedBox.shrink(),
                    ],
                  ),
                ),
              ),
            ),
            if (videoConnBlock)
              Container(
                color: Colors.black.withOpacity(0.5),
              ),
          ],
        );
      }),
    );
  }
}

class DesktopSettingPage extends StatefulWidget {
  final SettingsTabKey initialTabkey;
  static final List<SettingsTabKey> tabKeys = [
    if (bind.mainGetBuildinOption(key: kOptionHideGeneralSetting) != 'Y')
      SettingsTabKey.general,
    if (!isWeb &&
        !bind.isOutgoingOnly() &&
        !bind.isDisableSettings() &&
        bind.mainGetBuildinOption(key: kOptionHideSecuritySetting) != 'Y')
      SettingsTabKey.safety,
    if (!bind.isIncomingOnly()) SettingsTabKey.display,
    if (!bind.isDisableAccount()) SettingsTabKey.account,
    SettingsTabKey.about,
  ];

  DesktopSettingPage({Key? key, required this.initialTabkey}) : super(key: key);

  @override
  State<DesktopSettingPage> createState() =>
      _DesktopSettingPageState(initialTabkey);

  static void switch2page(SettingsTabKey page) {
    if (KapiDesktopEmbeddedSettingsRouter.tryOpen(page)) {
      return;
    }
    try {
      int index = tabKeys.indexOf(page);
      if (index == -1) {
        return;
      }
      if (Get.isRegistered<PageController>(tag: _kSettingPageControllerTag) &&
          Get.isRegistered<Rx<SettingsTabKey>>(tag: _kSettingPageTabKeyTag)) {
        DesktopTabPage.onAddSetting(initialPage: page);
        PageController controller =
            Get.find<PageController>(tag: _kSettingPageControllerTag);
        Rx<SettingsTabKey> selected =
            Get.find<Rx<SettingsTabKey>>(tag: _kSettingPageTabKeyTag);
        selected.value = page;
        controller.jumpToPage(index);
      } else {
        DesktopTabPage.onAddSetting(initialPage: page);
      }
    } catch (e) {
      debugPrintStack(label: '$e');
    }
  }
}

class _DesktopSettingPageState extends State<DesktopSettingPage>
    with
        TickerProviderStateMixin,
        AutomaticKeepAliveClientMixin,
        WidgetsBindingObserver {
  late PageController controller;
  late Rx<SettingsTabKey> selectedTab;

  @override
  bool get wantKeepAlive => true;

  final RxBool _block = false.obs;
  final RxBool _canBeBlocked = false.obs;
  Timer? _videoConnTimer;

  _DesktopSettingPageState(SettingsTabKey initialTabkey) {
    var initialIndex = DesktopSettingPage.tabKeys.indexOf(initialTabkey);
    if (initialIndex == -1) {
      initialIndex = 0;
    }
    selectedTab = DesktopSettingPage.tabKeys[initialIndex].obs;
    Get.put<Rx<SettingsTabKey>>(selectedTab, tag: _kSettingPageTabKeyTag);
    controller = PageController(initialPage: initialIndex);
    Get.put<PageController>(controller, tag: _kSettingPageControllerTag);
    controller.addListener(() {
      if (controller.page != null) {
        int page = controller.page!.toInt();
        if (page < DesktopSettingPage.tabKeys.length) {
          selectedTab.value = DesktopSettingPage.tabKeys[page];
        }
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      shouldBeBlocked(_block, canBeBlocked);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _videoConnTimer =
        periodic_immediate(Duration(milliseconds: 1000), () async {
      if (!mounted) {
        return;
      }
      final blocked = await canBeBlocked();
      if (!mounted) {
        return;
      }
      _canBeBlocked.value = blocked;
    });
  }

  @override
  void dispose() {
    _videoConnTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    Get.delete<PageController>(tag: _kSettingPageControllerTag);
    Get.delete<Rx<SettingsTabKey>>(tag: _kSettingPageTabKeyTag);
    // Get.delete does not dispose a plain ChangeNotifier.
    controller.dispose();
    super.dispose();
  }

  List<_TabInfo> _settingTabs() {
    final List<_TabInfo> settingTabs = <_TabInfo>[];
    for (final tab in DesktopSettingPage.tabKeys) {
      switch (tab) {
        case SettingsTabKey.general:
          settingTabs.add(_TabInfo(
              tab, 'General', Icons.settings_outlined, Icons.settings));
          break;
        case SettingsTabKey.safety:
          settingTabs.add(_TabInfo(tab, 'Security',
              Icons.enhanced_encryption_outlined, Icons.enhanced_encryption));
          break;
        case SettingsTabKey.network:
          settingTabs
              .add(_TabInfo(tab, 'Network', Icons.link_outlined, Icons.link));
          break;
        case SettingsTabKey.display:
          settingTabs.add(_TabInfo(tab, 'Display',
              Icons.desktop_windows_outlined, Icons.desktop_windows));
          break;
        case SettingsTabKey.account:
          settingTabs.add(
              _TabInfo(tab, 'Account', Icons.person_outline, Icons.person));
          break;
        case SettingsTabKey.printer:
          settingTabs
              .add(_TabInfo(tab, 'Printer', Icons.print_outlined, Icons.print));
          break;
        case SettingsTabKey.about:
          settingTabs
              .add(_TabInfo(tab, 'About', Icons.info_outline, Icons.info));
          break;
      }
    }
    return settingTabs;
  }

  List<Widget> _children() {
    final children = List<Widget>.empty(growable: true);
    for (final tab in DesktopSettingPage.tabKeys) {
      switch (tab) {
        case SettingsTabKey.general:
          children.add(const _General());
          break;
        case SettingsTabKey.safety:
          children.add(const _Safety());
          break;
        case SettingsTabKey.network:
          children.add(const _Network());
          break;
        case SettingsTabKey.display:
          children.add(const _Display());
          break;
        case SettingsTabKey.account:
          children.add(const _Account());
          break;
        case SettingsTabKey.printer:
          children.add(const _Printer());
          break;
        case SettingsTabKey.about:
          children.add(const _About());
          break;
      }
    }
    return children;
  }

  Widget _buildBlock({required List<Widget> children}) {
    // check both mouseMoveTime and videoConnCount
    return Obx(() {
      final videoConnBlock =
          _canBeBlocked.value && stateGlobal.videoConnCount > 0;
      return Stack(children: [
        buildRemoteBlock(
          block: _block,
          mask: false,
          use: canBeBlocked,
          child: preventMouseKeyBuilder(
            child: Row(children: children),
            block: videoConnBlock,
          ),
        ),
        if (videoConnBlock)
          Container(
            color: Colors.black.withOpacity(0.5),
          )
      ]);
    });
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.background,
      body: _buildBlock(
        children: <Widget>[
          SizedBox(
            width: _kTabWidth,
            child: Column(
              children: [
                _header(context),
                Flexible(child: _listView(tabs: _settingTabs())),
              ],
            ),
          ),
          const VerticalDivider(width: 1),
          Expanded(
            child: Container(
              color: Theme.of(context).scaffoldBackgroundColor,
              child: PageView(
                controller: controller,
                physics: NeverScrollableScrollPhysics(),
                children: _children(),
              ),
            ),
          )
        ],
      ),
    );
  }

  Widget _header(BuildContext context) {
    final settingsText = Text(
      translate('Settings'),
      textAlign: TextAlign.left,
      style: const TextStyle(
        color: _accentColor,
        fontSize: _kTitleFontSize,
        fontWeight: FontWeight.w400,
      ),
    );
    return Row(
      children: [
        if (isWeb)
          IconButton(
            onPressed: () {
              if (Navigator.canPop(context)) {
                Navigator.pop(context);
              }
            },
            icon: Icon(Icons.arrow_back),
          ).marginOnly(left: 5),
        if (isWeb)
          SizedBox(
            height: 62,
            child: Align(
              alignment: Alignment.center,
              child: settingsText,
            ),
          ).marginOnly(left: 20),
        if (!isWeb)
          SizedBox(
            height: 62,
            child: settingsText,
          ).marginOnly(left: 20, top: 10),
        const Spacer(),
      ],
    );
  }

  Widget _listView({required List<_TabInfo> tabs}) {
    final scrollController = ScrollController();
    return ListView(
      controller: scrollController,
      children: tabs.map((tab) => _listItem(tab: tab)).toList(),
    );
  }

  Widget _listItem({required _TabInfo tab}) {
    return Obx(() {
      bool selected = tab.key == selectedTab.value;
      return SizedBox(
        width: _kTabWidth,
        height: _kTabHeight,
        child: InkWell(
          onTap: () {
            if (selectedTab.value != tab.key) {
              int index = DesktopSettingPage.tabKeys.indexOf(tab.key);
              if (index == -1) {
                return;
              }
              controller.jumpToPage(index);
            }
            selectedTab.value = tab.key;
          },
          child: Row(children: [
            Container(
              width: 4,
              height: _kTabHeight * 0.7,
              color: selected ? _accentColor : null,
            ),
            Icon(
              selected ? tab.selected : tab.unselected,
              color: selected ? _accentColor : null,
              size: 20,
            ).marginOnly(left: 13, right: 10),
            Text(
              translate(tab.label),
              style: TextStyle(
                  color: selected ? _accentColor : null,
                  fontWeight: FontWeight.w400,
                  fontSize: _kContentFontSize),
            ),
          ]),
        ),
      );
    });
  }
}

//#region pages

class _General extends StatefulWidget {
  const _General({Key? key}) : super(key: key);

  @override
  State<_General> createState() => _GeneralState();
}

class _GeneralState extends State<_General> {
  final RxBool serviceStop =
      isWeb ? RxBool(false) : Get.find<RxBool>(tag: 'stop-service');
  RxBool serviceBtnEnabled = true.obs;
  final GlobalKey _minToolbarOptionKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final scrollController = ScrollController();
    final embedded = KapiEmbeddedSettingsScope.isEmbedded(context);
    return ListView(
      controller: scrollController,
      padding: embedded
          ? const EdgeInsets.fromLTRB(22, 6, 22, 24)
          : EdgeInsets.zero,
      children: [
        if (!isWeb) service(),
        theme(),
        _Card(title: 'Language', children: [language()]),
        if (!isWeb) hwcodec(),
        if (!isWeb) audio(context),
        if (!isWeb) WaylandCard(),
        other(),
        if (!bind.isIncomingOnly()) keyboardShortcuts(),
      ],
    ).marginOnly(bottom: _kListViewBottomMargin);
  }

  Widget keyboardShortcuts() {
    // The bindings JSON (LocalConfig key `keyboard-shortcuts`) holds three
    // flags + the bindings list: {enabled, pass_through, bindings}. When the
    // master is off, the pass-through toggle and the Configure entry are
    // hidden — both are meaningless without an active matcher.
    return StatefulBuilder(builder: (context, setLocalState) {
      final enabled = ShortcutModel.isEnabled();
      return _Card(title: 'Keyboard shortcuts', children: [
        _OptionCheckBox(
          context,
          'Enable keyboard shortcuts in remote session',
          kShortcutLocalConfigKey,
          isServer: false,
          optGetter: ShortcutModel.isEnabled,
          optSetter: (_, v) async {
            await ShortcutModel.setEnabled(v);
            setLocalState(() {});
          },
        ),
        if (enabled) ...[
          _OptionCheckBox(
            context,
            'Pass-through to remote',
            kShortcutLocalConfigKey,
            isServer: false,
            optGetter: ShortcutModel.isPassThrough,
            optSetter: (_, v) async {
              await ShortcutModel.setPassThrough(v);
              setLocalState(() {});
            },
            trailing: const InfoTooltipIcon(tipKey: 'shortcut-passthrough-tip'),
          ),
          _ShortcutsConfigureRow(),
        ],
      ]);
    });
  }

  Widget theme() {
    final current = MyTheme.getThemeModePreference().toShortString();
    onChanged(String value) async {
      await MyTheme.changeDarkMode(MyTheme.themeModeFromString(value));
      setState(() {});
    }

    final isOptFixed = isOptionFixed(kCommConfKeyTheme);
    return _Card(title: 'Theme', children: [
      _Radio<String>(context,
          value: 'light',
          groupValue: current,
          label: 'Light',
          onChanged: isOptFixed ? null : onChanged),
      _Radio<String>(context,
          value: 'dark',
          groupValue: current,
          label: 'Dark',
          onChanged: isOptFixed ? null : onChanged),
      _Radio<String>(context,
          value: 'system',
          groupValue: current,
          label: 'Follow System',
          onChanged: isOptFixed ? null : onChanged),
    ]);
  }

  Widget service() {
    if (bind.isOutgoingOnly()) {
      return const Offstage();
    }

    final hideStopService =
        bind.mainGetBuildinOption(key: kOptionHideStopService) == 'Y';

    return Obx(() {
      if (hideStopService && !serviceStop.value) {
        return const Offstage();
      }

      return _Card(title: 'Service', children: [
        _Button(serviceStop.value ? 'Start' : 'Stop', () {
          () async {
            serviceBtnEnabled.value = false;
            await start_service(serviceStop.value);
            // enable the button after 1 second
            Future.delayed(const Duration(seconds: 1), () {
              serviceBtnEnabled.value = true;
            });
          }();
        }, enabled: serviceBtnEnabled.value)
      ]);
    });
  }

  Widget other() {
    final incomingOnly = bind.isIncomingOnly();
    final outgoingOnly = bind.isOutgoingOnly();
    final children = <Widget>[
      if (!isWeb && !incomingOnly)
        _OptionCheckBox(context, 'Confirm before closing multiple tabs',
            kOptionEnableConfirmClosingTabs,
            isServer: false),
      if (!incomingOnly)
        _OptionCheckBox(
          context,
          'allow-remote-toolbar-docking-any-edge',
          kOptionAllowMultiEdgeToolbarDock,
          isServer: false,
          update: (_) {
            reloadAllWindows();
          },
        ),
      if (!isWeb && !incomingOnly) ...[
        _OptionCheckBox(
          context,
          'Open connection in new tab',
          kOptionOpenNewConnInTabs,
          isServer: false,
        ),
        // though this is related to GUI, but opengl problem affects all users, so put in config rather than local
        if (isLinux)
          Tooltip(
            message: translate('software_render_tip'),
            child: _OptionCheckBox(
              context,
              "Always use software rendering",
              kOptionAllowAlwaysSoftwareRender,
            ),
          ),
        if (!isWeb)
          Tooltip(
            message: translate('texture_render_tip'),
            child: _OptionCheckBox(
              context,
              "Use texture rendering",
              kOptionTextureRender,
              optGetter: bind.mainGetUseTextureRender,
              optSetter: (k, v) async =>
                  await bind.mainSetLocalOption(key: k, value: v ? 'Y' : 'N'),
            ),
          ),
        if (isWindows)
          Tooltip(
            message: translate('d3d_render_tip'),
            child: _OptionCheckBox(
              context,
              "Use D3D rendering",
              kOptionD3DRender,
              isServer: false,
            ),
          ),
      ],
      if (isWindows && !outgoingOnly)
        _OptionCheckBox(
          context,
          'Capture screen using DirectX',
          kOptionDirectxCapture,
        ),
      if (!isWeb && !incomingOnly)
        Tooltip(
          message: translate('sync-clipboard-between-sessions-tip'),
          child: _OptionCheckBox(
            context,
            'Sync clipboard between sessions',
            kOptionAllowSyncClipboardBetweenSessions,
            isServer: false,
          ),
        ),
    ];

    // Add client-side wakelock option for desktop platforms
    if (!bind.isIncomingOnly()) {
      children.add(_OptionCheckBox(
        context,
        'keep-awake-during-outgoing-sessions-label',
        kOptionKeepAwakeDuringOutgoingSessions,
        isServer: false,
      ));
    }
    children.add(_OptionCheckBox(
      context,
      'Show monitor switch button on the main toolbar',
      kOptionAllowMonitorSwitchMainToolbar,
      isServer: false,
      update: (enabled) async {
        if (!enabled) {
          await mainSetLocalBoolOption(
              kOptionAllowMonitorSwitchMinToolbar, false);
        }
        if (mounted) setState(() {});
        reloadAllWindows();
        if (enabled) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            final ctx = _minToolbarOptionKey.currentContext;
            if (ctx != null) {
              Scrollable.ensureVisible(
                ctx,
                alignment: 0.5,
                duration: const Duration(milliseconds: 250),
                curve: Curves.easeInOut,
              );
            }
          });
        }
      },
    ));
    if (mainGetLocalBoolOptionSync(kOptionAllowMonitorSwitchMainToolbar)) {
      children.add(KeyedSubtree(
        key: _minToolbarOptionKey,
        child: _OptionCheckBox(
          context,
          'Show on the minimized toolbar',
          kOptionAllowMonitorSwitchMinToolbar,
          isServer: false,
          update: (_) {
            reloadAllWindows();
          },
        ).marginOnly(left: _kCheckBoxLeftMargin * 3),
      ));
    }
    return _Card(title: 'Other', children: children);
  }

  Widget wallpaper() {
    if (bind.isOutgoingOnly()) {
      return const Offstage();
    }

    return futureBuilder(future: () async {
      final support = await bind.mainSupportRemoveWallpaper();
      return support;
    }(), hasData: (data) {
      if (data is bool && data == true) {
        bool value = mainGetBoolOptionSync(kOptionAllowRemoveWallpaper);
        return Row(
          children: [
            Flexible(
              child: _OptionCheckBox(
                context,
                'Remove wallpaper during incoming sessions',
                kOptionAllowRemoveWallpaper,
                update: (bool v) {
                  setState(() {});
                },
              ),
            ),
            if (value)
              _CountDownButton(
                text: 'Test',
                second: 5,
                onPressed: () {
                  bind.mainTestWallpaper(second: 5);
                },
              )
          ],
        );
      }

      return Offstage();
    });
  }

  Widget hwcodec() {
    final hwcodec = bind.mainHasHwcodec();
    final vram = bind.mainHasVram();
    return Offstage(
      offstage: !(hwcodec || vram),
      child: _Card(title: 'Hardware Codec', children: [
        _OptionCheckBox(
          context,
          'Enable hardware codec',
          kOptionEnableHwcodec,
          update: (bool v) {
            if (v) {
              bind.mainCheckHwcodec();
            }
          },
        )
      ]),
    );
  }

  Widget audio(BuildContext context) {
    if (bind.isOutgoingOnly()) {
      return const Offstage();
    }

    builder(devices, currentDevice, setDevice) {
      final child = ComboBox(
        keys: devices,
        values: devices,
        initialKey: currentDevice,
        onChanged: (key) async {
          setDevice(key);
          setState(() {});
        },
      ).marginOnly(left: _kContentHMargin);
      return _Card(title: 'Audio Input Device', children: [child]);
    }

    return AudioInput(builder: builder, isCm: false, isVoiceCall: false);
  }

  Widget record(BuildContext context) {
    final showRootDir = isWindows && bind.mainIsInstalled();
    return futureBuilder(future: () async {
      String user_dir = bind.mainVideoSaveDirectory(root: false);
      String root_dir =
          showRootDir ? bind.mainVideoSaveDirectory(root: true) : '';
      bool user_dir_exists = await Directory(user_dir).exists();
      bool root_dir_exists =
          showRootDir ? await Directory(root_dir).exists() : false;
      return {
        'user_dir': user_dir,
        'root_dir': root_dir,
        'user_dir_exists': user_dir_exists,
        'root_dir_exists': root_dir_exists,
      };
    }(), hasData: (data) {
      Map<String, dynamic> map = data as Map<String, dynamic>;
      String user_dir = map['user_dir']!;
      String root_dir = map['root_dir']!;
      bool root_dir_exists = map['root_dir_exists']!;
      bool user_dir_exists = map['user_dir_exists']!;
      return _Card(title: 'Recording', children: [
        if (!bind.isOutgoingOnly())
          _OptionCheckBox(context, 'Automatically record incoming sessions',
              kOptionAllowAutoRecordIncoming),
        if (!bind.isIncomingOnly())
          _OptionCheckBox(context, 'Automatically record outgoing sessions',
              kOptionAllowAutoRecordOutgoing,
              isServer: false),
        if (showRootDir && !bind.isOutgoingOnly())
          Row(
            children: [
              Text(
                  '${translate(bind.isIncomingOnly() ? "Directory" : "Incoming")}:'),
              Expanded(
                child: GestureDetector(
                    onTap: root_dir_exists
                        ? () => launchUrl(Uri.file(root_dir))
                        : null,
                    child: Text(
                      root_dir,
                      softWrap: true,
                      style: root_dir_exists
                          ? const TextStyle(
                              decoration: TextDecoration.underline)
                          : null,
                    )).marginOnly(left: 10),
              ),
            ],
          ).marginOnly(left: _kContentHMargin),
        if (!(showRootDir && bind.isIncomingOnly()))
          Row(
            children: [
              Text(
                  '${translate((showRootDir && !bind.isOutgoingOnly()) ? "Outgoing" : "Directory")}:'),
              Expanded(
                child: GestureDetector(
                    onTap: user_dir_exists
                        ? () => launchUrl(Uri.file(user_dir))
                        : null,
                    child: Text(
                      user_dir,
                      softWrap: true,
                      style: user_dir_exists
                          ? const TextStyle(
                              decoration: TextDecoration.underline)
                          : null,
                    )).marginOnly(left: 10),
              ),
              ElevatedButton(
                      onPressed: isOptionFixed(kOptionVideoSaveDirectory)
                          ? null
                          : () async {
                              String? initialDirectory;
                              if (await Directory.fromUri(
                                      Uri.directory(user_dir))
                                  .exists()) {
                                initialDirectory = user_dir;
                              }
                              String? selectedDirectory =
                                  await FilePicker.platform.getDirectoryPath(
                                      initialDirectory: initialDirectory);
                              if (selectedDirectory != null) {
                                await bind.mainSetLocalOption(
                                    key: kOptionVideoSaveDirectory,
                                    value: selectedDirectory);
                                setState(() {});
                              }
                            },
                      child: Text(translate('Change')))
                  .marginOnly(left: 5),
            ],
          ).marginOnly(left: _kContentHMargin),
      ]);
    });
  }

  Widget language() {
    return futureBuilder(future: () async {
      String langs = await bind.mainGetLangs();
      return {'langs': langs};
    }(), hasData: (res) {
      Map<String, String> data = res as Map<String, String>;
      List<dynamic> langsList = jsonDecode(data['langs']!);
      Map<String, String> langsMap = {for (var v in langsList) v[0]: v[1]};
      List<String> keys = langsMap.keys.toList();
      List<String> values = langsMap.values.toList();
      keys.insert(0, defaultOptionLang);
      values.insert(0, translate('Default'));
      String currentKey = bind.mainGetLocalOption(key: kCommConfKeyLang);
      if (!keys.contains(currentKey)) {
        currentKey = defaultOptionLang;
      }
      final isOptFixed = isOptionFixed(kCommConfKeyLang);
      return ComboBox(
        keys: keys,
        values: values,
        initialKey: currentKey,
        onChanged: (key) async {
          await bind.mainSetLocalOption(key: kCommConfKeyLang, value: key);
          if (isWeb) reloadCurrentWindow();
          if (!isWeb) reloadAllWindows();
          if (!isWeb) bind.mainChangeLanguage(lang: key);
        },
        enabled: !isOptFixed,
      ).marginOnly(left: _kContentHMargin);
    });
  }

  // How long an already-connected relay is held back to give the direct WebRTC
  // attempt a chance to win. It only means anything while WebRTC is on, so it
  // follows the checkbox as an indented sub-option and is hidden outright when
  // the box is clear — the shape `directIp` uses for its port.
  List<Widget> webrtcOptions(BuildContext context) {
    final stored = bind.mainGetLocalOption(key: kOptionRelayFallbackDelay);
    final controller = TextEditingController(text: stored);
    // What the field holds against what is saved. Apply is offered only while
    // the two differ, so an untouched field shows no button at all, and neither
    // does one typed back to its saved value or cleared when nothing was saved
    // — the state an "edited" flag alone would still call dirty.
    final typed = RxString(stored);
    final saved = RxString(stored);
    return [
      _OptionCheckBox(
        context,
        'Enable WebRTC P2P connection',
        kOptionEnableWebrtc,
        isServer: false,
        update: (_) => setState(() {}),
      ),
      () {
        final enabled = mainGetLocalBoolOptionSync(kOptionEnableWebrtc);
        final isOptFixed = isOptionFixed(kOptionRelayFallbackDelay);
        return Offstage(
          offstage: !enabled,
          child: Tooltip(
            message: translate('relay-fallback-delay-tip'),
            child: _SubLabeledWidget(
              context,
              'Relay fallback delay in seconds',
              Row(children: [
                SizedBox(
                  width: 95,
                  child: TextField(
                    controller: controller,
                    enabled: enabled && !isOptFixed,
                    onChanged: (v) => typed.value = v,
                    inputFormatters: [
                      // Seconds, at most one decimal. Clearing the field is
                      // allowed and restores the built-in default.
                      FilteringTextInputFormatter.allow(
                          RegExp(r'^([0-9]|[1-9][0-9])(\.[0-9]?)?$')),
                    ],
                    decoration: const InputDecoration(
                      hintText: '2.5',
                      contentPadding:
                          EdgeInsets.symmetric(vertical: 12, horizontal: 12),
                    ),
                  ).workaroundFreezeLinuxMint().marginOnly(right: 15),
                ),
                Obx(() => Offstage(
                      offstage: typed.value.trim() == saved.value.trim(),
                      child: ElevatedButton(
                        onPressed: enabled &&
                                !isOptFixed &&
                                !typed.value.trim().endsWith('.') &&
                                double.tryParse(typed.value.trim()) != 0
                            ? () async {
                                final v = controller.text.trim();
                                await MobileConnectWarmup.instance
                                    .runExplicitUserRelayDelaySave(() =>
                                        bind.mainSetLocalOption(
                                            key: kOptionRelayFallbackDelay,
                                            value: v));
                                if (controller.text != v) controller.text = v;
                                typed.value = v;
                                saved.value = v;
                              }
                            : null,
                        child: Text(translate('Apply')),
                      ),
                    ))
              ]),
              enabled: enabled && !isOptFixed,
            ),
          ),
        );
      }(),
    ];
  }
}

enum _AccessMode {
  custom,
  full,
  view,
}

class _Safety extends StatefulWidget {
  const _Safety({Key? key}) : super(key: key);

  @override
  State<_Safety> createState() => _SafetyState();
}

class _SafetyState extends State<_Safety> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  final bool _lockable = bind.mainIsInstalled();
  late bool locked = _lockable;
  bool _advancedExpanded = false;
  bool _highlightUnlockBanner = false;
  Timer? _highlightTimer;
  DateTime? _lastLockedToastAt;
  final scrollController = ScrollController();

  @override
  void dispose() {
    _highlightTimer?.cancel();
    scrollController.dispose();
    super.dispose();
  }

  void _onLockedContentTap(bool isZh) {
    if (!locked) return;
    _highlightTimer?.cancel();
    setState(() => _highlightUnlockBanner = true);
    _highlightTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) {
        setState(() => _highlightUnlockBanner = false);
      }
    });
    final now = DateTime.now();
    if (_lastLockedToastAt == null ||
        now.difference(_lastLockedToastAt!) > const Duration(seconds: 2)) {
      _lastLockedToastAt = now;
      showToast(isZh
          ? '请先点击上方「解锁设置」验证管理员权限'
          : 'Click Unlock above to modify security settings');
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final isZh = translate('Login') == '登录';
    final embedded = KapiEmbeddedSettingsScope.isEmbedded(context);
    final kapiPalette = embedded ? KapiDesktopPalette.of(context) : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_lockable)
          Container(
            width: double.infinity,
            decoration: BoxDecoration(
              color: embedded
                  ? kapiPalette!.windowBg
                  : Theme.of(context).scaffoldBackgroundColor,
              border: Border(
                bottom: BorderSide(
                  color: embedded
                      ? kapiPalette!.border
                      : Theme.of(context)
                          .dividerColor
                          .withOpacity(locked ? 0.35 : 0.2),
                ),
              ),
            ),
            padding: embedded
                ? const EdgeInsets.fromLTRB(22, 12, 22, 10)
                : const EdgeInsets.only(top: 12, bottom: 10),
            child: KapiSecurityLockBanner(
              locked: locked,
              showUnlockedBar: true,
              highlighted: _highlightUnlockBanner,
              isZh: isZh,
              onUnlocked: () {
                if (!mounted) return;
                _highlightTimer?.cancel();
                setState(() {
                  locked = false;
                  _highlightUnlockBanner = false;
                });
              },
              onRelock: () {
                if (!mounted) return;
                setState(() => locked = true);
              },
            ),
          ),
        Expanded(
          child: SingleChildScrollView(
            controller: scrollController,
            padding: embedded
                ? const EdgeInsets.fromLTRB(22, 4, 22, 0)
                : EdgeInsets.zero,
            child: KapiSafetyLayout(
              locked: locked,
              lockBanner: const SizedBox.shrink(),
              onLockedTap: () => _onLockedContentTap(isZh),
              primaryChildren: [
                kapiPasswordlessAccess(context),
                if (isMacOS || isWindows) kapiPrivacyGuard(context),
                password(context),
              ],
              advancedTitle: isZh ? '高级安全设置' : 'Advanced Security',
              advancedExpanded: _advancedExpanded,
              onToggleAdvanced: () {
                setState(() => _advancedExpanded = !_advancedExpanded);
              },
              advancedChildrenBuilder: () => [
                permissions(context),
                more(context),
              ],
            ).marginOnly(bottom: _kListViewBottomMargin),
          ),
        ),
      ],
    );
  }

  Widget tfa() {
    bool enabled = !locked;
    // Simple temp wrapper for PR check
    tmpWrapper() {
      RxBool has2fa = bind.mainHasValid2FaSync().obs;
      RxBool hasBot = bind.mainHasValidBotSync().obs;
      update() async {
        has2fa.value = bind.mainHasValid2FaSync();
        setState(() {});
      }

      onChanged(bool? checked) async {
        if (checked == false) {
          CommonConfirmDialog(
              gFFI.dialogManager, translate('cancel-2fa-confirm-tip'), () {
            change2fa(callback: update);
          });
        } else {
          change2fa(callback: update);
        }
      }

      final tfa = GestureDetector(
        child: InkWell(
          child: Obx(() => Row(
                children: [
                  Checkbox(
                          value: has2fa.value,
                          onChanged: enabled ? onChanged : null)
                      .marginOnly(right: 5),
                  Expanded(
                      child: Text(
                    translate('enable-2fa-title'),
                    style:
                        TextStyle(color: disabledTextColor(context, enabled)),
                  ))
                ],
              )),
        ),
        onTap: () {
          onChanged(!has2fa.value);
        },
      ).marginOnly(left: _kCheckBoxLeftMargin);
      if (!has2fa.value) {
        return tfa;
      }
      updateBot() async {
        hasBot.value = bind.mainHasValidBotSync();
        setState(() {});
      }

      onChangedBot(bool? checked) async {
        if (checked == false) {
          CommonConfirmDialog(
              gFFI.dialogManager, translate('cancel-bot-confirm-tip'), () {
            changeBot(callback: updateBot);
          });
        } else {
          changeBot(callback: updateBot);
        }
      }

      final bot = GestureDetector(
        child: Tooltip(
          waitDuration: Duration(milliseconds: 300),
          message: translate("enable-bot-tip"),
          child: InkWell(
              child: Obx(() => Row(
                    children: [
                      Checkbox(
                              value: hasBot.value,
                              onChanged: enabled ? onChangedBot : null)
                          .marginOnly(right: 5),
                      Expanded(
                          child: Text(
                        translate('Telegram bot'),
                        style: TextStyle(
                            color: disabledTextColor(context, enabled)),
                      ))
                    ],
                  ))),
        ),
        onTap: () {
          onChangedBot(!hasBot.value);
        },
      ).marginOnly(left: _kCheckBoxLeftMargin + 30);

      final trust = Row(
        children: [
          Flexible(
            child: Tooltip(
              waitDuration: Duration(milliseconds: 300),
              message: translate("enable-trusted-devices-tip"),
              child: _OptionCheckBox(context, "Enable trusted devices",
                  kOptionEnableTrustedDevices,
                  optSetter: (key, value) async {
                try {
                  await mainSetBoolOption(key, value);
                } catch (error) {
                  showToast(error.toString());
                }
              },
                  enabled: !locked, update: (v) {
                setState(() {});
              }),
            ),
          ),
          if (mainGetBoolOptionSync(kOptionEnableTrustedDevices))
            ElevatedButton(
                onPressed: locked
                    ? null
                    : () {
                        manageTrustedDeviceDialog();
                      },
                child: Text(translate('Manage trusted devices')))
        ],
      ).marginOnly(left: 30);

      return Column(
        children: [
          tfa,
          bot,
          trust,
          if (mainGetBoolOptionSync(kOptionEnableTrustedDevices))
            trustedDeviceExpiration(
              enabled: !locked,
              onChanged: () {
                if (mounted) setState(() {});
              },
            ).marginOnly(
              left: _kCheckBoxLeftMargin + 20 + _kContentHSubMargin,
              top: _kContentHMargin,
            ),
        ],
      );
    }

    return tmpWrapper();
  }

  Widget kapiPasswordlessAccess(BuildContext context) {
    final isZh = translate('Login') == '登录';
    final sameFixed = isOptionFixed(kOptionAllowSameAccountConnect);
    final sharedFixed = isOptionFixed(kOptionAllowSharedAccountConnect);
    return _Card(
      title: isZh ? '免密直连' : 'Passwordless Access',
      children: [
        CheckboxListTile(
          key: const Key('desktop_safety_same_account_passwordless'),
          contentPadding: EdgeInsets.only(left: _kCheckBoxLeftMargin),
          controlAffinity: ListTileControlAffinity.leading,
          dense: true,
          title: Text(isZh
              ? '允许同账号设备免密连接'
              : 'Allow passwordless connection from same SSO account'),
          value: isKapiSameAccountConnectEnabled(),
          onChanged: (locked || sameFixed)
              ? null
              : (v) async {
                  if (v == null) return;
                  try {
                    await setKapiSameAccountConnectEnabled(v);
                  } catch (error) {
                    showToast(error.toString());
                  } finally {
                    if (mounted) setState(() {});
                  }
                },
        ),
        CheckboxListTile(
          key: const Key('desktop_safety_shared_account_passwordless'),
          contentPadding: EdgeInsets.only(left: _kCheckBoxLeftMargin),
          controlAffinity: ListTileControlAffinity.leading,
          dense: true,
          title: Text(isZh
              ? '允许共享给同事的设备免密连接'
              : 'Allow passwordless connection from authorized shared users'),
          value: isKapiSharedAccountConnectEnabled(),
          onChanged: (locked || sharedFixed)
              ? null
              : (v) async {
                  if (v == null) return;
                  try {
                    await setKapiSharedAccountConnectEnabled(v);
                  } catch (error) {
                    showToast(error.toString());
                  } finally {
                    if (mounted) setState(() {});
                  }
                },
        ),
      ],
    );
  }

  Widget kapiPrivacyGuard(BuildContext context) {
    final isZh = translate('Login') == '登录';
    return KapiPrivacyGuardCard(
      isZh: isZh,
      locked: locked,
      showAutoUnlockControls: isMacOS,
      onChanged: () {
        if (mounted) setState(() {});
      },
      onError: (msg) => showToast(msg),
    );
  }

  Widget changeId() {
    return ChangeNotifierProvider.value(
        value: gFFI.serverModel,
        child: Consumer<ServerModel>(builder: ((context, model, child) {
          return _Button('Change ID', changeIdDialog,
              enabled: !locked && model.connectStatus > 0);
        })));
  }

  Widget permissions(context) {
    bool enabled = !locked;
    // Simple temp wrapper for PR check
    tmpWrapper() {
      String accessMode = bind.mainGetOptionSync(key: kOptionAccessMode);
      _AccessMode mode;
      if (accessMode == 'full') {
        mode = _AccessMode.full;
      } else if (accessMode == 'view') {
        mode = _AccessMode.view;
      } else {
        mode = _AccessMode.custom;
      }
      String initialKey;
      bool? fakeValue;
      switch (mode) {
        case _AccessMode.custom:
          initialKey = '';
          fakeValue = null;
          break;
        case _AccessMode.full:
          initialKey = 'full';
          fakeValue = true;
          break;
        case _AccessMode.view:
          initialKey = 'view';
          fakeValue = false;
          break;
      }

      return _Card(title: 'Permissions', children: [
        ComboBox(
            keys: [
              defaultOptionAccessMode,
              'full',
              'view',
            ],
            values: [
              translate('Custom'),
              translate('Full Access'),
              translate('Screen Share'),
            ],
            enabled: enabled && !isOptionFixed(kOptionAccessMode),
            initialKey: initialKey,
            onChanged: (mode) async {
              await bind.mainSetOption(key: kOptionAccessMode, value: mode);
              setState(() {});
            }).marginOnly(left: _kContentHMargin),
        Column(
          children: [
            _OptionCheckBox(
                context, 'Enable keyboard/mouse', kOptionEnableKeyboard,
                enabled: enabled, fakeValue: fakeValue),
            _OptionCheckBox(context, 'Enable clipboard', kOptionEnableClipboard,
                enabled: enabled, fakeValue: fakeValue),
            _OptionCheckBox(
                context, 'Enable file transfer', kOptionEnableFileTransfer,
                enabled: enabled, fakeValue: fakeValue),
            _OptionCheckBox(context, 'Enable audio', kOptionEnableAudio,
                enabled: enabled, fakeValue: fakeValue),
            _OptionCheckBox(
                context, 'Enable remote restart', kOptionEnableRemoteRestart,
                enabled: enabled, fakeValue: fakeValue),
            if (isWindows)
              _OptionCheckBox(context, 'Enable blocking user input',
                  kOptionEnableBlockInput,
                  enabled: enabled, fakeValue: fakeValue),
            if (bind.mainSupportedPrivacyModeImpls() != '[]')
              _OptionCheckBox(
                  context, 'Enable privacy mode', kOptionEnablePrivacyMode,
                  enabled: enabled, fakeValue: fakeValue),
          ],
        ),
      ]);
    }

    return tmpWrapper();
  }

  Widget password(BuildContext context) {
    return ChangeNotifierProvider.value(
        value: gFFI.serverModel,
        child: Consumer<ServerModel>(builder: ((context, model, child) {
          List<String> passwordKeys = [
            kUseTemporaryPassword,
            kUsePermanentPassword,
            kUseBothPasswords,
          ];
          List<String> passwordValues = [
            translate('Use one-time password'),
            translate('Use permanent password'),
            translate('Use both passwords'),
          ];
          bool tmpEnabled = model.verificationMethod != kUsePermanentPassword;
          bool permEnabled = model.verificationMethod != kUseTemporaryPassword;
          String currentValue =
              passwordValues[passwordKeys.indexOf(model.verificationMethod)];
          List<Widget> radios = passwordValues
              .map((value) => _Radio<String>(
                    context,
                    value: value,
                    groupValue: currentValue,
                    label: value,
                    onChanged: locked
                        ? null
                        : ((value) async {
                            callback() async {
                              await model.setVerificationMethod(
                                  passwordKeys[passwordValues.indexOf(value)]);
                              await model.updatePasswordModel();
                            }

                            if (value ==
                                    passwordValues[passwordKeys
                                        .indexOf(kUsePermanentPassword)] &&
                                (await bind.mainGetCommon(
                                        key: "permanent-password-set")) !=
                                    "true") {
                              if (isChangePermanentPasswordDisabled()) {
                                await callback();
                                return;
                              }
                              setPasswordDialog(notEmptyCallback: callback);
                            } else {
                              await callback();
                            }
                          }),
                  ))
              .toList();

          var onChanged = tmpEnabled && !locked
              ? (value) {
                  if (value != null) {
                    () async {
                      await model.setTemporaryPasswordLength(value.toString());
                      await model.updatePasswordModel();
                    }();
                  }
                }
              : null;
          List<Widget> lengthRadios = ['6', '8', '10']
              .map((value) => GestureDetector(
                    child: Row(
                      children: [
                        Radio(
                            value: value,
                            groupValue: model.temporaryPasswordLength,
                            onChanged: onChanged),
                        Text(
                          value,
                          style: TextStyle(
                              color: disabledTextColor(
                                  context, onChanged != null)),
                        ),
                      ],
                    ).paddingOnly(right: 10),
                    onTap: () => onChanged?.call(value),
                  ))
              .toList();

          final isOptFixedNumOTP =
              isOptionFixed(kOptionAllowNumericOneTimePassword);
          final isNumOPTChangable = !isOptFixedNumOTP && tmpEnabled && !locked;
          final numericOneTimePassword = GestureDetector(
            child: InkWell(
                child: Row(
              children: [
                Checkbox(
                        value: model.allowNumericOneTimePassword,
                        onChanged: isNumOPTChangable
                            ? (bool? v) {
                                model.switchAllowNumericOneTimePassword();
                              }
                            : null)
                    .marginOnly(right: 5),
                Expanded(
                    child: Text(
                  translate('Numeric one-time password'),
                  style: TextStyle(
                      color: disabledTextColor(context, isNumOPTChangable)),
                ))
              ],
            )),
            onTap: isNumOPTChangable
                ? () => model.switchAllowNumericOneTimePassword()
                : null,
          ).marginOnly(left: _kContentHSubMargin - 5);

          final modeKeys = <String>[
            'password',
            'click',
            defaultOptionApproveMode
          ];
          final modeValues = [
            translate('Accept sessions via password'),
            translate('Accept sessions via click'),
            translate('Accept sessions via both'),
          ];
          var modeInitialKey = model.approveMode;
          if (!modeKeys.contains(modeInitialKey)) {
            modeInitialKey = defaultOptionApproveMode;
          }
          final usePassword = model.approveMode != 'click';

          final isApproveModeFixed = isOptionFixed(kOptionApproveMode);
          return _Card(title: 'Password', children: [
            ComboBox(
              enabled: !locked && !isApproveModeFixed,
              keys: modeKeys,
              values: modeValues,
              initialKey: modeInitialKey,
              onChanged: (key) => model.setApproveMode(key),
            ).marginOnly(left: _kContentHMargin),
            if (usePassword) radios[0],
            if (usePassword)
              _SubLabeledWidget(
                  context,
                  'One-time password length',
                  Row(
                    children: [
                      ...lengthRadios,
                    ],
                  ),
                  enabled: tmpEnabled && !locked),
            if (usePassword) numericOneTimePassword,
            if (usePassword) radios[1],
            if (usePassword && !isChangePermanentPasswordDisabled())
              _SubButton('Set permanent password', setPasswordDialog,
                  permEnabled && !locked),
            // if (usePassword)
            //   hide_cm(!locked).marginOnly(left: _kContentHSubMargin - 6),
            if (usePassword) radios[2],
          ]);
        })));
  }

  Widget more(BuildContext context) {
    bool enabled = !locked;
    return _Card(title: 'Security', children: [
      shareRdp(context, enabled),
      _OptionCheckBox(context, 'Deny LAN discovery', 'enable-lan-discovery',
          reverse: true, enabled: enabled),
      ...autoDisconnect(context),
      _OptionCheckBox(context, 'keep-awake-during-incoming-sessions-label',
          kOptionKeepAwakeDuringIncomingSessions,
          reverse: false, enabled: enabled),
      if (bind.mainIsInstalled())
        _OptionCheckBox(context, 'allow-only-conn-window-open-tip',
            'allow-only-conn-window-open',
            reverse: false, enabled: enabled),
    ]);
  }

  shareRdp(BuildContext context, bool enabled) {
    onChanged(bool b) async {
      await bind.mainSetShareRdp(enable: b);
      setState(() {});
    }

    bool value = bind.mainIsShareRdp();
    return Offstage(
      offstage: !(isWindows && bind.mainIsInstalled()),
      child: GestureDetector(
          child: Row(
            children: [
              Checkbox(
                      value: value,
                      onChanged: enabled ? (_) => onChanged(!value) : null)
                  .marginOnly(right: 5),
              Expanded(
                child: Text(translate('Enable RDP session sharing'),
                    style:
                        TextStyle(color: disabledTextColor(context, enabled))),
              )
            ],
          ).marginOnly(left: _kCheckBoxLeftMargin),
          onTap: enabled ? () => onChanged(!value) : null),
    );
  }

  List<Widget> directIp(BuildContext context) {
    TextEditingController controller = TextEditingController();
    update(bool v) => setState(() {});
    RxBool applyEnabled = false.obs;
    return [
      _OptionCheckBox(context, 'Enable direct IP access', kOptionDirectServer,
          update: update, enabled: !locked),
      () {
        // Simple temp wrapper for PR check
        tmpWrapper() {
          bool enabled = option2bool(kOptionDirectServer,
              bind.mainGetOptionSync(key: kOptionDirectServer));
          if (!enabled) applyEnabled.value = false;
          controller.text =
              bind.mainGetOptionSync(key: kOptionDirectAccessPort);
          final isOptFixed = isOptionFixed(kOptionDirectAccessPort);
          return Offstage(
            offstage: !enabled,
            child: _SubLabeledWidget(
              context,
              'Port',
              Row(children: [
                SizedBox(
                  width: 95,
                  child: TextField(
                    controller: controller,
                    enabled: enabled && !locked && !isOptFixed,
                    onChanged: (_) => applyEnabled.value = true,
                    inputFormatters: [
                      FilteringTextInputFormatter.allow(RegExp(
                          r'^([0-9]|[1-9]\d|[1-9]\d{2}|[1-9]\d{3}|[1-5]\d{4}|6[0-4]\d{3}|65[0-4]\d{2}|655[0-2]\d|6553[0-5])$')),
                    ],
                    decoration: const InputDecoration(
                      hintText: '21118',
                      contentPadding:
                          EdgeInsets.symmetric(vertical: 12, horizontal: 12),
                    ),
                  ).workaroundFreezeLinuxMint().marginOnly(right: 15),
                ),
                Obx(() => ElevatedButton(
                      onPressed: applyEnabled.value &&
                              enabled &&
                              !locked &&
                              !isOptFixed
                          ? () async {
                              applyEnabled.value = false;
                              await bind.mainSetOption(
                                  key: kOptionDirectAccessPort,
                                  value: controller.text);
                            }
                          : null,
                      child: Text(
                        translate('Apply'),
                      ),
                    ))
              ]),
              enabled: enabled && !locked && !isOptFixed,
            ),
          );
        }

        return tmpWrapper();
      }(),
    ];
  }

  Widget whitelist() {
    bool enabled = !locked;
    // Simple temp wrapper for PR check
    tmpWrapper() {
      RxBool hasWhitelist = whitelistNotEmpty().obs;
      update() async {
        hasWhitelist.value = whitelistNotEmpty();
      }

      onChanged(bool? checked) async {
        changeWhiteList(callback: update);
      }

      final isOptFixed = isOptionFixed(kOptionWhitelist);
      return GestureDetector(
        child: Tooltip(
          message: translate('whitelist_tip'),
          child: Obx(() => Row(
                children: [
                  Checkbox(
                          value: hasWhitelist.value,
                          onChanged: enabled && !isOptFixed ? onChanged : null)
                      .marginOnly(right: 5),
                  Offstage(
                    offstage: !hasWhitelist.value,
                    child: MouseRegion(
                      child: const Icon(Icons.warning_amber_rounded,
                              color: Color.fromARGB(255, 255, 204, 0))
                          .marginOnly(right: 5),
                      cursor: SystemMouseCursors.click,
                    ),
                  ),
                  Expanded(
                      child: Text(
                    translate('Use IP Whitelisting'),
                    style:
                        TextStyle(color: disabledTextColor(context, enabled)),
                  ))
                ],
              )),
        ),
        onTap: enabled
            ? () {
                onChanged(!hasWhitelist.value);
              }
            : null,
      ).marginOnly(left: _kCheckBoxLeftMargin);
    }

    return tmpWrapper();
  }

  Widget idWhitelist() {
    bool enabled = !locked;
    RxBool hasIdWhitelist = idWhitelistNotEmpty().obs;
    update() async {
      hasIdWhitelist.value = idWhitelistNotEmpty();
    }

    onChanged(bool? checked) async {
      changeIdWhiteList(callback: update);
    }

    final isOptFixed = isOptionFixed(kOptionIdWhitelist);
    return GestureDetector(
      child: Tooltip(
        message: translate('id_whitelist_tip'),
        child: Obx(() => Row(
              children: [
                Checkbox(
                        value: hasIdWhitelist.value,
                        onChanged: enabled && !isOptFixed ? onChanged : null)
                    .marginOnly(right: 5),
                Offstage(
                  offstage: !hasIdWhitelist.value,
                  child: MouseRegion(
                    child: const Icon(Icons.warning_amber_rounded,
                            color: Color.fromARGB(255, 255, 204, 0))
                        .marginOnly(right: 5),
                    cursor: SystemMouseCursors.click,
                  ),
                ),
                Expanded(
                    child: Text(
                  translate('Use ID whitelisting'),
                  style: TextStyle(color: disabledTextColor(context, enabled)),
                ))
              ],
            )),
      ),
      onTap: enabled
          ? () {
              onChanged(!hasIdWhitelist.value);
            }
          : null,
    ).marginOnly(left: _kCheckBoxLeftMargin);
  }

  Widget hide_cm(bool enabled) {
    return ChangeNotifierProvider.value(
        value: gFFI.serverModel,
        child: Consumer<ServerModel>(builder: (context, model, child) {
          final enableHideCm = model.approveMode == 'password' &&
              model.verificationMethod == kUsePermanentPassword;
          onHideCmChanged(bool? b) {
            if (b != null) {
              bind.mainSetOption(
                  key: 'allow-hide-cm', value: bool2option('allow-hide-cm', b));
            }
          }

          return Tooltip(
              message: enableHideCm ? "" : translate('hide_cm_tip'),
              child: GestureDetector(
                onTap:
                    enableHideCm ? () => onHideCmChanged(!model.hideCm) : null,
                child: Row(
                  children: [
                    Checkbox(
                            value: model.hideCm,
                            onChanged: enabled && enableHideCm
                                ? onHideCmChanged
                                : null)
                        .marginOnly(right: 5),
                    Expanded(
                      child: Text(
                        translate('Hide connection management window'),
                        style: TextStyle(
                            color: disabledTextColor(
                                context, enabled && enableHideCm)),
                      ),
                    ),
                  ],
                ),
              ));
        }));
  }

  List<Widget> autoDisconnect(BuildContext context) {
    TextEditingController controller = TextEditingController();
    update(bool v) => setState(() {});
    RxBool applyEnabled = false.obs;
    return [
      _OptionCheckBox(
          context, 'auto_disconnect_option_tip', kOptionAllowAutoDisconnect,
          update: update, enabled: !locked),
      () {
        bool enabled = option2bool(kOptionAllowAutoDisconnect,
            bind.mainGetOptionSync(key: kOptionAllowAutoDisconnect));
        if (!enabled) applyEnabled.value = false;
        controller.text =
            bind.mainGetOptionSync(key: kOptionAutoDisconnectTimeout);
        final isOptFixed = isOptionFixed(kOptionAutoDisconnectTimeout);
        return Offstage(
          offstage: !enabled,
          child: _SubLabeledWidget(
            context,
            'Timeout in minutes',
            Row(children: [
              SizedBox(
                width: 95,
                child: TextField(
                  controller: controller,
                  enabled: enabled && !locked && !isOptFixed,
                  onChanged: (_) => applyEnabled.value = true,
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(
                        r'^([0-9]|[1-9]\d|[1-9]\d{2}|[1-9]\d{3}|[1-5]\d{4}|6[0-4]\d{3}|65[0-4]\d{2}|655[0-2]\d|6553[0-5])$')),
                  ],
                  decoration: const InputDecoration(
                    hintText: '10',
                    contentPadding:
                        EdgeInsets.symmetric(vertical: 12, horizontal: 12),
                  ),
                ).workaroundFreezeLinuxMint().marginOnly(right: 15),
              ),
              Obx(() => ElevatedButton(
                    onPressed:
                        applyEnabled.value && enabled && !locked && !isOptFixed
                            ? () async {
                                applyEnabled.value = false;
                                await bind.mainSetOption(
                                    key: kOptionAutoDisconnectTimeout,
                                    value: controller.text);
                              }
                            : null,
                    child: Text(
                      translate('Apply'),
                    ),
                  ))
            ]),
            enabled: enabled && !locked && !isOptFixed,
          ),
        );
      }(),
    ];
  }

  Widget unlockPin() {
    bool enabled = !locked;
    RxString unlockPin = bind.mainGetUnlockPin().obs;
    update() async {
      unlockPin.value = bind.mainGetUnlockPin();
    }

    onChanged(bool? checked) async {
      changeUnlockPinDialog(unlockPin.value, update);
    }

    final isOptFixed = isOptionFixed(kOptionWhitelist);
    return GestureDetector(
      child: Obx(() => Row(
            children: [
              Checkbox(
                      value: unlockPin.isNotEmpty,
                      onChanged: enabled && !isOptFixed ? onChanged : null)
                  .marginOnly(right: 5),
              Expanded(
                  child: Text(
                translate('Unlock with PIN'),
                style: TextStyle(color: disabledTextColor(context, enabled)),
              ))
            ],
          )),
      onTap: enabled
          ? () {
              onChanged(!unlockPin.isNotEmpty);
            }
          : null,
    ).marginOnly(left: _kCheckBoxLeftMargin);
  }
}

class _Network extends StatefulWidget {
  const _Network({Key? key}) : super(key: key);

  @override
  State<_Network> createState() => _NetworkState();
}

class _NetworkState extends State<_Network> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  bool locked = !isWeb && bind.mainIsInstalled();

  final scrollController = ScrollController();

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return ListView(controller: scrollController, children: [
      _lock(locked, 'Unlock Network Settings', () {
        locked = false;
        setState(() => {});
      }),
      preventMouseKeyBuilder(
        block: locked,
        child: Column(children: [
          network(context),
        ]),
      ),
    ]).marginOnly(bottom: _kListViewBottomMargin);
  }

  Widget network(BuildContext context) {
    final hideServer =
        bind.mainGetBuildinOption(key: kOptionHideServerSetting) == 'Y';
    final hideProxy =
        isWeb || bind.mainGetBuildinOption(key: kOptionHideProxySetting) == 'Y';
    final hideWebSocket = isWeb ||
        bind.mainGetBuildinOption(key: kOptionHideWebSocketSetting) == 'Y';

    if (hideServer && hideProxy && hideWebSocket) {
      return Offstage();
    }

    // Helper function to create network setting ListTiles
    Widget listTile({
      required IconData icon,
      required String title,
      VoidCallback? onTap,
      Widget? trailing,
      bool showTooltip = false,
      String tooltipMessage = '',
    }) {
      final titleWidget = showTooltip
          ? Row(
              children: [
                Tooltip(
                  waitDuration: Duration(milliseconds: 1000),
                  message: translate(tooltipMessage),
                  child: Row(
                    children: [
                      Text(
                        translate(title),
                        style: TextStyle(fontSize: _kContentFontSize),
                      ),
                      SizedBox(width: 5),
                      Icon(
                        Icons.help_outline,
                        size: 14,
                        color: Theme.of(context)
                            .textTheme
                            .titleLarge
                            ?.color
                            ?.withOpacity(0.7),
                      ),
                    ],
                  ),
                ),
              ],
            )
          : Text(
              translate(title),
              style: TextStyle(fontSize: _kContentFontSize),
            );

      return ListTile(
        leading: Icon(icon, color: _accentColor),
        title: titleWidget,
        enabled: !locked,
        onTap: onTap,
        trailing: trailing,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
        ),
        contentPadding: EdgeInsets.symmetric(horizontal: 16),
        minLeadingWidth: 0,
        horizontalTitleGap: 10,
      );
    }

    Widget switchWidget(IconData icon, String title, String tooltipMessage,
            String optionKey) =>
        listTile(
          icon: icon,
          title: title,
          showTooltip: true,
          tooltipMessage: tooltipMessage,
          trailing: Switch(
            value: mainGetBoolOptionSync(optionKey),
            onChanged: locked || isOptionFixed(optionKey)
                ? null
                : (value) {
                    mainSetBoolOption(optionKey, value);
                    setState(() {});
                  },
          ),
        );

    final outgoingOnly = bind.isOutgoingOnly();

    final divider = const Divider(height: 1, indent: 16, endIndent: 16);
    return _Card(
      title: 'Network',
      children: [
        Container(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (!hideServer)
                listTile(
                  icon: Icons.dns_outlined,
                  title: 'ID/Relay Server',
                  onTap: () => showServerSettings(gFFI.dialogManager, setState),
                ),
              if (!hideProxy && !hideServer) divider,
              if (!hideProxy)
                listTile(
                  icon: Icons.network_ping_outlined,
                  title: 'Socks5/Http(s) Proxy',
                  onTap: changeSocks5Proxy,
                ),
              if (!hideWebSocket && (!hideServer || !hideProxy)) divider,
              if (!hideWebSocket)
                switchWidget(
                    Icons.web_asset_outlined,
                    'Use WebSocket',
                    '${translate('websocket_tip')}\n\n${translate('server-oss-not-support-tip')}',
                    kOptionAllowWebSocket),
              if (!isWeb)
                futureBuilder(
                  future: bind.mainIsUsingPublicServer(),
                  hasData: (isUsingPublicServer) {
                    if (isUsingPublicServer) {
                      return Offstage();
                    } else {
                      return Column(
                        children: [
                          if (!hideServer || !hideProxy || !hideWebSocket)
                            divider,
                          switchWidget(
                              Icons.no_encryption_outlined,
                              'Allow insecure TLS fallback',
                              'allow-insecure-tls-fallback-tip',
                              kOptionAllowInsecureTLSFallback),
                          if (!outgoingOnly) divider,
                          if (!outgoingOnly)
                            listTile(
                              icon: Icons.lan_outlined,
                              title: 'Disable UDP',
                              showTooltip: true,
                              tooltipMessage:
                                  '${translate('disable-udp-tip')}\n\n${translate('server-oss-not-support-tip')}',
                              trailing: Switch(
                                value: bind.mainGetOptionSync(
                                        key: kOptionDisableUdp) ==
                                    'Y',
                                onChanged:
                                    locked || isOptionFixed(kOptionDisableUdp)
                                        ? null
                                        : (value) async {
                                            await bind.mainSetOption(
                                                key: kOptionDisableUdp,
                                                value: value ? 'Y' : 'N');
                                            setState(() {});
                                          },
                              ),
                            ),
                        ],
                      );
                    }
                  },
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _Display extends StatefulWidget {
  const _Display({Key? key}) : super(key: key);

  @override
  State<_Display> createState() => _DisplayState();
}

class _DisplayState extends State<_Display> {
  @override
  Widget build(BuildContext context) {
    final scrollController = ScrollController();
    final embedded = KapiEmbeddedSettingsScope.isEmbedded(context);
    return ListView(
        controller: scrollController,
        padding: embedded
            ? const EdgeInsets.fromLTRB(22, 6, 22, 24)
            : EdgeInsets.zero,
        children: [
      viewStyle(context),
      scrollStyle(context),
      imageQuality(context),
      codec(context),
      if (isDesktop) trackpadSpeed(context),
      other(context),
    ]).marginOnly(bottom: _kListViewBottomMargin);
  }

  Widget viewStyle(BuildContext context) {
    final isOptFixed = isOptionFixed(kOptionViewStyle);
    onChanged(String value) async {
      await bind.mainSetUserDefaultOption(key: kOptionViewStyle, value: value);
      setState(() {});
    }

    final groupValue = bind.mainGetUserDefaultOption(key: kOptionViewStyle);
    return _Card(title: 'Default View Style', children: [
      _Radio(context,
          value: kRemoteViewStyleAdaptive,
          groupValue: groupValue,
          label: 'Scale adaptive',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: kRemoteViewStyleFill,
          groupValue: groupValue,
          label: 'Scale fill',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: kRemoteViewStyleOriginal,
          groupValue: groupValue,
          label: 'Scale original',
          onChanged: isOptFixed ? null : onChanged),
    ]);
  }

  Widget scrollStyle(BuildContext context) {
    final isOptFixed = isOptionFixed(kOptionScrollStyle);
    onChanged(String value) async {
      await bind.mainSetUserDefaultOption(
          key: kOptionScrollStyle, value: value);
      setState(() {});
    }

    final groupValue = bind.mainGetUserDefaultOption(key: kOptionScrollStyle);

    onEdgeScrollEdgeThicknessChanged(double value) async {
      await bind.mainSetUserDefaultOption(
          key: kOptionEdgeScrollEdgeThickness, value: value.round().toString());
      setState(() {});
    }

    return _Card(title: 'Default Scroll Style', children: [
      _Radio(context,
          value: kRemoteScrollStyleBar,
          groupValue: groupValue,
          label: 'Scrollbar',
          onChanged: isOptFixed ? null : onChanged),
      if (!isWeb) ...[
        _Radio(context,
            value: kRemoteScrollStyleEdge,
            groupValue: groupValue,
            label: 'ScrollEdge',
            onChanged: isOptFixed ? null : onChanged),
        Offstage(
            offstage: groupValue != kRemoteScrollStyleEdge,
            child: EdgeThicknessControl(
              value: double.tryParse(bind.mainGetUserDefaultOption(
                      key: kOptionEdgeScrollEdgeThickness)) ??
                  100.0,
              onChanged: isOptionFixed(kOptionEdgeScrollEdgeThickness)
                  ? null
                  : onEdgeScrollEdgeThicknessChanged,
            )),
      ],
      _Radio(context,
          value: kRemoteScrollStyleAuto,
          groupValue: groupValue,
          label: 'ScrollAuto',
          onChanged: isOptFixed ? null : onChanged),
    ]);
  }

  Widget imageQuality(BuildContext context) {
    onChanged(String value) async {
      await bind.mainSetUserDefaultOption(
          key: kOptionImageQuality, value: value);
      setState(() {});
    }

    final isOptFixed = isOptionFixed(kOptionImageQuality);
    final groupValue = bind.mainGetUserDefaultOption(key: kOptionImageQuality);
    return _Card(title: 'Default Image Quality', children: [
      _Radio(context,
          value: kRemoteImageQualityBest,
          groupValue: groupValue,
          label: 'Good image quality',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: kRemoteImageQualityBalanced,
          groupValue: groupValue,
          label: 'Balanced',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: kRemoteImageQualityLow,
          groupValue: groupValue,
          label: 'Optimize reaction time',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: kRemoteImageQualityCustom,
          groupValue: groupValue,
          label: 'Custom',
          onChanged: isOptFixed ? null : onChanged),
      Offstage(
        offstage: groupValue != kRemoteImageQualityCustom,
        child: customImageQualitySetting(),
      )
    ]);
  }

  Widget trackpadSpeed(BuildContext context) {
    final initSpeed =
        (int.tryParse(bind.mainGetUserDefaultOption(key: kKeyTrackpadSpeed)) ??
            kDefaultTrackpadSpeed);
    final curSpeed = SimpleWrapper(initSpeed);
    void onDebouncer(int v) {
      bind.mainSetUserDefaultOption(
          key: kKeyTrackpadSpeed, value: v.toString());
      // It's better to notify all sessions that the default speed is changed.
      // But it may also be ok to take effect in the next connection.
    }

    return _Card(title: 'Default trackpad speed', children: [
      TrackpadSpeedWidget(
        value: curSpeed,
        onDebouncer: onDebouncer,
      ),
    ]);
  }

  Widget codec(BuildContext context) {
    onChanged(String value) async {
      await bind.mainSetUserDefaultOption(
          key: kOptionCodecPreference, value: value);
      setState(() {});
    }

    final groupValue =
        bind.mainGetUserDefaultOption(key: kOptionCodecPreference);
    var hwRadios = [];
    final isOptFixed = isOptionFixed(kOptionCodecPreference);
    try {
      final Map codecsJson = jsonDecode(bind.mainSupportedHwdecodings());
      final h264 = codecsJson['h264'] ?? false;
      final h265 = codecsJson['h265'] ?? false;
      if (h264) {
        hwRadios.add(_Radio(context,
            value: 'h264',
            groupValue: groupValue,
            label: 'H264',
            onChanged: isOptFixed ? null : onChanged));
      }
      if (h265) {
        hwRadios.add(_Radio(context,
            value: 'h265',
            groupValue: groupValue,
            label: 'H265',
            onChanged: isOptFixed ? null : onChanged));
      }
    } catch (e) {
      debugPrint("failed to parse supported hwdecodings, err=$e");
    }
    return _Card(title: 'Default Codec', children: [
      _Radio(context,
          value: 'auto',
          groupValue: groupValue,
          label: 'Auto',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: 'vp8',
          groupValue: groupValue,
          label: 'VP8',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: 'vp9',
          groupValue: groupValue,
          label: 'VP9',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: 'av1',
          groupValue: groupValue,
          label: 'AV1',
          onChanged: isOptFixed ? null : onChanged),
      ...hwRadios,
    ]);
  }

  Widget privacyModeImpl(BuildContext context) {
    final supportedPrivacyModeImpls = bind.mainSupportedPrivacyModeImpls();
    late final List<dynamic> privacyModeImpls;
    try {
      privacyModeImpls = jsonDecode(supportedPrivacyModeImpls);
    } catch (e) {
      debugPrint('failed to parse supported privacy mode impls, err=$e');
      return Offstage();
    }
    if (privacyModeImpls.length < 2) {
      return Offstage();
    }

    final key = 'privacy-mode-impl-key';
    onChanged(String value) async {
      await bind.mainSetOption(key: key, value: value);
      setState(() {});
    }

    String groupValue = bind.mainGetOptionSync(key: key);
    if (groupValue.isEmpty) {
      groupValue = bind.mainDefaultPrivacyModeImpl();
    }
    return _Card(
      title: 'Privacy mode',
      children: privacyModeImpls.map((impl) {
        final d = impl as List<dynamic>;
        return _Radio(context,
            value: d[0] as String,
            groupValue: groupValue,
            label: d[1] as String,
            onChanged: onChanged);
      }).toList(),
    );
  }

  Widget otherRow(String label, String key) {
    final value = getOtherDefaultSettingOption(key) == 'Y';
    final isOptFixed = isOtherDefaultSettingReadOnly(key);
    onChanged(bool b) async {
      await setOtherDefaultSettingOption(
        key,
        b ? 'Y' : (key == kOptionEnableFileCopyPaste ? 'N' : defaultOptionNo),
      );
      setState(() {});
    }

    return GestureDetector(
        child: Row(
          children: [
            Checkbox(
                    value: value,
                    onChanged: isOptFixed ? null : (_) => onChanged(!value))
                .marginOnly(right: 5),
            Expanded(
              child: Text(translate(label)),
            )
          ],
        ).marginOnly(left: _kCheckBoxLeftMargin),
        onTap: isOptFixed ? null : () => onChanged(!value));
  }

  Widget other(BuildContext context) {
    final children =
        otherDefaultSettings().map((e) => otherRow(e.$1, e.$2)).toList();
    return _Card(title: 'Other Default Options', children: children);
  }
}

class _Account extends StatefulWidget {
  const _Account({Key? key}) : super(key: key);

  @override
  State<_Account> createState() => _AccountState();
}

class _AccountState extends State<_Account> {
  @override
  Widget build(BuildContext context) {
    final scrollController = ScrollController();
    final embedded = KapiEmbeddedSettingsScope.isEmbedded(context);
    return ListView(
      controller: scrollController,
      padding: embedded
          ? const EdgeInsets.fromLTRB(22, 6, 22, 24)
          : EdgeInsets.zero,
      children: [
        _Card(title: 'Account', children: [accountAction(), useInfo()]),
      ],
    ).marginOnly(bottom: _kListViewBottomMargin);
  }

  Widget accountAction() {
    return Obx(() => _Button(
        gFFI.userModel.userName.value.isEmpty
            ? 'Login'
            : '${translate('Logout')} (${gFFI.userModel.accountLabelWithHandle})',
        () => {
              gFFI.userModel.userName.value.isEmpty
                  ? loginDialog()
                  : logOutConfirmDialog()
            }));
  }

  Widget useInfo() {
    return Obx(() => Offstage(
          offstage: gFFI.userModel.userName.value.isEmpty,
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Builder(builder: (context) {
              final avatarWidget = _buildUserAvatar();
              return Row(
                children: [
                  if (avatarWidget != null) avatarWidget,
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          gFFI.userModel.displayNameOrUserName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        SelectionArea(
                          child: Text(
                            '@${gFFI.userModel.userName.value}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              color:
                                  Theme.of(context).textTheme.bodySmall?.color,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              );
            }),
          ),
        )).marginOnly(left: 18, top: 16);
  }

  Widget? _buildUserAvatar() {
    // Resolve relative avatar path at display time
    final avatar =
        bind.mainResolveAvatarUrl(avatar: gFFI.userModel.avatar.value);
    return buildAvatarWidget(
      avatar: avatar,
      size: 44,
    );
  }
}

class _Checkbox extends StatefulWidget {
  final String label;
  final bool Function() getValue;
  final Future<void> Function(bool) setValue;

  const _Checkbox(
      {Key? key,
      required this.label,
      required this.getValue,
      required this.setValue})
      : super(key: key);

  @override
  State<_Checkbox> createState() => _CheckboxState();
}

class _CheckboxState extends State<_Checkbox> {
  var value = false;

  @override
  initState() {
    super.initState();
    value = widget.getValue();
  }

  @override
  Widget build(BuildContext context) {
    onChanged(bool b) async {
      await widget.setValue(b);
      setState(() {
        value = widget.getValue();
      });
    }

    return GestureDetector(
      child: Row(
        children: [
          Checkbox(
            value: value,
            onChanged: (_) => onChanged(!value),
          ).marginOnly(right: 5),
          Expanded(
            child: Text(translate(widget.label)),
          )
        ],
      ).marginOnly(left: _kCheckBoxLeftMargin),
      onTap: () => onChanged(!value),
    );
  }
}

class _Printer extends StatefulWidget {
  const _Printer({super.key});

  @override
  State<_Printer> createState() => __PrinterState();
}

class __PrinterState extends State<_Printer> {
  @override
  Widget build(BuildContext context) {
    final scrollController = ScrollController();
    final embedded = KapiEmbeddedSettingsScope.isEmbedded(context);
    return ListView(
        controller: scrollController,
        padding: embedded
            ? const EdgeInsets.fromLTRB(22, 6, 22, 24)
            : EdgeInsets.zero,
        children: [
      outgoing(context),
      incoming(context),
    ]).marginOnly(bottom: _kListViewBottomMargin);
  }

  Widget outgoing(BuildContext context) {
    final isSupportPrinterDriver =
        bind.mainGetCommonSync(key: 'is-support-printer-driver') == 'true';

    Widget tipOsNotSupported() {
      return Align(
        alignment: Alignment.topLeft,
        child: Text(translate('printer-os-requirement-tip')),
      ).marginOnly(left: _kCardLeftMargin);
    }

    Widget tipClientNotInstalled() {
      return Align(
        alignment: Alignment.topLeft,
        child:
            Text(translate('printer-requires-installed-{$appName}-client-tip')),
      ).marginOnly(left: _kCardLeftMargin);
    }

    Widget tipPrinterNotInstalled() {
      final failedMsg = ''.obs;
      platformFFI.registerEventHandler(
          'install-printer-res', 'install-printer-res', (evt) async {
        if (evt['success'] as bool) {
          setState(() {});
        } else {
          failedMsg.value = evt['msg'] as String;
        }
      }, replace: true);
      return Column(children: [
        Obx(
          () => failedMsg.value.isNotEmpty
              ? Offstage()
              : Align(
                  alignment: Alignment.topLeft,
                  child: Text(translate('printer-{$appName}-not-installed-tip'))
                      .marginOnly(bottom: 10.0),
                ),
        ),
        Obx(
          () => failedMsg.value.isEmpty
              ? Offstage()
              : Align(
                  alignment: Alignment.topLeft,
                  child: Text(failedMsg.value,
                          style: DefaultTextStyle.of(context)
                              .style
                              .copyWith(color: Colors.red))
                      .marginOnly(bottom: 10.0)),
        ),
        _Button('Install {$appName} Printer', () {
          failedMsg.value = '';
          bind.mainSetCommon(key: 'install-printer', value: '');
        })
      ]).marginOnly(left: _kCardLeftMargin, bottom: 2.0);
    }

    Widget tipReady() {
      return Align(
        alignment: Alignment.topLeft,
        child: Text(translate('printer-{$appName}-ready-tip')),
      ).marginOnly(left: _kCardLeftMargin);
    }

    final installed = bind.mainIsInstalled();
    // `is-printer-installed` may fail, but it's rare case.
    // Add additional error message here if it's really needed.
    final isPrinterInstalled =
        bind.mainGetCommonSync(key: 'is-printer-installed') == 'true';

    final List<Widget> children = [];
    if (!isSupportPrinterDriver) {
      children.add(tipOsNotSupported());
    } else {
      children.addAll([
        if (!installed) tipClientNotInstalled(),
        if (installed && !isPrinterInstalled) tipPrinterNotInstalled(),
        if (installed && isPrinterInstalled) tipReady()
      ]);
    }
    return _Card(title: 'Outgoing Print Jobs', children: children);
  }

  Widget incoming(BuildContext context) {
    onRadioChanged(String value) async {
      await bind.mainSetLocalOption(
          key: kKeyPrinterIncomingJobAction, value: value);
      setState(() {});
    }

    PrinterOptions printerOptions = PrinterOptions.load();
    return _Card(title: 'Incoming Print Jobs', children: [
      _Radio(context,
          value: kValuePrinterIncomingJobDismiss,
          groupValue: printerOptions.action,
          label: 'Dismiss',
          onChanged: onRadioChanged),
      _Radio(context,
          value: kValuePrinterIncomingJobDefault,
          groupValue: printerOptions.action,
          label: 'use-the-default-printer-tip',
          onChanged: onRadioChanged),
      _Radio(context,
          value: kValuePrinterIncomingJobSelected,
          groupValue: printerOptions.action,
          label: 'use-the-selected-printer-tip',
          onChanged: onRadioChanged),
      if (printerOptions.printerNames.isNotEmpty)
        ComboBox(
          initialKey: printerOptions.printerName,
          keys: printerOptions.printerNames,
          values: printerOptions.printerNames,
          enabled: printerOptions.action == kValuePrinterIncomingJobSelected,
          onChanged: (value) async {
            await bind.mainSetLocalOption(
                key: kKeyPrinterSelected, value: value);
            setState(() {});
          },
        ).marginOnly(left: 10),
      _OptionCheckBox(
        context,
        'auto-print-tip',
        kKeyPrinterAllowAutoPrint,
        isServer: false,
        enabled: printerOptions.action != kValuePrinterIncomingJobDismiss,
      )
    ]);
  }
}

class _About extends StatefulWidget {
  const _About({Key? key}) : super(key: key);

  @override
  State<_About> createState() => _AboutState();
}

class _AboutState extends State<_About> {
  bool _checkingUpdate = false;
  late final Future<Map<String, String>> _aboutFuture;
  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _aboutFuture = _loadAboutData();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<Map<String, String>> _loadAboutData() async {
    final rawVersion = await bind.mainGetVersion();
    final kapiVer = (await resolveCurrentKapiVersion()).trim();
    final version = kapiVer.isNotEmpty ? kapiVer : rawVersion;
    final buildDate = await bind.mainGetBuildDate();
    final myId = await bind.mainGetMyId();
    return {
      'version': version,
      'buildDate': buildDate,
      'myId': myId,
    };
  }

  Future<void> _onCheckForUpdates(bool isZh) async {
    if (_checkingUpdate) return;
    setState(() => _checkingUpdate = true);
    try {
      final updater = KapiAppUpdateController.instance;
      final eval = await updater.checkNow(userInitiated: true);
      if (!mounted) return;
      if (eval.hasUpdate) {
        unawaited(showKapiUpdateDialog(
          context,
          controller: updater,
          autoStart: false,
          forceZh: isZh,
        ));
      } else if (updater.lastCheckFailed) {
        showToast(isZh
            ? '检查更新失败，请检查网络后重试'
            : 'Failed to check for updates. Please retry.');
      } else {
        final cur = eval.currentVersion.isNotEmpty
            ? ' (v${eval.currentVersion})'
            : '';
        showToast(isZh ? '当前已是最新版本$cur' : 'Already up to date$cur');
      }
    } finally {
      if (mounted) {
        setState(() => _checkingUpdate = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isZh =
        kapiTranslate('Configure') == '配置' || kapiTranslate('Login') == '登录';
    return futureBuilder(
        future: _aboutFuture,
        hasData: (data) {
      final version = data['version'].toString();
      final buildDate = data['buildDate'].toString();
      final myId = data['myId'].toString();
      return SingleChildScrollView(
        controller: _scrollController,
        child: _Card(
            title: isZh ? '关于 KapiDesk' : 'About KapiDesk',
            translateTitle: false,
            children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(
                height: 8.0,
              ),
              SelectionArea(
                  child: Text('${translate('Version')}: $version')
                      .marginSymmetric(vertical: 4.0)),
              SelectionArea(
                  child: Text('${translate('Build Date')}: $buildDate')
                      .marginSymmetric(vertical: 4.0)),
              SelectionArea(
                  child: Text('${translate('ID')}: $myId')
                      .marginSymmetric(vertical: 4.0)),
              const SizedBox(height: 8.0),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (isMacOS)
                    ElevatedButton.icon(
                      key: const Key('kapi_about_check_update_btn'),
                      onPressed: _checkingUpdate
                          ? null
                          : () => unawaited(_onCheckForUpdates(isZh)),
                      icon: const Icon(Icons.system_update_alt_rounded,
                          size: 16),
                      label: Text(_checkingUpdate
                          ? (isZh ? '正在检查更新…' : 'Checking…')
                          : (isZh ? '检查更新' : 'Check for Updates')),
                    ),
                  TextButton(
                    onPressed: () {
                      unawaited(KapiAppUpdateController.instance
                          .openFallbackDownloadPage());
                    },
                    child: Text(isZh ? '打开下载页' : 'Download Page'),
                  ),
                ],
              ).marginSymmetric(vertical: 4.0),
            ],
          ).marginOnly(left: _kContentHMargin)
        ]),
      );
    });
  }
}

//#endregion

//#region components

// ignore: non_constant_identifier_names
Widget _Card(
    {required String title,
    required List<Widget> children,
    List<Widget>? title_suffix,
    bool translateTitle = true}) {
  return Builder(builder: (context) {
    final embedded = KapiEmbeddedSettingsScope.isEmbedded(context);
    if (embedded) {
      final p = KapiDesktopPalette.of(context);
      return Align(
        alignment: Alignment.centerLeft,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: Container(
            width: double.infinity,
            margin: const EdgeInsets.only(top: 12),
            decoration: BoxDecoration(
              color: p.surface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: p.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        translateTitle ? translate(title) : title,
                        textAlign: TextAlign.start,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: p.textPrimary,
                        ),
                      ),
                    ),
                    ...?title_suffix,
                  ],
                ).marginOnly(
                    left: _kContentHMargin,
                    right: _kContentHMargin,
                    top: 12,
                    bottom: 8),
                ...children
                    .map((e) => e.marginOnly(top: 4, right: _kContentHMargin)),
              ],
            ).marginOnly(bottom: 12),
          ),
        ),
      );
    }
    return Row(
      children: [
        Flexible(
          child: SizedBox(
            width: _kCardFixedWidth,
            child: Card(
              child: Column(
                children: [
                  Row(
                    children: [
                      Expanded(
                          child: Text(
                        translateTitle ? translate(title) : title,
                        textAlign: TextAlign.start,
                        style: const TextStyle(
                          fontSize: _kTitleFontSize,
                        ),
                      )),
                      ...?title_suffix
                    ],
                  ).marginOnly(left: _kContentHMargin, top: 10, bottom: 10),
                  ...children
                      .map((e) => e.marginOnly(top: 4, right: _kContentHMargin)),
                ],
              ).marginOnly(bottom: 10),
            ).marginOnly(left: _kCardLeftMargin, top: 15),
          ),
        ),
      ],
    );
  });
}

/// Host-side Privacy Guard & macOS Keychain auto-unlock settings card.
class KapiPrivacyGuardCard extends StatefulWidget {
  final bool isZh;
  final bool locked;
  final bool showAutoUnlockControls;
  final KapiPrivacyGuardBindings? bindings;
  final VoidCallback? onChanged;
  final ValueChanged<String>? onError;

  const KapiPrivacyGuardCard({
    super.key,
    required this.isZh,
    required this.locked,
    required this.showAutoUnlockControls,
    this.bindings,
    this.onChanged,
    this.onError,
  });

  @override
  State<KapiPrivacyGuardCard> createState() => _KapiPrivacyGuardCardState();
}

class _KapiPrivacyGuardCardState extends State<KapiPrivacyGuardCard> {
  bool _pickingWallpaper = false;

  Future<String?> _pickWallpaperImage() async {
    if (widget.bindings?.pickWallpaperPath != null) {
      return widget.bindings!.pickWallpaperPath!();
    }
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['png', 'jpg', 'jpeg', 'webp', 'heic'],
      allowMultiple: false,
    );
    if (result == null || result.files.isEmpty) {
      return null;
    }
    return result.files.first.path;
  }

  void _evictWallpaperImageCache(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) {
      return;
    }
    final base = FileImage(File(trimmed));
    base.evict();
    ResizeImage.resizeIfNeeded(240, null, base).evict();
  }

  @override
  Widget build(BuildContext context) {
    final isZh = widget.isZh;
    final locked = widget.locked;
    final showAutoUnlockControls = widget.showAutoUnlockControls;
    final bindings = widget.bindings;
    final onChanged = widget.onChanged;
    final onError = widget.onError;

    final guardEnabled = isKapiPrivacyGuardEnabled(bindings: bindings);
    final lockOnExitEnabled =
        guardEnabled && isKapiPrivacyLockOnExitEnabled(bindings: bindings);
    final showMacControls = showAutoUnlockControls && guardEnabled;
    final displayMode = showMacControls
        ? getKapiPrivacyDisplayMode(bindings: bindings)
        : kKapiPrivacyDisplayModeWallpaper;
    final wallpaperPreset = showMacControls
        ? getKapiPrivacyWallpaperPreset(bindings: bindings)
        : kKapiPrivacyWallpaperPresetDefault;
    final wallpaperPath = showMacControls
        ? getKapiPrivacyWallpaperPath(bindings: bindings)
        : '';
    final exitHotkey = showMacControls
        ? getKapiPrivacyExitHotkey(bindings: bindings)
        : kKapiPrivacyExitHotkeyCtrlOptCmdP;
    final autoUnlockEnabled =
        showMacControls && isKapiAutoUnlockEnabled(bindings: bindings);
    final hasPassword =
        showMacControls && hasKapiAutoUnlockPassword(bindings: bindings);
    final theme = Theme.of(context);

    return _Card(
      title: isZh ? '防窥守护' : 'Privacy Guard',
      translateTitle: false,
      children: [
        CheckboxListTile(
          key: const Key('desktop_safety_privacy_guard'),
          contentPadding: EdgeInsets.only(left: _kCheckBoxLeftMargin),
          controlAffinity: ListTileControlAffinity.leading,
          dense: true,
          title: Text(isZh ? '自动防窥' : 'Auto Privacy Guard'),
          value: guardEnabled,
          onChanged: locked
              ? null
              : (v) async {
                  if (v == null) return;
                  try {
                    await setKapiPrivacyGuardEnabled(v, bindings: bindings);
                  } catch (e) {
                    onError?.call(formatKapiAutoUnlockError(
                      e,
                      isZh: isZh,
                      isPasswordVerification: false,
                    ));
                  } finally {
                    onChanged?.call();
                  }
                },
        ),
        if (showMacControls)
          Padding(
            padding: const EdgeInsets.fromLTRB(
                _kContentHMargin, 4, _kContentHMargin, 8),
            child: Material(
              key: const Key('desktop_safety_auto_unlock_box'),
              color: theme.colorScheme.primary.withOpacity(0.06),
              clipBehavior: Clip.antiAlias,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
                side: BorderSide(
                  color: theme.colorScheme.primary.withOpacity(0.22),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  CheckboxListTile(
                    key: const Key('desktop_safety_auto_unlock'),
                  contentPadding: const EdgeInsets.only(left: 8, right: 12),
                  controlAffinity: ListTileControlAffinity.leading,
                  dense: true,
                  title: Text(
                    isZh
                        ? '锁屏时允许同账号免密自动解锁'
                        : 'Auto-unlock lock screen for same-account owner',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    isZh
                        ? '密码仅存于本机钥匙串，远控接入锁屏时在防窥画面下自动解锁'
                        : 'Stored locally in Keychain; unlocks automatically under Privacy Guard',
                    style: const TextStyle(fontSize: 11.5),
                  ),
                  value: autoUnlockEnabled,
                  onChanged: locked
                      ? null
                      : (v) async {
                          if (v == null) return;
                          if (v && !hasPassword) {
                            final saved =
                                await showKapiAutoUnlockPasswordDialog(
                              context,
                              isZh: isZh,
                              bindings: bindings,
                            );
                            if (!saved) {
                              onChanged?.call();
                              return;
                            }
                          }
                          try {
                            await setKapiAutoUnlockEnabled(
                              v,
                              bindings: bindings,
                            );
                          } catch (e) {
                            onError?.call(formatKapiAutoUnlockError(
                              e,
                              isZh: isZh,
                              isPasswordVerification: false,
                            ));
                          } finally {
                            onChanged?.call();
                          }
                        },
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(44, 0, 12, 8),
                  child: Row(
                    children: [
                      Icon(
                        hasPassword
                            ? Icons.verified_user_outlined
                            : Icons.key_off_outlined,
                        size: 15,
                        color: hasPassword
                            ? theme.colorScheme.primary
                            : theme.colorScheme.onSurface.withOpacity(0.55),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        hasPassword
                            ? (isZh ? '已存入本机钥匙串' : 'Saved in Keychain')
                            : (isZh ? '未配置本机密码' : 'Password not configured'),
                        key: const Key('desktop_safety_auto_unlock_status'),
                        style: TextStyle(
                          fontSize: 12,
                          color: hasPassword
                              ? theme.colorScheme.primary
                              : theme.colorScheme.onSurface.withOpacity(0.6),
                        ),
                      ),
                      const Spacer(),
                      TextButton(
                        key: const Key('desktop_safety_auto_unlock_config_btn'),
                        onPressed: locked
                            ? null
                            : () async {
                                final saved =
                                    await showKapiAutoUnlockPasswordDialog(
                                  context,
                                  isZh: isZh,
                                  bindings: bindings,
                                );
                                if (saved) {
                                  onChanged?.call();
                                }
                              },
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        child: Text(
                          hasPassword
                              ? (isZh ? '修改密码' : 'Update')
                              : (isZh ? '配置密码' : 'Configure'),
                        ),
                      ),
                      if (hasPassword)
                        TextButton(
                          key: const Key('desktop_safety_auto_unlock_clear_btn'),
                          onPressed: locked
                              ? null
                              : () async {
                                  try {
                                    await clearKapiAutoUnlockPassword(
                                      bindings: bindings,
                                    );
                                  } catch (e) {
                                    onError?.call(
                                      formatKapiAutoUnlockError(
                                        e,
                                        isZh: isZh,
                                        isPasswordVerification: false,
                                      ),
                                    );
                                  } finally {
                                    onChanged?.call();
                                  }
                                },
                          style: TextButton.styleFrom(
                            foregroundColor: theme.colorScheme.error,
                            visualDensity: VisualDensity.compact,
                          ),
                          child: Text(isZh ? '清除' : 'Clear'),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            ),
          ),
        if (guardEnabled)
          CheckboxListTile(
            key: const Key('desktop_safety_privacy_lock_on_exit'),
            contentPadding: EdgeInsets.only(left: _kCheckBoxLeftMargin),
            controlAffinity: ListTileControlAffinity.leading,
            dense: true,
            title: Text(isZh
                ? '防窥退出时自动锁屏'
                : 'Auto-lock screen when exiting privacy mode'),
            subtitle: lockOnExitEnabled
                ? null
                : Text(
                    isZh
                        ? '默认关闭：断开远控将直接撤除防窥画面并恢复桌面，不自动锁屏'
                        : 'Off by default: disconnecting lifts the shield without locking',
                    style: const TextStyle(fontSize: 11.5),
                  ),
            value: lockOnExitEnabled,
            onChanged: locked
                ? null
                : (v) async {
                    if (v == null) return;
                    try {
                      await setKapiPrivacyLockOnExitEnabled(
                        v,
                        bindings: bindings,
                      );
                    } catch (e) {
                      onError?.call(formatKapiAutoUnlockError(
                        e,
                        isZh: isZh,
                        isPasswordVerification: false,
                      ));
                    } finally {
                      onChanged?.call();
                    }
                  },
          ),
        if (showMacControls) ...[
          Padding(
            padding: EdgeInsets.only(
              left: _kCheckBoxLeftMargin + 36,
              right: _kContentHMargin,
              top: 4,
              bottom: 6,
            ),
            child: Row(
              key: const Key('desktop_safety_privacy_mode_row'),
              children: [
                Text(
                  isZh ? '防窥画面' : 'Shield style',
                  style: const TextStyle(fontSize: 13),
                ),
                const Spacer(),
                ChoiceChip(
                  key: const Key('desktop_safety_mode_wallpaper'),
                  label: Text(isZh ? '防窥壁纸' : 'Wallpaper'),
                  selected: displayMode == kKapiPrivacyDisplayModeWallpaper,
                  onSelected: locked
                      ? null
                      : (selected) async {
                          if (!selected) return;
                          try {
                            await setKapiPrivacyDisplayMode(
                              kKapiPrivacyDisplayModeWallpaper,
                              bindings: bindings,
                            );
                          } catch (e) {
                            onError?.call(formatKapiAutoUnlockError(
                              e,
                              isZh: isZh,
                              isPasswordVerification: false,
                            ));
                          } finally {
                            onChanged?.call();
                          }
                        },
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  key: const Key('desktop_safety_mode_black'),
                  label: Text(isZh ? '纯黑屏' : 'Black screen'),
                  selected: displayMode == kKapiPrivacyDisplayModeBlack,
                  onSelected: locked
                      ? null
                      : (selected) async {
                          if (!selected) return;
                          try {
                            await setKapiPrivacyDisplayMode(
                              kKapiPrivacyDisplayModeBlack,
                              bindings: bindings,
                            );
                          } catch (e) {
                            onError?.call(formatKapiAutoUnlockError(
                              e,
                              isZh: isZh,
                              isPasswordVerification: false,
                            ));
                          } finally {
                            onChanged?.call();
                          }
                        },
                ),
              ],
            ),
          ),
          if (displayMode == kKapiPrivacyDisplayModeWallpaper)
            Padding(
              padding: EdgeInsets.only(
                left: _kCheckBoxLeftMargin + 36,
                right: _kContentHMargin,
                bottom: 8,
              ),
              child: _KapiWallpaperGallery(
                key: const Key('desktop_safety_wallpaper_row'),
                isZh: isZh,
                locked: locked,
                selectedPreset: wallpaperPreset,
                customWallpaperPath: wallpaperPath,
                onSelectPreset: (preset) async {
                  try {
                    await setKapiPrivacyWallpaperPreset(
                      preset,
                      bindings: bindings,
                    );
                  } catch (e) {
                    onError?.call(formatKapiAutoUnlockError(
                      e,
                      isZh: isZh,
                      isPasswordVerification: false,
                    ));
                  } finally {
                    onChanged?.call();
                  }
                },
                onPickCustomImage: () async {
                  if (_pickingWallpaper || widget.locked) {
                    return;
                  }
                  _pickingWallpaper = true;
                  final previousPath = wallpaperPath;
                  bool pathUpdated = false;
                  try {
                    final picked = await _pickWallpaperImage();
                    if (!mounted ||
                        widget.locked ||
                        picked == null ||
                        picked.trim().isEmpty) {
                      return;
                    }
                    final trimmedPicked = picked.trim();
                    await setKapiPrivacyWallpaperPath(
                      trimmedPicked,
                      bindings: widget.bindings,
                    );
                    pathUpdated = true;
                    await setKapiPrivacyWallpaperPreset(
                      kKapiPrivacyWallpaperPresetCustom,
                      bindings: widget.bindings,
                    );
                    _evictWallpaperImageCache(previousPath);
                    _evictWallpaperImageCache(trimmedPicked);
                  } catch (e) {
                    if (pathUpdated) {
                      try {
                        await setKapiPrivacyWallpaperPath(
                          previousPath,
                          bindings: widget.bindings,
                        );
                      } catch (_) {}
                    }
                    if (mounted) {
                      widget.onError?.call(formatKapiAutoUnlockError(
                        e,
                        isZh: widget.isZh,
                        isPasswordVerification: false,
                      ));
                    }
                  } finally {
                    _pickingWallpaper = false;
                    if (mounted) {
                      widget.onChanged?.call();
                    }
                  }
                },
                onClearCustomImage: () async {
                  final previousPath = wallpaperPath;
                  try {
                    await setKapiPrivacyWallpaperPath(
                      '',
                      bindings: bindings,
                    );
                    _evictWallpaperImageCache(previousPath);
                    if (wallpaperPreset == kKapiPrivacyWallpaperPresetCustom) {
                      await setKapiPrivacyWallpaperPreset(
                        kKapiPrivacyWallpaperPresetDefault,
                        bindings: bindings,
                      );
                    }
                  } catch (e) {
                    if (mounted) {
                      onError?.call(formatKapiAutoUnlockError(
                        e,
                        isZh: isZh,
                        isPasswordVerification: false,
                      ));
                    }
                  } finally {
                    if (mounted) {
                      onChanged?.call();
                    }
                  }
                },
              ),
            ),
          Padding(
            padding: EdgeInsets.only(
              left: _kCheckBoxLeftMargin + 36,
              right: _kContentHMargin,
              bottom: 6,
            ),
            child: Row(
              key: const Key('desktop_safety_exit_hotkey_row'),
              children: [
                Text(
                  isZh ? '解除防窥功能键' : 'Exit shield hotkey',
                  style: const TextStyle(fontSize: 13),
                ),
                const Spacer(),
                DropdownButton<String>(
                  key: const Key('desktop_safety_exit_hotkey_dropdown'),
                  value: exitHotkey,
                  isDense: true,
                  underline: const SizedBox.shrink(),
                  items: kKapiPrivacyExitHotkeyPresets
                      .map((preset) => DropdownMenuItem<String>(
                            value: preset,
                            child: Text(
                              formatKapiPrivacyExitHotkeyLabel(
                                preset,
                                isZh: isZh,
                              ),
                              style: const TextStyle(fontSize: 13),
                            ),
                          ))
                      .toList(),
                  onChanged: locked
                      ? null
                      : (v) async {
                          if (v == null) return;
                          try {
                            await setKapiPrivacyExitHotkey(
                              v,
                              bindings: bindings,
                            );
                          } catch (e) {
                            onError?.call(formatKapiAutoUnlockError(
                              e,
                              isZh: isZh,
                              isPasswordVerification: false,
                            ));
                          } finally {
                            onChanged?.call();
                          }
                        },
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _KapiWallpaperGallery extends StatelessWidget {
  final bool isZh;
  final bool locked;
  final String selectedPreset;
  final String customWallpaperPath;
  final ValueChanged<String> onSelectPreset;
  final VoidCallback onPickCustomImage;
  final VoidCallback onClearCustomImage;

  const _KapiWallpaperGallery({
    super.key,
    required this.isZh,
    required this.locked,
    required this.selectedPreset,
    required this.customWallpaperPath,
    required this.onSelectPreset,
    required this.onPickCustomImage,
    required this.onClearCustomImage,
  });

  Widget _buildPresetPreview(String preset) {
    switch (preset) {
      case kKapiPrivacyWallpaperPresetUpdate:
        return Container(
          color: Colors.black,
          padding: const EdgeInsets.only(bottom: 10),
          child: Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.sync_rounded, color: Colors.white, size: 15),
                  const SizedBox(height: 5),
                  Container(
                    width: 44,
                    height: 3,
                    decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(2),
                    ),
                    alignment: Alignment.centerLeft,
                    child: Container(
                      width: 28,
                      height: 3,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      case kKapiPrivacyWallpaperPresetTerminal:
        return Container(
          color: const Color(0xFF0D1117),
          padding: const EdgeInsets.fromLTRB(7, 6, 6, 16),
          alignment: Alignment.topLeft,
          child: const ClipRect(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.topLeft,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '\$ cargo build',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Color(0xFFE6EDF3),
                      fontSize: 7.5,
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    'Compiling...',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Color(0xFF58A6FF),
                      fontSize: 7,
                      fontFamily: 'monospace',
                    ),
                  ),
                  Text(
                    '798/798 OK',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Color(0xFF3FB950),
                      fontSize: 7,
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      case kKapiPrivacyWallpaperPresetCapy:
        return Container(
          decoration: const BoxDecoration(
            gradient: RadialGradient(
              center: Alignment(0, -0.15),
              radius: 0.9,
              colors: [Color(0xFF2B241D), Color(0xFF14110E)],
            ),
          ),
          child: Center(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 14,
                      height: 10,
                      decoration: BoxDecoration(
                        color: const Color(0xFFFB923C),
                        borderRadius: BorderRadius.circular(5),
                      ),
                    ),
                    const SizedBox(height: 1),
                    Container(
                      width: 30,
                      height: 16,
                      decoration: BoxDecoration(
                        color: const Color(0xFFA16236),
                        borderRadius: BorderRadius.circular(6),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      case kKapiPrivacyWallpaperPresetClock:
        return Container(
          color: const Color(0xFF0A0C10),
          child: Center(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5, vertical: 3),
                      decoration: BoxDecoration(
                        color: const Color(0xFF1E222D),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: const Text(
                        '11',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 2),
                      child: Text(
                        ':',
                        style: TextStyle(
                          color: Colors.white54,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5, vertical: 3),
                      decoration: BoxDecoration(
                        color: const Color(0xFF1E222D),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: const Text(
                        '38',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      case kKapiPrivacyWallpaperPresetAurora:
        return Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Color(0xFF0EA5E9),
                Color(0xFF0B132B),
                Color(0xFF10B981),
                Color(0xFF4F46E5),
              ],
            ),
          ),
        );
      case kKapiPrivacyWallpaperPresetDefault:
      default:
        return Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF18284E), Color(0xFF0B1123)],
            ),
          ),
          child: const Center(
            child: Padding(
              padding: EdgeInsets.only(bottom: 10),
              child: Icon(
                Icons.shield_outlined,
                color: Color(0xFF93C5FD),
                size: 18,
              ),
            ),
          ),
        );
    }
  }

  Widget _buildTile({
    required Key tileKey,
    required Widget preview,
    required String label,
    Key? labelKey,
    required bool selected,
    required VoidCallback? onTap,
    Widget? topLeftAction,
    required Color primaryColor,
  }) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: selected ? primaryColor : Colors.black26,
          width: selected ? 2.0 : 1.0,
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(6.5),
        child: Stack(
          fit: StackFit.expand,
          children: [
            preview,
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: IgnorePointer(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Colors.transparent, Color(0xCC000000)],
                    ),
                  ),
                  child: Text(
                    label,
                    key: labelKey,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
            if (selected)
              Positioned(
                top: 4,
                right: 4,
                child: IgnorePointer(
                  child: Container(
                    width: 16,
                    height: 16,
                    decoration: BoxDecoration(
                      color: primaryColor,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.check_rounded,
                      color: Colors.white,
                      size: 11,
                    ),
                  ),
                ),
              ),
            Positioned.fill(
              child: Material(
                type: MaterialType.transparency,
                child: InkWell(
                  key: tileKey,
                  onTap: onTap,
                  hoverColor: Colors.white12,
                  splashColor: Colors.white24,
                ),
              ),
            ),
            if (topLeftAction != null)
              Positioned(
                top: 0,
                left: 0,
                child: topLeftAction,
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primaryColor = theme.colorScheme.primary;
    final hasCustom = customWallpaperPath.isNotEmpty;

    final tiles = <Widget>[
      for (final preset in kKapiPrivacyBuiltInWallpaperPresets)
        _buildTile(
          tileKey: Key('desktop_safety_preset_$preset'),
          preview: _buildPresetPreview(preset),
          label: formatKapiWallpaperPresetLabel(preset, isZh: isZh),
          selected: selectedPreset == preset,
          onTap: locked ? null : () => onSelectPreset(preset),
          primaryColor: primaryColor,
        ),
      if (hasCustom)
        _buildTile(
          tileKey: const Key('desktop_safety_preset_custom'),
          preview: Image.file(
            File(customWallpaperPath),
            fit: BoxFit.cover,
            cacheWidth: 240,
            errorBuilder: (_, __, ___) => Container(
              color: const Color(0xFF1F2937),
              child: const Center(
                child: Icon(
                  Icons.wallpaper_rounded,
                  color: Colors.white70,
                  size: 18,
                ),
              ),
            ),
          ),
          label: formatKapiWallpaperDisplayName(
            customWallpaperPath,
            isZh: isZh,
          ),
          labelKey: const Key('desktop_safety_wallpaper_name'),
          selected: selectedPreset == kKapiPrivacyWallpaperPresetCustom,
          onTap: locked
              ? null
              : () => onSelectPreset(kKapiPrivacyWallpaperPresetCustom),
          topLeftAction: Tooltip(
            message: isZh ? '移除本地图片' : 'Remove local image',
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                key: const Key('desktop_safety_wallpaper_reset_btn'),
                onTap: locked ? null : onClearCustomImage,
                customBorder: const CircleBorder(),
                child: SizedBox(
                  width: 24,
                  height: 24,
                  child: Center(
                    child: Container(
                      width: 17,
                      height: 17,
                      decoration: const BoxDecoration(
                        color: Color(0xB3000000),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.close_rounded,
                        color: Colors.white,
                        size: 11,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          primaryColor: primaryColor,
        ),
      Material(
        color: Colors.transparent,
        child: InkWell(
          key: const Key('desktop_safety_wallpaper_pick_btn'),
          borderRadius: BorderRadius.circular(8),
          onTap: locked ? null : onPickCustomImage,
          child: Container(
            decoration: BoxDecoration(
              color: theme.colorScheme.onSurface.withOpacity(0.04),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: theme.colorScheme.onSurface.withOpacity(0.22),
              ),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  Icons.add_photo_alternate_outlined,
                  size: 17,
                  color: theme.colorScheme.onSurface.withOpacity(0.7),
                ),
                const SizedBox(height: 2),
                Text(
                  isZh ? '本地图片' : 'Local Image',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: theme.colorScheme.onSurface.withOpacity(0.75),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ];

    return Opacity(
      opacity: locked ? 0.55 : 1.0,
      child: GridView.count(
        padding: EdgeInsets.zero,
        crossAxisCount: 3,
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        mainAxisSpacing: 8,
        crossAxisSpacing: 8,
        childAspectRatio: 1.6,
        children: tiles,
      ),
    );
  }
}

/// Desktop Security Settings layout that keeps the collapsible toggle
/// interactive even when security settings are locked for read-only inspection,
/// while blocking edits on both primary and expanded advanced controls.
class KapiSafetyLayout extends StatelessWidget {
  final bool locked;
  final Widget lockBanner;
  final VoidCallback? onLockedTap;
  final List<Widget> primaryChildren;
  final String advancedTitle;
  final bool advancedExpanded;
  final VoidCallback onToggleAdvanced;
  final List<Widget> Function() advancedChildrenBuilder;

  const KapiSafetyLayout({
    super.key,
    required this.locked,
    required this.lockBanner,
    this.onLockedTap,
    required this.primaryChildren,
    required this.advancedTitle,
    required this.advancedExpanded,
    required this.onToggleAdvanced,
    required this.advancedChildrenBuilder,
  });

  Widget _wrapLockedSection(Widget child) {
    final blocked = preventMouseKeyBuilder(block: locked, child: child);
    if (!locked || onLockedTap == null) {
      return blocked;
    }
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: onLockedTap,
      child: blocked,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        lockBanner,
        _wrapLockedSection(Column(children: primaryChildren)),
        KapiCollapsibleSection(
          toggleKey: const Key('desktop_safety_advanced_toggle'),
          contentKey: const Key('desktop_safety_advanced_content'),
          title: advancedTitle,
          expanded: advancedExpanded,
          onToggle: onToggleAdvanced,
          childrenBuilder: () => [
            _wrapLockedSection(Column(children: advancedChildrenBuilder())),
          ],
        ),
      ],
    );
  }
}

/// Clean collapsible container used to keep advanced security controls out of
/// the primary desktop Security Settings view while preserving full access.
class KapiCollapsibleSection extends StatelessWidget {
  final Key? toggleKey;
  final Key? contentKey;
  final String title;
  final bool expanded;
  final VoidCallback onToggle;
  final List<Widget> children;
  final List<Widget> Function()? childrenBuilder;

  const KapiCollapsibleSection({
    super.key,
    this.toggleKey,
    this.contentKey,
    required this.title,
    required this.expanded,
    required this.onToggle,
    this.children = const [],
    this.childrenBuilder,
  });

  @override
  Widget build(BuildContext context) {
    final embedded = KapiEmbeddedSettingsScope.isEmbedded(context);
    final p = embedded ? KapiDesktopPalette.of(context) : null;
    final resolvedChildren =
        expanded ? (childrenBuilder?.call() ?? children) : const <Widget>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (embedded)
          Align(
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 12),
                decoration: BoxDecoration(
                  color: p!.surface,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: p.border),
                ),
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    key: toggleKey,
                    borderRadius: BorderRadius.circular(12),
                    onTap: onToggle,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: _kContentHMargin,
                        vertical: 11,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              title,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: p.textSecondary,
                              ),
                            ),
                          ),
                          Icon(
                            expanded
                                ? Icons.keyboard_arrow_up_rounded
                                : Icons.keyboard_arrow_down_rounded,
                            size: 18,
                            color: p.textMuted,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          )
        else
          Row(
            children: [
              Flexible(
                child: SizedBox(
                  width: _kCardFixedWidth,
                  child: Card(
                    child: InkWell(
                      key: toggleKey,
                      borderRadius: BorderRadius.circular(8),
                      onTap: onToggle,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: _kContentHMargin,
                          vertical: 12,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                title,
                                style: const TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            Icon(
                              expanded
                                  ? Icons.keyboard_arrow_up_rounded
                                  : Icons.keyboard_arrow_down_rounded,
                              size: 20,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ).marginOnly(left: _kCardLeftMargin, top: 15),
                ),
              ),
            ],
          ),
        if (expanded)
          Column(
            key: contentKey,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: resolvedChildren,
          ),
      ],
    );
  }
}

// ignore: non_constant_identifier_names
Widget _OptionCheckBox(
  BuildContext context,
  String label,
  String key, {
  Function(bool)? update,
  bool reverse = false,
  bool enabled = true,
  Icon? checkedIcon,
  bool? fakeValue,
  bool isServer = true,
  bool Function()? optGetter,
  Future<void> Function(String, bool)? optSetter,
  // Optional widget rendered between the label and the trailing space.
  Widget? trailing,
}) {
  getOpt() => optGetter != null
      ? optGetter()
      : (isServer
          ? mainGetBoolOptionSync(key)
          : mainGetLocalBoolOptionSync(key));
  bool value = getOpt();
  final isOptFixed = isOptionFixed(key);
  if (reverse) value = !value;
  var ref = value.obs;
  onChanged(option) async {
    if (option != null) {
      if (reverse) option = !option;
      final setter =
          optSetter ?? (isServer ? mainSetBoolOption : mainSetLocalBoolOption);
      await setter(key, option);
      final readOption = getOpt();
      if (reverse) {
        ref.value = !readOption;
      } else {
        ref.value = readOption;
      }
      update?.call(readOption);
    }
  }

  if (fakeValue != null) {
    ref.value = fakeValue;
    enabled = false;
  }

  return GestureDetector(
    child: Obx(
      () => Row(
        children: [
          Checkbox(
                  value: ref.value,
                  onChanged: enabled && !isOptFixed ? onChanged : null)
              .marginOnly(right: 5),
          Offstage(
            offstage: !ref.value || checkedIcon == null,
            child: checkedIcon?.marginOnly(right: 5),
          ),
          // Without `trailing`, keep the original Expanded(Text) layout.
          if (trailing == null)
            Expanded(
                child: Text(
              translate(label),
              style: TextStyle(color: disabledTextColor(context, enabled)),
            ))
          else ...[
            Flexible(
              child: Text(
                translate(label),
                style: TextStyle(color: disabledTextColor(context, enabled)),
              ),
            ),
            trailing,
            const Spacer(),
          ],
        ],
      ),
    ).marginOnly(left: _kCheckBoxLeftMargin),
    onTap: enabled && !isOptFixed
        ? () {
            onChanged(!ref.value);
          }
        : null,
  );
}

// ignore: non_constant_identifier_names
Widget _Radio<T>(BuildContext context,
    {required T value,
    required T groupValue,
    required String label,
    required Function(T value)? onChanged,
    bool autoNewLine = true}) {
  final onChange2 = onChanged != null
      ? (T? value) {
          if (value != null) {
            onChanged(value);
          }
        }
      : null;
  return GestureDetector(
    child: Row(
      children: [
        Radio<T>(value: value, groupValue: groupValue, onChanged: onChange2),
        Expanded(
          child: Text(translate(label),
                  overflow: autoNewLine ? null : TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: _kContentFontSize,
                      color: disabledTextColor(context, onChange2 != null)))
              .marginOnly(left: 5),
        ),
      ],
    ).marginOnly(left: _kRadioLeftMargin),
    onTap: () => onChange2?.call(value),
  );
}

class WaylandCard extends StatefulWidget {
  const WaylandCard({Key? key}) : super(key: key);

  @override
  State<WaylandCard> createState() => _WaylandCardState();
}

class _WaylandCardState extends State<WaylandCard> {
  final restoreTokenKey = 'wayland-restore-token';
  static const _kClearShortcutsInhibitorEventKey =
      'clear-gnome-shortcuts-inhibitor-permission-res';
  final _clearShortcutsInhibitorFailedMsg = ''.obs;
  // Don't show the shortcuts permission reset button for now.
  // Users can change it manually:
  //   "Settings" -> "Apps" -> "RustDesk" -> "Permissions" -> "Inhibit Shortcuts".
  // For resetting(clearing) the permission from the portal permission store, you can
  // use (replace <desktop-id> with the RustDesk desktop file ID):
  //   busctl --user call org.freedesktop.impl.portal.PermissionStore \
  //   /org/freedesktop/impl/portal/PermissionStore org.freedesktop.impl.portal.PermissionStore \
  //   DeletePermission sss "gnome" "shortcuts-inhibitor" "<desktop-id>"
  // On a native install this is typically "rustdesk.desktop"; on Flatpak it is usually
  // the exported desktop ID derived from the Flatpak app-id (e.g. "com.rustdesk.RustDesk.desktop").
  //
  // We may add it back in the future if needed.
  final showResetInhibitorPermission = false;

  @override
  void initState() {
    super.initState();
    if (showResetInhibitorPermission) {
      platformFFI.registerEventHandler(
          _kClearShortcutsInhibitorEventKey, _kClearShortcutsInhibitorEventKey,
          (evt) async {
        if (!mounted) return;
        if (evt['success'] == true) {
          setState(() {});
        } else {
          _clearShortcutsInhibitorFailedMsg.value =
              evt['msg'] as String? ?? 'Unknown error';
        }
      });
    }
  }

  @override
  void dispose() {
    if (showResetInhibitorPermission) {
      platformFFI.unregisterEventHandler(
          _kClearShortcutsInhibitorEventKey, _kClearShortcutsInhibitorEventKey);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return futureBuilder(
      future: bind.mainHandleWaylandScreencastRestoreToken(
          key: restoreTokenKey, value: "get"),
      hasData: (restoreToken) {
        final hasShortcutsPermission = showResetInhibitorPermission &&
            bind.mainGetCommonSync(
                    key: "has-gnome-shortcuts-inhibitor-permission") ==
                "true";

        final children = [
          if (restoreToken.isNotEmpty)
            _buildClearScreenSelection(context, restoreToken),
          if (hasShortcutsPermission)
            _buildClearShortcutsInhibitorPermission(context),
        ];
        return Offstage(
          offstage: children.isEmpty,
          child: _Card(title: 'Wayland', children: children),
        );
      },
    );
  }

  Widget _buildClearScreenSelection(BuildContext context, String restoreToken) {
    onConfirm() async {
      final msg = await bind.mainHandleWaylandScreencastRestoreToken(
          key: restoreTokenKey, value: "clear");
      gFFI.dialogManager.dismissAll();
      if (msg.isNotEmpty) {
        msgBox(gFFI.sessionId, 'custom-nocancel', 'Error', msg, '',
            gFFI.dialogManager);
      } else {
        setState(() {});
      }
    }

    showConfirmMsgBox() => msgBoxCommon(
            gFFI.dialogManager,
            'Confirmation',
            Text(
              translate('confirm_clear_Wayland_screen_selection_tip'),
            ),
            [
              dialogButton('OK', onPressed: onConfirm),
              dialogButton('Cancel',
                  onPressed: () => gFFI.dialogManager.dismissAll())
            ]);

    return _Button(
      'Clear Wayland screen selection',
      showConfirmMsgBox,
      tip: 'clear_Wayland_screen_selection_tip',
      style: ButtonStyle(
        backgroundColor: MaterialStateProperty.all<Color>(
            Theme.of(context).colorScheme.error.withOpacity(0.75)),
      ),
    );
  }

  Widget _buildClearShortcutsInhibitorPermission(BuildContext context) {
    onConfirm() {
      _clearShortcutsInhibitorFailedMsg.value = '';
      bind.mainSetCommon(
          key: "clear-gnome-shortcuts-inhibitor-permission", value: "");
      gFFI.dialogManager.dismissAll();
    }

    showConfirmMsgBox() => msgBoxCommon(
            gFFI.dialogManager,
            'Confirmation',
            Text(
              translate('confirm-clear-shortcuts-inhibitor-permission-tip'),
            ),
            [
              dialogButton('OK', onPressed: onConfirm),
              dialogButton('Cancel',
                  onPressed: () => gFFI.dialogManager.dismissAll())
            ]);

    return Column(children: [
      Obx(
        () => _clearShortcutsInhibitorFailedMsg.value.isEmpty
            ? Offstage()
            : Align(
                alignment: Alignment.topLeft,
                child: Text(_clearShortcutsInhibitorFailedMsg.value,
                        style: DefaultTextStyle.of(context)
                            .style
                            .copyWith(color: Colors.red))
                    .marginOnly(bottom: 10.0)),
      ),
      _Button(
        'Reset keyboard shortcuts permission',
        showConfirmMsgBox,
        tip: 'clear-shortcuts-inhibitor-permission-tip',
        style: ButtonStyle(
          backgroundColor: MaterialStateProperty.all<Color>(
              Theme.of(context).colorScheme.error.withOpacity(0.75)),
        ),
      ),
    ]);
  }
}

// ignore: non_constant_identifier_names
Widget _Button(String label, Function() onPressed,
    {bool enabled = true, String? tip, ButtonStyle? style}) {
  var button = ElevatedButton(
    onPressed: enabled ? onPressed : null,
    child: Text(
      translate(label),
    ).marginSymmetric(horizontal: 15),
    style: style,
  );
  StatefulWidget child;
  if (tip == null) {
    child = button;
  } else {
    child = Tooltip(message: translate(tip), child: button);
  }
  return Row(children: [
    child,
  ]).marginOnly(left: _kContentHMargin);
}

// ignore: non_constant_identifier_names
Widget _SubButton(String label, Function() onPressed, [bool enabled = true]) {
  return Row(
    children: [
      ElevatedButton(
        onPressed: enabled ? onPressed : null,
        child: Text(
          translate(label),
        ).marginSymmetric(horizontal: 15),
      ),
    ],
  ).marginOnly(left: _kContentHSubMargin);
}

// ignore: non_constant_identifier_names
Widget _SubLabeledWidget(BuildContext context, String label, Widget child,
    {bool enabled = true}) {
  return Row(
    children: [
      Text(
        '${translate(label)}: ',
        style: TextStyle(color: disabledTextColor(context, enabled)),
      ),
      SizedBox(
        width: 10,
      ),
      child,
    ],
  ).marginOnly(left: _kContentHSubMargin);
}

/// High-contrast security lock banner with a dedicated tactile Unlock CTA
/// (and optional unlocked status bar with re-lock action).
class KapiSecurityLockBanner extends StatefulWidget {
  final bool locked;
  final bool showUnlockedBar;
  final bool highlighted;
  final bool? isZh;
  final String keyPrefix;
  final String? lockedTitle;
  final String? lockedSubtitle;
  final String? unlockButtonLabel;
  final Future<bool> Function()? onAuthenticate;
  final VoidCallback onUnlocked;
  final VoidCallback? onRelock;

  const KapiSecurityLockBanner({
    super.key,
    required this.locked,
    this.showUnlockedBar = false,
    this.highlighted = false,
    this.isZh,
    this.keyPrefix = 'desktop_safety',
    this.lockedTitle,
    this.lockedSubtitle,
    this.unlockButtonLabel,
    this.onAuthenticate,
    required this.onUnlocked,
    this.onRelock,
  });

  @override
  State<KapiSecurityLockBanner> createState() => _KapiSecurityLockBannerState();
}

class _KapiSecurityLockBannerState extends State<KapiSecurityLockBanner> {
  bool _unlocking = false;

  Future<void> _handleUnlockPressed() async {
    if (_unlocking) return;
    setState(() => _unlocking = true);
    try {
      if (widget.onAuthenticate != null) {
        final ok = await widget.onAuthenticate!();
        if (ok && mounted) {
          widget.onUnlocked();
        }
        return;
      }
      final unlockPin = bind.mainGetUnlockPin();
      if (unlockPin.isEmpty || isUnlockPinDisabled()) {
        final checked = await callMainCheckSuperUserPermission();
        if (checked && mounted) {
          widget.onUnlocked();
        }
      } else {
        checkUnlockPinDialog(unlockPin, widget.onUnlocked);
      }
    } finally {
      if (mounted) {
        setState(() => _unlocking = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isZh = widget.isZh ?? (translate('Login') == '登录');
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final animDuration =
        reduceMotion ? Duration.zero : const Duration(milliseconds: 180);

    if (!widget.locked) {
      if (!widget.showUnlockedBar) {
        return const SizedBox.shrink();
      }
      final bg = isDark ? const Color(0xFF13261E) : const Color(0xFFECFDF5);
      final border = const Color(0xFF10B981).withOpacity(isDark ? 0.4 : 0.35);
      final fg = isDark ? const Color(0xFFA7F3D0) : const Color(0xFF065F46);
      final iconColor =
          isDark ? const Color(0xFF34D399) : const Color(0xFF059669);
      final embedded = KapiEmbeddedSettingsScope.isEmbedded(context);
      return Align(
        alignment: Alignment.centerLeft,
        widthFactor: 1.0,
        child: Padding(
          padding: embedded
              ? EdgeInsets.zero
              : const EdgeInsets.only(left: _kCardLeftMargin, right: 15),
          child: ConstrainedBox(
            constraints: BoxConstraints(
                maxWidth: embedded ? 720 : _kCardFixedWidth),
            child: Container(
              key: Key('${widget.keyPrefix}_unlocked_bar'),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: border),
              ),
              child: Row(
                children: [
                  Icon(Icons.verified_user_rounded, size: 18, color: iconColor),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      isZh
                          ? '安全设置已解锁，可直接修改下方配置'
                          : 'Security settings unlocked for editing',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: fg,
                      ),
                    ),
                  ),
                  if (widget.onRelock != null) ...[
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      key: Key('${widget.keyPrefix}_relock_btn'),
                      onPressed: widget.onRelock,
                      icon: Icon(Icons.lock_outline_rounded,
                          size: 14, color: fg),
                      label: Text(
                        isZh ? '重新锁定' : 'Lock',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          color: fg,
                        ),
                      ),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 6),
                        minimumSize: const Size(0, 30),
                        side: BorderSide(color: border),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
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
    }

    final title = widget.lockedTitle ??
        (isZh ? '安全设置已锁定' : 'Security settings are locked');
    final subtitle = widget.lockedSubtitle ??
        (isZh
            ? '下方配置当前为只读，解锁管理员权限后可修改'
            : 'Options below are read-only until administrator unlock');
    final buttonText = _unlocking
        ? (isZh ? '验证中…' : 'Verifying…')
        : (widget.unlockButtonLabel ?? (isZh ? '解锁设置' : 'Unlock'));

    final bg = widget.highlighted
        ? (isDark ? const Color(0xFF3A2A14) : const Color(0xFFFFF1D6))
        : (isDark ? const Color(0xFF2B2113) : const Color(0xFFFFF8EB));
    final borderColor = widget.highlighted
        ? const Color(0xFFD97706)
        : const Color(0xFFF59E0B).withOpacity(isDark ? 0.55 : 0.6);
    final badgeBg =
        const Color(0xFFF59E0B).withOpacity(isDark ? 0.24 : 0.16);
    final badgeIconColor =
        isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706);
    final titleColor =
        isDark ? const Color(0xFFFEF3C7) : const Color(0xFF78350F);
    final subtitleColor = isDark
        ? const Color(0xFFFDE68A).withOpacity(0.84)
        : const Color(0xFF92400E).withOpacity(0.88);

    final embedded = KapiEmbeddedSettingsScope.isEmbedded(context);
    return Align(
      alignment: Alignment.centerLeft,
      widthFactor: 1.0,
      child: Padding(
        padding: embedded
            ? EdgeInsets.zero
            : const EdgeInsets.only(left: _kCardLeftMargin, right: 15),
        child: ConstrainedBox(
          constraints: BoxConstraints(
              maxWidth: embedded ? 720 : _kCardFixedWidth),
          child: AnimatedContainer(
            key: Key('${widget.keyPrefix}_lock_banner'),
            duration: animDuration,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: borderColor,
                width: 1.5,
              ),
              boxShadow: [
                if (widget.highlighted)
                  const BoxShadow(
                    color: Color(0x66D97706),
                    blurRadius: 0,
                    spreadRadius: 1.5,
                  ),
                BoxShadow(
                  color: widget.highlighted
                      ? const Color(0x38D97706)
                      : (isDark
                          ? const Color(0x33000000)
                          : const Color(0x1AD97706)),
                  blurRadius: widget.highlighted ? 14 : 10,
                  offset: const Offset(0, 3),
                ),
              ],
            ),
            child: Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: badgeBg,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    Icons.lock_rounded,
                    size: 20,
                    color: badgeIconColor,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                          color: titleColor,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.35,
                          color: subtitleColor,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 14),
                ElevatedButton(
                  key: Key('${widget.keyPrefix}_unlock_btn'),
                  onPressed: _unlocking ? null : _handleUnlockPressed,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: _accentColor,
                    disabledBackgroundColor: _accentColor.withOpacity(0.6),
                    foregroundColor: Colors.white,
                    disabledForegroundColor: Colors.white.withOpacity(0.9),
                    elevation: 2,
                    shadowColor: _accentColor.withOpacity(0.45),
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 10),
                    minimumSize: const Size(0, 38),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(9),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_unlocking)
                        const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor:
                                AlwaysStoppedAnimation<Color>(Colors.white),
                          ),
                        )
                      else
                        const Icon(Icons.lock_open_rounded, size: 17),
                      const SizedBox(width: 6),
                      Text(
                        buttonText,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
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

Widget _lock(
  bool locked,
  String label,
  Function() onUnlock,
) {
  if (!locked) {
    return const SizedBox.shrink();
  }
  return Padding(
    padding: const EdgeInsets.only(top: 12),
    child: KapiSecurityLockBanner(
      locked: true,
      keyPrefix: 'desktop_lock',
      lockedTitle: translate(label),
      onUnlocked: onUnlock,
    ),
  );
}

_LabeledTextField(
    BuildContext context,
    String label,
    TextEditingController controller,
    String errorText,
    bool enabled,
    bool secure) {
  return Table(
    columnWidths: const {
      0: FixedColumnWidth(150),
      1: FlexColumnWidth(),
    },
    defaultVerticalAlignment: TableCellVerticalAlignment.middle,
    children: [
      TableRow(
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 10),
            child: Text(
              '${translate(label)}:',
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 16,
                color: disabledTextColor(context, enabled),
              ),
            ),
          ),
          TextField(
            controller: controller,
            enabled: enabled,
            obscureText: secure,
            autocorrect: false,
            decoration: InputDecoration(
              errorText: errorText.isNotEmpty ? errorText : null,
            ),
            style: TextStyle(
              color: disabledTextColor(context, enabled),
            ),
          ).workaroundFreezeLinuxMint(),
        ],
      ),
    ],
  ).marginOnly(bottom: 8);
}

class _CountDownButton extends StatefulWidget {
  _CountDownButton({
    Key? key,
    required this.text,
    required this.second,
    required this.onPressed,
  }) : super(key: key);
  final String text;
  final VoidCallback? onPressed;
  final int second;

  @override
  State<_CountDownButton> createState() => _CountDownButtonState();
}

class _CountDownButtonState extends State<_CountDownButton> {
  bool _isButtonDisabled = false;

  late int _countdownSeconds = widget.second;

  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _startCountdownTimer() {
    _timer = Timer.periodic(Duration(seconds: 1), (timer) {
      if (_countdownSeconds <= 0) {
        setState(() {
          _isButtonDisabled = false;
        });
        timer.cancel();
      } else {
        setState(() {
          _countdownSeconds--;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return ElevatedButton(
      onPressed: _isButtonDisabled
          ? null
          : () {
              widget.onPressed?.call();
              setState(() {
                _isButtonDisabled = true;
                _countdownSeconds = widget.second;
              });
              _startCountdownTimer();
            },
      child: Text(
        _isButtonDisabled ? '$_countdownSeconds s' : translate(widget.text),
      ),
    );
  }
}

// Tappable row that pushes the shortcut configuration page.
class _ShortcutsConfigureRow extends StatelessWidget {
  // ignore: unused_element
  const _ShortcutsConfigureRow({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: () {
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => const DesktopKeyboardShortcutsPage(),
        ));
      },
      child: Row(
        children: [
          Expanded(
            child: Text(translate('Configure shortcuts...')),
          ),
          Icon(Icons.arrow_forward_ios,
                  size: 16, color: disabledTextColor(context, true))
              .marginOnly(right: 4),
        ],
      ).marginOnly(
        left: _kCheckBoxLeftMargin,
        top: 6,
        bottom: 6,
      ),
    );
  }
}

//#endregion

//#region dialogs

void changeSocks5Proxy() async {
  var socks = await bind.mainGetSocks();

  String proxy = '';
  String proxyMsg = '';
  String username = '';
  String password = '';
  if (socks.length == 3) {
    proxy = socks[0];
    username = socks[1];
    password = socks[2];
  }
  var proxyController = TextEditingController(text: proxy);
  var userController = TextEditingController(text: username);
  var pwdController = TextEditingController(text: password);
  RxBool obscure = true.obs;

  // proxy settings
  // The following option is a not real key, it is just used for custom client advanced settings.
  const String optionProxyUrl = "proxy-url";
  final isOptFixed = isOptionFixed(optionProxyUrl);

  var isInProgress = false;
  gFFI.dialogManager.show((setState, close, context) {
    submit() async {
      setState(() {
        proxyMsg = '';
        isInProgress = true;
      });
      cancel() {
        setState(() {
          isInProgress = false;
        });
      }

      proxy = proxyController.text.trim();
      username = userController.text.trim();
      password = pwdController.text.trim();

      if (proxy.isNotEmpty) {
        String domainPort = proxy;
        if (domainPort.contains('://')) {
          domainPort = domainPort.split('://')[1];
        }
        proxyMsg = translate(await bind.mainTestIfValidServer(
            server: domainPort, testWithProxy: false));
        if (proxyMsg.isEmpty) {
          // ignore
        } else {
          cancel();
          return;
        }
      }
      await bind.mainSetSocks(
          proxy: proxy, username: username, password: password);
      close();
    }

    return CustomAlertDialog(
      title: Text(translate('Socks5/Http(s) Proxy')),
      content: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 500),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (!isMobile)
                  ConstrainedBox(
                    constraints: const BoxConstraints(minWidth: 140),
                    child: Align(
                        alignment: Alignment.centerRight,
                        child: Row(
                          children: [
                            Text(
                              translate('Server'),
                            ).marginOnly(right: 4),
                            Tooltip(
                              waitDuration: Duration(milliseconds: 0),
                              message: translate("default_proxy_tip"),
                              child: Icon(
                                Icons.help_outline_outlined,
                                size: 16,
                                color: Theme.of(context)
                                    .textTheme
                                    .titleLarge
                                    ?.color
                                    ?.withOpacity(0.5),
                              ),
                            ),
                          ],
                        )).marginOnly(right: 10),
                  ),
                Expanded(
                  child: TextField(
                    decoration: InputDecoration(
                      errorText: proxyMsg.isNotEmpty ? proxyMsg : null,
                      labelText: isMobile ? translate('Server') : null,
                      helperText:
                          isMobile ? translate("default_proxy_tip") : null,
                      helperMaxLines: isMobile ? 3 : null,
                    ),
                    controller: proxyController,
                    autofocus: true,
                    enabled: !isOptFixed,
                  ).workaroundFreezeLinuxMint(),
                ),
              ],
            ).marginOnly(bottom: 8),
            Row(
              children: [
                if (!isMobile)
                  ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 140),
                      child: Text(
                        '${translate("Username")}:',
                        textAlign: TextAlign.right,
                      ).marginOnly(right: 10)),
                Expanded(
                  child: TextField(
                    controller: userController,
                    decoration: InputDecoration(
                      labelText: isMobile ? translate('Username') : null,
                    ),
                    enabled: !isOptFixed,
                  ).workaroundFreezeLinuxMint(),
                ),
              ],
            ).marginOnly(bottom: 8),
            Row(
              children: [
                if (!isMobile)
                  ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 140),
                      child: Text(
                        '${translate("Password")}:',
                        textAlign: TextAlign.right,
                      ).marginOnly(right: 10)),
                Expanded(
                  child: Obx(() => TextField(
                        obscureText: obscure.value,
                        decoration: InputDecoration(
                            labelText: isMobile ? translate('Password') : null,
                            suffixIcon: IconButton(
                                onPressed: () => obscure.value = !obscure.value,
                                icon: Icon(obscure.value
                                    ? Icons.visibility_off
                                    : Icons.visibility))),
                        controller: pwdController,
                        enabled: !isOptFixed,
                        maxLength: bind.mainMaxEncryptLen(),
                      ).workaroundFreezeLinuxMint()),
                ),
              ],
            ),
            // NOT use Offstage to wrap LinearProgressIndicator
            if (isInProgress)
              const LinearProgressIndicator().marginOnly(top: 8),
          ],
        ),
      ),
      actions: [
        dialogButton('Cancel', onPressed: close, isOutline: true),
        if (!isOptFixed) dialogButton('OK', onPressed: submit),
      ],
      onSubmit: submit,
      onCancel: close,
    );
  });
}

//#endregion

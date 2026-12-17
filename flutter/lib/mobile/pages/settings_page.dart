import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/kapi_app_updater.dart';
import 'package:flutter_hbb/common/widgets/kapi_update_widgets.dart';
import 'package:flutter_hbb/common/widgets/setting_widgets.dart';
import 'package:flutter_hbb/desktop/pages/desktop_setting_page.dart';
import 'package:flutter_hbb/mobile/gestures/mac_bottom_dock.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:settings_ui/settings_ui.dart';

import '../../common.dart';
import '../../common/widgets/dialog.dart';
import '../../common/widgets/login.dart';
import '../../consts.dart';
import '../../models/kapi_account_trust.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../../models/shortcut_model.dart';
import '../widgets/dialog.dart';
import 'home_page.dart';
import 'mobile_keyboard_shortcuts_page.dart';
import 'scan_page.dart';

class SettingsPage extends StatefulWidget implements PageShape {
  @override
  final title = translate("Settings");

  @override
  final icon = Icon(Icons.settings);

  @override
  final appBarActions = const <Widget>[];

  @override
  State<SettingsPage> createState() => _SettingsState();
}

enum KeepScreenOn {
  never,
  duringControlled,
  serviceOn,
}

KeepScreenOn optionToKeepScreenOn(String value) {
  switch (value) {
    case 'never':
      return KeepScreenOn.never;
    case 'service-on':
      return KeepScreenOn.serviceOn;
    default:
      return KeepScreenOn.duringControlled;
  }
}

bool _mobileSettingsUseZh(BuildContext context) {
  final locale = Localizations.maybeLocaleOf(context);
  if (locale != null && locale.languageCode.toLowerCase().startsWith('zh')) {
    return true;
  }
  try {
    return translate('Login') == '登录' || translate('Settings') == '设置';
  } catch (_) {
    return false;
  }
}

/// Unified mobile Settings presentation platform so Android and iOS share the
/// exact same inset-grouped card layout, switches, chevrons, and spacing.
const DevicePlatform kMobileSettingsPlatform = DevicePlatform.iOS;

/// Builds a mobile navigation tile with a Material chevron instead of
/// `settings_ui`'s default `CupertinoIcons.chevron_forward`.
///
/// The app bundles `MaterialIcons` (not `cupertino_icons`), so letting
/// `IOSSettingsTile` render `CupertinoIcons.chevron_forward` produces boxed `?`
/// replacement glyphs on the right edge of every navigation row.
SettingsTile _mobileNavigationTile({
  Key? key,
  required Widget title,
  Widget? leading,
  Widget? value,
  bool enabled = true,
  Function(BuildContext context)? onPressed,
}) {
  return SettingsTile.navigation(
    key: key,
    title: title,
    leading: leading,
    enabled: enabled,
    onPressed: onPressed,
    trailing: Builder(
      builder: (context) {
        final theme = SettingsTheme.of(context);
        final trailingColor = enabled
            ? theme.themeData.trailingTextColor
            : theme.themeData.inactiveTitleColor;
        final chevronColor = enabled
            ? theme.themeData.leadingIconsColor
            : theme.themeData.inactiveTitleColor;
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (value != null)
              DefaultTextStyle(
                style: TextStyle(
                  color: trailingColor,
                  fontSize: 16,
                ),
                child: value,
              ),
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 6, end: 2),
              child: Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: chevronColor,
              ),
            ),
          ],
        );
      },
    ),
  );
}

/// Builds a mobile switch tile that toggles whether the user taps the switch
/// itself or anywhere on the row label (matching both Android and iOS ergonomics).
SettingsTile _mobileSwitchTile({
  Key? key,
  required Widget title,
  Widget? leading,
  required bool initialValue,
  required ValueChanged<bool>? onToggle,
}) {
  return SettingsTile.switchTile(
    key: key,
    title: title,
    leading: leading,
    initialValue: initialValue,
    onToggle: onToggle,
    onPressed: onToggle == null ? null : (_) => onToggle(!initialValue),
  );
}

/// Builds the consumer-grade top-level mobile Settings sections below Account:
/// 1. General (`常用`: Touch & Trackpad, Keep screen awake, Language, Theme)
/// 2. Advanced (`高级`: single entry opening [MobileAdvancedSettingsPage])
/// 3. About (`关于`: KapiDesk version info, Check for Updates, Download Page)
List<AbstractSettingsSection> buildMobileEssentialSettingsSections({
  required BuildContext context,
  required bool isZh,
  required String gestureSummary,
  required bool showKeepAwake,
  required bool preventSleepWhileConnected,
  required VoidCallback onTapTouchGesture,
  required ValueChanged<bool> onToggleKeepAwake,
  required VoidCallback onTapLanguage,
  required VoidCallback onTapTheme,
  required VoidCallback onTapAdvanced,
  required String appVersion,
  VoidCallback? onTapVersion,
  bool checkingUpdate = false,
  VoidCallback? onCheckUpdate,
  VoidCallback? onOpenDownloadPage,
}) {
  final theme = Theme.of(context);
  final isLight = theme.brightness == Brightness.light;
  final mutedColor = theme.colorScheme.onSurface.withOpacity(0.55);
  final trimmedVersion = appVersion.trim();
  return [
    SettingsSection(
      title: Text(isZh ? '常用' : 'General'),
      tiles: [
        _mobileNavigationTile(
          key: const Key('mobile_settings_touch_gesture_tile'),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(isZh ? '触控手势' : 'Touch & Trackpad'),
              const SizedBox(height: 2),
              Text(
                gestureSummary,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  color: mutedColor,
                ),
              ),
            ],
          ),
          leading: const Icon(Icons.touch_app_outlined),
          onPressed: (_) => onTapTouchGesture(),
        ),
        if (showKeepAwake)
          _mobileSwitchTile(
            key: const Key('mobile_settings_keep_awake_tile'),
            title: Text(isZh ? '保持屏幕常亮' : 'Keep screen on'),
            leading: const Icon(Icons.brightness_high_outlined),
            initialValue: preventSleepWhileConnected,
            onToggle: onToggleKeepAwake,
          ),
        _mobileNavigationTile(
          key: const Key('mobile_settings_language_tile'),
          title: Text(isZh ? '语言' : 'Language'),
          leading: const Icon(Icons.translate),
          onPressed: (_) => onTapLanguage(),
        ),
        _mobileNavigationTile(
          key: const Key('mobile_settings_theme_tile'),
          title: Text(isZh ? '主题外观' : 'Appearance'),
          value: Text(isLight
              ? (isZh ? '浅色' : 'Light')
              : (isZh ? '深色' : 'Dark')),
          leading: Icon(isLight ? Icons.dark_mode : Icons.light_mode),
          onPressed: (_) => onTapTheme(),
        ),
      ],
    ),
    SettingsSection(
      title: Text(isZh ? '高级' : 'Advanced'),
      tiles: [
        _mobileNavigationTile(
          key: const Key('mobile_settings_advanced_tile'),
          title: Text(isZh ? '高级设置' : 'Advanced Settings'),
          leading: const Icon(Icons.tune_rounded),
          onPressed: (_) => onTapAdvanced(),
        ),
      ],
    ),
    SettingsSection(
      title: Text(isZh ? '关于' : 'About'),
      tiles: [
        SettingsTile(
          key: const Key('mobile_settings_about_version_tile'),
          title: Text(isZh ? 'KapiDesk 版本' : 'KapiDesk Version'),
          value: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 160),
            child: Text(
              trimmedVersion.isEmpty ? '—' : 'v$trimmedVersion',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.end,
              style: TextStyle(fontSize: 15, color: mutedColor),
            ),
          ),
          leading: const Icon(Icons.info_outline),
          onPressed: onTapVersion == null ? null : (_) => onTapVersion(),
        ),
        if (onCheckUpdate != null)
          _mobileNavigationTile(
            key: const Key('mobile_settings_check_update_tile'),
            title: Text(checkingUpdate
                ? (isZh ? '正在检查更新…' : 'Checking…')
                : (isZh ? '检查更新' : 'Check for Updates')),
            leading: const Icon(Icons.system_update_alt_rounded),
            enabled: !checkingUpdate,
            onPressed: checkingUpdate ? null : (_) => onCheckUpdate(),
          ),
        if (onOpenDownloadPage != null)
          _mobileNavigationTile(
            key: const Key('mobile_settings_download_page_tile'),
            title: Text(isZh ? '打开下载页' : 'Download Page'),
            leading: const Icon(Icons.open_in_new_rounded),
            onPressed: (_) => onOpenDownloadPage(),
          ),
      ],
    ),
  ];
}

class _SettingsState extends State<SettingsPage> {
  var _preventSleepWhileConnected = true;
  var _checkingUpdate = false;
  var _resolvedAppVersion = '';

  _SettingsState() {
    _preventSleepWhileConnected =
        mainGetLocalBoolOptionSync(kOptionKeepAwakeDuringOutgoingSessions);
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadResolvedVersion());
  }

  Future<void> _loadResolvedVersion() async {
    try {
      final kapiVer = (await resolveCurrentKapiVersion()).trim();
      if (mounted && kapiVer.isNotEmpty && kapiVer != _resolvedAppVersion) {
        setState(() => _resolvedAppVersion = kapiVer);
      }
    } catch (_) {}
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
    Provider.of<FfiModel>(context);
    final incomingOnly = bind.isIncomingOnly();
    final isZh = _mobileSettingsUseZh(context);
    final customClientSection = CustomSettingsSection(
        child: Column(
      children: [
        Align(
          alignment: Alignment.center,
          child: loadLogo(),
        )
      ],
    ));
    final settings = SettingsList(
      platform: kMobileSettingsPlatform,
      sections: [
        customClientSection,
        if (!bind.isDisableAccount())
          SettingsSection(
            title: Text(translate('Account')),
            tiles: [
              _mobileNavigationTile(
                title: Obx(() => Text(gFFI.userModel.userName.value.isEmpty
                    ? (translate('Login') == '登录'
                        ? '公司 SSO 登录'
                        : 'Company SSO Login')
                    : '${translate('Logout')} (${gFFI.userModel.accountLabelWithHandle})')),
                leading: Obx(() {
                  final avatar = bind.mainResolveAvatarUrl(
                      avatar: gFFI.userModel.avatar.value);
                  return buildAvatarWidget(
                        avatar: avatar,
                        size: 28,
                        borderRadius: null,
                        fallback: Icon(Icons.person),
                      ) ??
                      Icon(Icons.person);
                }),
                onPressed: (context) {
                  if (gFFI.userModel.userName.value.isEmpty) {
                    loginDialog();
                  } else {
                    logOutConfirmDialog();
                  }
                },
              ),
            ],
          ),
        ...buildMobileEssentialSettingsSections(
          context: context,
          isZh: isZh,
          gestureSummary: MacGestureConfigStore.instance.config.modeSummaryLabel,
          showKeepAwake: !incomingOnly,
          preventSleepWhileConnected: _preventSleepWhileConnected,
          onTapTouchGesture: () async {
            await showTouchGestureModeSheet(context);
            if (mounted) {
              setState(() {});
            }
          },
          onToggleKeepAwake: (v) async {
            await mainSetLocalBoolOption(
                kOptionKeepAwakeDuringOutgoingSessions, v);
            if (!mounted) return;
            setState(() {
              _preventSleepWhileConnected = v;
            });
          },
          onTapLanguage: () {
            showLanguageSettings(gFFI.dialogManager);
          },
          onTapTheme: () {
            showThemeSettings(gFFI.dialogManager);
          },
          onTapAdvanced: () {
            Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => const MobileAdvancedSettingsPage(),
              ),
            );
          },
          appVersion:
              _resolvedAppVersion.isNotEmpty ? _resolvedAppVersion : version,
          onTapVersion: () => unawaited(_onCheckForUpdates(isZh)),
          checkingUpdate: _checkingUpdate,
          onCheckUpdate: () => unawaited(_onCheckForUpdates(isZh)),
          onOpenDownloadPage: () {
            unawaited(
                KapiAppUpdateController.instance.openFallbackDownloadPage());
          },
        ),
      ],
    );
    return settings;
  }
}

/// Pure presentation widget for the mobile Advanced Settings sub-page.
/// Preserves server/network/proxy/hole-punching/codec/display debugging toggles
/// without cluttering the top-level Settings screen.
class MobileAdvancedSettingsContent extends StatelessWidget {
  final bool? forceZh;
  final bool showServer;
  final bool showProxy;
  final bool showWebSocket;
  final bool allowWebSocket;
  final bool showInsecureTls;
  final bool allowInsecureTlsFallback;
  final bool showDisableUdp;
  final bool disableUdp;
  final bool showP2p;
  final bool enableTcpPunch;
  final bool enableUdpPunch;
  final bool enableIpv6Punch;
  final bool enableWebrtc;
  final bool showDisplaySettings;
  final bool showKeyboardShortcuts;
  final bool keyboardShortcutsEnabled;
  final bool showHardwareCodec;
  final bool enableHardwareCodec;
  final bool showAndroidHostNetworkOptions;
  final bool enableAbr;
  final bool denyLanDiscovery;
  final bool enableDirectIpAccess;
  final String localIp;
  final String directAccessPort;
  final bool allowSameAccountConnect;
  final bool allowSharedAccountConnect;
  final VoidCallback? onTapServer;
  final VoidCallback? onTapProxy;
  final ValueChanged<bool>? onToggleWebSocket;
  final ValueChanged<bool>? onToggleInsecureTls;
  final ValueChanged<bool>? onToggleDisableUdp;
  final ValueChanged<bool>? onToggleTcpPunch;
  final ValueChanged<bool>? onToggleUdpPunch;
  final ValueChanged<bool>? onToggleIpv6Punch;
  final ValueChanged<bool>? onToggleWebrtc;
  final VoidCallback? onTapDisplaySettings;
  final VoidCallback? onTapKeyboardShortcuts;
  final ValueChanged<bool>? onToggleHardwareCodec;
  final ValueChanged<bool>? onToggleAbr;
  final ValueChanged<bool>? onToggleDenyLanDiscovery;
  final ValueChanged<bool>? onToggleDirectIpAccess;
  final VoidCallback? onEditDirectAccessPort;
  final ValueChanged<bool>? onToggleSameAccountConnect;
  final ValueChanged<bool>? onToggleSharedAccountConnect;

  const MobileAdvancedSettingsContent({
    super.key,
    this.forceZh,
    this.showServer = false,
    this.showProxy = false,
    this.showWebSocket = false,
    this.allowWebSocket = false,
    this.showInsecureTls = false,
    this.allowInsecureTlsFallback = false,
    this.showDisableUdp = false,
    this.disableUdp = false,
    this.showP2p = false,
    this.enableTcpPunch = false,
    this.enableUdpPunch = false,
    this.enableIpv6Punch = false,
    this.enableWebrtc = false,
    this.showDisplaySettings = true,
    this.showKeyboardShortcuts = true,
    this.keyboardShortcutsEnabled = false,
    this.showHardwareCodec = false,
    this.enableHardwareCodec = false,
    this.showAndroidHostNetworkOptions = false,
    this.enableAbr = false,
    this.denyLanDiscovery = false,
    this.enableDirectIpAccess = false,
    this.localIp = '',
    this.directAccessPort = '',
    this.allowSameAccountConnect = true,
    this.allowSharedAccountConnect = true,
    this.onTapServer,
    this.onTapProxy,
    this.onToggleWebSocket,
    this.onToggleInsecureTls,
    this.onToggleDisableUdp,
    this.onToggleTcpPunch,
    this.onToggleUdpPunch,
    this.onToggleIpv6Punch,
    this.onToggleWebrtc,
    this.onTapDisplaySettings,
    this.onTapKeyboardShortcuts,
    this.onToggleHardwareCodec,
    this.onToggleAbr,
    this.onToggleDenyLanDiscovery,
    this.onToggleDirectIpAccess,
    this.onEditDirectAccessPort,
    this.onToggleSameAccountConnect,
    this.onToggleSharedAccountConnect,
  });

  @override
  Widget build(BuildContext context) {
    final isZh = forceZh ?? _mobileSettingsUseZh(context);

    final networkTiles = <AbstractSettingsTile>[
      if (showServer)
        SettingsTile(
          key: const Key('mobile_adv_server_tile'),
          title: Text(isZh ? 'ID / 中继服务器' : 'ID/Relay Server'),
          leading: const Icon(Icons.cloud_outlined),
          onPressed: onTapServer == null ? null : (_) => onTapServer!(),
        ),
      if (showProxy)
        SettingsTile(
          key: const Key('mobile_adv_proxy_tile'),
          title: Text(isZh ? 'Socks5 / HTTP(S) 代理' : 'Socks5/Http(s) Proxy'),
          leading: const Icon(Icons.network_ping),
          onPressed: onTapProxy == null ? null : (_) => onTapProxy!(),
        ),
      if (showWebSocket)
        _mobileSwitchTile(
          key: const Key('mobile_adv_websocket_tile'),
          title: Text(isZh ? '使用 WebSocket' : 'Use WebSocket'),
          initialValue: allowWebSocket,
          onToggle: onToggleWebSocket,
        ),
      if (showInsecureTls)
        _mobileSwitchTile(
          key: const Key('mobile_adv_insecure_tls_tile'),
          title: Text(
              isZh ? '允许不安全的 TLS 回退' : 'Allow insecure TLS fallback'),
          initialValue: allowInsecureTlsFallback,
          onToggle: onToggleInsecureTls,
        ),
      if (showDisableUdp)
        _mobileSwitchTile(
          key: const Key('mobile_adv_disable_udp_tile'),
          title: Text(isZh ? '禁用 UDP' : 'Disable UDP'),
          initialValue: disableUdp,
          onToggle: onToggleDisableUdp,
        ),
    ];

    final p2pTiles = <AbstractSettingsTile>[
      if (showP2p) ...[
        _mobileSwitchTile(
          key: const Key('mobile_adv_tcp_punch_tile'),
          title: Text(isZh ? '启用 TCP 打洞' : 'Enable TCP hole punching'),
          initialValue: enableTcpPunch,
          onToggle: onToggleTcpPunch,
        ),
        _mobileSwitchTile(
          key: const Key('mobile_adv_udp_punch_tile'),
          title: Text(isZh ? '启用 UDP 打洞' : 'Enable UDP hole punching'),
          initialValue: enableUdpPunch,
          onToggle: onToggleUdpPunch,
        ),
        _mobileSwitchTile(
          key: const Key('mobile_adv_ipv6_punch_tile'),
          title:
              Text(isZh ? '启用 IPv6 P2P 连接' : 'Enable IPv6 P2P connection'),
          initialValue: enableIpv6Punch,
          onToggle: onToggleIpv6Punch,
        ),
        _mobileSwitchTile(
          key: const Key('mobile_adv_webrtc_tile'),
          title: Text(
              isZh ? '启用 WebRTC P2P 连接' : 'Enable WebRTC P2P connection'),
          initialValue: enableWebrtc,
          onToggle: onToggleWebrtc,
        ),
      ],
    ];

    final codecAndDisplayTiles = <AbstractSettingsTile>[
      if (showDisplaySettings)
        _mobileNavigationTile(
          key: const Key('mobile_adv_display_tile'),
          title: Text(isZh ? '显示设置' : 'Display Settings'),
          leading: const Icon(Icons.desktop_windows_outlined),
          onPressed:
              onTapDisplaySettings == null ? null : (_) => onTapDisplaySettings!(),
        ),
      if (showKeyboardShortcuts)
        _mobileNavigationTile(
          key: const Key('mobile_adv_shortcuts_tile'),
          leading: const Icon(Icons.keyboard_outlined),
          title: Text(isZh ? '键盘快捷键' : 'Keyboard shortcuts'),
          value: Text(keyboardShortcutsEnabled
              ? (isZh ? '已开启' : 'On')
              : (isZh ? '已关闭' : 'Off')),
          onPressed: onTapKeyboardShortcuts == null
              ? null
              : (_) => onTapKeyboardShortcuts!(),
        ),
      if (showHardwareCodec)
        _mobileSwitchTile(
          key: const Key('mobile_adv_hwcodec_tile'),
          title: Text(isZh ? '启用硬件编解码' : 'Enable hardware codec'),
          initialValue: enableHardwareCodec,
          onToggle: onToggleHardwareCodec,
        ),
      if (showAndroidHostNetworkOptions) ...[
        _mobileSwitchTile(
          key: const Key('mobile_adv_abr_tile'),
          title: Text(isZh ? '自适应码率' : 'Adaptive bitrate'),
          initialValue: enableAbr,
          onToggle: onToggleAbr,
        ),
        _mobileSwitchTile(
          key: const Key('mobile_adv_deny_lan_tile'),
          title: Text(isZh ? '禁止局域网发现' : 'Deny LAN discovery'),
          initialValue: denyLanDiscovery,
          onToggle: onToggleDenyLanDiscovery,
        ),
        _mobileSwitchTile(
          key: const Key('mobile_adv_direct_ip_tile'),
          title: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(isZh ? '直接 IP 访问' : 'Direct IP Access'),
                    Offstage(
                      offstage: !enableDirectIpAccess,
                      child: Text(
                        '$localIp${directAccessPort.isEmpty ? '' : ':$directAccessPort'}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
              ),
              Offstage(
                offstage: !enableDirectIpAccess,
                child: IconButton(
                  padding: EdgeInsets.zero,
                  icon: const Icon(Icons.edit, size: 20),
                  onPressed: onEditDirectAccessPort,
                ),
              ),
            ],
          ),
          initialValue: enableDirectIpAccess,
          onToggle: onToggleDirectIpAccess,
        ),
        _mobileSwitchTile(
          key: const Key('mobile_adv_same_account_connect_tile'),
          title: Text(isZh
              ? '允许同账号设备免密连接'
              : 'Allow same-account passwordless access'),
          initialValue: allowSameAccountConnect,
          onToggle: onToggleSameAccountConnect,
        ),
        _mobileSwitchTile(
          key: const Key('mobile_adv_shared_account_connect_tile'),
          title: Text(isZh
              ? '允许共享给同事的设备免密连接'
              : 'Allow shared colleagues passwordless access'),
          initialValue: allowSharedAccountConnect,
          onToggle: onToggleSharedAccountConnect,
        ),
      ],
    ];

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          onPressed: () => Navigator.pop(context),
          icon: const Icon(Icons.arrow_back_ios),
        ),
        title: Text(isZh ? '高级设置' : 'Advanced Settings'),
        centerTitle: true,
      ),
      body: SettingsList(
        platform: kMobileSettingsPlatform,
        sections: [
          if (networkTiles.isNotEmpty)
            SettingsSection(
              title: Text(isZh ? '服务器与网络' : 'Server & Network'),
              tiles: networkTiles,
            ),
          if (p2pTiles.isNotEmpty)
            SettingsSection(
              title: Text(isZh ? '直连与穿透' : 'P2P & Hole Punching'),
              tiles: p2pTiles,
            ),
          if (codecAndDisplayTiles.isNotEmpty)
            SettingsSection(
              title: Text(isZh ? '显示与编解码' : 'Display & Codec'),
              tiles: codecAndDisplayTiles,
            ),
        ],
      ),
    );
  }
}

class MobileAdvancedSettingsPage extends StatefulWidget {
  const MobileAdvancedSettingsPage({super.key});

  @override
  State<MobileAdvancedSettingsPage> createState() =>
      _MobileAdvancedSettingsPageState();
}

class _MobileAdvancedSettingsPageState
    extends State<MobileAdvancedSettingsPage> {
  var _enableAbr = false;
  var _denyLANDiscovery = false;
  var _enableDirectIPAccess = false;
  var _enableHardwareCodec = false;
  var _allowWebSocket = false;
  var _localIP = '';
  var _directAccessPort = '';
  var _enableTcpPunch = false;
  var _enableUdpPunch = false;
  var _allowInsecureTlsFallback = false;
  var _disableUdp = false;
  var _enableIpv6Punch = false;
  var _enableWebrtc = false;
  var _isUsingPublicServer = false;
  var _allowSameAccountConnect = true;
  var _allowSharedAccountConnect = true;

  @override
  void initState() {
    super.initState();
    _enableAbr = option2bool(
        kOptionEnableAbr, bind.mainGetOptionSync(key: kOptionEnableAbr));
    _denyLANDiscovery = !option2bool(kOptionEnableLanDiscovery,
        bind.mainGetOptionSync(key: kOptionEnableLanDiscovery));
    _enableDirectIPAccess = option2bool(
        kOptionDirectServer, bind.mainGetOptionSync(key: kOptionDirectServer));
    _enableHardwareCodec = option2bool(kOptionEnableHwcodec,
        bind.mainGetOptionSync(key: kOptionEnableHwcodec));
    _allowWebSocket = mainGetBoolOptionSync(kOptionAllowWebSocket);
    _allowInsecureTlsFallback =
        mainGetBoolOptionSync(kOptionAllowInsecureTLSFallback);
    _disableUdp = bind.mainGetOptionSync(key: kOptionDisableUdp) == 'Y';
    _localIP = bind.mainGetOptionSync(key: 'local-ip-addr');
    _directAccessPort = bind.mainGetOptionSync(key: kOptionDirectAccessPort);
    _enableTcpPunch = mainGetLocalBoolOptionSync(kOptionEnableTcpPunch);
    _enableUdpPunch = mainGetLocalBoolOptionSync(kOptionEnableUdpPunch);
    _enableIpv6Punch = mainGetLocalBoolOptionSync(kOptionEnableIpv6Punch);
    _enableWebrtc = mainGetLocalBoolOptionSync(kOptionEnableWebrtc);
    _allowSameAccountConnect = isKapiSameAccountConnectEnabled();
    _allowSharedAccountConnect = isKapiSharedAccountConnectEnabled();

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final isUsingPublicServer = await bind.mainIsUsingPublicServer();
      if (mounted && _isUsingPublicServer != isUsingPublicServer) {
        setState(() {
          _isUsingPublicServer = isUsingPublicServer;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final incomingOnly = bind.isIncomingOnly();
    final disabledSettings = bind.isDisableSettings();

    // KapiDesk manages rendezvous/relay, TLS, UDP, and P2P hole-punching
    // automatically via SSO bootstrap; only controller-relevant display,
    // keyboard shortcut, and hardware decoder options are exposed on mobile.
    return MobileAdvancedSettingsContent(
      showServer: false,
      showProxy: false,
      showWebSocket: false,
      allowWebSocket: _allowWebSocket,
      showInsecureTls: false,
      allowInsecureTlsFallback: _allowInsecureTlsFallback,
      showDisableUdp: false,
      disableUdp: _disableUdp,
      showP2p: false,
      enableTcpPunch: _enableTcpPunch,
      enableUdpPunch: _enableUdpPunch,
      enableIpv6Punch: _enableIpv6Punch,
      enableWebrtc: _enableWebrtc,
      showDisplaySettings: !incomingOnly,
      showKeyboardShortcuts: !disabledSettings,
      keyboardShortcutsEnabled: ShortcutModel.isEnabled(),
      showHardwareCodec: isAndroid,
      enableHardwareCodec: _enableHardwareCodec,
      showAndroidHostNetworkOptions: false,
      enableAbr: _enableAbr,
      denyLanDiscovery: _denyLANDiscovery,
      enableDirectIpAccess: _enableDirectIPAccess,
      localIp: _localIP,
      directAccessPort: _directAccessPort,
      allowSameAccountConnect: _allowSameAccountConnect,
      allowSharedAccountConnect: _allowSharedAccountConnect,
      onTapServer: () {
        showServerSettings(gFFI.dialogManager, (callback) async {
          _isUsingPublicServer = await bind.mainIsUsingPublicServer();
          if (mounted) setState(callback);
        });
      },
      onTapProxy: () {
        changeSocks5Proxy();
      },
      onToggleWebSocket: isOptionFixed(kOptionAllowWebSocket)
          ? null
          : (v) async {
              await mainSetBoolOption(kOptionAllowWebSocket, v);
              final newValue = await mainGetBoolOption(kOptionAllowWebSocket);
              if (mounted) setState(() => _allowWebSocket = newValue);
            },
      onToggleInsecureTls: isOptionFixed(kOptionAllowInsecureTLSFallback)
          ? null
          : (v) async {
              await mainSetBoolOption(kOptionAllowInsecureTLSFallback, v);
              final newValue =
                  mainGetBoolOptionSync(kOptionAllowInsecureTLSFallback);
              if (mounted) setState(() => _allowInsecureTlsFallback = newValue);
            },
      onToggleDisableUdp: isOptionFixed(kOptionDisableUdp)
          ? null
          : (v) async {
              await bind.mainSetOption(
                  key: kOptionDisableUdp, value: v ? 'Y' : 'N');
              final newValue =
                  bind.mainGetOptionSync(key: kOptionDisableUdp) == 'Y';
              if (mounted) setState(() => _disableUdp = newValue);
            },
      onToggleTcpPunch: isOptionFixed(kOptionEnableTcpPunch)
          ? null
          : (v) async {
              await mainSetLocalBoolOption(kOptionEnableTcpPunch, v);
              final newValue =
                  mainGetLocalBoolOptionSync(kOptionEnableTcpPunch);
              if (mounted) setState(() => _enableTcpPunch = newValue);
            },
      onToggleUdpPunch: isOptionFixed(kOptionEnableUdpPunch)
          ? null
          : (v) async {
              await mainSetLocalBoolOption(kOptionEnableUdpPunch, v);
              final newValue =
                  mainGetLocalBoolOptionSync(kOptionEnableUdpPunch);
              if (mounted) setState(() => _enableUdpPunch = newValue);
            },
      onToggleIpv6Punch: isOptionFixed(kOptionEnableIpv6Punch)
          ? null
          : (v) async {
              await mainSetLocalBoolOption(kOptionEnableIpv6Punch, v);
              final newValue =
                  mainGetLocalBoolOptionSync(kOptionEnableIpv6Punch);
              if (mounted) setState(() => _enableIpv6Punch = newValue);
            },
      onToggleWebrtc: isOptionFixed(kOptionEnableWebrtc)
          ? null
          : (v) async {
              await mainSetLocalBoolOption(kOptionEnableWebrtc, v);
              final newValue = mainGetLocalBoolOptionSync(kOptionEnableWebrtc);
              if (mounted) setState(() => _enableWebrtc = newValue);
            },
      onTapDisplaySettings: () {
        Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const _DisplayPage()),
        );
      },
      onTapKeyboardShortcuts: () {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => const MobileKeyboardShortcutsPage(),
          ),
        ).then((_) {
          if (mounted) setState(() {});
        });
      },
      onToggleHardwareCodec: isOptionFixed(kOptionEnableHwcodec)
          ? null
          : (v) async {
              await mainSetBoolOption(kOptionEnableHwcodec, v);
              final newValue = await mainGetBoolOption(kOptionEnableHwcodec);
              if (mounted) setState(() => _enableHardwareCodec = newValue);
            },
      onToggleAbr: isOptionFixed(kOptionEnableAbr)
          ? null
          : (v) async {
              await mainSetBoolOption(kOptionEnableAbr, v);
              final newValue = await mainGetBoolOption(kOptionEnableAbr);
              if (mounted) setState(() => _enableAbr = newValue);
            },
      onToggleDenyLanDiscovery: isOptionFixed(kOptionEnableLanDiscovery)
          ? null
          : (v) async {
              await bind.mainSetOption(
                  key: kOptionEnableLanDiscovery,
                  value: bool2option(kOptionEnableLanDiscovery, !v));
              final newValue = !option2bool(kOptionEnableLanDiscovery,
                  await bind.mainGetOption(key: kOptionEnableLanDiscovery));
              if (mounted) setState(() => _denyLANDiscovery = newValue);
            },
      onToggleDirectIpAccess: isOptionFixed(kOptionDirectServer)
          ? null
          : (v) async {
              _enableDirectIPAccess = v;
              final value =
                  bool2option(kOptionDirectServer, _enableDirectIPAccess);
              await bind.mainSetOption(key: kOptionDirectServer, value: value);
              if (mounted) setState(() {});
            },
      onEditDirectAccessPort: isOptionFixed(kOptionDirectAccessPort)
          ? null
          : () async {
              final port =
                  await changeDirectAccessPort(_localIP, _directAccessPort);
              if (mounted) setState(() => _directAccessPort = port);
            },
      onToggleSameAccountConnect: isOptionFixed(kOptionAllowSameAccountConnect)
          ? null
          : (v) async {
              try {
                await setKapiSameAccountConnectEnabled(v);
              } catch (error) {
                showToast(error.toString());
              } finally {
                if (mounted) {
                  setState(() => _allowSameAccountConnect =
                      isKapiSameAccountConnectEnabled());
                }
              }
            },
      onToggleSharedAccountConnect:
          isOptionFixed(kOptionAllowSharedAccountConnect)
              ? null
              : (v) async {
                  try {
                    await setKapiSharedAccountConnectEnabled(v);
                  } catch (error) {
                    showToast(error.toString());
                  } finally {
                    if (mounted) {
                      setState(() => _allowSharedAccountConnect =
                          isKapiSharedAccountConnectEnabled());
                    }
                  }
                },
    );
  }
}

void showLanguageSettings(OverlayDialogManager dialogManager) async {
  try {
    final langs = json.decode(await bind.mainGetLangs()) as List<dynamic>;
    var lang = bind.mainGetLocalOption(key: kCommConfKeyLang);
    dialogManager.show((setState, close, context) {
      setLang(v) async {
        if (lang != v) {
          setState(() {
            lang = v;
          });
          await bind.mainSetLocalOption(key: kCommConfKeyLang, value: v);
          HomePage.homeKey.currentState?.refreshPages();
          Future.delayed(Duration(milliseconds: 200), close);
        }
      }

      final isOptFixed = isOptionFixed(kCommConfKeyLang);
      return CustomAlertDialog(
        content: Column(
          children: [
                getRadio(Text(translate('Default')), defaultOptionLang, lang,
                    isOptFixed ? null : setLang),
                Divider(color: MyTheme.border),
              ] +
              langs.map((e) {
                final key = e[0] as String;
                final name = e[1] as String;
                return getRadio(Text(translate(name)), key, lang,
                    isOptFixed ? null : setLang);
              }).toList(),
        ),
      );
    }, backDismiss: true, clickMaskDismiss: true);
  } catch (e) {
    //
  }
}

void showThemeSettings(OverlayDialogManager dialogManager) async {
  var themeMode = MyTheme.getThemeModePreference();

  dialogManager.show((setState, close, context) {
    setTheme(v) {
      if (themeMode != v) {
        setState(() {
          themeMode = v;
        });
        MyTheme.changeDarkMode(themeMode);
        Future.delayed(Duration(milliseconds: 200), close);
      }
    }

    final isOptFixed = isOptionFixed(kCommConfKeyTheme);
    return CustomAlertDialog(
      content: Column(children: [
        getRadio(Text(translate('Light')), ThemeMode.light, themeMode,
            isOptFixed ? null : setTheme),
        getRadio(Text(translate('Dark')), ThemeMode.dark, themeMode,
            isOptFixed ? null : setTheme),
        getRadio(Text(translate('Follow System')), ThemeMode.system, themeMode,
            isOptFixed ? null : setTheme)
      ]),
    );
  }, backDismiss: true, clickMaskDismiss: true);
}

void showAbout(OverlayDialogManager dialogManager) {
  dialogManager.show((setState, close, context) {
    final isZh = _mobileSettingsUseZh(context);
    return CustomAlertDialog(
      title: Text(isZh ? '关于 KapiDesk' : 'About KapiDesk'),
      content: Wrap(direction: Axis.vertical, spacing: 12, children: [
        Text('KapiDesk v$version'),
      ]),
      actions: [],
    );
  }, clickMaskDismiss: true, backDismiss: true);
}

class ScanButton extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: Icon(Icons.qr_code_scanner),
      onPressed: () {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (BuildContext context) => ScanPage(),
          ),
        );
      },
    );
  }
}

class _DisplayPage extends StatefulWidget {
  const _DisplayPage();

  @override
  State<_DisplayPage> createState() => __DisplayPageState();
}

class __DisplayPageState extends State<_DisplayPage> {
  @override
  Widget build(BuildContext context) {
    final Map codecsJson = jsonDecode(bind.mainSupportedHwdecodings());
    final h264 = codecsJson['h264'] ?? false;
    final h265 = codecsJson['h265'] ?? false;
    var codecList = [
      _RadioEntry('Auto', 'auto'),
      _RadioEntry('VP8', 'vp8'),
      _RadioEntry('VP9', 'vp9'),
      _RadioEntry('AV1', 'av1'),
      if (h264) _RadioEntry('H264', 'h264'),
      if (h265) _RadioEntry('H265', 'h265')
    ];
    RxBool showCustomImageQuality = false.obs;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
            onPressed: () => Navigator.pop(context),
            icon: Icon(Icons.arrow_back_ios)),
        title: Text(translate('Display Settings')),
        centerTitle: true,
      ),
      body: SettingsList(
        platform: kMobileSettingsPlatform,
        sections: [
        SettingsSection(
          tiles: [
            _getPopupDialogRadioEntry(
              title: 'Default View Style',
              list: [
                _RadioEntry('Scale original', kRemoteViewStyleOriginal),
                _RadioEntry('Scale adaptive', kRemoteViewStyleAdaptive),
                _RadioEntry('Scale fill', kRemoteViewStyleFill),
              ],
              getter: () =>
                  bind.mainGetUserDefaultOption(key: kOptionViewStyle),
              asyncSetter: isOptionFixed(kOptionViewStyle)
                  ? null
                  : (value) async {
                      await bind.mainSetUserDefaultOption(
                          key: kOptionViewStyle, value: value);
                    },
            ),
            _getPopupDialogRadioEntry(
              title: 'Default Image Quality',
              list: [
                _RadioEntry('Good image quality', kRemoteImageQualityBest),
                _RadioEntry('Balanced', kRemoteImageQualityBalanced),
                _RadioEntry('Optimize reaction time', kRemoteImageQualityLow),
                _RadioEntry('Custom', kRemoteImageQualityCustom),
              ],
              getter: () {
                final v =
                    bind.mainGetUserDefaultOption(key: kOptionImageQuality);
                showCustomImageQuality.value = v == kRemoteImageQualityCustom;
                return v;
              },
              asyncSetter: isOptionFixed(kOptionImageQuality)
                  ? null
                  : (value) async {
                      await bind.mainSetUserDefaultOption(
                          key: kOptionImageQuality, value: value);
                      showCustomImageQuality.value =
                          value == kRemoteImageQualityCustom;
                    },
              tail: customImageQualitySetting(),
              showTail: showCustomImageQuality,
              notCloseValue: kRemoteImageQualityCustom,
            ),
            _getPopupDialogRadioEntry(
              title: 'Default Codec',
              list: codecList,
              getter: () =>
                  bind.mainGetUserDefaultOption(key: kOptionCodecPreference),
              asyncSetter: isOptionFixed(kOptionCodecPreference)
                  ? null
                  : (value) async {
                      await bind.mainSetUserDefaultOption(
                          key: kOptionCodecPreference, value: value);
                    },
            ),
          ],
        ),
        SettingsSection(
          title: Text(translate('Other Default Options')),
          tiles:
              otherDefaultSettings().map((e) => otherRow(e.$1, e.$2)).toList(),
        ),
      ]),
    );
  }

  SettingsTile otherRow(String label, String key) {
    final value = getOtherDefaultSettingOption(key) == 'Y';
    final isOptFixed = isOtherDefaultSettingReadOnly(key);
    return _mobileSwitchTile(
      initialValue: value,
      title: Text(translate(label)),
      onToggle: isOptFixed
          ? null
          : (b) async {
              await setOtherDefaultSettingOption(
                key,
                b ? 'Y' : defaultOptionNo,
              );
              setState(() {});
            },
    );
  }
}

class _RadioEntry {
  final String label;
  final String value;
  _RadioEntry(this.label, this.value);
}

typedef _RadioEntryGetter = String Function();
typedef _RadioEntrySetter = Future<void> Function(String);

SettingsTile _getPopupDialogRadioEntry({
  required String title,
  required List<_RadioEntry> list,
  required _RadioEntryGetter getter,
  required _RadioEntrySetter? asyncSetter,
  Widget? tail,
  RxBool? showTail,
  String? notCloseValue,
}) {
  RxString groupValue = ''.obs;
  RxString valueText = ''.obs;

  init() {
    groupValue.value = getter();
    final e = list.firstWhereOrNull((e) => e.value == groupValue.value);
    if (e != null) {
      valueText.value = e.label;
    }
  }

  init();

  void showDialog() async {
    gFFI.dialogManager.show((setState, close, context) {
      final onChanged = asyncSetter == null
          ? null
          : (String? value) async {
              if (value == null) return;
              await asyncSetter(value);
              init();
              if (value != notCloseValue) {
                close();
              }
            };

      return CustomAlertDialog(
          content: Obx(
        () => Column(children: [
          ...list
              .map((e) => getRadio(Text(translate(e.label)), e.value,
                  groupValue.value, onChanged))
              .toList(),
          Offstage(
            offstage:
                !(tail != null && showTail != null && showTail.value == true),
            child: tail,
          ),
        ]),
      ));
    }, backDismiss: true, clickMaskDismiss: true);
  }

  return _mobileNavigationTile(
    title: Text(translate(title)),
    onPressed: asyncSetter == null ? null : (context) => showDialog(),
    value: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 150),
      child: Obx(() => Text(
            translate(valueText.value),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.end,
          )),
    ),
  );
}

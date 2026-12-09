import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/autocomplete.dart';
import 'package:flutter_hbb/common/widgets/peer_tab_page.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/widgets/update_progress.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:window_manager/window_manager.dart';

/// Matches upstream `ConnectionPage` peer autocomplete filtering: strips spaces
/// from numeric queries and matches case-insensitively across id, username,
/// hostname, and alias.
List<Peer> filterKapiAutocompletePeers(Iterable<Peer> peers, String rawQuery) {
  if (rawQuery.isEmpty) return const <Peer>[];
  final withoutSpaces = rawQuery.replaceAll(' ', '');
  final normalized =
      (int.tryParse(withoutSpaces) != null ? withoutSpaces : rawQuery)
          .toLowerCase();
  return peers
      .where((peer) =>
          peer.id.toLowerCase().contains(normalized) ||
          peer.username.toLowerCase().contains(normalized) ||
          peer.hostname.toLowerCase().contains(normalized) ||
          peer.alias.toLowerCase().contains(normalized))
      .toList(growable: false);
}

enum KapiConnectMode { remote, fileTransfer, terminal, tcpTunneling, camera }

@immutable
class KapiConnectRequest {
  final KapiConnectMode mode;
  final bool requestApproval;

  const KapiConnectRequest(this.mode, {this.requestApproval = false});
}

@immutable
class KapiMissingPermissionItem {
  final String label;
  final String actionLabel;
  final VoidCallback onAction;

  const KapiMissingPermissionItem({
    required this.label,
    required this.actionLabel,
    required this.onAction,
  });
}

@immutable
class KapiHomeUpdateNotice {
  final String label;
  final String actionLabel;
  final VoidCallback onAction;
  final String? changelogLabel;
  final VoidCallback? onOpenChangelog;
  final VoidCallback onDismiss;

  const KapiHomeUpdateNotice({
    required this.label,
    required this.actionLabel,
    required this.onAction,
    this.changelogLabel,
    this.onOpenChangelog,
    required this.onDismiss,
  });
}

/// Stateful wrapper that binds [KapiDesktopHomeContent] to live RustDesk models
/// (`ServerModel`, `PeerTabPage`, `stateGlobal`, `WindowListener`, and `bind.*`).
class KapiDesktopHomeView extends StatefulWidget {
  final ServerModel serverModel;
  final RxBool svcStopped;
  final String systemError;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenSafetySettings;
  final VoidCallback onRequestScreenRecording;
  final VoidCallback onRequestAccessibility;
  final VoidCallback onRequestInputMonitoring;
  final VoidCallback onInstallDaemon;
  final VoidCallback? onIncomingOnlySizeChanged;
  final GlobalKey? childKey;

  const KapiDesktopHomeView({
    Key? key,
    required this.serverModel,
    required this.svcStopped,
    required this.systemError,
    required this.onOpenSettings,
    required this.onOpenSafetySettings,
    required this.onRequestScreenRecording,
    required this.onRequestAccessibility,
    required this.onRequestInputMonitoring,
    required this.onInstallDaemon,
    this.onIncomingOnlySizeChanged,
    this.childKey,
  }) : super(key: key);

  @override
  State<KapiDesktopHomeView> createState() => _KapiDesktopHomeViewState();
}

class _KapiDesktopHomeViewState extends State<KapiDesktopHomeView>
    with WindowListener {
  final IDTextEditingController _idController = IDTextEditingController();
  final TextEditingController _idEditingController = TextEditingController();
  final FocusNode _idFocusNode = FocusNode();
  final AllPeersLoader _allPeersLoader = AllPeersLoader();
  bool _showPassword = false;
  bool _updateCardDismissed = false;
  Timer? _statusTimer;
  bool _registeredIdController = false;
  bool _registeredTextController = false;
  String _lastIncomingOnlySignature = '';
  bool _canScreenRecording = true;
  bool _isProcessTrusted = true;
  bool _canInputMonitoring = true;
  bool _daemonInstalled = true;
  bool _permissionsInitialized = false;

  @override
  void initState() {
    super.initState();
    _allPeersLoader.init(setState);
    _idFocusNode.addListener(_onIdFocusChanged);
    if (!Get.isRegistered<TextEditingController>()) {
      Get.put<TextEditingController>(_idEditingController);
      _registeredTextController = true;
    }
    if (!Get.isRegistered<IDTextEditingController>()) {
      Get.put<IDTextEditingController>(_idController);
      _registeredIdController = true;
    }
    windowManager.addListener(this);
    _refreshPermissions(forceAll: true, notify: false);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (isMacOS) {
        try {
          await windowManager
              .setTitle(resolveKapiMacBrandName(bind.mainGetAppNameSync()));
        } catch (_) {
          // Ignore if window title API is unavailable in tests or teardown.
        }
      }
      final lastRemoteId = await bind.mainGetLastRemoteId();
      if (mounted &&
          _idController.text.isEmpty &&
          lastRemoteId.isNotEmpty &&
          lastRemoteId != _idController.id) {
        setState(() {
          _idController.id = lastRemoteId;
          updateTextAndPreserveSelection(
              _idEditingController, _idController.text);
        });
      }
    });
    _statusTimer = periodic_immediate(const Duration(seconds: 1), () async {
      await _pollConnectStatus();
      _refreshPermissions(forceAll: false, notify: true);
    });
  }

  void _onIdFocusChanged() {
    if (_idFocusNode.hasFocus) {
      if (_allPeersLoader.needLoad) {
        _allPeersLoader.getAllPeers();
      }
      final textLength = _idEditingController.value.text.length;
      _idEditingController.selection =
          TextSelection(baseOffset: 0, extentOffset: textLength);
    }
  }

  @override
  void dispose() {
    _statusTimer?.cancel();
    windowManager.removeListener(this);
    _allPeersLoader.clear();
    _idFocusNode.removeListener(_onIdFocusChanged);
    _idFocusNode.dispose();
    if (_registeredIdController && Get.isRegistered<IDTextEditingController>()) {
      Get.delete<IDTextEditingController>();
    }
    if (_registeredTextController &&
        Get.isRegistered<TextEditingController>()) {
      Get.delete<TextEditingController>();
    }
    _idController.dispose();
    _idEditingController.dispose();
    super.dispose();
  }

  @override
  void onWindowEnterFullScreen() {
    stateGlobal.resizeEdgeSize.value = 0;
  }

  @override
  void onWindowLeaveFullScreen() {
    stateGlobal.resizeEdgeSize.value = stateGlobal.isMaximized.isTrue
        ? kMaximizeEdgeSize
        : windowResizeEdgeSize;
  }

  @override
  void onWindowFocus() {
    super.onWindowFocus();
    _refreshPermissions(forceAll: true, notify: true);
  }

  @override
  void onWindowClose() {
    super.onWindowClose();
    bind.mainOnMainWindowClose();
  }

  void _refreshPermissions({required bool forceAll, required bool notify}) {
    if (!isMacOS || (notify && !mounted)) return;
    final prevScreen = _canScreenRecording;
    final prevAcc = _isProcessTrusted;
    final prevInput = _canInputMonitoring;
    final prevDaemon = _daemonInstalled;

    final needInit = !_permissionsInitialized;
    if (needInit || forceAll || !_canScreenRecording) {
      _canScreenRecording = bind.mainIsCanScreenRecording(prompt: false);
    }
    if (needInit || forceAll || !_isProcessTrusted) {
      _isProcessTrusted = bind.mainIsProcessTrusted(prompt: false);
    }
    if (needInit || forceAll || !_canInputMonitoring) {
      _canInputMonitoring = bind.mainIsCanInputMonitoring(prompt: false);
    }
    if (needInit || forceAll || !_daemonInstalled) {
      _daemonInstalled = !bind.mainIsInstalled() ||
          bind.mainIsInstalledDaemon(prompt: false);
    }
    _permissionsInitialized = true;

    final changed = prevScreen != _canScreenRecording ||
        prevAcc != _isProcessTrusted ||
        prevInput != _canInputMonitoring ||
        prevDaemon != _daemonInstalled;
    if (notify && changed && mounted) {
      setState(() {});
      widget.onIncomingOnlySizeChanged?.call();
    }
  }

  Future<void> _pollConnectStatus() async {
    try {
      final status =
          jsonDecode(await bind.mainGetConnectStatus()) as Map<String, dynamic>;
      if (!mounted) return;
      final statusNum = status['status_num'] as int?;
      final prevStatus = stateGlobal.svcStatus.value;
      if (statusNum == 0) {
        stateGlobal.svcStatus.value = SvcStatus.connecting;
      } else if (statusNum == 1) {
        stateGlobal.svcStatus.value = SvcStatus.ready;
      } else {
        stateGlobal.svcStatus.value = SvcStatus.notReady;
      }
      if (prevStatus != stateGlobal.svcStatus.value) {
        widget.onIncomingOnlySizeChanged?.call();
      }
      final videoCount = status['video_conn_count'];
      if (videoCount is int) {
        stateGlobal.videoConnCount.value = videoCount;
      }
    } catch (_) {
      // Ignore transient status decode failures during startup/teardown.
    }
  }

  KapiHomeUpdateNotice? _buildUpdateNotice(String updateUrl) {
    final hideHelpCards =
        bind.mainGetBuildinOption(key: kOptionHideHelpCards) == 'Y';
    if (hideHelpCards ||
        _updateCardDismissed ||
        bind.isCustomClient() ||
        updateUrl.isEmpty ||
        !bind.mainUriPrefixSync().contains('rustdesk')) {
      return null;
    }
    final isToUpdate = (isWindows || isMacOS) && bind.mainIsInstalled();
    final newVersion = bind.mainGetNewVersion();
    final rawAppName = bind.mainGetAppNameSync();
    final brandName = resolveKapiMacBrandName(rawAppName);
    return KapiHomeUpdateNotice(
      label: kapiBrandizeText(
        '${kapiTranslate("new-version-of-{$rawAppName}-tip")} ($newVersion).',
        brandName: brandName,
      ),
      actionLabel: kapiTranslate(isToUpdate ? 'Update' : 'Download'),
      onAction: () async {
        if (isToUpdate) {
          handleUpdate(updateUrl);
        } else {
          await launchUrl(Uri.parse('https://rustdesk.com/download'));
        }
      },
      changelogLabel: isToUpdate ? kapiTranslate('Changelog') : null,
      onOpenChangelog: isToUpdate
          ? () async {
              await launchUrl(Uri.parse(
                  'https://github.com/rustdesk/rustdesk/releases/tag/$newVersion'));
            }
          : null,
      onDismiss: () {
        if (!mounted) return;
        setState(() => _updateCardDismissed = true);
        widget.onIncomingOnlySizeChanged?.call();
      },
    );
  }

  List<KapiMissingPermissionItem> _collectMissingPermissions(
      bool isOutgoingOnly, String brandName) {
    if (!isMacOS) return const [];
    if (!_permissionsInitialized) {
      _refreshPermissions(forceAll: true, notify: false);
    }
    final hideHelpCards =
        bind.mainGetBuildinOption(key: kOptionHideHelpCards) == 'Y';
    final items = <KapiMissingPermissionItem>[];
    if (!hideHelpCards && !isOutgoingOnly && !_canScreenRecording) {
      items.add(KapiMissingPermissionItem(
        label: kapiBrandizeText(
          kapiTranslate('config_screen'),
          brandName: brandName,
        ),
        actionLabel: kapiTranslate('Configure'),
        onAction: widget.onRequestScreenRecording,
      ));
    }
    if (!hideHelpCards && !isOutgoingOnly && !_isProcessTrusted) {
      items.add(KapiMissingPermissionItem(
        label: kapiBrandizeText(
          kapiTranslate('config_acc'),
          brandName: brandName,
        ),
        actionLabel: kapiTranslate('Configure'),
        onAction: widget.onRequestAccessibility,
      ));
    }
    if (!hideHelpCards && !_canInputMonitoring) {
      items.add(KapiMissingPermissionItem(
        label: kapiBrandizeText(
          kapiTranslate('config_input'),
          brandName: brandName,
        ),
        actionLabel: kapiTranslate('Configure'),
        onAction: widget.onRequestInputMonitoring,
      ));
    }
    if (!isOutgoingOnly &&
        !widget.svcStopped.value &&
        bind.mainIsInstalled() &&
        !_daemonInstalled) {
      items.add(KapiMissingPermissionItem(
        label: kapiBrandizeText(
          kapiTranslate('install_daemon_tip'),
          brandName: brandName,
        ),
        actionLabel: kapiTranslate('Install'),
        onAction: widget.onInstallDaemon,
      ));
    }
    return items;
  }

  void _revealAppInFinder(String bundlePath) {
    if (!isMacOS) return;
    unawaited(Process.start('/usr/bin/open', ['-R', bundlePath]).catchError(
      (_) => Process.start('/usr/bin/open', ['/Applications']),
    ));
  }

  void _openApplicationsGuide(String bundlePath) {
    if (!isMacOS) return;
    unawaited(Process.start('/usr/bin/open', ['/Applications'])
        .catchError((_) => Process.start('/usr/bin/true', const [])));
    unawaited(Process.start('/usr/bin/open', ['-R', bundlePath])
        .catchError((_) => Process.start('/usr/bin/true', const [])));
  }

  void _connectTo(String peerId, KapiConnectRequest request) {
    final trimmed = trimID(peerId);
    if (trimmed.isEmpty) return;
    connect(
      context,
      trimmed,
      loginMethod: request.requestApproval ? 'request-approval' : '',
      isFileTransfer: request.mode == KapiConnectMode.fileTransfer,
      isTerminal: request.mode == KapiConnectMode.terminal,
      isTcpTunneling: request.mode == KapiConnectMode.tcpTunneling,
      isViewCamera: request.mode == KapiConnectMode.camera,
    );
  }

  @override
  Widget build(BuildContext context) {
    final isIncomingOnly = bind.isIncomingOnly();
    final isOutgoingOnly = bind.isOutgoingOnly();
    final disableSettings = bind.isDisableSettings();
    final brandName = resolveKapiMacBrandName(bind.mainGetAppNameSync());
    final resolvedExe = isMacOS ? Platform.resolvedExecutable : '';
    final appBundlePath = resolveKapiAppBundlePath(resolvedExe);
    final needsInstallInApplications = isMacOS &&
        appBundlePath != null &&
        !isKapiAppInApplications(
          resolvedExe,
          homeDir: Platform.environment['HOME'],
        );

    return ChangeNotifierProvider<ServerModel>.value(
      value: widget.serverModel,
      child: Consumer<ServerModel>(
        builder: (context, serverModel, _) {
          final showOneTime = serverModel.approveMode != 'click' &&
              serverModel.verificationMethod != kUsePermanentPassword;
          final rawPasswd = serverModel.serverPasswd.text;

          return Obx(() {
            final svcStopped = widget.svcStopped.value;
            final svcStatus = stateGlobal.svcStatus.value;
            final updateNotice = _buildUpdateNotice(stateGlobal.updateUrl.value);
            final missingPermissions =
                _collectMissingPermissions(isOutgoingOnly, brandName);
            if (isIncomingOnly) {
              final permSig = missingPermissions.map((e) => e.label).join('|');
              final signature =
                  '$svcStopped|$svcStatus|${widget.systemError}|${updateNotice?.label ?? ''}|$permSig';
              if (_lastIncomingOnlySignature != signature) {
                _lastIncomingOnlySignature = signature;
                widget.onIncomingOnlySizeChanged?.call();
              }
            }
            return KapiDesktopHomeContent(
              contentKey: widget.childKey,
              brandName: brandName,
              serverId: serverModel.serverId.text,
              password: rawPasswd,
              showOneTimePassword: showOneTime,
              passwordVisible: _showPassword,
              isIncomingOnly: isIncomingOnly,
              isOutgoingOnly: isOutgoingOnly,
              disableSettings: disableSettings,
              serviceStopped: svcStopped,
              serviceStatus: svcStatus,
              systemError: widget.systemError,
              presetPasswordWarning:
                  isOutgoingOnly ? null : buildPresetPasswordWarning(),
              updateNotice: updateNotice,
              needsInstallInApplications: needsInstallInApplications,
              onOpenApplicationsGuide: appBundlePath != null
                  ? () => _openApplicationsGuide(appBundlePath)
                  : null,
              onRevealAppInFinder: appBundlePath != null
                  ? () => _revealAppInFinder(appBundlePath)
                  : null,
              missingPermissions: missingPermissions,
              peersSection: isIncomingOnly ? null : const PeerTabPage(),
              idController: _idController,
              idEditingController: _idEditingController,
              idFocusNode: _idFocusNode,
              autocompletePeers: List<Peer>.of(_allPeersLoader.peers),
              autocompleteLoading:
                  _allPeersLoader.peers.isEmpty && !_allPeersLoader.isPeersLoaded,
              onAutocompleteMatches: _allPeersLoader.queryOnlines,
              onCopyId: () {
                final idText = serverModel.serverId.text;
                if (idText.isEmpty) return;
                Clipboard.setData(ClipboardData(text: idText));
                showToast(kapiTranslate('Copied'));
              },
              onCopyPassword: () {
                if (!showOneTime) return;
                final pwd = serverModel.serverPasswd.text;
                if (pwd.isEmpty || pwd == '-') return;
                Clipboard.setData(ClipboardData(text: pwd));
                showToast(kapiTranslate('Copied'));
              },
              onTogglePasswordVisible: () {
                setState(() => _showPassword = !_showPassword);
              },
              onRefreshPassword: () {
                bind.mainUpdateTemporaryPassword();
              },
              onOpenSettings: widget.onOpenSettings,
              onOpenSafetySettings: widget.onOpenSafetySettings,
              onStartService: () => start_service(true),
              onQuitIncomingOnly: () => SystemNavigator.pop(),
              onConnect: (id, request) => _connectTo(id, request),
            );
          });
        },
      ),
    );
  }
}

/// Pure presentation layer for the macOS KapiDesk main window.
class KapiDesktopHomeContent extends StatelessWidget {
  final Key? contentKey;
  final String brandName;
  final String serverId;
  final String password;
  final bool showOneTimePassword;
  final bool passwordVisible;
  final bool isIncomingOnly;
  final bool isOutgoingOnly;
  final bool disableSettings;
  final bool serviceStopped;
  final SvcStatus serviceStatus;
  final String systemError;
  final Widget? presetPasswordWarning;
  final KapiHomeUpdateNotice? updateNotice;
  final bool needsInstallInApplications;
  final VoidCallback? onOpenApplicationsGuide;
  final VoidCallback? onRevealAppInFinder;
  final List<KapiMissingPermissionItem> missingPermissions;
  final Widget? peersSection;
  final IDTextEditingController idController;
  final TextEditingController? idEditingController;
  final FocusNode? idFocusNode;
  final List<Peer> autocompletePeers;
  final bool autocompleteLoading;
  final ValueChanged<Iterable<Peer>>? onAutocompleteMatches;
  final VoidCallback onCopyId;
  final VoidCallback onCopyPassword;
  final VoidCallback onTogglePasswordVisible;
  final VoidCallback onRefreshPassword;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenSafetySettings;
  final VoidCallback onStartService;
  final VoidCallback? onQuitIncomingOnly;
  final void Function(String peerId, KapiConnectRequest request) onConnect;

  const KapiDesktopHomeContent({
    Key? key,
    this.contentKey,
    this.brandName = 'KapiDesk',
    required this.serverId,
    required this.password,
    required this.showOneTimePassword,
    required this.passwordVisible,
    required this.isIncomingOnly,
    required this.isOutgoingOnly,
    required this.disableSettings,
    required this.serviceStopped,
    required this.serviceStatus,
    required this.systemError,
    this.presetPasswordWarning,
    this.updateNotice,
    this.needsInstallInApplications = false,
    this.onOpenApplicationsGuide,
    this.onRevealAppInFinder,
    required this.missingPermissions,
    this.peersSection,
    required this.idController,
    this.idEditingController,
    this.idFocusNode,
    this.autocompletePeers = const [],
    this.autocompleteLoading = false,
    this.onAutocompleteMatches,
    required this.onCopyId,
    required this.onCopyPassword,
    required this.onTogglePasswordVisible,
    required this.onRefreshPassword,
    required this.onOpenSettings,
    required this.onOpenSafetySettings,
    required this.onStartService,
    this.onQuitIncomingOnly,
    required this.onConnect,
  }) : super(key: key);

  Color _statusDotColor(KapiDesktopPalette p) {
    if (serviceStopped || serviceStatus == SvcStatus.connecting) {
      return p.amber;
    }
    if (serviceStatus == SvcStatus.ready) {
      return p.green;
    }
    return p.danger;
  }

  String _statusLabel() {
    if (serviceStopped) return kapiTranslate('Service is not running');
    if (serviceStatus == SvcStatus.connecting) {
      return kapiTranslate('connecting_status');
    }
    if (serviceStatus == SvcStatus.ready) return kapiTranslate('Ready');
    return kapiTranslate('not_ready_status');
  }

  String _displayPassword() {
    if (!showOneTimePassword || password.isEmpty || password == '-') {
      return password.isEmpty ? '-' : password;
    }
    return passwordVisible ? password : '••••••';
  }

  bool get _hasCopyablePassword =>
      showOneTimePassword && password.isNotEmpty && password != '-';

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    if (isIncomingOnly) {
      return ColoredBox(
        color: p.windowBg,
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 280,
            child: SingleChildScrollView(
              child: Column(
                key: contentKey,
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildHeader(p),
                  Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (presetPasswordWarning != null)
                          presetPasswordWarning!,
                        if (updateNotice != null)
                          _buildUpdateStrip(p, updateNotice!),
                        if (needsInstallInApplications)
                          _buildInstallToApplicationsStrip(p),
                        if (systemError.isNotEmpty)
                          _buildAlertStrip(
                            p: p,
                            color: p.danger,
                            bg: p.dangerSoft,
                            border: p.dangerBorder,
                            label: systemError,
                          ),
                        if (missingPermissions.isNotEmpty)
                          _buildPermissionsCard(p, missingPermissions),
                        _buildLocalHostCard(p),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            if (serviceStopped)
                              TextButton(
                                onPressed: onStartService,
                                child: Text(
                                  kapiTranslate('Start service'),
                                  style: TextStyle(
                                      fontSize: 12, color: p.accentText),
                                ),
                              ),
                            const Spacer(),
                            if (onQuitIncomingOnly != null)
                              OutlinedButton(
                                key: const Key('kapi_home_quit_btn'),
                                onPressed: onQuitIncomingOnly,
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: p.textPrimary,
                                  side: BorderSide(color: p.borderStrong),
                                ),
                                child: Text(kapiTranslate('Quit')),
                              ),
                          ],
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

    return ColoredBox(
      color: p.windowBg,
      child: Row(
        key: contentKey,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildSidebar(p),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildHeader(p),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (presetPasswordWarning != null)
                          presetPasswordWarning!,
                        if (updateNotice != null)
                          _buildUpdateStrip(p, updateNotice!),
                        if (needsInstallInApplications)
                          _buildInstallToApplicationsStrip(p),
                        if (systemError.isNotEmpty)
                          _buildAlertStrip(
                            p: p,
                            color: p.danger,
                            bg: p.dangerSoft,
                            border: p.dangerBorder,
                            label: systemError,
                          ),
                        if (missingPermissions.isNotEmpty)
                          _buildPermissionsCard(p, missingPermissions),
                        _buildTopSection(p),
                        const SizedBox(height: 14),
                        Expanded(child: _buildPeersCard(p)),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSidebar(KapiDesktopPalette p) {
    final dotColor = _statusDotColor(p);
    final badgeLetter = brandName.trim().isNotEmpty
        ? brandName.trim().characters.first.toUpperCase()
        : 'K';
    return Container(
      width: 168,
      decoration: BoxDecoration(
        color: p.sidebarBg,
        border: Border(right: BorderSide(color: p.border)),
      ),
      padding: const EdgeInsets.fromLTRB(10, 14, 10, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 2, 4, 16),
            child: Row(
              children: [
                Container(
                  width: 26,
                  height: 26,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(7),
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [Color(0xFF3B82F6), Color(0xFF1D4ED8)],
                    ),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    badgeLetter,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      fontSize: 13,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    brandName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: p.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          _SidebarNavItem(
            palette: p,
            icon: Icons.desktop_mac_outlined,
            label: kapiTranslate('Home'),
            selected: true,
            onTap: () {},
          ),
          if (!disableSettings) ...[
            const SizedBox(height: 4),
            _SidebarNavItem(
              key: const Key('kapi_home_sidebar_settings_btn'),
              palette: p,
              icon: Icons.settings_outlined,
              label: kapiTranslate('Settings'),
              selected: false,
              onTap: onOpenSettings,
            ),
          ],
          const Spacer(),
          if (!isOutgoingOnly)
            Container(
              padding: const EdgeInsets.only(top: 10),
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: p.border)),
              ),
              child: Row(
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: dotColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      _statusLabel(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: p.textSecondary),
                    ),
                  ),
                  if (serviceStopped)
                    TextButton(
                      onPressed: onStartService,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        minimumSize: const Size(0, 24),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: Text(
                        kapiTranslate('Start service'),
                        style: TextStyle(fontSize: 11, color: p.accentText),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildHeader(KapiDesktopPalette p) {
    final ready = !serviceStopped && serviceStatus == SvcStatus.ready;
    return Container(
      height: 46,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              isOutgoingOnly
                  ? kapiTranslate('Control Remote Desktop')
                  : kapiTranslate('Your Desktop'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: p.textPrimary,
              ),
            ),
          ),
          const SizedBox(width: 8),
          if (!isOutgoingOnly)
            ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: isIncomingOnly ? 140 : 240,
              ),
              child: Container(
                key: const Key('kapi_home_header_status_badge'),
                padding:
                    const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                decoration: BoxDecoration(
                  color: ready ? p.greenSoft : p.amberSoft,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: _statusDotColor(p),
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        _statusLabel(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: ready ? p.green : p.amber,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildUpdateStrip(KapiDesktopPalette p, KapiHomeUpdateNotice notice) {
    return Container(
      key: const Key('kapi_home_update_strip'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: p.accentSoft,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.accent.withOpacity(0.32)),
      ),
      child: Row(
        children: [
          Icon(Icons.system_update_alt_rounded, size: 16, color: p.accentText),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              notice.label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: p.accentText,
              ),
            ),
          ),
          if (notice.changelogLabel != null &&
              notice.onOpenChangelog != null) ...[
            const SizedBox(width: 6),
            TextButton(
              key: const Key('kapi_home_update_changelog_btn'),
              onPressed: notice.onOpenChangelog,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 26),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                notice.changelogLabel!,
                style: TextStyle(fontSize: 11.5, color: p.accentText),
              ),
            ),
          ],
          const SizedBox(width: 6),
          SizedBox(
            height: 26,
            child: ElevatedButton(
              key: const Key('kapi_home_update_action_btn'),
              onPressed: notice.onAction,
              style: ElevatedButton.styleFrom(
                backgroundColor: p.accent,
                foregroundColor: Colors.white,
                elevation: 0,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(6),
                ),
              ),
              child:
                  Text(notice.actionLabel, style: const TextStyle(fontSize: 11.5)),
            ),
          ),
          const SizedBox(width: 4),
          InkWell(
            key: const Key('kapi_home_update_dismiss_btn'),
            borderRadius: BorderRadius.circular(6),
            onTap: notice.onDismiss,
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Icon(Icons.close_rounded, size: 14, color: p.accentText),
            ),
          ),
        ],
      ),
    );
  }

  bool get _isZhUi => kapiTranslate('Configure') == '配置';

  Widget _buildInstallToApplicationsStrip(KapiDesktopPalette p) {
    final label = _isZhUi
        ? '请先将 $brandName 拖入「应用程序」文件夹，再配置系统权限'
        : 'Drag $brandName into Applications before granting permissions';
    final btnLabel = _isZhUi ? '打开应用程序' : 'Open Applications';
    return Container(
      key: const Key('kapi_home_install_apps_strip'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: p.accentSoft,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.accent.withOpacity(0.32)),
      ),
      child: Row(
        children: [
          Icon(Icons.drive_file_move_outlined, size: 16, color: p.accentText),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: p.accentText,
              ),
            ),
          ),
          if (onOpenApplicationsGuide != null) ...[
            const SizedBox(width: 8),
            SizedBox(
              height: 26,
              child: ElevatedButton(
                key: const Key('kapi_home_open_apps_btn'),
                onPressed: onOpenApplicationsGuide,
                style: ElevatedButton.styleFrom(
                  backgroundColor: p.accent,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(6),
                  ),
                ),
                child: Text(btnLabel, style: const TextStyle(fontSize: 11.5)),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPermissionsCard(
    KapiDesktopPalette p,
    List<KapiMissingPermissionItem> items,
  ) {
    final locateLabel = _isZhUi ? '在访达中定位 $brandName' : 'Reveal $brandName';
    return Container(
      key: const Key('kapi_home_permissions_card'),
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: p.amberSoft,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.amberBorder),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (onRevealAppInFinder != null) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 8, 5),
              child: Row(
                children: [
                  Icon(Icons.verified_user_outlined, size: 14, color: p.amber),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      kapiTranslate('Permissions'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: p.amber,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    key: const Key('kapi_home_reveal_app_btn'),
                    onPressed: onRevealAppInFinder,
                    style: TextButton.styleFrom(
                      foregroundColor: p.accentText,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      minimumSize: const Size(0, 22),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: const Icon(Icons.folder_open_rounded, size: 13),
                    label: Text(
                      locateLabel,
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: p.amberBorder),
          ],
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) Divider(height: 1, color: p.amberBorder),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              child: Row(
                children: [
                  Icon(Icons.warning_amber_rounded, size: 16, color: p.amber),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      items[i].label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: p.amber,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    height: 26,
                    child: ElevatedButton(
                      key: i == 0
                          ? const Key('kapi_home_alert_action_btn')
                          : Key('kapi_home_alert_action_btn_$i'),
                      onPressed: items[i].onAction,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: p.accent,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(6),
                        ),
                      ),
                      child: Text(
                        items[i].actionLabel,
                        style: const TextStyle(fontSize: 11.5),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildAlertStrip({
    required KapiDesktopPalette p,
    required Color color,
    required Color bg,
    required Color border,
    required String label,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: border),
      ),
      child: Row(
        children: [
          Icon(Icons.warning_amber_rounded, size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: color,
              ),
            ),
          ),
          if (actionLabel != null && onAction != null) ...[
            const SizedBox(width: 8),
            SizedBox(
              height: 26,
              child: ElevatedButton(
                key: const Key('kapi_home_alert_action_btn'),
                onPressed: onAction,
                style: ElevatedButton.styleFrom(
                  backgroundColor: p.accent,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(6),
                  ),
                ),
                child: Text(actionLabel, style: const TextStyle(fontSize: 11.5)),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTopSection(KapiDesktopPalette p) {
    if (isOutgoingOnly) {
      return _buildRemoteConnectCard(p);
    }
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(flex: 11, child: _buildLocalHostCard(p)),
          const SizedBox(width: 12),
          Expanded(flex: 9, child: _buildRemoteConnectCard(p)),
        ],
      ),
    );
  }

  Widget _buildLocalHostCard(KapiDesktopPalette p) {
    final displayId = serverId.isEmpty ? '-' : serverId;
    return Container(
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      padding: const EdgeInsets.fromLTRB(16, 13, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                kapiTranslate('ID'),
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
              const Spacer(),
              if (!disableSettings)
                _KapiIconButton(
                  key: const Key('kapi_home_more_btn'),
                  palette: p,
                  icon: Icons.more_vert,
                  tooltip: kapiTranslate('Settings'),
                  onPressed: onOpenSettings,
                ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: SelectableText(
                  displayId,
                  key: const Key('kapi_home_server_id'),
                  style: TextStyle(
                    fontSize: 19,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.6,
                    color: p.textPrimary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              _KapiIconButton(
                key: const Key('kapi_home_copy_id_btn'),
                palette: p,
                icon: Icons.copy_rounded,
                tooltip: kapiTranslate('Copy to clipboard'),
                onPressed: onCopyId,
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Divider(height: 1, color: p.border),
          ),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      kapiTranslate('One-time Password'),
                      style: TextStyle(fontSize: 11, color: p.textMuted),
                    ),
                    const SizedBox(height: 2),
                    GestureDetector(
                      onDoubleTap: _hasCopyablePassword ? onCopyPassword : null,
                      child: SelectableText(
                        _displayPassword(),
                        key: const Key('kapi_home_password_value'),
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.8,
                          color: p.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (_hasCopyablePassword) ...[
                _KapiIconButton(
                  key: const Key('kapi_home_copy_pwd_btn'),
                  palette: p,
                  icon: Icons.copy_rounded,
                  tooltip: kapiTranslate('Copy to clipboard'),
                  onPressed: onCopyPassword,
                ),
                const SizedBox(width: 6),
              ],
              if (showOneTimePassword) ...[
                _KapiIconButton(
                  key: const Key('kapi_home_toggle_pwd_btn'),
                  palette: p,
                  icon: passwordVisible
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                  tooltip: kapiTranslate('Password'),
                  onPressed: onTogglePasswordVisible,
                ),
                const SizedBox(width: 6),
                _KapiIconButton(
                  key: const Key('kapi_home_refresh_pwd_btn'),
                  palette: p,
                  icon: Icons.refresh_rounded,
                  tooltip: kapiTranslate('Refresh Password'),
                  onPressed: onRefreshPassword,
                ),
              ],
              if (!disableSettings) ...[
                const SizedBox(width: 6),
                _KapiIconButton(
                  key: const Key('kapi_home_edit_pwd_btn'),
                  palette: p,
                  icon: Icons.edit_outlined,
                  tooltip: kapiTranslate('Change Password'),
                  onPressed: onOpenSafetySettings,
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRemoteConnectCard(KapiDesktopPalette p) {
    return Container(
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      padding: const EdgeInsets.fromLTRB(16, 13, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            kapiTranslate('Control Remote Desktop'),
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: p.textPrimary,
            ),
          ),
          const SizedBox(height: 14),
          _KapiRemoteIdAutocompleteField(
            palette: p,
            idController: idController,
            textEditingController: idEditingController,
            focusNode: idFocusNode,
            peers: autocompletePeers,
            loading: autocompleteLoading,
            onMatches: onAutocompleteMatches,
            onSubmitted: () {
              final id = idController.id.trim();
              if (id.isNotEmpty) {
                onConnect(id, const KapiConnectRequest(KapiConnectMode.remote));
              }
            },
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 34,
                  child: ElevatedButton(
                    key: const Key('kapi_home_connect_btn'),
                    onPressed: () {
                      final id = idController.id.trim();
                      if (id.isNotEmpty) {
                        onConnect(
                          id,
                          const KapiConnectRequest(KapiConnectMode.remote),
                        );
                      }
                    },
                    style: ElevatedButton.styleFrom(
                      backgroundColor: p.accent,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    child: Text(
                      kapiTranslate('Connect'),
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              PopupMenuButton<KapiConnectRequest>(
                key: const Key('kapi_home_connect_mode_btn'),
                tooltip: kapiTranslate('Connect'),
                color: p.surface,
                surfaceTintColor: Colors.transparent,
                elevation: 6,
                padding: EdgeInsets.zero,
                offset: const Offset(0, 38),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: p.border),
                ),
                onSelected: (request) {
                  final id = idController.id.trim();
                  if (id.isNotEmpty) onConnect(id, request);
                },
                itemBuilder: (_) => [
                  _buildConnectMenuItem(
                    p,
                    value: const KapiConnectRequest(KapiConnectMode.fileTransfer),
                    label: kapiTranslate('Transfer file'),
                  ),
                  _buildConnectMenuItem(
                    p,
                    value: const KapiConnectRequest(KapiConnectMode.camera),
                    label: kapiTranslate('View camera'),
                  ),
                  _buildConnectMenuItem(
                    p,
                    value: const KapiConnectRequest(KapiConnectMode.terminal),
                    label: '${kapiTranslate('Terminal')} (beta)',
                  ),
                  _buildConnectMenuItem(
                    p,
                    value: const KapiConnectRequest(KapiConnectMode.tcpTunneling),
                    label: kapiTranslate('TCP tunneling'),
                  ),
                  const PopupMenuDivider(height: 8),
                  _buildConnectMenuItem(
                    p,
                    key: const Key('kapi_home_request_approval_remote'),
                    value: const KapiConnectRequest(
                      KapiConnectMode.remote,
                      requestApproval: true,
                    ),
                    label:
                        '${kapiTranslate('Request approval')} · ${kapiTranslate('Connect')}',
                  ),
                  _buildConnectMenuItem(
                    p,
                    value: const KapiConnectRequest(
                      KapiConnectMode.fileTransfer,
                      requestApproval: true,
                    ),
                    label:
                        '${kapiTranslate('Request approval')} · ${kapiTranslate('Transfer file')}',
                  ),
                  _buildConnectMenuItem(
                    p,
                    value: const KapiConnectRequest(
                      KapiConnectMode.camera,
                      requestApproval: true,
                    ),
                    label:
                        '${kapiTranslate('Request approval')} · ${kapiTranslate('View camera')}',
                  ),
                  _buildConnectMenuItem(
                    p,
                    value: const KapiConnectRequest(
                      KapiConnectMode.terminal,
                      requestApproval: true,
                    ),
                    label:
                        '${kapiTranslate('Request approval')} · ${kapiTranslate('Terminal')}',
                  ),
                  _buildConnectMenuItem(
                    p,
                    value: const KapiConnectRequest(
                      KapiConnectMode.tcpTunneling,
                      requestApproval: true,
                    ),
                    label:
                        '${kapiTranslate('Request approval')} · ${kapiTranslate('TCP tunneling')}',
                  ),
                ],
                child: Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: p.subtle,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: p.border),
                  ),
                  child: Icon(
                    Icons.keyboard_arrow_down_rounded,
                    size: 18,
                    color: p.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  PopupMenuItem<KapiConnectRequest> _buildConnectMenuItem(
    KapiDesktopPalette p, {
    Key? key,
    required KapiConnectRequest value,
    required String label,
  }) {
    return PopupMenuItem<KapiConnectRequest>(
      key: key,
      value: value,
      height: 30,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Text(
        label,
        style: TextStyle(fontSize: 12.5, color: p.textPrimary),
      ),
    );
  }

  Widget _buildPeersCard(KapiDesktopPalette p) {
    return Container(
      key: const Key('kapi_home_peers_card'),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
      child: peersSection ??
          Center(
            child: Text(
              kapiTranslate('Empty'),
              style: TextStyle(fontSize: 12.5, color: p.textMuted),
            ),
          ),
    );
  }
}

class _SidebarNavItem extends StatelessWidget {
  final KapiDesktopPalette palette;
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _SidebarNavItem({
    Key? key,
    required this.palette,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected ? palette.accentSoft : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Container(
          height: 33,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Row(
            children: [
              Icon(
                icon,
                size: 16,
                color: selected ? palette.accentText : palette.textSecondary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color:
                        selected ? palette.accentText : palette.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _KapiIconButton extends StatelessWidget {
  final KapiDesktopPalette palette;
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  const _KapiIconButton({
    Key? key,
    required this.palette,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: Material(
        color: palette.subtle,
        borderRadius: BorderRadius.circular(7),
        child: InkWell(
          borderRadius: BorderRadius.circular(7),
          onTap: onPressed,
          child: Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(7),
              border: Border.all(color: palette.border),
            ),
            child: Icon(icon, size: 15, color: palette.textSecondary),
          ),
        ),
      ),
    );
  }
}

class _KapiRemoteIdAutocompleteField extends StatefulWidget {
  final KapiDesktopPalette palette;
  final IDTextEditingController idController;
  final TextEditingController? textEditingController;
  final FocusNode? focusNode;
  final List<Peer> peers;
  final bool loading;
  final ValueChanged<Iterable<Peer>>? onMatches;
  final VoidCallback onSubmitted;

  const _KapiRemoteIdAutocompleteField({
    required this.palette,
    required this.idController,
    this.textEditingController,
    this.focusNode,
    required this.peers,
    required this.loading,
    this.onMatches,
    required this.onSubmitted,
  });

  @override
  State<_KapiRemoteIdAutocompleteField> createState() =>
      _KapiRemoteIdAutocompleteFieldState();
}

class _KapiRemoteIdAutocompleteFieldState
    extends State<_KapiRemoteIdAutocompleteField> {
  final LayerLink _layerLink = LayerLink();
  final OverlayPortalController _overlayController = OverlayPortalController();
  TextEditingController? _ownedController;
  FocusNode? _ownedFocusNode;
  List<Peer> _matches = const <Peer>[];
  String _lastQuery = '';
  String _lastPeersSignature = '';
  String _lastQueriedMatchIds = '';
  bool _dismissedByUser = false;

  TextEditingController get _effectiveController =>
      widget.textEditingController ??
      (_ownedController ??=
          TextEditingController(text: widget.idController.text));

  FocusNode get _effectiveFocusNode =>
      widget.focusNode ?? (_ownedFocusNode ??= FocusNode());

  String _computePeersSignature(List<Peer> peers, bool loading) {
    final buf = StringBuffer(loading ? 'L:' : 'R:');
    for (final p in peers) {
      buf
        ..write(p.id)
        ..write('|')
        ..write(p.alias)
        ..write('|')
        ..write(p.hostname)
        ..write('|')
        ..write(p.username)
        ..write('|')
        ..write(p.online ? '1;' : '0;');
    }
    return buf.toString();
  }

  bool get _shouldShowOverlay =>
      !_dismissedByUser &&
      _effectiveFocusNode.hasFocus &&
      _effectiveController.text.isNotEmpty &&
      (_matches.isNotEmpty || (widget.loading && widget.peers.isEmpty));

  @override
  void initState() {
    super.initState();
    _lastPeersSignature = _computePeersSignature(widget.peers, widget.loading);
    _attachListeners(_effectiveController, _effectiveFocusNode);
    _recomputeMatches(allowOnlineQuery: false);
  }

  void _attachListeners(TextEditingController ctrl, FocusNode focus) {
    ctrl.addListener(_handleFieldOrFocusChanged);
    focus.addListener(_handleFieldOrFocusChanged);
  }

  void _detachListeners(TextEditingController ctrl, FocusNode focus) {
    ctrl.removeListener(_handleFieldOrFocusChanged);
    focus.removeListener(_handleFieldOrFocusChanged);
  }

  @override
  void didUpdateWidget(covariant _KapiRemoteIdAutocompleteField oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldCtrl = oldWidget.textEditingController ?? _ownedController;
    final oldFocus = oldWidget.focusNode ?? _ownedFocusNode;
    final newCtrl = _effectiveController;
    final newFocus = _effectiveFocusNode;
    if (!identical(oldCtrl, newCtrl) || !identical(oldFocus, newFocus)) {
      if (oldCtrl != null && oldFocus != null) {
        _detachListeners(oldCtrl, oldFocus);
      }
      _attachListeners(newCtrl, newFocus);
    }
    final nextSig = _computePeersSignature(widget.peers, widget.loading);
    if (nextSig != _lastPeersSignature) {
      _lastPeersSignature = nextSig;
      _recomputeMatches(allowOnlineQuery: _effectiveFocusNode.hasFocus);
      _syncOverlayPostFrame();
    }
  }

  @override
  void dispose() {
    _detachListeners(_effectiveController, _effectiveFocusNode);
    _ownedController?.dispose();
    _ownedFocusNode?.dispose();
    super.dispose();
  }

  void _handleFieldOrFocusChanged() {
    if (!mounted) return;
    final query = _effectiveController.text;
    final queryEdited = query != _lastQuery;
    if (queryEdited || !_effectiveFocusNode.hasFocus) {
      _dismissedByUser = false;
    }
    _lastQuery = query;
    _recomputeMatches(
      allowOnlineQuery: _effectiveFocusNode.hasFocus,
      forceOnlineQuery: queryEdited,
    );
    _syncOverlayVisibility();
    setState(() {});
  }

  void _recomputeMatches({
    required bool allowOnlineQuery,
    bool forceOnlineQuery = false,
  }) {
    final query = _effectiveController.text;
    if (query.isEmpty || (widget.loading && widget.peers.isEmpty)) {
      _matches = const <Peer>[];
      _lastQueriedMatchIds = '';
      return;
    }
    _matches = filterKapiAutocompletePeers(widget.peers, query);
    if (!allowOnlineQuery || _matches.isEmpty) {
      if (_matches.isEmpty) _lastQueriedMatchIds = '';
      return;
    }
    final matchIds = _matches.map((p) => p.id).join(',');
    if (forceOnlineQuery || matchIds != _lastQueriedMatchIds) {
      _lastQueriedMatchIds = matchIds;
      widget.onMatches?.call(_matches);
    }
  }

  void _dismissOverlay() {
    if (_overlayController.isShowing) {
      _dismissedByUser = true;
      _overlayController.hide();
      setState(() {});
    }
  }

  void _syncOverlayVisibility() {
    if (_shouldShowOverlay) {
      if (!_overlayController.isShowing) {
        _overlayController.show();
      }
    } else if (_overlayController.isShowing) {
      _overlayController.hide();
    }
  }

  void _syncOverlayPostFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncOverlayVisibility();
      if (_overlayController.isShowing) {
        setState(() {});
      }
    });
  }

  void _selectPeer(Peer peer) {
    if (peer.id.isEmpty) return;
    widget.idController.id = peer.id;
    updateTextAndPreserveSelection(
        _effectiveController, widget.idController.text);
    _lastQuery = _effectiveController.text;
    _matches = const <Peer>[];
    if (_overlayController.isShowing) {
      _overlayController.hide();
    }
    FocusScope.of(context).unfocus();
  }

  Widget _buildOverlayDropdown(BuildContext context) {
    final p = widget.palette;
    final showLoading = widget.loading && widget.peers.isEmpty;
    final maxHeight =
        showLoading ? 56.0 : (_matches.length * 46.0 + 10.0).clamp(48.0, 200.0);
    return CompositedTransformFollower(
      link: _layerLink,
      showWhenUnlinked: false,
      targetAnchor: Alignment.bottomLeft,
      followerAnchor: Alignment.topLeft,
      offset: const Offset(0, 4),
      child: Align(
        alignment: Alignment.topLeft,
        child: TextFieldTapRegion(
          child: Material(
            elevation: 6,
            color: p.surface,
            borderRadius: BorderRadius.circular(10),
            child: Container(
              constraints: BoxConstraints(
                maxHeight: maxHeight,
                maxWidth: 320,
              ),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: p.borderStrong),
              ),
              child: showLoading
                  ? const SizedBox(
                      height: 56,
                      child: Center(
                        child: SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      shrinkWrap: true,
                      itemCount: _matches.length,
                      itemBuilder: (context, index) {
                        final peer = _matches[index];
                        final title = peer.alias.isNotEmpty
                            ? peer.alias
                            : (peer.hostname.isNotEmpty
                                ? peer.hostname
                                : (peer.username.isNotEmpty
                                    ? peer.username
                                    : formatID(peer.id)));
                        return InkWell(
                          key: Key('kapi_home_autocomplete_${peer.id}'),
                          onTap: () => _selectPeer(peer),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 7),
                            child: Row(
                              children: [
                                Container(
                                  width: 6,
                                  height: 6,
                                  decoration: BoxDecoration(
                                    color:
                                        peer.online ? p.green : p.textMuted,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w500,
                                      color: p.textPrimary,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  formatID(peer.id),
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: p.textMuted,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures()
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    if (widget.idController.text.isNotEmpty &&
        _effectiveController.text.isEmpty) {
      final pendingText = widget.idController.text;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _effectiveController.text.isNotEmpty) return;
        updateTextAndPreserveSelection(_effectiveController, pendingText);
      });
    }
    return CompositedTransformTarget(
      link: _layerLink,
      child: OverlayPortal(
        controller: _overlayController,
        overlayChildBuilder: _buildOverlayDropdown,
        child: Focus(
          skipTraversal: true,
          canRequestFocus: false,
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape &&
                _overlayController.isShowing) {
              _dismissOverlay();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: TextField(
            key: const Key('kapi_home_remote_id_input'),
            controller: _effectiveController,
            focusNode: _effectiveFocusNode,
            autocorrect: false,
            enableSuggestions: false,
            inputFormatters: [IDTextInputFormatter()],
            onChanged: (v) {
              widget.idController.id = v;
            },
            onSubmitted: (_) {
              if (_overlayController.isShowing) {
                _overlayController.hide();
              }
              widget.onSubmitted();
            },
            style: TextStyle(
              fontSize: 13.5,
              color: p.textPrimary,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
            decoration: InputDecoration(
              hintText: kapiTranslate('Enter Remote ID'),
              hintStyle: TextStyle(fontSize: 12.5, color: p.textMuted),
              filled: true,
              fillColor: p.inputBg,
              isDense: true,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide(color: p.borderStrong),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide(color: p.borderStrong),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide(color: p.accent, width: 1.5),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/widgets/windows_cm_window_position.dart';
import 'package:flutter_hbb/main.dart' show isKapiCmWindowReady, kapiCmWindowReadyEpoch;
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/common/widgets/audio_input.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';

/// Pure eligibility helper shared by live builds and delayed `checkClickTime`
/// callbacks so a delayed collapse action can never shrink the CM window after
/// chat opens, a second client connects, or the session disconnects/disposes.
bool canCollapseKapiCmCard({
  required bool mounted,
  required bool sameClient,
  required bool authorized,
  required bool disconnected,
  required bool isShowCMSidePage,
  required bool inVoiceCall,
  required bool incomingVoiceCall,
  required int clientCount,
}) {
  return mounted &&
      sameClient &&
      authorized &&
      !disconnected &&
      !isShowCMSidePage &&
      !inVoiceCall &&
      !incomingVoiceCall &&
      clientCount == 1;
}

/// Resolves the target Connection Manager window size from live state.
Size resolveKapiCmTargetWindowSize({
  required bool collapsed,
  required bool canCollapse,
  required bool isShowCMSidePage,
  bool edgeHidden = false,
}) {
  if (isShowCMSidePage) {
    return kConnectionManagerWindowSizeOpenChat;
  }
  if (collapsed && canCollapse) {
    return edgeHidden
        ? resolveKapiCmEdgeEarWindowSize()
        : resolveKapiCmCapsuleWindowSize();
  }
  return kConnectionManagerWindowSizeClosedChat;
}

typedef KapiCmWindowResizer = Future<void> Function(Size size);

Future<void> _defaultResizeKapiCmWindow(Size size) async {
  try {
    if (isWindows) {
      await setWindowsCmWindowBounds(size);
    } else if (isMacOS) {
      // Resize and top-right align in one atomic native setFrame call so the
      // floating pill never jumps off-screen or emits spurious exit/enter events.
      final position = await calcWindowPosition(size, Alignment.topRight);
      await windowManager.setBounds(
        Rect.fromLTWH(position.dx, position.dy, size.width, size.height),
      );
    }
  } catch (_) {
    // Window resize may be unavailable in headless tests or during teardown.
  }
}

/// Coordinates collapse/edge-hide/expand window resizes on a FIFO queue with
/// post-await reconciliation so a capsule/edge-ear resize racing with
/// `ChatModel`'s open-chat resize can never leave the CM window clipped.
class KapiCmWindowSizeController {
  /// Window-scoped shared controller so rapid client disconnect/reconnect
  /// transitions and `showCmWindow()` never race separate resize queues.
  static final KapiCmWindowSizeController shared =
      KapiCmWindowSizeController(resize: _defaultResizeKapiCmWindow);

  final KapiCmWindowResizer _resize;
  bool _collapsed = false;
  bool _edgeHidden = false;
  bool _windowNeedsRestore = false;
  bool _chatOpeningInFlight = false;
  int _inFlightResizes = 0;
  int _epoch = 0;
  Future<void> _resizeQueue = Future<void>.value();

  KapiCmWindowSizeController({required KapiCmWindowResizer resize})
      : _resize = resize;

  bool get collapsed => _collapsed;
  bool get edgeHidden => _edgeHidden;
  bool get windowNeedsRestore => _windowNeedsRestore;

  /// Resets tracked state to expanded without enqueuing an OS resize (used when
  /// `showCmWindow` / `hideCmWindow` explicitly resets the native CM window).
  void resetTrackedState() {
    _epoch++;
    _collapsed = false;
    _edgeHidden = false;
    _windowNeedsRestore = false;
    _chatOpeningInFlight = false;
  }

  Future<void> _enqueueResize(Size size) {
    _inFlightResizes++;
    final next = _resizeQueue.catchError((_) {}).then((_) async {
      try {
        await _resize(size);
      } finally {
        _inFlightResizes--;
      }
    });
    _resizeQueue = next;
    return next;
  }

  /// Clears collapsed UI state when Chat is opened locally. If a collapse
  /// resize is already in flight, preserves `_windowNeedsRestore` and does not
  /// advance `_epoch`, ensuring post-await reconciliation still repairs the
  /// window if the collapse resize lands after ChatModel's resize.
  void markChatOpening() {
    _collapsed = false;
    _edgeHidden = false;
    if (_inFlightResizes == 0) {
      _windowNeedsRestore = false;
      _chatOpeningInFlight = false;
    } else {
      _chatOpeningInFlight = true;
    }
  }

  Future<void> setCollapsed(
    bool wantCollapsed, {
    required bool Function() canCollapseNow,
    required bool Function() isChatOpenNow,
    bool wantEdgeHidden = false,
    VoidCallback? onBeforeShrinkResize,
  }) async {
    if (wantCollapsed && !canCollapseNow()) {
      return;
    }
    final prevCollapsed = _collapsed;
    final prevEdgeHidden = _edgeHidden;
    final epoch = ++_epoch;
    _collapsed = wantCollapsed;
    _edgeHidden = wantCollapsed && wantEdgeHidden;
    _chatOpeningInFlight = false;
    if (wantCollapsed) {
      _windowNeedsRestore = true;
    }
    final isShrinking = (!prevCollapsed && _collapsed) ||
        (!prevEdgeHidden && _edgeHidden);
    if (isShrinking) {
      // Switch Flutter to the smaller layout BEFORE shrinking the native window
      // so intermediate frames never overflow.
      onBeforeShrinkResize?.call();
    }
    final initialTarget = resolveKapiCmTargetWindowSize(
      collapsed: _collapsed,
      canCollapse: canCollapseNow(),
      isShowCMSidePage: isChatOpenNow(),
      edgeHidden: _edgeHidden,
    );
    await _enqueueResize(initialTarget);
    if (_epoch != epoch) return;

    // Post-await reconciliation: if chat opened, a second client joined, or the
    // session disconnected while our resize was in flight, immediately restore
    // the live target size (700x490 for open chat, 300x490 otherwise).
    final liveTarget = resolveKapiCmTargetWindowSize(
      collapsed: _collapsed,
      canCollapse: canCollapseNow(),
      isShowCMSidePage: isChatOpenNow(),
      edgeHidden: _edgeHidden,
    );
    final edgeSize = resolveKapiCmEdgeEarWindowSize();
    final capsuleSize = resolveKapiCmCapsuleWindowSize();
    if (liveTarget != initialTarget) {
      _collapsed = liveTarget == capsuleSize || liveTarget == edgeSize;
      _edgeHidden = liveTarget == edgeSize;
      await _enqueueResize(liveTarget);
      if (_epoch != epoch) return;
      final afterRestore = resolveKapiCmTargetWindowSize(
        collapsed: _collapsed,
        canCollapse: canCollapseNow(),
        isShowCMSidePage: isChatOpenNow(),
        edgeHidden: _edgeHidden,
      );
      if (afterRestore != liveTarget) {
        _collapsed = afterRestore == capsuleSize || afterRestore == edgeSize;
        _edgeHidden = afterRestore == edgeSize;
        await _enqueueResize(afterRestore);
      }
      final waitingForChatCommit = _chatOpeningInFlight && !isChatOpenNow();
      _windowNeedsRestore = _collapsed || waitingForChatCommit;
      if (!waitingForChatCommit) {
        _chatOpeningInFlight = false;
      }
    } else if (!_collapsed) {
      _windowNeedsRestore = false;
      _chatOpeningInFlight = false;
    }
  }

  Future<void> setEdgeHidden(
    bool wantEdgeHidden, {
    required bool Function() canCollapseNow,
    required bool Function() isChatOpenNow,
    VoidCallback? onBeforeShrinkResize,
  }) async {
    if (!_collapsed) return;
    if (_edgeHidden == wantEdgeHidden) return;
    await setCollapsed(
      true,
      wantEdgeHidden: wantEdgeHidden,
      canCollapseNow: canCollapseNow,
      isChatOpenNow: isChatOpenNow,
      onBeforeShrinkResize: onBeforeShrinkResize,
    );
  }

  Future<void> reconcileWhenNotCollapsible({
    required bool Function() isChatOpenNow,
  }) async {
    if (!_collapsed && !_edgeHidden && !_windowNeedsRestore) return;
    final epoch = ++_epoch;
    _collapsed = false;
    _edgeHidden = false;
    _chatOpeningInFlight = false;
    final needsResize = _windowNeedsRestore;
    _windowNeedsRestore = false;
    if (!needsResize) return;
    final target = resolveKapiCmTargetWindowSize(
      collapsed: false,
      canCollapse: false,
      isShowCMSidePage: isChatOpenNow(),
    );
    await _enqueueResize(target);
    if (_epoch != epoch) return;
    final liveTarget = resolveKapiCmTargetWindowSize(
      collapsed: false,
      canCollapse: false,
      isShowCMSidePage: isChatOpenNow(),
    );
    if (liveTarget != target) {
      await _enqueueResize(liveTarget);
    }
  }
}

/// Pure presentation item for a single permission toggle chip.
@immutable
class KapiCmPermissionItem {
  final String name;
  final String label;
  final String tooltip;
  final IconData icon;
  final bool enabled;

  const KapiCmPermissionItem({
    required this.name,
    required this.label,
    required this.tooltip,
    required this.icon,
    required this.enabled,
  });
}

/// Stateful macOS incoming-connection card bound to [Client], [ServerModel],
/// and [ChatModel]. Every mutating user click routes through [onCheckClick]
/// to preserve RustDesk's anti-remote-click-jacking check (`checkClickTime`).
class KapiConnectionCard extends StatefulWidget {
  final Client client;
  final void Function(VoidCallback action) onCheckClick;
  final VoidCallback onOpenChat;
  final void Function(String name, bool enabled) onSwitchPermission;
  final VoidCallback onDisconnect;
  final void Function(BuildContext context) onAccept;
  final void Function(BuildContext context) onElevate;
  final VoidCallback onCloseDisconnected;
  final VoidCallback onSwitchBack;
  final ValueChanged<bool> onHandleVoiceCall;
  final VoidCallback onCloseVoiceCall;

  const KapiConnectionCard({
    Key? key,
    required this.client,
    required this.onCheckClick,
    required this.onOpenChat,
    required this.onSwitchPermission,
    required this.onDisconnect,
    required this.onAccept,
    required this.onElevate,
    required this.onCloseDisconnected,
    required this.onSwitchBack,
    required this.onHandleVoiceCall,
    required this.onCloseVoiceCall,
  }) : super(key: key);

  @override
  State<KapiConnectionCard> createState() => _KapiConnectionCardState();
}

class _KapiConnectionCardState extends State<KapiConnectionCard>
    with AutomaticKeepAliveClientMixin {
  static const Duration _kAutoEdgeHideDelay = Duration(seconds: 4);

  final ValueNotifier<int> _elapsedSeconds = ValueNotifier<int>(0);
  Timer? _timer;
  Timer? _autoEdgeHideTimer;
  Timer? _hoverRevealVerifyTimer;
  int _hoverRevealSeq = 0;
  bool _hovered = false;
  bool _localPointerVerified = false;
  bool _didAutoCollapseForSession = false;
  bool _canModifyPermission = true;
  bool _canElevate = false;
  bool _hideUnauthElevate = false;
  bool _supportsPrivacyMode = false;
  String? _cachedAvatarData;
  Widget? _cachedAvatarWidget;
  final KapiCmWindowSizeController _windowController =
      KapiCmWindowSizeController.shared;

  Client get client => widget.client;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _loadStaticCapabilities();
    kapiCmWindowReadyEpoch.addListener(_onCmWindowReadyChanged);
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (client.authorized && !client.disconnected) {
        _elapsedSeconds.value += 1;
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      gFFI.serverModel.tabController.onSelected?.call(client.id.toString());
      if (isMacOS) {
        try {
          final brand = resolveKapiMacBrandName(bind.mainGetAppNameSync());
          await windowManager.setTitle('${client.peerId} - $brand');
        } catch (_) {
          // Ignore if window title API is unavailable in tests or teardown.
        }
      }
      _maybeAutoCollapseOnAuthorized();
    });
  }

  void _onCmWindowReadyChanged() {
    if (!mounted) return;
    setState(() {});
    _maybeAutoCollapseOnAuthorized();
  }

  void _loadStaticCapabilities() {
    try {
      _canModifyPermission = bind.mainGetBuildinOption(
              key: kOptionEnablePermChangeInAcceptWindow) !=
          'N';
      _canElevate = bind.cmCanElevate();
      _hideUnauthElevate = bind.mainGetBuildinOption(
              key: kOptionHideElevateButtonInAcceptWindow) ==
          'Y';
      _supportsPrivacyMode = bind.mainSupportedPrivacyModeImpls() != '[]';
    } catch (_) {}
  }

  Widget? _avatarWidgetFor(String avatar) {
    if (_cachedAvatarData != avatar) {
      _cachedAvatarData = avatar;
      _cachedAvatarWidget = buildAvatarWidget(
        avatar: avatar,
        size: 42,
        borderRadius: 11,
      );
    }
    return _cachedAvatarWidget;
  }

  @override
  void dispose() {
    kapiCmWindowReadyEpoch.removeListener(_onCmWindowReadyChanged);
    _timer?.cancel();
    _autoEdgeHideTimer?.cancel();
    _hoverRevealVerifyTimer?.cancel();
    _elapsedSeconds.dispose();
    // Skip restoring to 300x490 when no clients remain (CM window is being hidden).
    if (gFFI.serverModel.clients.isNotEmpty &&
        (_windowController.windowNeedsRestore ||
            _windowController.collapsed ||
            _windowController.edgeHidden)) {
      unawaited(_windowController.reconcileWhenNotCollapsible(
        isChatOpenNow: () => gFFI.chatModel.isShowCMSidePage,
      ));
    }
    super.dispose();
  }

  void _maybeAutoCollapseOnAuthorized() {
    if (!mounted || _didAutoCollapseForSession || !isKapiCmWindowReady) return;
    final expectedClientId = client.id;
    if (!_canCollapseLive(expectedClientId)) return;
    _didAutoCollapseForSession = true;
    unawaited(_setCollapsed(true, expectedClientId: expectedClientId));
  }

  void _scheduleAutoEdgeHide(int expectedClientId) {
    _autoEdgeHideTimer?.cancel();
    if (_hovered ||
        !_windowController.collapsed ||
        _windowController.edgeHidden ||
        !_canCollapseLive(expectedClientId)) {
      return;
    }
    _autoEdgeHideTimer = Timer(_kAutoEdgeHideDelay, () {
      if (!mounted ||
          _hovered ||
          !_windowController.collapsed ||
          _windowController.edgeHidden ||
          !_canCollapseLive(expectedClientId)) {
        return;
      }
      unawaited(_setEdgeHidden(true, expectedClientId: expectedClientId));
    });
  }

  bool _allowRemoteCmModification() {
    try {
      return option2bool(
        kOptionAllowRemoteCmModification,
        bind.mainGetLocalOption(key: kOptionAllowRemoteCmModification),
      );
    } catch (_) {
      return false;
    }
  }

  void _handleMouseEnterVerify(int expectedClientId) {
    _hoverRevealVerifyTimer?.cancel();
    _localPointerVerified = false;
    final seq = ++_hoverRevealSeq;
    if (_allowRemoteCmModification()) {
      _localPointerVerified = true;
      if (_windowController.collapsed && _windowController.edgeHidden) {
        unawaited(_setEdgeHidden(false, expectedClientId: expectedClientId));
      }
      return;
    }
    // Anti-clickjacking: verify the pointer entering the CM window is a local
    // mouse rather than remote input (matching `shouldBeBlocked`'s 120ms check).
    final enterMs = DateTime.now().millisecondsSinceEpoch;
    unawaited(() async {
      try {
        await bind.mainCheckMouseTime();
      } catch (_) {
        return;
      }
      if (!mounted || !_hovered || seq != _hoverRevealSeq) return;
      _hoverRevealVerifyTimer = Timer(const Duration(milliseconds: 130), () {
        unawaited(() async {
          if (!mounted ||
              !_hovered ||
              seq != _hoverRevealSeq ||
              widget.client.id != expectedClientId) {
            return;
          }
          try {
            final d = enterMs - await bind.mainGetMouseTime();
            if (d < 120) return;
          } catch (_) {
            return;
          }
          if (!mounted ||
              !_hovered ||
              seq != _hoverRevealSeq ||
              widget.client.id != expectedClientId) {
            return;
          }
          _localPointerVerified = true;
          if (_windowController.collapsed && _windowController.edgeHidden) {
            await _setEdgeHidden(false, expectedClientId: expectedClientId);
          }
        }());
      });
    }());
  }

  void _handleDragWindowStart() {
    if (_allowRemoteCmModification() || _localPointerVerified) {
      try {
        windowManager.startDragging();
      } catch (_) {
        // Window drag may be unavailable in headless tests or teardown.
      }
    }
  }

  Future<void> _setEdgeHidden(
    bool hidden, {
    required int expectedClientId,
  }) async {
    await _windowController.setEdgeHidden(
      hidden,
      canCollapseNow: () => _canCollapseLive(expectedClientId),
      isChatOpenNow: () => gFFI.chatModel.isShowCMSidePage,
      onBeforeShrinkResize: () {
        if (mounted) setState(() {});
      },
    );
    if (mounted) {
      setState(() {});
      // If pointer left while expanding from edge ear, re-arm auto-hide so the
      // capsule never gets stuck open.
      if (!hidden && !_hovered && _windowController.collapsed) {
        _scheduleAutoEdgeHide(expectedClientId);
      }
    }
  }

  bool _canCollapseLive(int expectedClientId) {
    return canCollapseKapiCmCard(
      mounted: mounted,
      sameClient: widget.client.id == expectedClientId,
      authorized: widget.client.authorized,
      disconnected: widget.client.disconnected,
      isShowCMSidePage: gFFI.chatModel.isShowCMSidePage,
      inVoiceCall: widget.client.inVoiceCall,
      incomingVoiceCall: widget.client.incomingVoiceCall,
      clientCount: gFFI.serverModel.clients.length,
    );
  }

  Future<void> _setCollapsed(
    bool collapsed, {
    required int expectedClientId,
  }) async {
    _autoEdgeHideTimer?.cancel();
    _hoverRevealVerifyTimer?.cancel();
    await _windowController.setCollapsed(
      collapsed,
      canCollapseNow: () => _canCollapseLive(expectedClientId),
      isChatOpenNow: () => gFFI.chatModel.isShowCMSidePage,
      onBeforeShrinkResize: () {
        if (mounted) setState(() {});
      },
    );
    if (mounted) {
      setState(() {});
      if (collapsed) {
        _scheduleAutoEdgeHide(expectedClientId);
      }
    }
  }

  Future<void> _showAudioInputMenu(
      BuildContext context, Offset globalPosition) async {
    final devicesInfo = await AudioInput.getDevicesInfo(true, true);
    final devices = (devicesInfo['devices'] as List<dynamic>).cast<String>();
    if (devices.isEmpty) {
      msgBox(
        gFFI.sessionId,
        'custom-nocancel-info',
        'Prompt',
        'no_audio_input_device_tip',
        '',
        gFFI.dialogManager,
      );
      return;
    }
    if (!context.mounted) return;
    final currentDevice = devicesInfo['current'] as String;
    final position = RelativeRect.fromLTRB(
      globalPosition.dx,
      globalPosition.dy,
      globalPosition.dx,
      globalPosition.dy,
    );
    await showMenu<String>(
      context: context,
      position: position,
      items: devices
          .map(
            (d) => PopupMenuItem<String>(
              value: d,
              height: 28,
              onTap: () => widget.onCheckClick(() {
                if (!mounted) return;
                AudioInput.setDevice(d, true, true);
              }),
              child: Row(
                children: [
                  Icon(
                    d == currentDevice
                        ? Icons.radio_button_checked
                        : Icons.radio_button_off,
                    size: 14,
                  ),
                  const SizedBox(width: 6),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth:
                          kConnectionManagerWindowSizeClosedChat.width - 96,
                    ),
                    child: Text(
                      d,
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                    ),
                  ),
                ],
              ),
            ),
          )
          .toList(),
    );
  }

  List<KapiCmPermissionItem> _buildPermissionItems() {
    final type = client.type_();
    if (type == ClientType.camera) {
      return [
        KapiCmPermissionItem(
          name: 'audio',
          label: kapiTranslate('Audio Input'),
          tooltip: kapiTranslate('Enable audio'),
          icon: Icons.volume_up_outlined,
          enabled: client.audio,
        ),
        KapiCmPermissionItem(
          name: 'recording',
          label: kapiTranslate('Recording'),
          tooltip: kapiTranslate('Enable recording session'),
          icon: Icons.videocam_outlined,
          enabled: client.recording,
        ),
      ];
    }
    return [
      KapiCmPermissionItem(
        name: 'keyboard',
        label: kapiTranslate('Keyboard'),
        tooltip: kapiTranslate('Enable keyboard/mouse'),
        icon: Icons.keyboard_outlined,
        enabled: client.keyboard,
      ),
      KapiCmPermissionItem(
        name: 'clipboard',
        label: kapiTranslate('Enable clipboard'),
        tooltip: kapiTranslate('Enable clipboard'),
        icon: Icons.content_paste_outlined,
        enabled: client.clipboard,
      ),
      KapiCmPermissionItem(
        name: 'audio',
        label: kapiTranslate('Enable audio'),
        tooltip: kapiTranslate('Enable audio'),
        icon: Icons.volume_up_outlined,
        enabled: client.audio,
      ),
      KapiCmPermissionItem(
        name: 'file',
        label: kapiTranslate('Transfer file'),
        tooltip: kapiTranslate('Enable file copy and paste'),
        icon: Icons.upload_file_outlined,
        enabled: client.file,
      ),
      KapiCmPermissionItem(
        name: 'restart',
        label: kapiTranslate('Restart remote device'),
        tooltip: kapiTranslate('Enable remote restart'),
        icon: Icons.restart_alt_rounded,
        enabled: client.restart,
      ),
      KapiCmPermissionItem(
        name: 'recording',
        label: kapiTranslate('Recording'),
        tooltip: kapiTranslate('Enable recording session'),
        icon: Icons.videocam_outlined,
        enabled: client.recording,
      ),
      if (isWindows)
        KapiCmPermissionItem(
          name: 'block_input',
          label: kapiTranslate('Block user input'),
          tooltip: kapiTranslate('Enable blocking user input'),
          icon: Icons.block_outlined,
          enabled: client.blockInput,
        ),
      if (_supportsPrivacyMode)
        KapiCmPermissionItem(
          name: 'privacy_mode',
          label: kapiTranslate('Privacy mode'),
          tooltip: kapiTranslate('Enable privacy mode'),
          icon: Icons.visibility_off_outlined,
          enabled: client.privacyMode,
        ),
    ];
  }

  void _applyLocalPermission(String name, bool enabled) {
    if (!mounted) return;
    setState(() {
      switch (name) {
        case 'keyboard':
          client.keyboard = enabled;
          break;
        case 'clipboard':
          client.clipboard = enabled;
          break;
        case 'audio':
          client.audio = enabled;
          break;
        case 'file':
          client.file = enabled;
          break;
        case 'restart':
          client.restart = enabled;
          break;
        case 'recording':
          client.recording = enabled;
          break;
        case 'block_input':
          client.blockInput = enabled;
          break;
        case 'privacy_mode':
          client.privacyMode = enabled;
          break;
      }
    });
  }

  String? _sessionTypeTag() {
    switch (client.type_()) {
      case ClientType.terminal:
        return kapiTranslate('Terminal');
      case ClientType.file:
        return kapiTranslate('Transfer file');
      case ClientType.camera:
        return kapiTranslate('View camera');
      case ClientType.portForward:
        return client.portForward.isNotEmpty
            ? 'Port Forward: ${client.portForward}'
            : kapiTranslate('TCP tunneling');
      case ClientType.remote:
        return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Consumer2<ServerModel, ChatModel>(
      builder: (context, serverModel, chatModel, _) {
        final type = client.type_();
        // Match upstream server_page.dart: show permissions both before and
        // after authorization so the host can tune rights before clicking Accept.
        final showPermissions = !client.disconnected &&
            type != ClientType.file &&
            type != ClientType.portForward &&
            type != ClientType.terminal;
        final canModifyPermission = _canModifyPermission;
        final canCollapse = canCollapseKapiCmCard(
          mounted: true,
          sameClient: true,
          authorized: client.authorized,
          disconnected: client.disconnected,
          isShowCMSidePage: chatModel.isShowCMSidePage,
          inVoiceCall: client.inVoiceCall,
          incomingVoiceCall: client.incomingVoiceCall,
          clientCount: serverModel.clients.length,
        );
        final isCollapsed = _windowController.collapsed && canCollapse;
        final isEdgeHidden = isCollapsed && _windowController.edgeHidden;
        if (canCollapse && !_didAutoCollapseForSession) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _maybeAutoCollapseOnAuthorized();
          });
        }
        if (!isCollapsed &&
            (_windowController.collapsed ||
                _windowController.edgeHidden ||
                _windowController.windowNeedsRestore)) {
          _autoEdgeHideTimer?.cancel();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            unawaited(_windowController.reconcileWhenNotCollapsible(
              isChatOpenNow: () => gFFI.chatModel.isShowCMSidePage,
            ));
          });
        }
        final showChatButton = client.authorized &&
            (type == ClientType.remote ||
                type == ClientType.file ||
                type == ClientType.camera);
        final showElevation =
            _canElevate && serverModel.showElevation && type == ClientType.remote;
        final showUnauthElevation = showElevation && !_hideUnauthElevate;
        final showAccept = serverModel.approveMode != 'password';
        final singleFramelessCm = shouldUseKapiMacDesktopUi() &&
            serverModel.clients.length == 1 &&
            !chatModel.isShowCMSidePage;

        return MouseRegion(
          onEnter: (_) {
            _hovered = true;
            _autoEdgeHideTimer?.cancel();
            _handleMouseEnterVerify(client.id);
          },
          onExit: (_) {
            _hovered = false;
            _localPointerVerified = false;
            _hoverRevealVerifyTimer?.cancel();
            _hoverRevealSeq++;
            if (_windowController.collapsed && !_windowController.edgeHidden) {
              _scheduleAutoEdgeHide(client.id);
            }
          },
          child: KapiConnectionCardContent(
            peerName: client.name,
            peerId: client.peerId,
            authorized: client.authorized,
            disconnected: client.disconnected,
            collapsed: isCollapsed,
            edgeHidden: isEdgeHidden,
            canCollapse: canCollapse,
            sessionTypeTag: _sessionTypeTag(),
            durationText:
                formatDurationToTime(Duration(seconds: _elapsedSeconds.value)),
            elapsedSecondsListenable: _elapsedSeconds,
            avatarWidget: _avatarWidgetFor(client.avatar),
            showChatButton: showChatButton,
            isFileTransferChat: type == ClientType.file,
            unreadChatCount: client.unreadChatMessageCount.value,
            showPermissions: showPermissions,
            canModifyPermissions: canModifyPermission,
            permissions: showPermissions ? _buildPermissionItems() : const [],
            showAccept: showAccept,
            showElevation: client.authorized ? showElevation : showUnauthElevation,
            inVoiceCall:
                client.authorized && !client.disconnected && client.inVoiceCall,
            incomingVoiceCall: client.authorized &&
                !client.disconnected &&
                client.incomingVoiceCall,
            fromSwitch:
                client.authorized && !client.disconnected && client.fromSwitch,
            onDragWindowStart:
                singleFramelessCm ? _handleDragWindowStart : null,
            onRevealFromEdge: () {
              final expectedClientId = client.id;
              widget.onCheckClick(() {
                if (!mounted ||
                    widget.client.id != expectedClientId ||
                    !_windowController.edgeHidden) {
                  return;
                }
                unawaited(
                  _setEdgeHidden(false, expectedClientId: expectedClientId),
                );
              });
            },
            onToggleCollapsed: () {
              final expectedClientId = client.id;
              final targetCollapsed = !isCollapsed;
              widget.onCheckClick(() {
                if (!mounted || widget.client.id != expectedClientId) return;
                if (targetCollapsed && !_canCollapseLive(expectedClientId)) {
                  return;
                }
                unawaited(_setCollapsed(
                  targetCollapsed,
                  expectedClientId: expectedClientId,
                ));
              });
            },
            onOpenChat: () {
              final expectedClientId = client.id;
              widget.onCheckClick(() {
                if (!mounted || widget.client.id != expectedClientId) return;
                _autoEdgeHideTimer?.cancel();
                _hoverRevealVerifyTimer?.cancel();
                if (_windowController.collapsed ||
                    _windowController.edgeHidden ||
                    _windowController.windowNeedsRestore) {
                  _windowController.markChatOpening();
                  setState(() {});
                }
                widget.onOpenChat();
              });
            },
            onTogglePermission: (name, enabled) {
              if (!canModifyPermission) return;
              widget.onCheckClick(() {
                widget.onSwitchPermission(name, enabled);
                _applyLocalPermission(name, enabled);
              });
            },
            onDisconnect: () => widget.onCheckClick(widget.onDisconnect),
            onAccept: () => widget.onCheckClick(() {
              if (!mounted) return;
              widget.onAccept(context);
              // Do not call windowManager.minimize() here: KapiDesk transitions
              // smoothly into the compact capsule -> 4s edge-ear flow.
            }),
            onAcceptAndElevate: () => widget.onCheckClick(() {
              if (!mounted) return;
              widget.onAccept(context);
              widget.onElevate(context);
            }),
            onElevate: () => widget.onCheckClick(() {
              if (!mounted) return;
              widget.onElevate(context);
            }),
            onCloseDisconnected: () =>
                widget.onCheckClick(widget.onCloseDisconnected),
            onSwitchBack: () => widget.onCheckClick(widget.onSwitchBack),
            onAcceptVoiceCall: () =>
                widget.onCheckClick(() => widget.onHandleVoiceCall(true)),
            onDismissVoiceCall: () =>
                widget.onCheckClick(() => widget.onHandleVoiceCall(false)),
            onCloseVoiceCall: () => widget.onCheckClick(widget.onCloseVoiceCall),
            onSelectAudioInput: (details) => widget.onCheckClick(() {
              if (!mounted) return;
              unawaited(_showAudioInputMenu(context, details.globalPosition));
            }),
          ),
        );
      },
    );
  }
}

/// Pure presentation widget for the macOS incoming-connection card and its
/// collapsed mini-pill mode.
class KapiConnectionCardContent extends StatelessWidget {
  final String peerName;
  final String peerId;
  final bool authorized;
  final bool disconnected;
  final bool collapsed;
  final bool edgeHidden;
  final bool canCollapse;
  final String? sessionTypeTag;
  final String durationText;
  final ValueListenable<int>? elapsedSecondsListenable;
  final Widget? avatarWidget;
  final bool showChatButton;
  final bool isFileTransferChat;
  final int unreadChatCount;
  final bool showPermissions;
  final bool canModifyPermissions;
  final List<KapiCmPermissionItem> permissions;
  final bool showAccept;
  final bool showElevation;
  final bool inVoiceCall;
  final bool incomingVoiceCall;
  final bool fromSwitch;
  final VoidCallback? onDragWindowStart;
  final VoidCallback? onRevealFromEdge;
  final VoidCallback onToggleCollapsed;
  final VoidCallback onOpenChat;
  final void Function(String name, bool enabled) onTogglePermission;
  final VoidCallback onDisconnect;
  final VoidCallback onAccept;
  final VoidCallback onAcceptAndElevate;
  final VoidCallback onElevate;
  final VoidCallback onCloseDisconnected;
  final VoidCallback? onSwitchBack;
  final VoidCallback? onAcceptVoiceCall;
  final VoidCallback? onDismissVoiceCall;
  final VoidCallback? onCloseVoiceCall;
  final GestureTapDownCallback? onSelectAudioInput;

  const KapiConnectionCardContent({
    Key? key,
    required this.peerName,
    required this.peerId,
    required this.authorized,
    required this.disconnected,
    required this.collapsed,
    this.edgeHidden = false,
    required this.canCollapse,
    required this.sessionTypeTag,
    required this.durationText,
    this.elapsedSecondsListenable,
    required this.avatarWidget,
    required this.showChatButton,
    required this.isFileTransferChat,
    this.unreadChatCount = 0,
    required this.showPermissions,
    required this.canModifyPermissions,
    required this.permissions,
    required this.showAccept,
    required this.showElevation,
    this.inVoiceCall = false,
    this.incomingVoiceCall = false,
    this.fromSwitch = false,
    this.onDragWindowStart,
    this.onRevealFromEdge,
    required this.onToggleCollapsed,
    required this.onOpenChat,
    required this.onTogglePermission,
    required this.onDisconnect,
    required this.onAccept,
    required this.onAcceptAndElevate,
    required this.onElevate,
    required this.onCloseDisconnected,
    this.onSwitchBack,
    this.onAcceptVoiceCall,
    this.onDismissVoiceCall,
    this.onCloseVoiceCall,
    this.onSelectAudioInput,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        // Defensive layout fallback prevents RenderFlex overflow on any
        // transient frame while the OS window is resizing.
        if ((collapsed && edgeHidden) || constraints.maxWidth < 120) {
          return _buildEdgeEar(p, constraints);
        }
        if (collapsed || constraints.maxHeight < 110) {
          return _buildCollapsedPill(p);
        }
        return ColoredBox(
          color: p.windowBg,
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildPeerCard(p),
                if (showPermissions) ...[
                  const SizedBox(height: 10),
                  Expanded(child: _buildPermissionsCard(p)),
                ] else
                  const Spacer(),
                const SizedBox(height: 10),
                _buildFooter(p),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildDurationText({
    required TextStyle style,
    String prefix = '',
  }) {
    final listenable = elapsedSecondsListenable;
    if (listenable == null) {
      return Text(
        '$prefix$durationText',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
    }
    return ValueListenableBuilder<int>(
      valueListenable: listenable,
      builder: (_, secs, __) => Text(
        '$prefix${formatDurationToTime(Duration(seconds: secs))}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      ),
    );
  }

  Widget _buildEdgeEar(KapiDesktopPalette p, BoxConstraints constraints) {
    final earW = constraints.maxWidth.isFinite
        ? math.min(40.0, math.max(24.0, constraints.maxWidth - 4.0))
        : 40.0;
    final earH = constraints.maxHeight.isFinite
        ? math.min(40.0, math.max(24.0, constraints.maxHeight - 4.0))
        : 40.0;
    return ColoredBox(
      color: p.windowBg,
      child: Align(
        alignment: Alignment.centerRight,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            key: const Key('kapi_cm_edge_ear'),
            behavior: HitTestBehavior.opaque,
            onTap: onRevealFromEdge,
            child: Container(
              width: earW,
              height: earH,
              margin: const EdgeInsets.only(right: 2),
              decoration: BoxDecoration(
                color: p.surface,
                borderRadius: const BorderRadius.horizontal(
                  left: Radius.circular(20),
                  right: Radius.circular(10),
                ),
                border: Border.all(color: p.borderStrong),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 6.5,
                    height: 6.5,
                    decoration: BoxDecoration(
                      color: p.green,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 1),
                  Icon(
                    Icons.chevron_left_rounded,
                    size: 15,
                    color: p.textSecondary,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _wrapWindowDragRegion({Key? key, required Widget child}) {
    final onDrag = onDragWindowStart;
    if (onDrag == null) return child;
    // Scope window dragging strictly to non-button label/header regions so
    // Flutter's 2px mouse pan slop never competes with or cancels button taps.
    return GestureDetector(
      key: key,
      behavior: HitTestBehavior.opaque,
      onPanStart: (_) => onDrag(),
      child: child,
    );
  }

  Widget _buildCollapsedPill(KapiDesktopPalette p) {
    return ColoredBox(
      color: p.windowBg,
      child: Center(
        child: Container(
          key: const Key('kapi_cm_collapsed_pill'),
          margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          padding: const EdgeInsets.fromLTRB(11, 5, 7, 5),
          decoration: BoxDecoration(
            color: p.surface,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: p.borderStrong),
          ),
          child: Row(
            children: [
              Expanded(
                child: _wrapWindowDragRegion(
                  key: const Key('kapi_cm_pill_drag_area'),
                  child: Row(
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: p.green,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          peerName.isEmpty ? peerId : peerName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: p.textPrimary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      _buildDurationText(
                        style: TextStyle(
                          fontSize: 11,
                          color: p.textSecondary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 6),
              _MiniPillIconAction(
                key: const Key('kapi_cm_expand_btn'),
                icon: Icons.tune_rounded,
                tooltip: kapiTranslate('Permissions'),
                color: p.textPrimary,
                bg: p.subtle,
                border: p.border,
                onTap: onToggleCollapsed,
              ),
              const SizedBox(width: 5),
              _MiniPillIconAction(
                key: const Key('kapi_cm_mini_disconnect_btn'),
                icon: Icons.link_off_rounded,
                tooltip: kapiTranslate('Disconnect'),
                color: p.danger,
                bg: p.dangerSoft,
                border: p.dangerBorder,
                onTap: onDisconnect,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPeerCard(KapiDesktopPalette p) {
    final initial = peerName.trim().isNotEmpty
        ? peerName.trim().characters.first.toUpperCase()
        : '?';
    final statusBg = !authorized
        ? p.amberSoft
        : (disconnected ? p.subtle : p.greenSoft);
    final statusColor = !authorized
        ? p.amber
        : (disconnected ? p.textMuted : p.green);
    final statusText = !authorized
        ? kapiTranslate('Request access to your device')
        : (disconnected
            ? kapiTranslate('Disconnected')
            : '${kapiTranslate('Connected')} $durationText');

    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: p.border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: _wrapWindowDragRegion(
              key: const Key('kapi_cm_card_drag_area'),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  avatarWidget ??
                      Container(
                        width: 42,
                        height: 42,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(11),
                          gradient: const LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [Color(0xFF3B82F6), Color(0xFF1D4ED8)],
                          ),
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          initial,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          peerName.isEmpty ? peerId : peerName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: p.textPrimary,
                          ),
                        ),
                        // Security invariant: always show true peerId on unauthorized
                        // requests so callers cannot spoof a trusted name before Accept.
                        if (!authorized &&
                            peerName.isNotEmpty &&
                            peerId.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            peerId,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: p.textSecondary,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ],
                        if (sessionTypeTag != null) ...[
                          const SizedBox(height: 3),
                          Text(
                            sessionTypeTag!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: p.textSecondary,
                            ),
                          ),
                        ],
                        const SizedBox(height: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: statusBg,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: authorized && !disconnected
                              ? _buildDurationText(
                                  prefix: '${kapiTranslate('Connected')} ',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: statusColor,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                )
                              : Text(
                                  statusText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: statusColor,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 6),
          Column(
            children: [
              if (showChatButton)
                Stack(
                  clipBehavior: Clip.none,
                  children: [
                    _CmIconSquare(
                      key: const Key('kapi_cm_chat_btn'),
                      palette: p,
                      icon: isFileTransferChat
                          ? Icons.folder_outlined
                          : Icons.chat_bubble_outline_rounded,
                      tooltip: isFileTransferChat
                          ? kapiTranslate('Transfer file')
                          : kapiTranslate('Chat'),
                      onPressed: onOpenChat,
                    ),
                    if (unreadChatCount > 0)
                      Positioned(
                        top: -3,
                        right: -3,
                        child: Container(
                          key: const Key('kapi_cm_chat_unread_dot'),
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: p.danger,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                  ],
                ),
              if (canCollapse) ...[
                if (showChatButton) const SizedBox(height: 6),
                _CmIconSquare(
                  key: const Key('kapi_cm_collapse_btn'),
                  palette: p,
                  icon: Icons.unfold_less_rounded,
                  tooltip: kapiTranslate('Minimize'),
                  onPressed: onToggleCollapsed,
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPermissionsCard(KapiDesktopPalette p) {
    final enabledCount = permissions.where((item) => item.enabled).length;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                kapiTranslate('Permissions'),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
              const Spacer(),
              Text(
                '$enabledCount / ${permissions.length}',
                key: const Key('kapi_cm_perm_counter'),
                style: TextStyle(
                  fontSize: 11,
                  color: p.textMuted,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Expanded(
            child: GridView.builder(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                mainAxisExtent: 34,
                crossAxisSpacing: 6,
                mainAxisSpacing: 6,
              ),
              itemCount: permissions.length,
              itemBuilder: (context, index) {
                final item = permissions[index];
                return _KapiPermissionChip(
                  key: Key('kapi_cm_perm_${item.name}'),
                  palette: p,
                  item: item,
                  canModify: canModifyPermissions,
                  onTap: () => onTogglePermission(item.name, !item.enabled),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFooter(KapiDesktopPalette p) {
    if (!authorized) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (showElevation && showAccept) ...[
            SizedBox(
              height: 34,
              child: ElevatedButton(
                key: const Key('kapi_cm_accept_elevate_btn'),
                onPressed: onAcceptAndElevate,
                style: ElevatedButton.styleFrom(
                  backgroundColor: p.green,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(9),
                  ),
                ),
                child: Text(
                  kapiTranslate('Accept and Elevate'),
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ),
            const SizedBox(height: 6),
          ],
          Row(
            children: [
              if (showAccept) ...[
                Expanded(
                  child: SizedBox(
                    height: 34,
                    child: ElevatedButton(
                      key: const Key('kapi_cm_accept_btn'),
                      onPressed: onAccept,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: p.accent,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(9),
                        ),
                      ),
                      child: Text(
                        kapiTranslate('Accept'),
                        style: const TextStyle(fontSize: 12.5),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: SizedBox(
                  height: 34,
                  child: OutlinedButton(
                    key: const Key('kapi_cm_cancel_btn'),
                    onPressed: onDisconnect,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: p.textPrimary,
                      side: BorderSide(color: p.borderStrong),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(9),
                      ),
                    ),
                    child: Text(
                      kapiTranslate('Cancel'),
                      style: const TextStyle(fontSize: 12.5),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      );
    }

    if (disconnected) {
      return SizedBox(
        height: 36,
        child: ElevatedButton(
          key: const Key('kapi_cm_close_btn'),
          onPressed: onCloseDisconnected,
          style: ElevatedButton.styleFrom(
            backgroundColor: p.accent,
            foregroundColor: Colors.white,
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(9),
            ),
          ),
          child: Text(
            kapiTranslate('Close'),
            style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (incomingVoiceCall) ...[
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 32,
                  child: ElevatedButton.icon(
                    key: const Key('kapi_cm_voice_accept_btn'),
                    onPressed: onAcceptVoiceCall,
                    icon: const Icon(Icons.call_rounded, size: 14),
                    label: Text(
                      kapiTranslate('Accept'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: p.accent,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: SizedBox(
                  height: 32,
                  child: OutlinedButton.icon(
                    key: const Key('kapi_cm_voice_dismiss_btn'),
                    onPressed: onDismissVoiceCall,
                    icon: const Icon(Icons.phone_disabled_rounded, size: 14),
                    label: Text(
                      kapiTranslate('Dismiss'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12),
                    ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: p.danger,
                      side: BorderSide(color: p.dangerBorder),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
        ],
        if (inVoiceCall) ...[
          Row(
            children: [
              Expanded(
                child: GestureDetector(
                  key: const Key('kapi_cm_audio_input_btn'),
                  onTapDown: onSelectAudioInput,
                  child: Container(
                    height: 32,
                    decoration: BoxDecoration(
                      color: p.accentSoft,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: p.accent.withOpacity(0.32)),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.mic_none_rounded,
                            size: 14, color: p.accentText),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            kapiTranslate('Audio Input'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: p.accentText,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: SizedBox(
                  height: 32,
                  child: OutlinedButton.icon(
                    key: const Key('kapi_cm_voice_stop_btn'),
                    onPressed: onCloseVoiceCall,
                    icon: const Icon(Icons.call_end_rounded, size: 14),
                    label: Text(
                      kapiTranslate('Stop voice call'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11.5),
                    ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: p.danger,
                      side: BorderSide(color: p.dangerBorder),
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
        ],
        if (fromSwitch) ...[
          SizedBox(
            height: 32,
            child: OutlinedButton.icon(
              key: const Key('kapi_cm_switch_sides_btn'),
              onPressed: onSwitchBack,
              icon: const Icon(Icons.reply, size: 14),
              label: Text(
                kapiTranslate('Switch Sides'),
                style: const TextStyle(fontSize: 12),
              ),
              style: OutlinedButton.styleFrom(
                foregroundColor: p.textPrimary,
                side: BorderSide(color: p.borderStrong),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(9),
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
        ],
        if (showElevation) ...[
          SizedBox(
            height: 32,
            child: OutlinedButton(
              key: const Key('kapi_cm_elevate_btn'),
              onPressed: onElevate,
              style: OutlinedButton.styleFrom(
                foregroundColor: p.textPrimary,
                side: BorderSide(color: p.borderStrong),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(9),
                ),
              ),
              child: Text(
                kapiTranslate('Elevate'),
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ),
          const SizedBox(height: 6),
        ],
        SizedBox(
          height: 36,
          child: TextButton(
            key: const Key('kapi_cm_disconnect_btn'),
            onPressed: onDisconnect,
            style: TextButton.styleFrom(
              backgroundColor: p.dangerSoft,
              foregroundColor: p.danger,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(9),
                side: BorderSide(color: p.dangerBorder),
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(Icons.link_off_rounded, size: 15),
                const SizedBox(width: 6),
                Text(
                  kapiTranslate('Disconnect'),
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _CmIconSquare extends StatelessWidget {
  final KapiDesktopPalette palette;
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  const _CmIconSquare({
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

class _KapiPermissionChip extends StatelessWidget {
  final KapiDesktopPalette palette;
  final KapiCmPermissionItem item;
  final bool canModify;
  final VoidCallback onTap;

  const _KapiPermissionChip({
    Key? key,
    required this.palette,
    required this.item,
    required this.canModify,
    required this.onTap,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final bg = item.enabled ? palette.accentSoft : palette.subtle;
    final border =
        item.enabled ? palette.accent.withOpacity(0.32) : palette.border;
    final fg = item.enabled ? palette.accentText : palette.textSecondary;

    return Tooltip(
      message:
          '${item.tooltip}: ${kapiTranslate(item.enabled ? 'On' : 'Off')}',
      waitDuration: const Duration(milliseconds: 500),
      child: Opacity(
        opacity: canModify ? 1.0 : 0.65,
        child: Material(
          color: bg,
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: canModify ? onTap : null,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: border),
              ),
              child: Row(
                children: [
                  Icon(item.icon, size: 14, color: fg),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Text(
                      item.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight:
                            item.enabled ? FontWeight.w600 : FontWeight.w500,
                        color: fg,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: item.enabled ? palette.accent : palette.textMuted,
                      shape: BoxShape.circle,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MiniPillIconAction extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final Color color;
  final Color bg;
  final Color border;
  final VoidCallback onTap;

  const _MiniPillIconAction({
    Key? key,
    required this.icon,
    required this.tooltip,
    required this.color,
    required this.bg,
    required this.border,
    required this.onTap,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: Container(
            width: 26,
            height: 26,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: border),
            ),
            child: Icon(icon, size: 14, color: color),
          ),
        ),
      ),
    );
  }
}

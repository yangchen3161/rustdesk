import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/kapi_remote_auto_unlock_dialog.dart';
import 'package:flutter_hbb/common/widgets/kapi_takeover_ui.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/kapi_peer_thumbnail_store.dart';
import 'package:flutter_hbb/models/kapi_privacy_guard.dart';
import 'package:flutter_hbb/mobile/gestures/mac_bottom_dock.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_guide_sheet.dart';
import 'package:flutter_hbb/mobile/gestures/mac_ime_input_bridge.dart';
import 'package:flutter_hbb/mobile/gestures/mac_keyboard_panel.dart';
import 'package:flutter_hbb/mobile/gestures/mac_macro_pad.dart';
import 'package:flutter_hbb/mobile/gestures/mac_orientation_controller.dart';
import 'package:flutter_hbb/mobile/gestures/mac_perf_capsule.dart';
import 'package:flutter_hbb/mobile/gestures/mac_virtual_mouse_overlay.dart';
import 'package:flutter_hbb/mobile/pages/file_manager_page.dart';
import 'package:flutter_hbb/mobile/mobile_background_keepalive.dart';
import 'package:flutter_hbb/mobile/mobile_clipboard_sync.dart';
import 'package:flutter_hbb/mobile/mobile_network_readiness.dart';
import 'package:flutter_hbb/mobile/widgets/floating_mouse.dart';
import 'package:flutter_hbb/mobile/widgets/floating_mouse_widgets.dart';
import 'package:flutter_hbb/mobile/widgets/gesture_help.dart';
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_keyboard_visibility/flutter_keyboard_visibility.dart';
import 'package:flutter_svg/svg.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';

import '../../common.dart';
import '../../common/widgets/overlay.dart';
import '../../common/widgets/dialog.dart';
import '../../common/widgets/remote_input.dart';
import '../../models/input_model.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../../models/shortcut_model.dart';
import '../../utils/image.dart';
import '../../models/state_model.dart';
import '../../models/file_model.dart';
import '../android_session_keepalive.dart';
import '../mobile_adaptive_connect.dart';
import '../mobile_power_keepalive.dart';
import '../widgets/dialog.dart';
import '../widgets/custom_scale_widget.dart';

// Workaround for Android (default input method, Microsoft SwiftKey keyboard) when using physical keyboard.
// When connecting a physical keyboard, `KeyEvent.physicalKey.usbHidUsage` are wrong is using Microsoft SwiftKey keyboard.
// https://github.com/flutter/flutter/issues/159384
// https://github.com/flutter/flutter/issues/159383
void _disableAndroidSoftKeyboard({bool? isKeyboardVisible}) {
  if (isAndroid) {
    if (isKeyboardVisible != true) {
      // `enable_soft_keyboard` will be set to `true` when clicking the keyboard icon, in `openKeyboard()`.
      gFFI.invokeMethod("enable_soft_keyboard", false);
    }
  }
}

Future<void> closeMobileRemoteSession(SessionID sid,
    {required bool lockOnClose}) async {
  if (lockOnClose) {
    try {
      await bind.sessionLockScreen(sessionId: sid);
      // Give the outgoing lock-screen key event time to flush before teardown.
      await Future<void>.delayed(const Duration(milliseconds: 180));
    } catch (_) {}
  }
  await bind.sessionClose(sessionId: sid);
}

bool handleMobileLocalKeyEvent(KeyEvent event,
    {required bool remoteFocused, required InputModel inputModel}) {
  if (event is KeyUpEvent && inputModel.isViewOnly) {
    // View-only skips normal modifier cleanup; stale physical keys would
    // otherwise look like touch selections in the input helper.
    inputModel.handleKeyUpEventModifiers(event);
  }
  if (!remoteFocused &&
      event is KeyUpEvent &&
      const [
        PhysicalKeyboardKey.controlLeft,
        PhysicalKeyboardKey.controlRight,
        PhysicalKeyboardKey.altLeft,
        PhysicalKeyboardKey.altRight,
        PhysicalKeyboardKey.shiftLeft,
        PhysicalKeyboardKey.shiftRight,
        PhysicalKeyboardKey.metaLeft,
        PhysicalKeyboardKey.metaRight,
      ].contains(event.physicalKey)) {
    // Local UI may consume key-ups while the remote input path still owns
    // the modifiers pressed before focus moved.
    inputModel.handleKeyEvent(event);
  }
  return false;
}

LayoutBuilder buildMobileCanvasViewport({
  required CanvasModel canvas,
  required bool Function() isKeyboardPanelOpen,
  required WidgetBuilder builder,
}) {
  return LayoutBuilder(builder: (context, constraints) {
    if (canvas.updateMobileViewportSize(constraints.biggest) &&
        isKeyboardPanelOpen()) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted && isKeyboardPanelOpen()) {
          canvas.clampMobileOffsetToViewport();
        }
      });
    }
    return builder(context);
  });
}

class RemotePage extends StatefulWidget {
  RemotePage(
      {Key? key,
      required this.id,
      this.loginMethod = '',
      this.password,
      this.isSharedPassword,
      this.forceRelay,
      this.kapiJoinMode,
      this.kapiForceTakeover = false})
      : super(key: key);

  final String id;
  final String loginMethod;
  final String? password;
  final bool? isSharedPassword;
  final bool? forceRelay;
  final String? kapiJoinMode;
  final bool kapiForceTakeover;

  @override
  State<RemotePage> createState() => _RemotePageState(id);
}

class _RemotePageState extends State<RemotePage> with WidgetsBindingObserver {
  Timer? _timer;
  bool _showBar = !isWebDesktop;
  bool _showGestureHelp = false;
  bool _wasBackgrounded = false;
  NetworkPathSnapshot _lastNetworkPathSnapshot =
      MobileNetworkReadiness.instance.snapshot.value;
  bool _networkReadinessInitialized = false;
  bool _pendingNetworkHandoverWhileBackgrounded = false;
  String _value = '';
  Orientation? _currentOrientation;
  final _uniqueKey = UniqueKey();
  late final String _keepaliveToken = AndroidSessionKeepalive.nextToken();
  late final List<Worker> _keepaliveWorkers;
  Timer? _iosKeyboardWorkaroundTimer;

  final _blockableOverlayState = BlockableOverlayState();

  final keyboardVisibilityController = KeyboardVisibilityController();
  late final StreamSubscription<bool> keyboardSubscription;
  final FocusNode _mobileFocusNode = FocusNode();
  final FocusNode _physicalFocusNode = FocusNode();
  var _showEdit = false; // use soft keyboard

  Worker? _waylandKeyboardGateWorker;
  bool _waylandKeyboardGateInitialized = false;
  final MacBackNavigationGuard _macBackGuard = MacBackNavigationGuard();
  final MacVirtualKeyboardController _macKeyboardController =
      MacVirtualKeyboardController();
  final GlobalKey _macKeyboardPanelKey = GlobalKey();
  late final FfiMacGestureActionSink _macDockSink;
  bool _macKeyboardPanelOpen = false;
  MacKeyboardTab _macKeyboardTab = MacKeyboardTab.ime;
  bool _landscapePcKeyboardAtTop = false;
  late final MacOrientationController _orientationController;
  int _currentCustomFps = kDefaultFps.toInt();
  String _currentViewStyle = kRemoteViewStyleAdaptive;
  Timer? _orientationSettleTimer;
  final Map<int, ({int width, int height})> _mobileOriginalResByDisplay = {};
  Route<void>? _activeIsolatedFileRoute;
  bool _macLocalDialogInputActive = false;

  bool get _landscapeHandleOnLeft =>
      MacGestureConfigStore.instance.config.landscapeHandleOnLeft;
  final Stopwatch _connectStopwatch = Stopwatch();

  InputModel get inputModel => gFFI.inputModel;
  SessionID get sessionId => gFFI.sessionId;
  late final int? _attemptToken;

  final TextEditingController _textController =
      TextEditingController(text: kMacImeSentinel);
  late final MacImeInputBridge _imeBridge;

  _RemotePageState(String id) {
    initSharedStates(id);
    gFFI.chatModel.voiceCallStatus.value = VoiceCallStatus.notStarted;
    gFFI.dialogManager.loadMobileActionsOverlayVisible();
    _imeBridge = MacImeInputBridge(
      controller: _textController,
      isAllowed: () =>
          inputModel.keyboardInputAllowed &&
          inputModel.keyboardPerm &&
          !inputModel.isViewCamera,
      isInputActive: () => _showEdit,
      focusNode: _mobileFocusNode,
      sendKey: _sendImeKeyAsync,
      captureModifiers: () => inputModel.imeModifiers,
      sendString: _sendImeStringAsync,
      onAutoPairReset: isAndroid ? _openKeyboardUnlocked : null,
    );
    inputModel.mobileIme = _imeBridge;
    inputModel.virtualKeyboardModifiers =
        () => _macKeyboardController.activeModifiers;
    inputModel.consumeVirtualKeyboardModifiers =
        _macKeyboardController.consumeModifiersForAction;
    assert(_value.isEmpty);
  }

  bool _audioMigrationComplete = false;
  late final int _startEpoch;
  bool get _ownsStart => _startEpoch == gFFI.mobileStartEpoch;
  FirstFrameTimeoutRecoveryController? _firstFrameRecovery;
  AdaptiveP2pUpgradeCoordinator? _adaptiveP2pUpgrade;
  KeepaliveResumeReconnectController? _keepaliveResumeReconnect;
  Completer<bool>? _keepaliveHandoffCompleter;
  Future<bool>? _iosKeepaliveReleaseFuture;
  bool? _keepaliveReconnectForceRelayOverride;
  int _openOwnedPopupCount = 0;
  VoidCallback? _adaptiveImageListener;
  final RxBool _adaptiveP2pInputGuarded = false.obs;
  final Map<String, Completer<KapiRemoteAutoUnlockEnrollResult>>
      _kapiRemoteUnlockPending = {};
  int _kapiRemoteUnlockReqSeq = 0;
  bool _kapiRemoteUnlockPromptConsumed = false;
  bool _kapiRemoteUnlockDialogOpen = false;
  KapiRemoteAutoUnlockState? _remoteAutoUnlockState;
  bool _lockScreenBannerDismissed = false;
  Timer? _lockScreenPollTimer;
  Timer? _lockScreenOneShotQueryTimer;
  final KapiMobileLockTapAdvisor _lockTapAdvisor = KapiMobileLockTapAdvisor();
  KapiRemoteAutoUnlockState? _pendingAutoUnlockPromptState;
  Timer? _autoUnlockPromptFallbackTimer;
  final GlobalKey _thumbnailBoundaryKey = GlobalKey();
  Timer? _thumbnailInitialTimer;
  Timer? _thumbnailPeriodicTimer;
  DateTime? _lastThumbnailCapturedAt;
  bool _thumbnailCaptureInFlight = false;
  bool _remoteHostLockedForThumbnail = false;
  bool _closingSessionWithThumbnail = false;
  late final int _thumbnailSessionStoreGen;
  late final String _thumbnailSessionAuthKey;
  late final MobileClipboardSyncController _clipboardSync;
  Future<void> Function()? _beforeMobilePasteHook;

  void _completeKeepaliveHandoff(bool completedCleanly) {
    final completer = _keepaliveHandoffCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete(completedCleanly);
    }
  }

  @override
  void initState() {
    super.initState();
    _thumbnailSessionStoreGen = KapiPeerThumbnailStore.instance.globalGeneration;
    _thumbnailSessionAuthKey = gFFI.userModel.sessionKey;
    final initialGestureCfg = MacGestureConfigStore.instance.config;
    _orientationController = MacOrientationController(
      initialPolicy: initialGestureCfg.orientationPolicy,
    )..addListener(_onOrientationStateChanged);
    unawaited(_orientationController.start());
    _connectStopwatch
      ..reset()
      ..start();
    final peerId = widget.id;
    final peerAudio = KeepalivePeerAudio.forSession(peerId, sessionId,
        currentPeerId: () => gFFI.id);
    final keepalive = MobilePowerKeepalive.instance;
    peerAudio.recoverIfClosed();
    _audioMigrationComplete = parseMigratedAudioPeerIds(
            bind.mainGetLocalOption(key: kOptionMacAudioMigratedPeers))
        .contains(peerId);
    gFFI.start(
      widget.id,
      loginMethod: widget.loginMethod,
      password: widget.password,
      isSharedPassword: widget.isSharedPassword,
      forceRelay: widget.forceRelay,
      kapiJoinMode: widget.kapiJoinMode,
      kapiForceTakeover: widget.kapiForceTakeover,
    );
    unawaited(MobileBackgroundKeepalive.beginSession(sessionId.toString()));
    unawaited(MobileNetworkReadiness.instance.ensureInitialized().whenComplete(() {
      if (!mounted) return;
      _lastNetworkPathSnapshot = MobileNetworkReadiness.instance.snapshot.value;
      _networkReadinessInitialized = true;
    }));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
      if (mounted &&
          gFFI.ffiModel.waitForFirstImage.isTrue &&
          !gFFI.imageModel.hasFrame) {
        gFFI.dialogManager
            .showLoading(translate('Connecting...'), onCancel: closeConnection);
      }
    });
    _startEpoch = gFFI.mobileStartEpoch;
    gFFI.ffiModel.updateEventListener(sessionId, widget.id);
    WakelockManager.enable(_uniqueKey);
    unawaited(AndroidSessionKeepalive.beginSession(_keepaliveToken,
        sessionId: sessionId.toString()));
    bool isStillActive() =>
        mounted && _ownsStart && keepalive.isCurrentOwner(_keepaliveToken);
    _clipboardSync = MobileClipboardSyncController(
      isIOS: isIOS,
      isAndroid: isAndroid,
      sessionId: gFFI.mobileClipboardSessionKey,
      isSessionClipboardReady: () =>
          isStillActive() &&
          bind.sessionGetCommonSync(
                sessionId: sessionId,
                key: kSessionCommonKeyIsTextClipboardReady,
                param: '',
              ) ==
              'true',
      readSentSeq: () =>
          bind.sessionGetCommonSync(
            sessionId: sessionId,
            key: kSessionCommonKeyTextClipboardSentSeq,
            param: '',
          ) ??
          '0',
      sendTextToRemote: (text) => bind.sessionSetCommon(
        sessionId: sessionId,
        key: kSessionCommonKeySyncClipboardText,
        value: text,
      ),
      syncAndroidClipboard: ({required bool force}) async {
        final status = await gFFI.invokeMethodWithResult<String>(
          'try_sync_clipboard_status',
          <String, Object>{'force': force},
        );
        return status ?? 'unavailable';
      },
    );
    _beforeMobilePasteHook = _clipboardSync.ensureSyncedBeforePaste;
    inputModel.onBeforeMobilePaste = _beforeMobilePasteHook;
    final model = gFFI.ffiModel;
    bool supportsCapture() =>
        _ownsStart && model.pi.isSet.isTrue && model.pi.isSupportMultiUiSession;
    List<int> currentDisplays([int? display]) => resolveActiveMobileDisplays(
          // Legacy peers do not implement CaptureDisplays. Audio and the
          // disconnect deadline still apply while their video is streaming.
          isPeerInfoSet: supportsCapture(),
          waitingForFirstImage: model.waitForFirstImage.isTrue,
          currentDisplay: display ?? model.pi.currentDisplay,
          displayCount: model.pi.displays.length,
        );
    keepalive.attachSession(
      token: _keepaliveToken,
      sessionId: sessionId.toString(),
      keepaliveDuration: initialGestureCfg.keepaliveMode.duration,
      getActiveDisplays: currentDisplays,
      getRestoreDisplays: (saved) => resolveMobileRestoreDisplays(
          isPeerInfoSet: supportsCapture(),
          currentDisplay: model.pi.currentDisplay,
          displayCount: model.pi.displays.length,
          savedDisplays: saved),
      pauseVideo: () async {
        if (isStillActive()) {
          await bind.sessionSwitchDisplay(
              isDesktop: false,
              sessionId: sessionId,
              value: encodeMobileDisplayList(const <int>[]));
        }
      },
      resumeVideo: (displays) {
        final display =
            displays.length == 1 ? displays.single : kAllDisplayValue;
        if (model.pi.currentDisplay != display) {
          model.switchToNewDisplay(display, sessionId, widget.id);
        }
        return bind.sessionSwitchDisplay(
          isDesktop: false,
          sessionId: sessionId,
          value: encodeMobileDisplayList(displays),
        );
      },
      refreshVideo: (displays) => Future.wait([
        if (_ownsStart)
          for (final display in displays)
            bind.sessionRefresh(sessionId: sessionId, display: display),
      ]),
      peerAudio: peerAudio,
      canMuteAudio: () => _ownsStart && _audioMigrationComplete,
      getAudioDisabled: () => model.pi.isSet.isTrue && !gFFI.closed
          ? bind.sessionGetToggleOption(
              sessionId: sessionId, arg: 'disable-audio')
          : null,
      toggleAudio: () async {
        if (_ownsStart && !gFFI.closed) {
          await bind.sessionToggleOption(
              sessionId: sessionId, value: 'disable-audio');
          final nowMuted = bind.sessionGetToggleOptionSync(
              sessionId: sessionId, arg: 'disable-audio');
          unawaited(MobileAudioSessionBridge.setRemoteAudioActive(!nowMuted));
        }
      },
      onTimeoutDisconnect: () async {
        if (!isStillActive()) return;
        _firstFrameRecovery?.dispose();
        _firstFrameRecovery = null;
        _adaptiveP2pUpgrade?.dispose();
        _adaptiveP2pUpgrade = null;
        model.waitForImageTimer?.cancel();
        model.waitForImageTimer = null;
        model.cancelPendingRestoreTimer();
        model.cancelPendingReconnectTimer();
        model.resetRestartReconnectState();
        _timer?.cancel();
        _iosKeyboardWorkaroundTimer?.cancel();
        WakelockManager.disable(_uniqueKey);
        gFFI.chatModel.hideChatOverlay();
        gFFI.chatModel.onVoiceCallClosed("End connection");
        _iosKeepaliveReleaseFuture =
            releaseIosBackgroundKeepaliveSession(sessionId.toString());
        final hasAuditDialog =
            gFFI.dialogManager.existing(connEndAuditDialogTag(sessionId));
        if (!hasAuditDialog) {
          gFFI.dialogManager.dismissAll();
        }
        await _restoreMobileAutoFitResolutionsIfNeeded();
        gFFI.closed = true;
        await bind.sessionClose(sessionId: sessionId);
        if (!isStillActive()) return;
        if (hasAuditDialog ||
            gFFI.dialogManager.existing(connEndAuditDialogTag(sessionId))) {
          return;
        }
        _keepaliveResumeReconnect?.onKeepaliveTimedOut();
      },
    );
    model.pauseFollowedDisplay = (display) =>
        isStillActive() &&
        keepalive.notifyDisplayChanged(
            _keepaliveToken, currentDisplays(display));
    void ready(bool _) => keepalive.notifySessionReady(_keepaliveToken);
    _firstFrameRecovery = FirstFrameTimeoutRecoveryController(
      isSessionActive: () => isStillActive() && !gFFI.closed,
      hasFrame: () =>
          gFFI.imageModel.hasFrame || model.waitForFirstImage.isFalse,
      isBlockedByAuthOrPermission: () =>
          !model.waitForImageDialogShow.value ||
          !gFFI.dialogManager.existing('$sessionId-waiting-for-image') ||
          gFFI.dialogManager.existing('$sessionId-on-uac') ||
          gFFI.dialogManager.existing('$sessionId-on-foreground-elevated') ||
          gFFI.dialogManager.existing('$sessionId-wait-uac'),
      onTriggerRelayRecovery: () async {
        if (!isStillActive() || gFFI.closed) return;
        _adaptiveP2pUpgrade?.onReconnectStarted();
        _connectStopwatch
          ..reset()
          ..start();
        gFFI.qualityMonitorModel.beginConnectRound();
        final userLockedRelay = widget.forceRelay == true ||
            bind.mainGetPeerOptionSync(
                    id: widget.id, key: kOptionForceAlwaysRelay) ==
                'Y';
        if (!userLockedRelay) {
          await bind.sessionSetFlutterOption(
              sessionId: sessionId,
              k: kOptionMobileAdaptiveRecoveryRelay,
              v: '1');
        }
        model.waitForImageTimer?.cancel();
        model.waitForImageTimer = null;
        model.waitForFirstImage.value = true;
        model.waitForImageDialogShow.value = true;
        gFFI.dialogManager.showLoading(
          kFirstFrameRecoveryStatusText,
          onCancel: closeConnection,
          tag: '$sessionId-waiting-for-image',
        );
        gFFI.imageModel.advanceDecodeEpoch();
        _clipboardSync.onSessionTransportReset();
        await bind.sessionReconnect(sessionId: sessionId, forceRelay: true);
        if (isStillActive() && !gFFI.closed && model.pi.isSet.isTrue) {
          unawaited(sessionRefreshVideo(sessionId, model.pi));
        }
      },
      onShowDiagnostic: (onRetry, onCancel) {
        if (!isStillActive() || gFFI.closed) return;
        model.waitForImageTimer?.cancel();
        model.waitForImageTimer = null;
        gFFI.dialogManager.dismissByTag('$sessionId-waiting-for-image');
        gFFI.dialogManager.show(
          (setState, close, context) => CustomAlertDialog(
            title: Text(kFirstFrameDiagnosticTitle),
            content: Text(kFirstFrameDiagnosticMessage),
            actions: [
              dialogButton(
                '取消',
                onPressed: () {
                  close();
                  onCancel();
                },
                isOutline: true,
              ),
              dialogButton(
                '重试',
                onPressed: () {
                  close();
                  onRetry();
                },
              ),
            ],
            onCancel: () {
              close();
              onCancel();
            },
          ),
          tag: firstFrameDiagnosticDialogTag(sessionId),
        );
      },
      onManualRetry: () {
        if (!isStillActive() || gFFI.closed) return;
        gFFI.imageModel.advanceDecodeEpoch();
        _adaptiveP2pUpgrade?.onReconnectStarted();
        _connectStopwatch
          ..reset()
          ..start();
        gFFI.qualityMonitorModel.beginConnectRound();
        model.reconnect(gFFI.dialogManager, sessionId, false);
      },
      onCancelSession: closeConnection,
      onRecoveryCancelled: () {
        gFFI.dialogManager
            .dismissByTag(firstFrameDiagnosticDialogTag(sessionId));
      },
    );
    _adaptiveP2pUpgrade = AdaptiveP2pUpgradeCoordinator(
      peerId: widget.id,
      observeAppLifecycle: true,
      isSessionActive: () => isStillActive() && !gFFI.closed,
      isForceRelay: () =>
          widget.forceRelay == true ||
          bind.mainGetPeerOptionSync(
                  id: widget.id, key: kOptionForceAlwaysRelay) ==
              'Y',
      isForegrounded: () =>
          (WidgetsBinding.instance.lifecycleState ??
              AppLifecycleState.resumed) ==
          AppLifecycleState.resumed,
      hasFrame: () =>
          gFFI.imageModel.hasFrame && model.waitForFirstImage.isFalse,
      hasActiveTransferOrVoice: () =>
          gFFI.chatModel.voiceCallStatus.value != VoiceCallStatus.notStarted ||
          gFFI.fileModel.jobController.jobTable.any((job) =>
              job.state == JobState.inProgress || job.state == JobState.none),
      hasOpenDialog: () =>
          _macLocalDialogInputActive ||
          model.waitForImageDialogShow.value ||
          gFFI.dialogManager.existing('$sessionId-waiting-for-image') ||
          gFFI.dialogManager.existing(firstFrameDiagnosticDialogTag(sessionId)) ||
          gFFI.dialogManager.existing('$sessionId-on-uac') ||
          gFFI.dialogManager.existing('$sessionId-on-foreground-elevated'),
      performSilentReconnect: () async {
        if (!isStillActive() || gFFI.closed) return;
        gFFI.imageModel.advanceDecodeEpoch();
        gFFI.inputModel.setRelativeMouseMode(false);
        _clipboardSync.onSessionTransportReset();
        await bind.sessionReconnect(sessionId: sessionId, forceRelay: false);
      },
      onInputGuardChanged: (guarded) {
        if (!mounted || !_ownsStart) return;
        if (guarded) {
          inputModel.resetModifiers();
        }
        inputModel.adaptiveHandoffInputGuarded = guarded;
        inputModel.keyboardInputAllowed = !guarded;
        _adaptiveP2pInputGuarded.value = guarded;
        if (guarded) {
          FocusManager.instance.primaryFocus?.unfocus();
        } else if (!_macLocalDialogInputActive && !_showEdit) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted ||
                !_ownsStart ||
                _adaptiveP2pInputGuarded.value ||
                _macLocalDialogInputActive ||
                _showEdit) {
              return;
            }
            _physicalFocusNode.requestFocus();
          });
        }
      },
      getRenderedFrameSeq: () => gFFI.imageModel.renderedFrameSeq,
      onHandoffTimedOutWithoutFrame: () {
        if (!isStillActive() || gFFI.closed) return;
        gFFI.imageModel.advanceDecodeEpoch();
        _adaptiveP2pUpgrade?.onReconnectStarted();
        gFFI.imageModel.clearImage();
        _connectStopwatch
          ..reset()
          ..start();
        gFFI.qualityMonitorModel.beginConnectRound();
        model.waitForFirstImage.value = true;
        model.waitForImageDialogShow.value = true;
        _firstFrameRecovery?.resetForNewRound();
        model.showConnectedWaitingForImage(
          gFFI.dialogManager,
          sessionId,
          'custom-nook-nocancel-hasclose',
          translate('Connected'),
          kMsgboxTextWaitingForImage,
        );
        if (model.pi.isSet.isTrue) {
          unawaited(sessionRefreshVideo(sessionId, model.pi));
        }
      },
    );
    _keepaliveResumeReconnect = KeepaliveResumeReconnectController(
      isSessionActive: isStillActive,
      onReconnect: () {
        if (!isStillActive()) return false;
        final route = ModalRoute.of(context);
        final nav = route?.navigator ?? Navigator.maybeOf(context);
        if (route == null || nav == null || !route.isActive) return false;
        if (!route.isCurrent) {
          if (_openOwnedPopupCount <= 0) {
            return false;
          }
          final fileRoute = _activeIsolatedFileRoute;
          if (fileRoute != null && fileRoute.isActive) {
            nav.removeRoute(fileRoute);
            _activeIsolatedFileRoute = null;
          }
          nav.popUntil((r) => identical(r, route) || r is! PopupRoute);
          if (!isStillActive() || !route.isActive || !route.isCurrent) {
            return false;
          }
        }
        final handoff = _keepaliveHandoffCompleter ??= Completer<bool>();
        final expectedStartEpoch = _startEpoch;
        final reconnectForceRelay =
            _keepaliveReconnectForceRelayOverride ?? widget.forceRelay;
        // Capture active join mode synchronously BEFORE nav.replace triggers
        // dispose -> closeAttempt -> ffiModel.clear() (which resets kapiJoinMode).
        final reconnectJoinMode =
            gFFI.ffiModel.kapiJoinMode ?? widget.kapiJoinMode;
        nav.replace<void>(
          oldRoute: route,
          newRoute: PageRouteBuilder<void>(
            transitionDuration: Duration.zero,
            reverseTransitionDuration: Duration.zero,
            pageBuilder: (_, __, ___) => KeepaliveReconnectBridgePage(
              waitForTeardown: handoff.future,
              isSuperseded: () => gFFI.mobileStartEpoch != expectedStartEpoch,
              buildTarget: () => RemotePage(
                id: widget.id,
                loginMethod: widget.loginMethod,
                password: widget.password,
                isSharedPassword: widget.isSharedPassword,
                forceRelay: reconnectForceRelay,
                kapiJoinMode: reconnectJoinMode,
              ),
              onCancel: closeConnection,
              onAborted: () {
                if (gFFI.mobileStartEpoch != expectedStartEpoch) return;
                if (nav.mounted && nav.canPop()) return;
                unawaited(SystemChrome.setPreferredOrientations(const []));
                unawaited(SystemChrome.setEnabledSystemUIMode(
                    SystemUiMode.manual,
                    overlays: SystemUiOverlay.values));
                stateGlobal.isInMainPage = true;
              },
              label: translate('Connecting...'),
              cancelLabel: translate('Cancel'),
              backgroundColor: MyTheme.canvasColor,
            ),
          ),
        );
        return true;
      },
    );
    model.onAuditDialogCanceledWhileClosed = ({bool? forceRelay}) {
      if (!isStillActive()) return;
      if (forceRelay != null) {
        _keepaliveReconnectForceRelayOverride = forceRelay;
      }
      _keepaliveResumeReconnect?.onKeepaliveTimedOut();
    };
    model.isFirstFrameDiagnosticActive =
        () => isStillActive() && (_firstFrameRecovery?.isDiagnosticShown ?? false);
    model.onWaitingForImageShown = (dialogManager, sid) {
      if (!isStillActive() || sid != sessionId) return;
      _firstFrameRecovery?.onWaitingForImageShown();
    };
    model.onAdaptiveConnectTimingStages = (evt) {
      if (!isStillActive()) return;
      final direct = evt['direct'] == true || evt['direct']?.toString() == 'true';
      final round = int.tryParse(evt['round']?.toString().trim() ?? '');
      if (round != null &&
          round > 0 &&
          round != _adaptiveP2pUpgrade?.activeRound) {
        // Do NOT advance decodeEpoch here: controlEventChain can deliver
        // connect_timing_stages after the replacement round's first RGBA frame
        // has already started decoding. Departing-round invalidation happens at
        // reconnect initiation boundaries.
        if (_adaptiveP2pUpgrade?.isUpgrading != true &&
            model.waitForFirstImage.isTrue &&
            _firstFrameRecovery?.phase == FirstFrameRecoveryPhase.completed) {
          _firstFrameRecovery?.resetForNewRound();
        }
      }
      _adaptiveP2pUpgrade?.onConnectionReady(direct: direct, round: round);
    };
    model.onAdaptiveP2pUpgradeReady = (evt) {
      if (!isStillActive()) return;
      _adaptiveP2pUpgrade?.handleUpgradeReadyEvent(evt);
    };
    model.onSilentReconnectStarted = () {
      if (!isStillActive()) return;
      _stopRemoteLockQueryTimers();
      _lockTapAdvisor.reset();
      _remoteAutoUnlockState = null;
      _remoteHostLockedForThumbnail = false;
      _lockScreenBannerDismissed = false;
      _abortPendingKapiRemoteUnlockRequests();
      _clipboardSync.onSessionTransportReset();
      gFFI.ffiModel.sessionLiveCustomFps = null;
      _currentCustomFps = kDefaultFps.toInt();
      gFFI.imageModel.advanceDecodeEpoch();
      _adaptiveP2pUpgrade?.onReconnectStarted();
      if (mounted) setState(() {});
    };
    model.onSessionTransportReset = () {
      if (!isStillActive()) return;
      _stopRemoteLockQueryTimers();
      _lockTapAdvisor.reset();
      _remoteAutoUnlockState = null;
      _remoteHostLockedForThumbnail = false;
      _lockScreenBannerDismissed = false;
      _abortPendingKapiRemoteUnlockRequests();
      _clipboardSync.onSessionTransportReset();
      gFFI.ffiModel.sessionLiveCustomFps = null;
      _currentCustomFps = kDefaultFps.toInt();
      if (mounted) setState(() {});
    };
    model.onPeerInfoReceived = () {
      if (!isStillActive()) return;
      unawaited(_clipboardSync.sync(
        trigger: MobileClipboardSyncTrigger.sessionReady,
      ));
    };
    model.onClipboardPermissionChanged = () {
      if (!isStillActive()) return;
      _clipboardSync.onClipboardPermissionMaybeChanged();
    };
    model.onDialogOrErrorShown = () {
      if (!isStillActive()) return;
      _adaptiveP2pUpgrade?.onDialogOrErrorShown();
      _firstFrameRecovery?.onAuthOrPermissionPrompted();
    };
    _remoteAutoUnlockState = model.kapiRemoteAutoUnlockState;
    model.onKapiRemoteAutoUnlockState = (state) {
      if (!isStillActive()) return;
      _handleKapiRemoteAutoUnlockState(state);
    };
    model.onKapiRemoteAutoUnlockEnrollResponse = (result) {
      if (!isStillActive()) return;
      _handleKapiRemoteAutoUnlockEnrollResponse(result);
    };
    _adaptiveImageListener = () {
      if (!isStillActive()) return;
      if (gFFI.imageModel.hasFrame) {
        _firstFrameRecovery?.onFirstFrameArrived();
        _adaptiveP2pUpgrade?.onVideoFrameRendered(
          renderedFrameSeq: gFFI.imageModel.renderedFrameSeq,
        );
        _maybeShowPendingAutoUnlockPrompt();
      }
    };
    gFFI.imageModel.addListener(_adaptiveImageListener!);
    _keepaliveWorkers = [
      ever(model.pi.isSet, (bool isSet) {
        ready(isSet);
        if (isSet &&
            model.waitForImageDialogShow.isTrue &&
            model.waitForFirstImage.isTrue &&
            !gFFI.imageModel.hasFrame) {
          _firstFrameRecovery?.onWaitingForImageShown();
        }
      }),
      ever(model.pi.displays,
          (_) => keepalive.notifySessionReady(_keepaliveToken)),
      ever(model.waitForFirstImage, (bool waiting) {
        ready(waiting);
        handleMobileWaitForFirstImageChanged(
          waiting: waiting,
          firstFrameRecovery: _firstFrameRecovery,
          adaptiveP2pUpgrade: _adaptiveP2pUpgrade,
          connectStopwatch: _connectStopwatch,
          onBeginConnectRound: gFFI.qualityMonitorModel.beginConnectRound,
          waitForImageDialogShow: model.waitForImageDialogShow.isTrue,
          hasFrame: gFFI.imageModel.hasFrame,
        );
        if (!waiting) {
          _maybeShowPendingAutoUnlockPrompt();
          _schedulePeerThumbnailCaptures();
        }
      }),
      ever(model.waitForImageDialogShow, (bool shown) {
        if (!shown) {
          _maybeShowPendingAutoUnlockPrompt();
        }
      }),
    ];
    _physicalFocusNode.requestFocus();
    HardwareKeyboard.instance.addHandler(_handleLocalKeyEvent);
    gFFI.inputModel.listenToMouse(true);
    _attemptToken = gFFI.warmupAttemptToken;
    if (_attemptToken == null) {
      gFFI.qualityMonitorModel.checkShowQualityMonitor(sessionId);
    }
    keyboardSubscription =
        keyboardVisibilityController.onChange.listen(onSoftKeyboardChanged);
    gFFI.chatModel
        .changeCurrentKey(MessageKey(widget.id, ChatModel.clientModeID));
    _blockableOverlayState.applyFfi(gFFI);
    gFFI.imageModel.addCallbackOnFirstImage((String peerId) {
      if (!isStillActive()) return;
      if (_connectStopwatch.isRunning) {
        _connectStopwatch.stop();
        gFFI.qualityMonitorModel.recordFirstFrameConnectMs(
          _connectStopwatch.elapsedMilliseconds,
          round: gFFI.qualityMonitorModel.currentStageRound,
        );
      }
      gFFI.recordingModel
          .updateStatus(bind.sessionGetIsRecording(sessionId: gFFI.sessionId));
      if (gFFI.recordingModel.start) {
        showToast(translate('Automatically record outgoing sessions'));
      }
      if (!_macLocalDialogInputActive) {
        _disableAndroidSoftKeyboard(
            isKeyboardVisible: keyboardVisibilityController.isVisible);
      }
      _maybeShowPendingAutoUnlockPrompt();
      _schedulePeerThumbnailCaptures();
      unawaited(_clipboardSync.sync(
        trigger: MobileClipboardSyncTrigger.sessionReady,
      ));
      final expectedConnId = bind.sessionGetConnSessionId(sessionId: sessionId);
      bool activeForMigration() =>
          mounted &&
          _ownsStart &&
          keepalive.isSessionActiveForAudio(_keepaliveToken) &&
          expectedConnId.isNotEmpty &&
          bind.sessionGetConnSessionId(sessionId: sessionId) == expectedConnId;
      bool audioMuted() => bind.sessionGetToggleOptionSync(
          sessionId: sessionId, arg: 'disable-audio');
      unawaited(ensureSessionPeerDefaultAudioMuted(
        peerId: widget.id,
        isStillActive: activeForMigration,
        currentlyMuted: audioMuted(),
        verifyMuted: audioMuted,
        toggleDisableAudio: () => bind.sessionToggleOption(
            sessionId: sessionId, value: 'disable-audio'),
      ).then((completed) {
        if (!completed || !activeForMigration()) return;
        _audioMigrationComplete = true;
        MobilePowerKeepalive.instance.notifySessionReady(_keepaliveToken);
        unawaited(MobileAudioSessionBridge.setRemoteAudioActive(!audioMuted()));
      }));
      unawaited(_syncInitialSessionDisplayMeta());
      // Seed shortcut action callbacks once the session is ready, so that
      // global keyboard shortcuts work even if the user never opens the
      // toolbar menu. The returned list is intentionally discarded — the
      // side effect of registering callbacks (inside toolbarControls) is
      // what we want here.
      if (mounted) {
        toolbarControls(context, widget.id, gFFI);
        // Mobile has no DesktopTabController, so tab-switch shortcuts will
        // log a no-handler debug line if a user binds one.
        registerSessionShortcutActions(gFFI);
        _registerMobileChatShortcut();
        registerToolbarShortcuts(context, widget.id, gFFI);
        setState(() {});
      }
    });
    WidgetsBinding.instance.addObserver(this);
    _macDockSink = FfiMacGestureActionSink(gFFI);
    MacGestureConfigStore.instance.addListener(_onMacGestureConfigChanged);
    MobileNetworkReadiness.instance.addListener(_onMobileNetworkPathChanged);

    inputModel.keyboardInputAllowed = true;

    // Wayland sessions may use clipboard-based text input on the controlled side.
    // Require explicit user confirmation before allowing soft-keyboard and
    // clipboard-assisted text input. Physical keyboard events are not gated here.
    _waylandKeyboardGateWorker = ever(gFFI.ffiModel.pi.isSet, (bool isSet) {
      if (isSet) {
        _initWaylandKeyboardGateIfNeeded();
      }
    });
    if (gFFI.ffiModel.pi.isSet.value) {
      _initWaylandKeyboardGateIfNeeded();
      unawaited(_clipboardSync.sync(
        trigger: MobileClipboardSyncTrigger.sessionReady,
      ));
    }
  }

  @override
  Future<void> dispose() async {
    if (_adaptiveImageListener != null) {
      gFFI.imageModel.removeListener(_adaptiveImageListener!);
      _adaptiveImageListener = null;
    }
    _firstFrameRecovery?.dispose();
    _firstFrameRecovery = null;
    _adaptiveP2pUpgrade?.dispose();
    _adaptiveP2pUpgrade = null;
    _keepaliveResumeReconnect?.dispose();
    _keepaliveResumeReconnect = null;
    inputModel.adaptiveHandoffInputGuarded = false;
    for (final worker in _keepaliveWorkers) {
      worker.dispose();
    }
    _autoUnlockPromptFallbackTimer?.cancel();
    _autoUnlockPromptFallbackTimer = null;
    _stopRemoteLockQueryTimers();
    _thumbnailInitialTimer?.cancel();
    _thumbnailInitialTimer = null;
    _thumbnailPeriodicTimer?.cancel();
    _thumbnailPeriodicTimer = null;
    _pendingAutoUnlockPromptState = null;
    _abortPendingKapiRemoteUnlockRequests();
    _clipboardSync.dispose();
    final keepalive = MobilePowerKeepalive.instance;
    final owner = keepalive.isCurrentOwner(_keepaliveToken);
    if (owner && _ownsStart) {
      gFFI.ffiModel.pauseFollowedDisplay = null;
      gFFI.ffiModel.onWaitingForImageShown = null;
      gFFI.ffiModel.onAdaptiveConnectTimingStages = null;
      gFFI.ffiModel.onAdaptiveP2pUpgradeReady = null;
      gFFI.ffiModel.isFirstFrameDiagnosticActive = null;
      gFFI.ffiModel.onSilentReconnectStarted = null;
      gFFI.ffiModel.onSessionTransportReset = null;
      gFFI.ffiModel.onPeerInfoReceived = null;
      gFFI.ffiModel.onClipboardPermissionChanged = null;
      gFFI.ffiModel.onAuditDialogCanceledWhileClosed = null;
      gFFI.ffiModel.onKapiRemoteAutoUnlockState = null;
      gFFI.ffiModel.onKapiRemoteAutoUnlockEnrollResponse = null;
    }
    final restore = keepalive.detachSession(_keepaliveToken,
        closed: gFFI.closed || !_ownsStart);
    final native = platformFFI.ffiBind;
    // State.dispose must reach super.dispose synchronously. Only the native
    // close waits when a peer audio preference still needs to be written.
    bool mayClose() => owner && _ownsStart;
    unawaited(AndroidSessionKeepalive.endSession(_keepaliveToken));
    HardwareKeyboard.instance.removeHandler(_handleLocalKeyEvent);
    WidgetsBinding.instance.removeObserver(this);
    MacGestureConfigStore.instance.removeListener(_onMacGestureConfigChanged);
    MobileNetworkReadiness.instance.removeListener(_onMobileNetworkPathChanged);
    _orientationSettleTimer?.cancel();
    _orientationSettleTimer = null;
    _orientationController.removeListener(_onOrientationStateChanged);
    final oriDispose = _orientationController.stopAndDispose(
      restoreSystemOrientations:
          mayClose() && _keepaliveHandoffCompleter == null,
    );
    final shouldRestoreAutoFit = mayClose() &&
        _mobileOriginalResByDisplay.isNotEmpty &&
        !gFFI.closed &&
        !gFFI.ffiModel.viewOnly;
    final pendingAutoFitRestore = shouldRestoreAutoFit
        ? _restoreMobileAutoFitResolutionsIfNeeded(allowWhenClosing: true)
        : null;
    if (mayClose()) {
      unawaited(MobileAudioSessionBridge.setRemoteAudioActive(false));
    }
    final ownsNativeSession = gFFI.isNativeAttemptRegistered(_attemptToken);
    // Close the session up-front. `gFFI.close()` below only calls `sessionClose`
    // after several awaits (canvas save, image update, the `enable_soft_keyboard`
    // platform call), so if the app is backgrounded while this page is disposing,
    // dispose can be suspended before reaching it and the connection is never torn
    // down. The reconnect then re-attaches to the leaked session and is stuck on
    // "Connecting...". Dispatching it here makes teardown happen synchronously on
    // pop; the `sessionClose` in `gFFI.close()` becomes a no-op once removed.
    final sid = sessionId;
    unawaited(MobileBackgroundKeepalive.endSession(sid.toString()));
    gFFI.ffiModel.clearSilentResumeReconnect(leavingSession: true);
    if (ownsNativeSession) {
      unawaited(gFFI.closeRegisteredNativeSession(_attemptToken, () async {
        if (restore != null) await restore;
        if (pendingAutoFitRestore != null) await pendingAutoFitRestore;
        await native.sessionClose(sessionId: sid);
      }));
    } else if (pendingAutoFitRestore != null) {
      unawaited(pendingAutoFitRestore);
    }
    // https://github.com/flutter/flutter/issues/64935
    super.dispose();
    WakelockManager.disable(_uniqueKey);
    unawaited(keyboardSubscription.cancel());
    _waylandKeyboardGateWorker?.dispose();
    _iosKeyboardWorkaroundTimer?.cancel();
    if (!mayClose()) {
      _macKeyboardController.clearModifiers(notify: false);
      if (inputModel.mobileIme == _imeBridge) {
        inputModel.virtualKeyboardModifiers = null;
        inputModel.consumeVirtualKeyboardModifiers = null;
      }
      if (inputModel.onBeforeMobilePaste == _beforeMobilePasteHook) {
        inputModel.onBeforeMobilePaste = null;
      }
      _macKeyboardController.dispose();
      _mobileFocusNode.dispose();
      _physicalFocusNode.dispose();
      _timer?.cancel();
      _completeKeepaliveHandoff(false);
      return;
    }
    gFFI.dialogManager.hideMobileActionsOverlay(store: false);
    gFFI.inputModel.listenToMouse(false);
    gFFI.imageModel.disposeImage();
    gFFI.cursorModel.disposeImages();
    if (inputModel.mobileIme == _imeBridge) {
      inputModel.mobileIme = null;
      inputModel.virtualKeyboardModifiers = null;
      inputModel.consumeVirtualKeyboardModifiers = null;
    }
    if (inputModel.onBeforeMobilePaste == _beforeMobilePasteHook) {
      inputModel.onBeforeMobilePaste = null;
    }
    _macKeyboardController.clearModifiers(notify: false);
    _macKeyboardController.dispose();
    _imeBridge.dispose();
    await gFFI.invokeMethod("enable_soft_keyboard", true);
    _textController.dispose();
    _mobileFocusNode.dispose();
    _physicalFocusNode.dispose();
    if (!mayClose()) {
      _timer?.cancel();
      _completeKeepaliveHandoff(false);
      return;
    }
    clearWaylandKeyboardPromptSuppressedForConnection(sessionId.toString());
    inputModel.keyboardInputAllowed = true;
    await gFFI.closeAttempt(closeSession: true, attemptToken: _attemptToken);
    _timer?.cancel();
    if (!mayClose()) {
      _completeKeepaliveHandoff(false);
      return;
    }
    gFFI.dialogManager.dismissAll();
    if (_keepaliveHandoffCompleter == null) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
          overlays: SystemUiOverlay.values);
    }
    if (!mayClose()) {
      _completeKeepaliveHandoff(false);
      return;
    }
    removeSharedStates(widget.id);
    gFFI.chatModel.onVoiceCallClosed("End connection");
    final iosRelease = _iosKeepaliveReleaseFuture;
    _iosKeepaliveReleaseFuture = null;
    await oriDispose;
    final iosReleased = iosRelease == null ? true : await iosRelease;
    if (!mayClose() || !iosReleased) {
      _completeKeepaliveHandoff(false);
      return;
    }
    _completeKeepaliveHandoff(true);
  }

  bool _hasActiveTransferOrVoiceForHandover() =>
      gFFI.chatModel.voiceCallStatus.value != VoiceCallStatus.notStarted ||
      gFFI.fileModel.jobController.jobTable.any((job) =>
          job.state == JobState.inProgress || job.state == JobState.none);

  bool _canSilentHandoverReconnect() =>
      !_hasActiveTransferOrVoiceForHandover() &&
      bind.sessionGetCommonSync(
            sessionId: sessionId,
            key: kSessionCommonKeyCanSilentHandoverReconnect,
            param: '',
          ) ==
          'true';

  bool _canTriggerNetworkHandoverNow() =>
      mounted &&
      _ownsStart &&
      MobilePowerKeepalive.instance.isCurrentOwner(_keepaliveToken) &&
      !gFFI.closed &&
      !_macLocalDialogInputActive &&
      !gFFI.dialogManager.hasOpenDialogs &&
      _keepaliveResumeReconnect?.isSuspendedInBackground != true &&
      _keepaliveResumeReconnect?.hasTriggeredReconnect != true &&
      _adaptiveP2pUpgrade?.isUpgrading != true &&
      gFFI.ffiModel.isMobileSessionLiveForHandover &&
      _canSilentHandoverReconnect();

  void _onMobileNetworkPathChanged() {
    final previous = _lastNetworkPathSnapshot;
    final current = MobileNetworkReadiness.instance.snapshot.value;
    _lastNetworkPathSnapshot = current;
    if (!_networkReadinessInitialized) {
      return;
    }
    if (!current.satisfied || !mounted || !_ownsStart || gFFI.closed) {
      _pendingNetworkHandoverWhileBackgrounded = false;
      return;
    }
    if (!shouldTriggerImmediateNetworkHandover(
      previous: previous,
      current: current,
    )) {
      return;
    }
    if (_wasBackgrounded) {
      if (_keepaliveResumeReconnect?.isSuspendedInBackground != true &&
          _keepaliveResumeReconnect?.hasTriggeredReconnect != true &&
          !_macLocalDialogInputActive &&
          !gFFI.dialogManager.hasOpenDialogs &&
          gFFI.ffiModel.isMobileSessionLiveForHandover &&
          _canSilentHandoverReconnect()) {
        _pendingNetworkHandoverWhileBackgrounded = true;
      } else {
        _pendingNetworkHandoverWhileBackgrounded = false;
      }
      return;
    }
    if (_canTriggerNetworkHandoverNow()) {
      gFFI.ffiModel.triggerMobileNetworkHandoverReconnect(
        sessionId,
        widget.id,
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive) {
      unawaited(_capturePeerThumbnail(
        force: false,
        readbackBudget: const Duration(milliseconds: 180),
      ));
    }
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _wasBackgrounded = true;
      _stopRemoteLockQueryTimers();
      gFFI.ffiModel.markMobileBackgrounded();
    }
    if (state == AppLifecycleState.resumed) {
      trySyncClipboard();
      // Proactively request a fresh video frame on foreground resume: if the
      // transport survived background suspension we get an immediate keyframe,
      // and if the OS tore down the socket it accelerates failure detection.
      final hadPendingHandover = _pendingNetworkHandoverWhileBackgrounded;
      _pendingNetworkHandoverWhileBackgrounded = false;
      if (_wasBackgrounded) {
        _wasBackgrounded = false;
        gFFI.ffiModel.markMobileForegroundResumed();
      }
      if (hadPendingHandover &&
          MobileNetworkReadiness.instance.isSatisfied &&
          _canTriggerNetworkHandoverNow() &&
          gFFI.ffiModel.triggerMobileNetworkHandoverReconnect(
            sessionId,
            widget.id,
          )) {
        return;
      }
      if (gFFI.ffiModel.pi.isSet.isTrue &&
          gFFI.ffiModel.waitForFirstImage.isFalse) {
        sessionRefreshVideo(sessionId, gFFI.ffiModel.pi);
        _queryKapiRemoteAutoUnlockState();
        _syncRemoteLockPollTimer(_remoteHostLockedForThumbnail);
      }
    }
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (!mounted || !_useMacUnifiedChrome()) {
      return;
    }
    final canvas = gFFI.canvasModel;
    canvas.updateSize();
    if (!_macKeyboardPanelOpen) {
      if (canvas.isMobileCanvasChanged) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _macKeyboardPanelOpen) return;
          gFFI.canvasModel.clampMobileOffsetToViewport(recenterIfFits: true);
        });
      }
      return;
    }
    final tab = _macKeyboardTab;
    final previousWidth = canvas.liveViewportSize.width;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_macKeyboardPanelOpen || _macKeyboardTab != tab) return;
      if (tab == MacKeyboardTab.pcKeyboard ||
          canvas.isMobileCanvasChanged ||
          canvas.liveViewportSize.width != previousWidth) {
        canvas.clampMobileOffsetToViewport();
      }
    });
    final view = View.maybeOf(context);
    if (view == null) return;
    final mediaData = MediaQueryData.fromView(view);
    final orientation = mediaData.orientation;
    final bottomSafe =
        math.max(mediaData.padding.bottom, mediaData.viewPadding.bottom);
    _syncMobileKeyboardOverscroll(
      orientation: orientation,
      viewInsetBottom: mediaData.viewInsets.bottom,
      viewportHeight: mediaData.size.height,
      bottomSafeInset: bottomSafe,
    );
    if (_macKeyboardTab == MacKeyboardTab.pcKeyboard) {
      if (orientation == Orientation.landscape &&
          !_landscapePcKeyboardAtTop &&
          !canvas.isMobileCanvasChanged) {
        final overlayHeight = _landscapeKeyboardOverlayHeight(
          orientation,
          viewInsetBottom: mediaData.viewInsets.bottom,
          viewportHeight: mediaData.size.height,
          bottomSafeInset: bottomSafe,
        );
        gFFI.canvasModel.mobileFocusCanvasCursor(
          extraBottomInset: overlayHeight,
          overlayBottomHeight: overlayHeight,
          ignoreSystemBottomInset: true,
          skipIfUserChanged: true,
          delay: const Duration(milliseconds: 35),
        );
      }
      return;
    }
    if (!canvas.isMobileCanvasChanged && mediaData.viewInsets.bottom > 0) {
      // Re-run vertical avoidance once Android's IME animation expands
      // viewInsets.bottom to its final height.
      gFFI.canvasModel.mobileFocusCanvasCursor(
        extraBottomInset: MacKeyboardPanel.imePanelHeightFor(
          orientation,
          showShortcutBar: true,
        ),
        overlayBottomHeight: _landscapeKeyboardOverlayHeight(
          orientation,
          viewInsetBottom: mediaData.viewInsets.bottom,
          viewportHeight: mediaData.size.height,
          bottomSafeInset: bottomSafe,
        ),
        ignoreSystemBottomInset: orientation == Orientation.landscape,
        skipIfUserChanged: true,
        delay: const Duration(milliseconds: 35),
      );
    }
  }

  // For client side
  // When switching from another app to this app, sync local clipboard text.
  void trySyncClipboard() {
    unawaited(_clipboardSync.sync(
      trigger: MobileClipboardSyncTrigger.foregroundResume,
    ));
  }

  bool _shouldGateKeyboardForWayland() {
    if (!(isAndroid || isIOS)) return false;
    final pi = gFFI.ffiModel.pi;
    return pi.platform == kPeerPlatformLinux && pi.isWayland;
  }

  void _initWaylandKeyboardGateIfNeeded() {
    if (!mounted) return;
    if (_waylandKeyboardGateInitialized) return;
    if (!_shouldGateKeyboardForWayland()) return;

    _waylandKeyboardGateInitialized = true;

    final allowWaylandKeyboard =
        mainGetPeerBoolOptionSync(widget.id, kPeerOptionAllowWaylandKeyboard);
    if (!shouldShowWaylandKeyboardPrompt(
      connectionId: sessionId.toString(),
      isWaylandPeer: _shouldGateKeyboardForWayland(),
      allowWaylandKeyboardRemembered: allowWaylandKeyboard,
    )) {
      inputModel.keyboardInputAllowed = true;
      return;
    }

    inputModel.keyboardInputAllowed = false;

    // Ensure soft keyboard is not active before user confirms.
    _showEdit = false;
    gFFI.invokeMethod("enable_soft_keyboard", false);
    _mobileFocusNode.unfocus();
    _physicalFocusNode.requestFocus();
    setState(() {});
  }

  // to-do: It should be better to use transparent color instead of the bgColor.
  // But for now, the transparent color will cause the canvas to be white.
  // I'm sure that the white color is caused by the Overlay widget in BlockableOverlay.
  // But I don't know why and how to fix it.
  Widget emptyOverlay(Color bgColor) {
    final thumbMeta = !isWeb
        ? KapiPeerThumbnailStore.instance.thumbnailFor(widget.id)
        : null;
    final hasThumb = thumbMeta != null && thumbMeta.filePath.isNotEmpty;
    return BlockableOverlay(
      /// the Overlay key will be set with _blockableOverlayState in BlockableOverlay
      /// see override build() in [BlockableOverlay]
      state: _blockableOverlayState,
      underlying: Container(
        color: bgColor,
        child: hasThumb
            ? Stack(
                fit: StackFit.expand,
                children: [
                  ImageFiltered(
                    imageFilter: ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                    child: Image.file(
                      io.File(thumbMeta.filePath),
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                      errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                    ),
                  ),
                  Container(color: Colors.black.withOpacity(0.45)),
                ],
              )
            : null,
      ),
    );
  }

  void onSoftKeyboardChanged(bool visible) {
    // While a local Flutter modal dialog (e.g. OS password input) owns the IME,
    // do not toggle Android's FLAG_ALT_FOCUSABLE_IM or steal focus back to
    // `_mobileFocusNode`.
    if (_macLocalDialogInputActive) {
      return;
    }
    final useUnified = _useMacUnifiedChrome();
    if (!visible) {
      if (_remoteHostLockedForThumbnail) {
        _scheduleOneShotLockQuery(const Duration(milliseconds: 600));
      }
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
      // [pi.version.isNotEmpty] -> check ready or not, avoid login without soft-keyboard
      if (gFFI.chatModel.chatWindowOverlayEntry == null &&
          gFFI.ffiModel.pi.version.isNotEmpty) {
        gFFI.invokeMethod("enable_soft_keyboard", false);
      }
      if (useUnified &&
          _macKeyboardPanelOpen &&
          _macKeyboardTab == MacKeyboardTab.ime &&
          _showEdit) {
        _macKeyboardPanelOpen = false;
        _landscapePcKeyboardAtTop = false;
        _showEdit = false;
        _macKeyboardController.clearModifiers(notify: false);
        gFFI.canvasModel.setMobileBottomOverscroll(0.0, clampNow: true);
        gFFI.canvasModel.restoreMobileOffsetAfterSoftKeyboard();
      }

      // Workaround for iOS: physical keyboard input fails after virtual keyboard is hidden
      // https://github.com/flutter/flutter/issues/39900
      // https://github.com/rustdesk/rustdesk/discussions/11843#discussioncomment-13499698 - Virtual keyboard issue
      if (isIOS) {
        _iosKeyboardWorkaroundTimer?.cancel();
        _iosKeyboardWorkaroundTimer = Timer(Duration(milliseconds: 100), () {
          if (!mounted ||
              _macLocalDialogInputActive ||
              gFFI.chatModel.inputNode.hasFocus) {
            return;
          }
          _physicalFocusNode.unfocus();
          _iosKeyboardWorkaroundTimer = Timer(Duration(milliseconds: 50), () {
            if (!mounted ||
                _macLocalDialogInputActive ||
                gFFI.chatModel.inputNode.hasFocus) {
              return;
            }
            _physicalFocusNode.requestFocus();
          });
        });
      }
    } else {
      _iosKeyboardWorkaroundTimer?.cancel();
      _iosKeyboardWorkaroundTimer = null;
      _timer?.cancel();
      _timer = Timer(kMobileDelaySoftKeyboardFocus, () {
        if (!mounted || _macLocalDialogInputActive || !_showEdit) return;
        // Keep system bars hidden in landscape Mac mode so SafeArea horizontal
        // insets do not jump sideways when opening the IME.
        final isLandscape =
            MediaQuery.orientationOf(context) == Orientation.landscape;
        if (!(useUnified && isLandscape)) {
          SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
              overlays: SystemUiOverlay.values);
        }
        _mobileFocusNode.requestFocus();
      });
      if (useUnified &&
          _macKeyboardPanelOpen &&
          _macKeyboardTab == MacKeyboardTab.ime) {
        final view = View.maybeOf(context);
        final mediaData =
            view != null ? MediaQueryData.fromView(view) : MediaQuery.of(context);
        final orientation = mediaData.orientation;
        final bottomSafe =
            math.max(mediaData.padding.bottom, mediaData.viewPadding.bottom);
        _syncMobileKeyboardOverscroll(
          orientation: orientation,
          viewInsetBottom: mediaData.viewInsets.bottom,
          viewportHeight: mediaData.size.height,
          bottomSafeInset: bottomSafe,
        );
        gFFI.canvasModel.mobileFocusCanvasCursor(
          extraBottomInset: MacKeyboardPanel.imePanelHeightFor(
            orientation,
            showShortcutBar: true,
          ),
          overlayBottomHeight: _landscapeKeyboardOverlayHeight(
            orientation,
            viewInsetBottom: mediaData.viewInsets.bottom,
            viewportHeight: mediaData.size.height,
            bottomSafeInset: bottomSafe,
          ),
          ignoreSystemBottomInset: orientation == Orientation.landscape,
          skipIfUserChanged: true,
        );
      }
    }
    // update for Scaffold
    setState(() {});
    if (!visible) _imeBridge.flushPending();
  }

  Future<void> _sendImeKeyAsync(
      String keyName, MacImeModifiers modifiers) async {
    if (!inputModel.keyboardInputAllowed ||
        !inputModel.keyboardPerm ||
        inputModel.isViewCamera) {
      return;
    }
    await bind.sessionInputKey(
      sessionId: sessionId,
      name: keyName,
      down: false,
      press: true,
      alt: modifiers.alt,
      ctrl: modifiers.ctrl,
      shift: modifiers.shift,
      command: modifiers.command,
    );
    if (modifiers.alt || modifiers.ctrl || modifiers.shift || modifiers.command) {
      inputModel.consumeVirtualKeyboardModifiers?.call();
    }
  }

  Future<void> _sendImeStringAsync(String text) async {
    if (!inputModel.keyboardInputAllowed ||
        !inputModel.keyboardPerm ||
        inputModel.isViewCamera) {
      return;
    }
    await bind.sessionInputString(sessionId: sessionId, value: text);
  }

  void openKeyboard() {
    final allowWaylandKeyboard =
        mainGetPeerBoolOptionSync(widget.id, kPeerOptionAllowWaylandKeyboard);
    if (shouldShowWaylandKeyboardPrompt(
      connectionId: sessionId.toString(),
      isWaylandPeer: _shouldGateKeyboardForWayland(),
      allowWaylandKeyboardRemembered: allowWaylandKeyboard,
    )) {
      inputModel.keyboardInputAllowed = false;
      showWaylandKeyboardInputWarningDialog(
        id: widget.id,
        connectionId: sessionId.toString(),
        ffi: gFFI,
        onEnable: () async {
          _openKeyboardUnlocked();
        },
      );
      return;
    }
    _openKeyboardUnlocked();
  }

  void _openKeyboardUnlocked() {
    inputModel.keyboardInputAllowed = true;
    gFFI.invokeMethod("enable_soft_keyboard", true);
    _imeBridge.flushPending();
    _imeBridge.reset();
    setState(() => _showEdit = false);
    _timer?.cancel();
    _timer = Timer(kMobileDelaySoftKeyboard, () {
      if (!mounted || _macLocalDialogInputActive) return;
      // show now, and sleep a while to requestFocus to
      // make sure edit ready, so that keyboard won't show/hide/show/hide happen
      setState(() => _showEdit = true);
      _timer?.cancel();
      _timer = Timer(kMobileDelaySoftKeyboardFocus, () {
        if (!mounted || _macLocalDialogInputActive || !_showEdit) return;
        final isLandscape =
            MediaQuery.orientationOf(context) == Orientation.landscape;
        if (!(_useMacUnifiedChrome() && isLandscape)) {
          SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
              overlays: SystemUiOverlay.values);
        }
        _mobileFocusNode.requestFocus();
      });
    });
  }

  void _onMacGestureConfigChanged() {
    if (!mounted) return;
    final cfg = MacGestureConfigStore.instance.config;
    if (_orientationController.policy != cfg.orientationPolicy) {
      unawaited(_orientationController.setPolicy(cfg.orientationPolicy));
    }
    if (gFFI.ffiModel.pi.isSet.isTrue && !gFFI.closed) {
      final currentSwap = bind.sessionGetToggleOptionSync(
          sessionId: sessionId, arg: 'allow_swap_key');
      if (currentSwap != cfg.swapCtrlCmd) {
        unawaited(bind.sessionToggleOption(
            sessionId: sessionId, value: 'allow_swap_key'));
      }
    }
    setState(() {});
  }

  void _onOrientationStateChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _syncInitialSessionDisplayMeta() async {
    if (!mounted || gFFI.closed) return;
    try {
      final quality =
          await bind.sessionGetImageQuality(sessionId: sessionId) ??
              kRemoteImageQualityBalanced;
      final fpsStr =
          await bind.sessionGetOption(sessionId: sessionId, arg: 'custom-fps');
      final effectiveFps = resolveEffectiveSessionFps(
        imageQuality: quality,
        customFpsOption: fpsStr,
        liveSessionFps: gFFI.ffiModel.sessionLiveCustomFps,
      );
      final style = await bind.sessionGetViewStyle(sessionId: sessionId);
      final cfg = MacGestureConfigStore.instance.config;
      final currentSwap = bind.sessionGetToggleOptionSync(
          sessionId: sessionId, arg: 'allow_swap_key');
      if (currentSwap != cfg.swapCtrlCmd && !gFFI.closed) {
        unawaited(bind.sessionToggleOption(
            sessionId: sessionId, value: 'allow_swap_key'));
      }
      if (!mounted) return;
      setState(() {
        _currentCustomFps = effectiveFps;
        if (style != null && style.isNotEmpty) {
          _currentViewStyle = style;
        }
      });
      _maybeApplyMobileAutoFitResolution(MediaQuery.orientationOf(context));
    } catch (_) {}
  }

  Future<void> _restoreMobileAutoFitResolutionsIfNeeded({
    bool allowWhenClosing = false,
  }) async {
    if (_mobileOriginalResByDisplay.isEmpty) return;
    if ((!allowWhenClosing && gFFI.closed) || gFFI.ffiModel.viewOnly) {
      _mobileOriginalResByDisplay.clear();
      return;
    }
    final entries = _mobileOriginalResByDisplay.entries.toList(growable: false);
    _mobileOriginalResByDisplay.clear();
    var restoredAny = false;
    for (final entry in entries) {
      try {
        await bind.sessionChangeResolution(
          sessionId: sessionId,
          display: entry.key,
          width: entry.value.width,
          height: entry.value.height,
        );
        restoredAny = true;
      } catch (_) {}
    }
    if (restoredAny) {
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }
  }

  void _maybeApplyMobileAutoFitResolution(Orientation orientation) {
    if (!mounted ||
        gFFI.closed ||
        gFFI.ffiModel.viewOnly ||
        !gFFI.ffiModel.keyboard) {
      return;
    }
    final cfg = MacGestureConfigStore.instance.config;
    if (!cfg.autoFitRemoteResolution) return;
    if (orientation != Orientation.landscape) return;
    final pi = gFFI.ffiModel.pi;
    final joinMode = gFFI.ffiModel.kapiJoinMode ?? widget.kapiJoinMode;
    if (joinMode == KapiJoinMode.viewOnly.wireValue ||
        joinMode == KapiJoinMode.coConnect.wireValue) {
      return;
    }
    final dispIdx = pi.currentDisplay;
    if (dispIdx == kAllDisplayValue ||
        dispIdx < 0 ||
        dispIdx >= pi.displays.length ||
        pi.resolutions.isEmpty) {
      return;
    }
    final disp = pi.displays[dispIdx];
    final mq = MediaQuery.of(context);
    final target = computeMobileAutoFitResolution(
      logicalScreenSize: mq.size,
      devicePixelRatio: mq.devicePixelRatio,
      candidates: pi.resolutions,
      peerIsMacOS: pi.platform == kPeerPlatformMacOS,
      isVirtualDisplay: disp.isVirtualDisplayResolution,
      hostScale: disp.scale,
    );
    if (target == null) return;
    if (disp.width == target.width && disp.height == target.height) {
      return;
    }
    if (disp.originalWidth > 0 && disp.originalHeight > 0) {
      _mobileOriginalResByDisplay.putIfAbsent(
        dispIdx,
        () => (width: disp.originalWidth, height: disp.originalHeight),
      );
    }
    unawaited(bind.sessionChangeResolution(
      sessionId: sessionId,
      display: dispIdx,
      width: target.width,
      height: target.height,
    ));
  }

  void _openInSessionFileTransfer() {
    if (!mounted || gFFI.closed || _activeIsolatedFileRoute != null) return;
    if (gFFI.ffiModel.permissions['file'] == false) {
      showToast('当前连接未开启文件传输权限');
      return;
    }
    if (_macKeyboardPanelOpen) {
      _closeMacKeyboardPanel();
    }
    final connToken = bind.sessionGetConnToken(sessionId: sessionId);
    final route = MaterialPageRoute<void>(
      builder: (_) => FileManagerPage(
        id: widget.id,
        loginMethod: widget.loginMethod,
        password: widget.password,
        isSharedPassword: widget.isSharedPassword,
        connToken:
            connToken != null && connToken.isNotEmpty ? connToken : null,
        forceRelay: widget.forceRelay,
        isolatedSession: true,
      ),
    );
    _activeIsolatedFileRoute = route;
    _openOwnedPopupCount++;
    unawaited(SystemChrome.setEnabledSystemUIMode(
      SystemUiMode.manual,
      overlays: SystemUiOverlay.values,
    ));
    unawaited(() async {
      try {
        await Navigator.of(context).push(route);
      } finally {
        if (identical(_activeIsolatedFileRoute, route)) {
          _activeIsolatedFileRoute = null;
        }
        _openOwnedPopupCount--;
        if (mounted && _ownsStart) {
          if (gFFI.closed &&
              !gFFI.dialogManager.existing(connEndAuditDialogTag(sessionId))) {
            _keepaliveResumeReconnect?.onKeepaliveTimedOut();
          } else if (!gFFI.closed && !_showEdit) {
            unawaited(SystemChrome.setEnabledSystemUIMode(
              SystemUiMode.manual,
              overlays: [],
            ));
          }
        }
      }
    }());
  }

  void _applyCustomFps(int fps) {
    final clamped = fps.clamp(kMinFps.toInt(), kMaxFps.toInt());
    gFFI.ffiModel.sessionLiveCustomFps = clamped;
    setState(() => _currentCustomFps = clamped);
    unawaited(bind.sessionSetCustomFps(sessionId: sessionId, fps: clamped));
    showToast('目标帧率已切换为 ${clamped}fps');
  }

  void _applyViewStyle(String style) {
    setState(() => _currentViewStyle = style);
    unawaited(bind
        .sessionSetViewStyle(sessionId: sessionId, value: style)
        .then((_) => gFFI.canvasModel.updateViewStyle()));
  }

  bool _isMacGestureActive() {
    if (!isMobile ||
        gFFI.ffiModel.isPeerAndroid ||
        gFFI.ffiModel.viewOnly ||
        !gFFI.ffiModel.keyboard) {
      return false;
    }
    return MacGestureConfigStore.instance.config
        .isEffectiveForPeer(gFFI.ffiModel.pi.platform);
  }

  bool _useMacUnifiedChrome() {
    if (!isMobile ||
        gFFI.ffiModel.isPeerAndroid ||
        gFFI.ffiModel.pi.isSet.isFalse ||
        gFFI.ffiModel.waitForFirstImage.isTrue) {
      return false;
    }
    final cfg = MacGestureConfigStore.instance.config;
    return cfg.showFloatingCapsule &&
        cfg.isEffectiveForPeer(gFFI.ffiModel.pi.platform);
  }

  bool _shouldHideLegacyCursorPaint() {
    return _isMacGestureActive() &&
        !inputModel.isPhysicalMouse.value &&
        !inputModel.relativeMouseMode.value &&
        MacGestureConfigStore.instance.config.shouldHideLegacyArrow;
  }

  void _hideSystemImeOnly() {
    _timer?.cancel();
    _showEdit = false;
    gFFI.invokeMethod("enable_soft_keyboard", false);
    _mobileFocusNode.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(SystemChannels.textInput.invokeMethod('TextInput.hide'));
    _physicalFocusNode.requestFocus();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
  }

  MediaQueryData _liveKeyboardMediaData() {
    final view = View.maybeOf(context);
    return view != null ? MediaQueryData.fromView(view) : MediaQuery.of(context);
  }

  double _landscapeKeyboardOverlayHeight(
    Orientation orientation, {
    double? viewInsetBottom,
    double? viewportHeight,
    double? bottomSafeInset,
  }) {
    if (!_macKeyboardPanelOpen || orientation != Orientation.landscape) {
      return 0.0;
    }
    MediaQueryData? liveMedia;
    MediaQueryData readLive() => liveMedia ??= _liveKeyboardMediaData();
    if (_macKeyboardTab == MacKeyboardTab.ime) {
      final imeInset = viewInsetBottom ?? readLive().viewInsets.bottom;
      return imeInset +
          MacKeyboardPanel.imePanelHeightFor(
            orientation,
            showShortcutBar: true,
          );
    }
    if (_landscapePcKeyboardAtTop) {
      return 0.0;
    }
    final screenH = viewportHeight ?? readLive().size.height;
    final bottomSafe = bottomSafeInset ??
        math.max(readLive().padding.bottom, readLive().viewPadding.bottom);
    return MacKeyboardPanel.estimatedPcKeyboardHeight(
      orientation,
      bottomSafeInset: bottomSafe,
      viewportHeight: screenH,
    );
  }

  void _syncMobileKeyboardOverscroll({
    Orientation? orientation,
    double? viewInsetBottom,
    double? viewportHeight,
    double? bottomSafeInset,
    bool clampNow = true,
  }) {
    final resolvedOrientation = orientation ?? MediaQuery.orientationOf(context);
    final overlayHeight = _landscapeKeyboardOverlayHeight(
      resolvedOrientation,
      viewInsetBottom: viewInsetBottom,
      viewportHeight: viewportHeight,
      bottomSafeInset: bottomSafeInset,
    );
    final overscroll = mobileKeyboardBottomOverscroll(
      isKeyboardPanelOpen: _macKeyboardPanelOpen,
      isImeTab: _macKeyboardTab == MacKeyboardTab.ime,
      isLandscape: resolvedOrientation == Orientation.landscape,
      landscapeOverlayHeight: overlayHeight,
    );
    gFFI.canvasModel.setMobileBottomOverscroll(overscroll, clampNow: clampNow);
  }

  void _openMacKeyboardPanel({MacKeyboardTab? tab}) {
    final targetTab = tab ?? _macKeyboardTab;
    final wasOpen = _macKeyboardPanelOpen;
    final liveMedia = _liveKeyboardMediaData();
    final orientation = liveMedia.orientation;
    final viewportHeight = liveMedia.size.height;
    final bottomSafe =
        math.max(liveMedia.padding.bottom, liveMedia.viewPadding.bottom);
    if (!wasOpen) {
      gFFI.canvasModel.saveMobileOffsetBeforeSoftKeyboard();
      gFFI.canvasModel.isMobileCanvasChanged = false;
    }
    if (targetTab == MacKeyboardTab.pcKeyboard) {
      _hideSystemImeOnly();
    } else {
      _macKeyboardController.clearModifiers();
    }
    setState(() {
      _macKeyboardPanelOpen = true;
      _macKeyboardTab = targetTab;
      _showGestureHelp = false;
    });
    _syncMobileKeyboardOverscroll(
      orientation: orientation,
      viewInsetBottom: liveMedia.viewInsets.bottom,
      viewportHeight: viewportHeight,
      bottomSafeInset: bottomSafe,
      clampNow: targetTab != MacKeyboardTab.pcKeyboard,
    );
    if (targetTab == MacKeyboardTab.ime) {
      openKeyboard();
      gFFI.canvasModel.mobileFocusCanvasCursor(
        extraBottomInset: MacKeyboardPanel.imePanelHeightFor(
          orientation,
          showShortcutBar: true,
        ),
        overlayBottomHeight: _landscapeKeyboardOverlayHeight(
          orientation,
          viewInsetBottom: liveMedia.viewInsets.bottom,
          viewportHeight: viewportHeight,
          bottomSafeInset: bottomSafe,
        ),
        ignoreSystemBottomInset: orientation == Orientation.landscape,
        skipIfUserChanged: true,
      );
    } else if (orientation == Orientation.landscape &&
        _landscapePcKeyboardAtTop) {
      gFFI.canvasModel.cancelPendingMobileCursorFocus();
      gFFI.canvasModel.clampMobileOffsetToViewport();
    } else {
      final estimatedHeight = MacKeyboardPanel.estimatedPcKeyboardHeight(
        orientation,
        bottomSafeInset: bottomSafe,
        viewportHeight: viewportHeight,
      );
      gFFI.canvasModel.focusAfterPcKeyboardLayout(
        isPcKeyboardOpen: () =>
            mounted &&
            _macKeyboardPanelOpen &&
            _macKeyboardTab == MacKeyboardTab.pcKeyboard &&
            !(orientation == Orientation.landscape &&
                _landscapePcKeyboardAtTop),
        estimatedPanelHeight: estimatedHeight,
        overlayBottomHeight: (orientation == Orientation.landscape &&
                !_landscapePcKeyboardAtTop)
            ? estimatedHeight
            : 0.0,
      );
    }
  }

  void _toggleLandscapePcKeyboardPosition() {
    if (!_macKeyboardPanelOpen ||
        _macKeyboardTab != MacKeyboardTab.pcKeyboard) {
      return;
    }
    final liveMedia = _liveKeyboardMediaData();
    final orientation = liveMedia.orientation;
    final bottomSafe =
        math.max(liveMedia.padding.bottom, liveMedia.viewPadding.bottom);
    setState(() => _landscapePcKeyboardAtTop = !_landscapePcKeyboardAtTop);
    if (_landscapePcKeyboardAtTop) {
      gFFI.canvasModel.cancelPendingMobileCursorFocus();
    }
    _syncMobileKeyboardOverscroll(
      orientation: orientation,
      viewInsetBottom: liveMedia.viewInsets.bottom,
      viewportHeight: liveMedia.size.height,
      bottomSafeInset: bottomSafe,
      clampNow: true,
    );
    if (orientation == Orientation.landscape && !_landscapePcKeyboardAtTop) {
      final estimatedHeight = MacKeyboardPanel.estimatedPcKeyboardHeight(
        orientation,
        bottomSafeInset: bottomSafe,
        viewportHeight: liveMedia.size.height,
      );
      gFFI.canvasModel.mobileFocusCanvasCursor(
        extraBottomInset: estimatedHeight,
        overlayBottomHeight: estimatedHeight,
        ignoreSystemBottomInset: true,
        skipIfUserChanged: true,
        delay: const Duration(milliseconds: 35),
      );
    }
  }

  void _closeMacKeyboardPanel() {
    if (!_macKeyboardPanelOpen) return;
    _macKeyboardController.clearModifiers();
    _hideSystemImeOnly();
    setState(() {
      _macKeyboardPanelOpen = false;
      _landscapePcKeyboardAtTop = false;
    });
    gFFI.canvasModel.setMobileBottomOverscroll(0.0, clampNow: true);
    gFFI.canvasModel.restoreMobileOffsetAfterSoftKeyboard();
    if (_remoteHostLockedForThumbnail) {
      _scheduleOneShotLockQuery(const Duration(milliseconds: 600));
    }
  }

  void _toggleMacKeyboardPanel() {
    if (_macKeyboardPanelOpen) {
      _closeMacKeyboardPanel();
    } else {
      _openMacKeyboardPanel(tab: _macKeyboardTab);
    }
  }

  void _toggleForcedRotation() {
    final current = MediaQuery.orientationOf(context);
    unawaited(_orientationController.triggerManualRotate(current).then((nextPolicy) {
      final cfg = MacGestureConfigStore.instance.config;
      if (cfg.orientationPolicy != nextPolicy) {
        unawaited(MacGestureConfigStore.instance
            .update(cfg.copyWith(orientationPolicy: nextPolicy)));
      }
      if (mounted) setState(() {});
    }));
  }

  MacActionDrawerMonitorSnapshot _readMonitorSnapshot() {
    final pi = gFFI.ffiModel.pi;
    final privacyModeState = PrivacyModeState.find(widget.id);
    final canSwitchDisplay = pi.displays.length > 1 &&
        (privacyModeState.isEmpty ||
            allowDisplaySwitchInPrivacyMode(pi, privacyModeState.value));
    final canChangeResolution = pi.currentDisplay != kAllDisplayValue &&
        gFFI.ffiModel.keyboard &&
        !gFFI.ffiModel.viewOnly;
    return MacActionDrawerMonitorSnapshot(
      displays: [
        for (var i = 0; i < pi.displays.length; i++)
          MacActionDrawerDisplayItem(
            index: i,
            width: pi.displays[i].width,
            height: pi.displays[i].height,
            scale: pi.displays[i].scale,
            originalWidth: pi.displays[i].originalWidth,
            originalHeight: pi.displays[i].originalHeight,
          ),
      ],
      currentDisplay: pi.currentDisplay,
      resolutions: pi.resolutions
          .map((r) => RemoteResolutionPair(r.width, r.height))
          .toList(growable: false),
      canSwitchDisplay: canSwitchDisplay,
      canChangeResolution: canChangeResolution,
    );
  }

  void _abortPendingKapiRemoteUnlockRequests(
      [String errorCode = kErrRemoteUnlockSessionNotConnected]) {
    if (_kapiRemoteUnlockPending.isEmpty) return;
    final pending =
        Map<String, Completer<KapiRemoteAutoUnlockEnrollResult>>.from(
            _kapiRemoteUnlockPending);
    _kapiRemoteUnlockPending.clear();
    for (final entry in pending.entries) {
      if (!entry.value.isCompleted) {
        entry.value.complete(KapiRemoteAutoUnlockEnrollResult(
          requestId: entry.key,
          ok: false,
          errorCode: errorCode,
          savedToHost: false,
          unlocked: false,
          screenLocked: false,
          autoUnlockConfigured: false,
          hasLiveState: false,
        ));
      }
    }
  }

  void _schedulePeerThumbnailCaptures({bool forceInitialRefresh = false}) {
    if (!mounted || !_ownsStart || gFFI.closed) return;
    if (forceInitialRefresh ||
        (_thumbnailInitialTimer == null && _lastThumbnailCapturedAt == null)) {
      _thumbnailInitialTimer?.cancel();
      _thumbnailInitialTimer = Timer(const Duration(milliseconds: 2500), () {
        _thumbnailInitialTimer = null;
        unawaited(_capturePeerThumbnail(force: forceInitialRefresh));
      });
    }
    _thumbnailPeriodicTimer ??=
        Timer.periodic(const Duration(seconds: 45), (_) {
      unawaited(_capturePeerThumbnail(force: false));
    });
  }

  Future<({Uint8List bytes, int width, int height})?> _readbackImageWithBudget(
    Future<ui.Image> imageFuture,
    Duration? budget,
  ) async {
    final sw = budget != null ? (Stopwatch()..start()) : null;
    var timedOut = false;
    // Always dispose the native GPU-backed ui.Image if `imageFuture` completes
    // after a timeout so we never leak texture memory.
    final guardedImageFuture = imageFuture.then<ui.Image?>((img) {
      if (timedOut) {
        img.dispose();
        return null;
      }
      return img;
    });

    ui.Image? image;
    try {
      if (budget != null) {
        image = await guardedImageFuture.timeout(budget);
      } else {
        image = await guardedImageFuture;
      }
      if (image == null) return null;

      final bdFuture = image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final ByteData? byteData;
      if (budget != null && sw != null) {
        final remaining = budget - sw.elapsed;
        if (remaining <= Duration.zero) {
          return null;
        }
        byteData = await bdFuture.timeout(remaining);
      } else {
        byteData = await bdFuture;
      }
      if (byteData == null) return null;
      return (
        bytes: Uint8List.fromList(byteData.buffer.asUint8List(
          byteData.offsetInBytes,
          byteData.lengthInBytes,
        )),
        width: image.width,
        height: image.height,
      );
    } on TimeoutException {
      timedOut = true;
      return null;
    } finally {
      image?.dispose();
    }
  }

  Future<void> _capturePeerThumbnail({
    required bool force,
    Duration? readbackBudget,
  }) async {
    if (!mounted ||
        !_ownsStart ||
        gFFI.closed ||
        _wasBackgrounded ||
        _thumbnailCaptureInFlight) {
      return;
    }
    if (gFFI.ffiModel.waitForFirstImage.isTrue ||
        gFFI.ffiModel.silentResumeReconnecting.value ||
        _remoteHostLockedForThumbnail) {
      return;
    }
    final last = _lastThumbnailCapturedAt;
    if (!force &&
        last != null &&
        DateTime.now().difference(last) < const Duration(seconds: 20)) {
      return;
    }

    // Verify the session's initial auth/store generation (captured once in
    // `initState`) BEFORE and AFTER awaits so a 401 logout occurring while
    // `RemotePage` is open can never write User A's screenshot after `clearAll`.
    if (KapiPeerThumbnailStore.instance.globalGeneration !=
            _thumbnailSessionStoreGen ||
        (_thumbnailSessionAuthKey.isNotEmpty &&
            gFFI.userModel.sessionKey != _thumbnailSessionAuthKey)) {
      return;
    }

    _thumbnailCaptureInFlight = true;
    try {
      ({Uint8List bytes, int width, int height})? frame;

      final imageModel = gFFI.imageModel;
      final softImage = imageModel.image;
      final usingTexture = imageModel.useTextureRender &&
          imageModel.hasTextureFrame &&
          gFFI.textureModel.mobileTextureId.value >= 0;
      if (!usingTexture && softImage != null) {
        final srcW = softImage.width;
        final srcH = softImage.height;
        if (srcW > 0 && srcH > 0) {
          final scale = math.min(
            1.0,
            math.min(
              kKapiThumbnailMaxWidth / srcW,
              kKapiThumbnailMaxHeight / srcH,
            ),
          );
          final targetW = math.max(1, (srcW * scale).round());
          final targetH = math.max(1, (srcH * scale).round());
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder);
          canvas.drawImageRect(
            softImage,
            Rect.fromLTWH(0, 0, srcW.toDouble(), srcH.toDouble()),
            Rect.fromLTWH(0, 0, targetW.toDouble(), targetH.toDouble()),
            Paint()..filterQuality = FilterQuality.medium,
          );
          final picture = recorder.endRecording();
          try {
            frame = await _readbackImageWithBudget(
              picture.toImage(targetW, targetH),
              readbackBudget,
            );
          } finally {
            picture.dispose();
          }
        }
      } else {
        final renderObj =
            _thumbnailBoundaryKey.currentContext?.findRenderObject();
        if (renderObj is RenderRepaintBoundary &&
            renderObj.attached &&
            renderObj.hasSize &&
            renderObj.size.width > 0 &&
            renderObj.size.height > 0) {
          // `debugNeedsPaint` throws `LateInitializationError` in release/profile
          // builds; only check it inside `assert`.
          var debugNeedsPaint = false;
          assert(() {
            debugNeedsPaint = renderObj.debugNeedsPaint;
            return true;
          }());
          if (!debugNeedsPaint) {
            final ratio = math
                .min(
                  kKapiThumbnailMaxWidth / renderObj.size.width,
                  kKapiThumbnailMaxHeight / renderObj.size.height,
                )
                .clamp(0.05, 1.0)
                .toDouble();
            frame = await _readbackImageWithBudget(
              renderObj.toImage(pixelRatio: ratio),
              readbackBudget,
            );
          }
        }
      }

      if (frame != null &&
          frame.width > 0 &&
          frame.height > 0 &&
          mounted &&
          _ownsStart &&
          !gFFI.closed &&
          !_remoteHostLockedForThumbnail &&
          (_thumbnailSessionAuthKey.isEmpty ||
              gFFI.userModel.sessionKey == _thumbnailSessionAuthKey) &&
          KapiPeerThumbnailStore.instance.globalGeneration ==
              _thumbnailSessionStoreGen) {
        _lastThumbnailCapturedAt = DateTime.now();
        unawaited(KapiPeerThumbnailStore.instance.saveRgba(
          peerId: widget.id,
          rgba: frame.bytes,
          width: frame.width,
          height: frame.height,
          expectedGlobalGeneration: _thumbnailSessionStoreGen,
        ));
      }
    } catch (e) {
      debugPrint('[kapi_thumb] mobile capture skipped: $e');
    } finally {
      _thumbnailCaptureInFlight = false;
    }
  }

  Future<void> _closeRemoteSessionWithThumbnail() async {
    if (_closingSessionWithThumbnail) return;
    _closingSessionWithThumbnail = true;
    try {
      final last = _lastThumbnailCapturedAt;
      final needsFresh = last == null ||
          DateTime.now().difference(last) > const Duration(seconds: 10);
      if (needsFresh) {
        await _capturePeerThumbnail(
          force: true,
          readbackBudget: const Duration(milliseconds: 180),
        );
      }
    } finally {
      _closingSessionWithThumbnail = false;
      if (mounted && _ownsStart) {
        if (gFFI.closed) {
          closeConnection();
        } else {
          clientClose(sessionId, gFFI);
        }
      }
    }
  }

  void _stopRemoteLockQueryTimers() {
    _lockScreenPollTimer?.cancel();
    _lockScreenPollTimer = null;
    _lockScreenOneShotQueryTimer?.cancel();
    _lockScreenOneShotQueryTimer = null;
  }

  void _queryKapiRemoteAutoUnlockState() {
    if (!mounted || !_ownsStart || gFFI.closed || _wasBackgrounded) return;
    if (gFFI.ffiModel.pi.isSet.isFalse ||
        gFFI.ffiModel.silentResumeReconnecting.value) {
      return;
    }
    final supported =
        _remoteAutoUnlockState?.supported == true ||
            gFFI.ffiModel.kapiRemoteAutoUnlockState?.supported == true ||
            gFFI.ffiModel.pi.platform == kPeerPlatformMacOS;
    if (!supported) return;
    unawaited(bind.sessionSetCommon(
      sessionId: sessionId,
      key: kSessionCommonKapiRemoteAutoUnlockQuery,
      value: '1',
    ));
  }

  void _syncRemoteLockPollTimer(bool locked) {
    if (locked && mounted && _ownsStart && !gFFI.closed && !_wasBackgrounded) {
      _lockScreenPollTimer ??= Timer.periodic(
        const Duration(seconds: 3),
        (_) => _queryKapiRemoteAutoUnlockState(),
      );
    } else {
      _lockScreenPollTimer?.cancel();
      _lockScreenPollTimer = null;
    }
  }

  void _scheduleOneShotLockQuery(
      [Duration delay = const Duration(milliseconds: 1200)]) {
    _lockScreenOneShotQueryTimer?.cancel();
    _lockScreenOneShotQueryTimer = Timer(delay, () {
      _lockScreenOneShotQueryTimer = null;
      _queryKapiRemoteAutoUnlockState();
    });
  }

  void _openKeyboardForLockScreen() {
    if (!mounted || !_ownsStart || gFFI.closed) return;
    if (_useMacUnifiedChrome()) {
      _openMacKeyboardPanel(tab: MacKeyboardTab.ime);
    } else {
      openKeyboard();
    }
  }

  void _handleRemoteCanvasTap() {
    if (!mounted ||
        !_ownsStart ||
        gFFI.closed ||
        _kapiRemoteUnlockDialogOpen ||
        _macKeyboardPanelOpen ||
        _showEdit ||
        gFFI.ffiModel.viewOnly ||
        !gFFI.ffiModel.keyboard) {
      return;
    }
    final isZh = translate('Login') == '登录';
    final decision = _lockTapAdvisor.onTap(
      state: _remoteAutoUnlockState,
      isZh: isZh,
      bannerDismissed: _lockScreenBannerDismissed,
      now: DateTime.now(),
    );
    if (decision.shouldRestoreBanner && mounted) {
      setState(() => _lockScreenBannerDismissed = false);
    }
    if (decision.toastMessage != null) {
      showToast(decision.toastMessage!, timeout: const Duration(seconds: 3));
    }
    if (decision.shouldRefreshLockState) {
      _queryKapiRemoteAutoUnlockState();
    }
  }

  bool get _shouldShowMobileLockScreenBanner {
    final state = _remoteAutoUnlockState;
    return state != null &&
        state.supported &&
        state.screenLocked &&
        !_lockScreenBannerDismissed &&
        !_kapiRemoteUnlockDialogOpen &&
        !_macKeyboardPanelOpen &&
        !_showEdit &&
        gFFI.ffiModel.pi.isSet.isTrue &&
        gFFI.ffiModel.waitForFirstImage.isFalse &&
        !gFFI.ffiModel.silentResumeReconnecting.value &&
        !gFFI.ffiModel.viewOnly &&
        gFFI.ffiModel.keyboard;
  }

  void _handleKapiRemoteAutoUnlockState(KapiRemoteAutoUnlockState state) {
    final wasLocked = _remoteHostLockedForThumbnail;
    final isNowLocked = state.supported && state.screenLocked;
    _remoteAutoUnlockState = state;
    _remoteHostLockedForThumbnail = isNowLocked;
    if (wasLocked != isNowLocked) {
      _lockScreenBannerDismissed = false;
      _lockTapAdvisor.reset();
    }
    if (wasLocked && !isNowLocked) {
      _schedulePeerThumbnailCaptures(forceInitialRefresh: true);
    }
    _syncRemoteLockPollTimer(isNowLocked);
    if (mounted) {
      setState(() {});
    }
    if (!state.supported || !state.screenLocked || state.isPrelogin) {
      _pendingAutoUnlockPromptState = null;
      _autoUnlockPromptFallbackTimer?.cancel();
      _autoUnlockPromptFallbackTimer = null;
      return;
    }
    if (!state.promptRecommended ||
        _kapiRemoteUnlockPromptConsumed ||
        _kapiRemoteUnlockDialogOpen) {
      return;
    }
    _pendingAutoUnlockPromptState = state;
    if (gFFI.imageModel.hasFrame &&
        !gFFI.ffiModel.waitForImageDialogShow.value &&
        !gFFI.dialogManager.existing('$sessionId-waiting-for-image')) {
      _maybeShowPendingAutoUnlockPrompt();
    } else {
      _autoUnlockPromptFallbackTimer?.cancel();
      _autoUnlockPromptFallbackTimer =
          Timer(const Duration(milliseconds: 1200), () {
        if (!mounted || !_ownsStart || gFFI.closed) return;
        // Try showing now if waiting-for-image already cleared; otherwise keep
        // `_pendingAutoUnlockPromptState` alive so `waitForFirstImage` /
        // `waitForImageDialogShow` workers pop it as soon as the first frame clears.
        _maybeShowPendingAutoUnlockPrompt(allowBeforeFirstFrame: true);
      });
    }
  }

  void _maybeShowPendingAutoUnlockPrompt({bool allowBeforeFirstFrame = false}) {
    final pending = _pendingAutoUnlockPromptState;
    if (pending == null ||
        !mounted ||
        !_ownsStart ||
        gFFI.closed ||
        _kapiRemoteUnlockPromptConsumed ||
        _kapiRemoteUnlockDialogOpen ||
        _openOwnedPopupCount > 0) {
      return;
    }
    if (gFFI.dialogManager.existing('$sessionId-waiting-for-image') ||
        gFFI.dialogManager.existing(firstFrameDiagnosticDialogTag(sessionId))) {
      return;
    }
    if (!allowBeforeFirstFrame &&
        (!gFFI.imageModel.hasFrame ||
            gFFI.ffiModel.waitForImageDialogShow.value)) {
      return;
    }
    _pendingAutoUnlockPromptState = null;
    _autoUnlockPromptFallbackTimer?.cancel();
    _autoUnlockPromptFallbackTimer = null;
    _kapiRemoteUnlockPromptConsumed = true;
    unawaited(_openKapiRemoteAutoUnlockDialog(initialState: pending));
  }

  void _handleKapiRemoteAutoUnlockEnrollResponse(
      KapiRemoteAutoUnlockEnrollResult result) {
    if (result.ok || (result.hasLiveState && !result.screenLocked)) {
      _pendingAutoUnlockPromptState = null;
      _autoUnlockPromptFallbackTimer?.cancel();
      _autoUnlockPromptFallbackTimer = null;
      _kapiRemoteUnlockPromptConsumed = true;
    }
    if (result.hasLiveState) {
      final wasLocked = _remoteHostLockedForThumbnail;
      final latestState = gFFI.ffiModel.kapiRemoteAutoUnlockState ??
          _remoteAutoUnlockState?.copyWith(
            screenLocked: result.screenLocked,
            autoUnlockConfigured: result.autoUnlockConfigured,
          );
      _remoteAutoUnlockState = latestState;
      final isNowLocked =
          (latestState?.supported ?? false) && result.screenLocked;
      _remoteHostLockedForThumbnail = isNowLocked;
      if (wasLocked && !isNowLocked) {
        _lockScreenBannerDismissed = false;
        _lockTapAdvisor.reset();
        _schedulePeerThumbnailCaptures(forceInitialRefresh: true);
      }
      _syncRemoteLockPollTimer(isNowLocked);
      if (mounted) {
        setState(() {});
      }
    }
    final completer = _kapiRemoteUnlockPending.remove(result.requestId);
    if (completer != null && !completer.isCompleted) {
      completer.complete(result);
    }
  }

  Future<KapiRemoteAutoUnlockEnrollResult> _submitKapiRemoteAutoUnlock({
    required String username,
    required String password,
    required bool saveToHost,
    required bool unlockNow,
  }) async {
    if (!mounted || !_ownsStart || gFFI.closed) {
      return const KapiRemoteAutoUnlockEnrollResult(
        requestId: '',
        ok: false,
        errorCode: kErrRemoteUnlockSessionNotConnected,
        savedToHost: false,
        unlocked: false,
        screenLocked: false,
        autoUnlockConfigured: false,
        hasLiveState: false,
      );
    }
    _kapiRemoteUnlockReqSeq += 1;
    final requestId =
        'kapi_unlock_${DateTime.now().millisecondsSinceEpoch}_$_kapiRemoteUnlockReqSeq';
    final completer = Completer<KapiRemoteAutoUnlockEnrollResult>();
    _kapiRemoteUnlockPending[requestId] = completer;
    final payload = encodeKapiRemoteAutoUnlockEnrollPayload(
      requestId: requestId,
      username: username,
      password: password,
      saveToHost: saveToHost,
      unlockNow: unlockNow,
    );
    try {
      await bind.sessionSetCommon(
        sessionId: sessionId,
        key: kSessionCommonKapiRemoteAutoUnlockEnroll,
        value: payload,
      );
      return await completer.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          _kapiRemoteUnlockPending.remove(requestId);
          return KapiRemoteAutoUnlockEnrollResult(
            requestId: requestId,
            ok: false,
            errorCode: kErrRemoteUnlockClientTimeout,
            savedToHost: false,
            unlocked: false,
            screenLocked:
                gFFI.ffiModel.kapiRemoteAutoUnlockState?.screenLocked ?? false,
            autoUnlockConfigured: gFFI.ffiModel.kapiRemoteAutoUnlockState
                    ?.autoUnlockConfigured ??
                false,
            hasLiveState: false,
          );
        },
      );
    } catch (_) {
      _kapiRemoteUnlockPending.remove(requestId);
      return KapiRemoteAutoUnlockEnrollResult(
        requestId: requestId,
        ok: false,
        errorCode: kErrRemoteUnlockSessionNotConnected,
        savedToHost: false,
        unlocked: false,
        screenLocked:
            gFFI.ffiModel.kapiRemoteAutoUnlockState?.screenLocked ?? false,
        autoUnlockConfigured:
            gFFI.ffiModel.kapiRemoteAutoUnlockState?.autoUnlockConfigured ??
                false,
        hasLiveState: false,
      );
    }
  }

  Future<void> _openKapiRemoteAutoUnlockDialog({
    KapiRemoteAutoUnlockState? initialState,
  }) async {
    final state = initialState ?? gFFI.ffiModel.kapiRemoteAutoUnlockState;
    if (!mounted ||
        !_ownsStart ||
        gFFI.closed ||
        state == null ||
        !state.supported ||
        _kapiRemoteUnlockDialogOpen) {
      return;
    }
    // Consume any pending auto-prompt so manual opening/completion never triggers
    // a stale second popup after unlock or dismissal.
    _kapiRemoteUnlockPromptConsumed = true;
    _pendingAutoUnlockPromptState = null;
    _autoUnlockPromptFallbackTimer?.cancel();
    _autoUnlockPromptFallbackTimer = null;

    final isZh = translate('Login') == '登录';
    final pi = gFFI.ffiModel.pi;
    final peerName = pi.hostname.trim().isNotEmpty ? pi.hostname.trim() : widget.id;

    _kapiRemoteUnlockDialogOpen = true;
    _macLocalDialogInputActive = true;
    _openOwnedPopupCount++;
    if (mounted) {
      setState(() {});
    }
    KapiRemoteAutoUnlockEnrollResult? result;
    try {
      _iosKeyboardWorkaroundTimer?.cancel();
      _iosKeyboardWorkaroundTimer = null;
      _timer?.cancel();
      _timer = null;
      if (_macKeyboardPanelOpen) {
        _closeMacKeyboardPanel();
      } else if (_showEdit && mounted) {
        setState(() => _showEdit = false);
      }
      _physicalFocusNode.canRequestFocus = false;
      _mobileFocusNode.canRequestFocus = false;
      _physicalFocusNode.unfocus();
      _mobileFocusNode.unfocus();
      _adaptiveP2pUpgrade?.onDialogOrErrorShown();
      if (isAndroid) {
        try {
          await gFFI.invokeMethod("enable_soft_keyboard", true);
        } catch (e) {
          debugPrint('enable_soft_keyboard(true) failed before unlock dialog: $e');
        }
      }
      if (!mounted || gFFI.closed) return;
      result = await showKapiRemoteAutoUnlockDialog(
        context,
        initialState: state,
        peerPlatform: pi.platform,
        isZh: isZh,
        peerName: peerName,
        onSubmit: _submitKapiRemoteAutoUnlock,
      );
    } finally {
      _kapiRemoteUnlockDialogOpen = false;
      _macLocalDialogInputActive = false;
      _openOwnedPopupCount--;
      if (mounted) {
        setState(() {});
      }
      _physicalFocusNode.canRequestFocus = true;
      _mobileFocusNode.canRequestFocus = true;
      if (mounted) {
        unawaited(
          SystemChannels.textInput
              .invokeMethod<void>('TextInput.hide')
              .catchError((_) {}),
        );
      }
      if (mounted && !gFFI.closed && !_showEdit) {
        unawaited(SystemChrome.setEnabledSystemUIMode(
          SystemUiMode.manual,
          overlays: [],
        ));
      }
      if (isAndroid &&
          mounted &&
          !gFFI.closed &&
          !_showEdit &&
          gFFI.chatModel.chatWindowOverlayEntry == null) {
        unawaited(
          gFFI
              .invokeMethod("enable_soft_keyboard", false)
              .catchError((_) => false),
        );
      }
      if (mounted &&
          !gFFI.closed &&
          !_showEdit &&
          !_adaptiveP2pInputGuarded.value) {
        if (isIOS) {
          // Restore iOS physical keyboard input after soft-keyboard dismissal (Flutter #39900).
          _iosKeyboardWorkaroundTimer?.cancel();
          _iosKeyboardWorkaroundTimer =
              Timer(const Duration(milliseconds: 100), () {
            if (!mounted ||
                !_ownsStart ||
                gFFI.closed ||
                _macLocalDialogInputActive ||
                _showEdit ||
                _adaptiveP2pInputGuarded.value ||
                gFFI.chatModel.inputNode.hasFocus) {
              return;
            }
            _physicalFocusNode.unfocus();
            _iosKeyboardWorkaroundTimer =
                Timer(const Duration(milliseconds: 50), () {
              if (!mounted ||
                  !_ownsStart ||
                  gFFI.closed ||
                  _macLocalDialogInputActive ||
                  _showEdit ||
                  _adaptiveP2pInputGuarded.value ||
                  gFFI.chatModel.inputNode.hasFocus) {
                return;
              }
              _physicalFocusNode.requestFocus();
            });
          });
        } else {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted ||
                !_ownsStart ||
                gFFI.closed ||
                _macLocalDialogInputActive ||
                _showEdit ||
                _adaptiveP2pInputGuarded.value) {
              return;
            }
            _physicalFocusNode.requestFocus();
          });
        }
      }
    }
    if (result != null && result.ok && mounted && !gFFI.closed) {
      final msg = formatKapiRemoteAutoUnlockSuccessToast(result, isZh: isZh);
      if (msg.isNotEmpty) {
        showToast(msg, timeout: const Duration(seconds: 4));
      }
    }
  }

  void _openMacActionDrawer(
      {MacActionDrawerPage initialPage = MacActionDrawerPage.root}) {
    if (_macKeyboardPanelOpen) {
      _closeMacKeyboardPanel();
    }
    unawaited(_openMacActionDrawerAsync(initialPage: initialPage));
  }

  Future<void> _openMacActionDrawerAsync(
      {MacActionDrawerPage initialPage = MacActionDrawerPage.root}) async {
    final imageQuality =
        await bind.sessionGetImageQuality(sessionId: sessionId) ??
            kRemoteImageQualityBalanced;
    final viewStyle = await bind.sessionGetViewStyle(sessionId: sessionId) ??
        kRemoteViewStyleAdaptive;
    final fpsStr =
        await bind.sessionGetOption(sessionId: sessionId, arg: 'custom-fps');
    final effectiveFps = resolveEffectiveSessionFps(
      imageQuality: imageQuality,
      customFpsOption: fpsStr,
      liveSessionFps: gFFI.ffiModel.sessionLiveCustomFps,
    );
    final codecPref = await bind.sessionGetOption(
            sessionId: sessionId, arg: kOptionCodecPreference) ??
        '';
    final supportedCodecs = <String>[];
    try {
      final rawCodecs =
          await bind.sessionAlternativeCodecs(sessionId: sessionId);
      final decoded = jsonDecode(rawCodecs);
      if (decoded is Map) {
        final vp8 = decoded['vp8'] == true;
        final av1 = decoded['av1'] == true;
        final h264 = decoded['h264'] == true;
        final h265 = decoded['h265'] == true;
        if (vp8 || av1 || h264 || h265) {
          if (h264) supportedCodecs.add('h264');
          if (h265) supportedCodecs.add('h265');
          if (av1) supportedCodecs.add('av1');
          supportedCodecs.add('vp9');
        }
      }
    } catch (_) {}
    if (!mounted) return;
    if (_currentCustomFps != effectiveFps) {
      setState(() => _currentCustomFps = effectiveFps);
    }

    final pi = gFFI.ffiModel.pi;
    final perms = gFFI.ffiModel.permissions;
    final muted = bind.sessionGetToggleOptionSync(
        sessionId: sessionId, arg: 'disable-audio');
    final showQM = bind.sessionGetToggleOptionSync(
        sessionId: sessionId, arg: 'show-quality-monitor');
    final followCursor = bind.sessionGetToggleOptionSync(
        sessionId: sessionId, arg: 'follow-remote-cursor');
    final disableClipboard = bind.sessionGetToggleOptionSync(
        sessionId: sessionId, arg: 'disable-clipboard');
    final isI444 =
        bind.sessionGetToggleOptionSync(sessionId: sessionId, arg: 'i444');
    final activeCodec =
        (gFFI.qualityMonitorModel.data.codecFormat ?? '').toUpperCase();
    final supportsI444 = versionCmp(pi.version, '1.2.4') >= 0 &&
        (activeCodec == 'AV1' ||
            activeCodec == 'VP9' ||
            codecPref.toLowerCase() == 'av1' ||
            codecPref.toLowerCase() == 'vp9');
    final blockInputState = BlockInputState.find(widget.id);
    final isBlockInput = blockInputState.value;
    final canBlockInput = pi.platform == kPeerPlatformWindows &&
        gFFI.ffiModel.keyboard &&
        !gFFI.ffiModel.viewOnly &&
        perms['block_input'] != false;
    final isVoiceActive =
        gFFI.chatModel.voiceCallStatus.value != VoiceCallStatus.notStarted;
    final canVoiceCall = perms['audio'] != false;
    final supportsVirtualDisplay = pi.platform == kPeerPlatformWindows &&
        !gFFI.ffiModel.viewOnly &&
        gFFI.ffiModel.keyboard &&
        showVirtualDisplayMenu(gFFI);
    bool readLiveVirtualDisplayOn() => gFFI.ffiModel.pi.isRustDeskIdd
        ? gFFI.ffiModel.pi.RustDeskVirtualDisplays.isNotEmpty
        : gFFI.ffiModel.pi.amyuniVirtualDisplayCount > 0;
    final isVirtualDisplayOn = readLiveVirtualDisplayOn();
    // Mobile renders a single display texture/image surface; multi-display
    // tiled "All Displays" rendering is desktop-only.
    const supportsAllDisplays = false;
    final canOpenFileTransfer = perms['file'] != false;
    final privacyModeState = PrivacyModeState.find(widget.id);
    final privacyMenus =
        (pi.features.privacyMode && gFFI.ffiModel.keyboard) ||
                privacyModeState.isNotEmpty
            ? toolbarPrivacyMode(privacyModeState, context, widget.id, gFFI)
            : const <TToggleMenu>[];
    final canRestart = perms['restart'] != false &&
        (pi.platform == kPeerPlatformLinux ||
            pi.platform == kPeerPlatformWindows ||
            pi.platform == kPeerPlatformMacOS);
    final canSendCtrlAltDel = !gFFI.ffiModel.viewOnly &&
        gFFI.ffiModel.keyboard &&
        (pi.platform == kPeerPlatformLinux || pi.sasEnabled);

    final privacyNotifier = ValueNotifier<bool>(privacyModeState.isNotEmpty);
    final privacySub = privacyModeState.listen((val) {
      privacyNotifier.value = val.isNotEmpty;
    });
    final blockInputNotifier = ValueNotifier<bool>(blockInputState.value);
    final blockInputSub = blockInputState.listen((val) {
      blockInputNotifier.value = val;
    });
    final voiceCallNotifier = ValueNotifier<bool>(isVoiceActive);
    final voiceCallSub = gFFI.chatModel.voiceCallStatus.listen((status) {
      voiceCallNotifier.value = status != VoiceCallStatus.notStarted;
    });
    final drawerLiveListenable = Listenable.merge([
      privacyNotifier,
      blockInputNotifier,
      voiceCallNotifier,
      _orientationController,
    ]);

    if (gFFI.ffiModel.kapiRemoteAutoUnlockState?.supported == true ||
        pi.platform == kPeerPlatformMacOS) {
      unawaited(bind.sessionSetCommon(
        sessionId: sessionId,
        key: kSessionCommonKapiRemoteAutoUnlockQuery,
        value: '1',
      ));
    }

    _openOwnedPopupCount++;
    try {
      await showMacActionDrawer(
      context: context,
      sink: _macDockSink,
      initialPage: initialPage,
      monitorListenable: gFFI.ffiModel,
      readMonitorSnapshot: _readMonitorSnapshot,
      privacyListenable: drawerLiveListenable,
      readPrivacyModeOn: () => privacyModeState.isNotEmpty,
      readSupportsPrivacyMode: () =>
          (gFFI.ffiModel.pi.features.privacyMode &&
              gFFI.ffiModel.keyboard &&
              gFFI.ffiModel.permissions['privacy_mode'] != false) ||
          privacyModeState.isNotEmpty,
      readCanTogglePrivacyMode: () =>
          !gFFI.ffiModel.viewOnly &&
          gFFI.ffiModel.keyboard &&
          gFFI.ffiModel.permissions['privacy_mode'] != false,
      readViewOnly: () => gFFI.ffiModel.viewOnly,
      readBlockInputOn: () => blockInputState.value,
      readVirtualDisplayOn: readLiveVirtualDisplayOn,
      readVoiceCallActive: () =>
          gFFI.chatModel.voiceCallStatus.value != VoiceCallStatus.notStarted,
      readTemporaryOrientationLabel: () =>
          _orientationController.temporaryOverrideLabel,
      readRemoteAutoUnlockState: () => gFFI.ffiModel.kapiRemoteAutoUnlockState,
      onOpenRemoteAutoUnlock: () {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_ownsStart || gFFI.closed) return;
          unawaited(_openKapiRemoteAutoUnlockDialog());
        });
      },
      onSwitchDisplay: (i) {
        if (i == gFFI.ffiModel.pi.currentDisplay) return;
        openMonitorInTheSameTab(i, gFFI, gFFI.ffiModel.pi);
        showToast('已切换到显示器 ${i + 1}');
      },
      onChangeResolution: (displayIdx, w, h) {
        _mobileOriginalResByDisplay.remove(displayIdx);
        unawaited(bind.sessionChangeResolution(
          sessionId: sessionId,
          display: displayIdx,
          width: w,
          height: h,
        ));
        showToast('已请求切换分辨率：$w×$h');
      },
      sessionState: MacActionDrawerSessionState(
        peerPlatform: pi.platform,
        peerVersion: pi.version,
        isMuted: muted,
        landscapeHandleOnLeft: _landscapeHandleOnLeft,
        imageQuality: imageQuality,
        viewStyle: viewStyle,
        showQualityMonitor: showQM,
        followRemoteCursor: followCursor,
        supportsPrivacyMode: privacyMenus.isNotEmpty,
        isPrivacyModeOn: privacyModeState.isNotEmpty,
        isViewOnly: gFFI.ffiModel.viewOnly,
        isViewOnlyLocked: !gFFI.ffiModel.keyboard ||
            (gFFI.ffiModel.kapiJoinMode ?? widget.kapiJoinMode) ==
                KapiJoinMode.viewOnly.wireValue,
        isClipboardDisabled: disableClipboard,
        canRestartRemote: canRestart,
        canSendCtrlAltDel: canSendCtrlAltDel,
        customFps: effectiveFps,
        codecFormat: codecPref == 'auto' ? '' : codecPref,
        supportedCodecs: supportedCodecs,
        isI444: isI444,
        isVoiceCallActive: isVoiceActive,
        isBlockInputOn: isBlockInput,
        supportsVirtualDisplay: supportsVirtualDisplay,
        isVirtualDisplayOn: isVirtualDisplayOn,
        supportsAllDisplays: supportsAllDisplays,
        monitors: _readMonitorSnapshot(),
      ),
      onToggleMute: () {
        unawaited(() async {
          await bind.sessionToggleOption(
              sessionId: sessionId, value: 'disable-audio');
          final nowMuted = bind.sessionGetToggleOptionSync(
              sessionId: sessionId, arg: 'disable-audio');
          await MobileAudioSessionBridge.setRemoteAudioActive(!nowMuted);
        }());
      },
      onToggleLandscapeHandleSide: () {
        final cfg = MacGestureConfigStore.instance.config;
        unawaited(MacGestureConfigStore.instance.update(
            cfg.copyWith(landscapeHandleOnLeft: !cfg.landscapeHandleOnLeft)));
      },
      onSetCustomFps: _applyCustomFps,
      onSetCodecFormat: (codec) {
        unawaited(() async {
          await bind.sessionPeerOption(
            sessionId: sessionId,
            name: kOptionCodecPreference,
            value: codec.isEmpty ? 'auto' : codec,
          );
          bind.sessionChangePreferCodec(sessionId: sessionId);
        }());
      },
      onSetI444: supportsI444
          ? (_) {
              unawaited(() async {
                await bind.sessionToggleOption(
                    sessionId: sessionId, value: 'i444');
                bind.sessionChangePreferCodec(sessionId: sessionId);
              }());
            }
          : null,
      onToggleVoiceCall: canVoiceCall
          ? () {
              if (gFFI.chatModel.voiceCallStatus.value !=
                  VoiceCallStatus.notStarted) {
                bind.sessionCloseVoiceCall(sessionId: sessionId);
              } else {
                bind.sessionRequestVoiceCall(sessionId: sessionId);
              }
            }
          : null,
      onSetBlockInput: canBlockInput
          ? (enabled) {
              blockInputState.value = enabled;
              unawaited(bind.sessionToggleOption(
                sessionId: sessionId,
                value: enabled ? 'block-input' : 'unblock-input',
              ));
            }
          : null,
      onToggleVirtualDisplay: (enabled) {
        if (privacyModeState.isNotEmpty) return;
        final vdIndex = enabled
            ? (gFFI.ffiModel.pi.isRustDeskIdd ? 1 : 0)
            : -1;
        unawaited(bind.sessionToggleVirtualDisplay(
          sessionId: sessionId,
          index: vdIndex,
          on: enabled,
        ));
      },
      onSelectAllDisplays: null,
      onOpenFileTransfer: canOpenFileTransfer ? _openInSessionFileTransfer : null,
      onTakeScreenshot: null,
      onOpenGestureGuide: () {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          unawaited(showMacGestureGuideSheet(context));
        });
      },
      onSetOrientationPolicy: (policy) {
        unawaited(_orientationController.setPolicy(policy));
      },
      onSetKeepaliveMode: (mode) {
        MobilePowerKeepalive.instance
            .updateSessionKeepaliveDuration(_keepaliveToken, mode.duration);
      },
      onSetAutoFitResolution: (enabled) {
        if (enabled && mounted) {
          _maybeApplyMobileAutoFitResolution(MediaQuery.orientationOf(context));
        } else if (!enabled) {
          unawaited(_restoreMobileAutoFitResolutionsIfNeeded());
        }
      },
      temporaryOrientationLabel: _orientationController.temporaryOverrideLabel,
      onClearTemporaryOrientation: () {
        unawaited(_orientationController.clearTemporaryOverride());
      },
      onSetImageQuality: (value) {
        unawaited(
            bind.sessionSetImageQuality(sessionId: sessionId, value: value));
        if (value == kRemoteImageQualityCustom) {
          gFFI.ffiModel.sessionLiveCustomFps = null;
          customImageQualityDialog(sessionId, widget.id, gFFI);
        } else {
          final defaultFps = kDefaultFps.toInt();
          gFFI.ffiModel.sessionLiveCustomFps = defaultFps;
          if (mounted) {
            setState(() => _currentCustomFps = defaultFps);
          }
        }
      },
      onSetViewStyle: _applyViewStyle,
      onToggleQualityMonitor: () {
        unawaited(() async {
          await bind.sessionToggleOption(
              sessionId: sessionId, value: 'show-quality-monitor');
          gFFI.qualityMonitorModel.checkShowQualityMonitor(sessionId);
        }());
      },
      onToggleFollowRemoteCursor: () {
        unawaited(bind.sessionToggleOption(
            sessionId: sessionId, value: 'follow-remote-cursor'));
      },
      onLockNow: () {
        unawaited(bind.sessionLockScreen(sessionId: sessionId));
        _scheduleOneShotLockQuery(const Duration(milliseconds: 1200));
      },
      onTogglePrivacyMode: () {
        final currentMenus =
            toolbarPrivacyMode(privacyModeState, context, widget.id, gFFI);
        if (currentMenus.isEmpty) return;
        final isOn = privacyModeState.isNotEmpty;
        final target = isOn
            ? currentMenus.firstWhere(
                (item) => item.value,
                orElse: () => currentMenus.first,
              )
            : currentMenus.first;
        target.onChanged?.call(!isOn);
      },
      onSetViewOnly: (_) {
        if (!gFFI.ffiModel.keyboard ||
            (gFFI.ffiModel.kapiJoinMode ?? widget.kapiJoinMode) ==
                KapiJoinMode.viewOnly.wireValue) {
          return;
        }
        unawaited(() async {
          await bind.sessionToggleOption(
              sessionId: sessionId, value: kOptionToggleViewOnly);
          final effective = bind.sessionGetToggleOptionSync(
              sessionId: sessionId, arg: kOptionToggleViewOnly);
          gFFI.ffiModel.setViewOnly(widget.id, effective);
        }());
      },
      onSendClipboardKeystrokes: () {
        Future<void> sendText() async {
          final data = await Clipboard.getData(Clipboard.kTextPlain);
          final text = data?.text;
          if (text != null && text.isNotEmpty) {
            await bind.sessionInputString(sessionId: sessionId, value: text);
          }
        }

        final allowWaylandKeyboard = mainGetPeerBoolOptionSync(
            widget.id, kPeerOptionAllowWaylandKeyboard);
        if (shouldShowWaylandKeyboardPrompt(
          connectionId: sessionId.toString(),
          isWaylandPeer: _shouldGateKeyboardForWayland(),
          allowWaylandKeyboardRemembered: allowWaylandKeyboard,
        )) {
          inputModel.keyboardInputAllowed = false;
          showWaylandKeyboardInputWarningDialog(
            id: widget.id,
            connectionId: sessionId.toString(),
            ffi: gFFI,
            onEnable: sendText,
          );
          return;
        }
        unawaited(sendText());
      },
      onRefreshVideo: () {
        sessionRefreshVideo(sessionId, pi);
      },
      onSendCtrlAltDel: () {
        unawaited(bind.sessionCtrlAltDel(sessionId: sessionId));
      },
      onRestartRemote: () {
        showRestartRemoteDevice(pi, widget.id, sessionId, gFFI.dialogManager);
      },
      onToggleDisableClipboard: () {
        unawaited(() async {
          await bind.sessionToggleOption(
              sessionId: sessionId, value: 'disable-clipboard');
          _clipboardSync.onClipboardPermissionMaybeChanged();
        }());
      },
      onDisconnect: () => unawaited(_closeRemoteSessionWithThumbnail()),
    );
    } finally {
      await privacySub.cancel();
      await blockInputSub.cancel();
      await voiceCallSub.cancel();
      privacyNotifier.dispose();
      blockInputNotifier.dispose();
      voiceCallNotifier.dispose();
      _openOwnedPopupCount--;
    }
  }

  Widget _bottomWidget(Orientation orientation, bool useMacUnified) {
    // Never mount either the unified dock or the legacy blue BottomAppBar
    // while connecting or waiting for the first video frame; otherwise
    // BottomAppBar stretches to the full height of the `emptyOverlay` Stack
    // and paints a solid blue screen with centered legacy icons.
    if (gFFI.ffiModel.pi.isSet.isFalse ||
        gFFI.ffiModel.waitForFirstImage.isTrue) {
      return const Offstage();
    }
    if (useMacUnified) {
      // When the keyboard panel is open it is hosted inside Scaffold.body so it
      // rises directly above the system IME instead of sitting behind it.
      if (_macKeyboardPanelOpen) {
        return const Offstage();
      }
      if (shouldUsePortraitDock(orientation)) {
        return MacPortraitBottomDock(
          sink: _macDockSink,
          peerPlatform: gFFI.ffiModel.pi.platform,
          isKeyboardOpen: _macKeyboardPanelOpen,
          onOpenMonitors: () => _openMacActionDrawer(
            initialPage: MacActionDrawerPage.monitors,
          ),
          onOpenFileTransfer: gFFI.ffiModel.permissions['file'] != false
              ? _openInSessionFileTransfer
              : null,
          onToggleRotation: _toggleForcedRotation,
          onToggleKeyboard: _toggleMacKeyboardPanel,
          onOpenActions: _openMacActionDrawer,
        );
      }
      return const Offstage();
    }
    return _showGestureHelp
        ? getGestureHelp()
        : (_showBar && gFFI.ffiModel.pi.displays.isNotEmpty
            ? getBottomAppBar()
            : Offstage());
  }

  @override
  Widget build(BuildContext context) {
    final orientation = MediaQuery.orientationOf(context);
    final useMacUnified = _useMacUnifiedChrome();
    final keyboardIsVisible =
        keyboardVisibilityController.isVisible && _showEdit;
    final outerBottomSafeInset = MacKeyboardPanel.bottomSafeInsetOf(context);
    final outerTopSafeInset = math.max(
      MediaQuery.paddingOf(context).top,
      MediaQuery.viewPaddingOf(context).top,
    );
    final outerBottomViewInset = MediaQuery.viewInsetsOf(context).bottom;

    return WillPopScope(
      onWillPop: () async {
        if (_macKeyboardPanelOpen) {
          _closeMacKeyboardPanel();
          return false;
        }
        final cfg = MacGestureConfigStore.instance.config;
        if (_isMacGestureActive() && cfg.backGestureToMacBack) {
          final decision = _macBackGuard.onSystemBack();
          if (decision == MacBackDecision.navigateMacBack) {
            final dispatcher = MacShortcutDispatcher(
              _macDockSink,
              peerPlatform: gFFI.ffiModel.pi.platform,
            );
            unawaited(dispatcher.navigateBack(
                useCmdBracket: cfg.useCmdBracketForNav));
            showToast('← 后退（再滑一次断开连接）');
            return false;
          }
        }
        unawaited(_closeRemoteSessionWithThumbnail());
        return false;
      },
      child: Scaffold(
          // In landscape keyboard mode (both IME and PC keyboard) or portrait PC
          // keyboard mode, keep the remote canvas at full un-squished size and
          // position the keyboard overlay on top of the Stack instead of resizing
          // the Scaffold body.
          resizeToAvoidBottomInset: !(useMacUnified &&
              _macKeyboardPanelOpen &&
              (_macKeyboardTab == MacKeyboardTab.pcKeyboard ||
                  orientation == Orientation.landscape)),
          // workaround for https://github.com/rustdesk/rustdesk/issues/3131
          floatingActionButtonLocation: keyboardIsVisible
              ? FABLocation(FloatingActionButtonLocation.endFloat, 0, -35)
              : null,
          floatingActionButton: Obx(() {
            final unified = _useMacUnifiedChrome();
            final visible = gFFI.ffiModel.pi.isSet.isTrue &&
                gFFI.ffiModel.waitForFirstImage.isFalse &&
                !unified &&
                (!_showBar || keyboardIsVisible || _showGestureHelp);
            if (!visible) {
              return const SizedBox.shrink();
            }
            return FloatingActionButton(
                mini: !keyboardIsVisible,
                child: Icon(
                  (keyboardIsVisible || _showGestureHelp)
                      ? Icons.expand_more
                      : Icons.expand_less,
                  color: Colors.white,
                ),
                backgroundColor: MyTheme.accent,
                onPressed: () {
                  setState(() {
                    if (keyboardIsVisible) {
                      _showEdit = false;
                      gFFI.invokeMethod("enable_soft_keyboard", false);
                      _mobileFocusNode.unfocus();
                      _physicalFocusNode.requestFocus();
                    } else if (_showGestureHelp) {
                      _showGestureHelp = false;
                    } else {
                      _showBar = !_showBar;
                    }
                  });
                });
          }),
          bottomNavigationBar: Obx(() {
            final unified = _useMacUnifiedChrome();
            return Stack(
              alignment: Alignment.bottomCenter,
              children: [
                gFFI.ffiModel.pi.isSet.isTrue &&
                        gFFI.ffiModel.waitForFirstImage.isTrue
                    ? emptyOverlay(MyTheme.canvasColor)
                    : () {
                        gFFI.ffiModel.tryShowAndroidActionsOverlay();
                        return Offstage();
                      }(),
                _bottomWidget(orientation, unified),
                gFFI.ffiModel.pi.isSet.isFalse
                    ? emptyOverlay(MyTheme.canvasColor)
                    : Offstage(),
              ],
            );
          }),
          body: Obx(() {
            final guarded = _adaptiveP2pInputGuarded.value;
            return Focus(
              descendantsAreFocusable: !guarded,
              skipTraversal: guarded,
              onKeyEvent: (_, __) =>
                  guarded ? KeyEventResult.handled : KeyEventResult.ignored,
              child: IgnorePointer(
                ignoring: guarded,
                child: Obx(() {
            final unifiedNow = _useMacUnifiedChrome();
            final showLandscapeHandle = unifiedNow &&
                !shouldUsePortraitDock(orientation) &&
                !_macKeyboardPanelOpen;
            return Column(
              children: [
                Expanded(
                  child: ClipRect(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        getRawPointerAndKeyBody(Overlay(
                          initialEntries: [
                            OverlayEntry(builder: (context) {
                              return Container(
                                color: kColorCanvas,
                                child: isWebDesktop
                                    ? getBodyForDesktopWithListener()
                                    : SafeArea(
                                        top: orientation !=
                                            Orientation.landscape,
                                        bottom: orientation !=
                                                Orientation.landscape &&
                                            !(unifiedNow &&
                                                _macKeyboardPanelOpen),
                                        child: buildMobileCanvasViewport(
                                            canvas: gFFI.canvasModel,
                                            isKeyboardPanelOpen: () =>
                                                _macKeyboardPanelOpen,
                                            builder: (ctx) {
                                          // Use MediaQuery.orientationOf instead of OrientationBuilder so
                                          // opening the soft keyboard in portrait does not make the shrunk
                                          // body height trigger a false landscape transition and reset zoom/pan.
                                          final currentOri =
                                              MediaQuery.orientationOf(ctx);
                                          if (_currentOrientation !=
                                              currentOri) {
                                            _currentOrientation = currentOri;
                                            if (_macKeyboardPanelOpen) {
                                              _syncMobileKeyboardOverscroll(
                                                orientation: currentOri,
                                                clampNow: false,
                                              );
                                            }
                                            WidgetsBinding.instance
                                                .addPostFrameCallback((_) {
                                              if (!mounted) return;
                                              gFFI.dialogManager
                                                  .resetMobileActionsOverlay(
                                                      ffi: gFFI);
                                              gFFI.canvasModel
                                                  .updateViewStyle();
                                              _maybeApplyMobileAutoFitResolution(
                                                  currentOri);
                                            });
                                            _orientationSettleTimer?.cancel();
                                            _orientationSettleTimer = Timer(
                                                const Duration(
                                                    milliseconds: 120), () {
                                              if (!mounted) return;
                                              gFFI.canvasModel
                                                  .updateViewStyle();
                                            });
                                          }
                                          return Container(
                                            color: MyTheme.canvasColor,
                                            child: withKeyHelpTools(
                                              Obx(() => inputModel
                                                      .isPhysicalMouse.value
                                                  ? getBodyForMobile()
                                                  : RawTouchGestureDetectorRegion(
                                                      child: getBodyForMobile(),
                                                      ffi: gFFI,
                                                      onRemoteTap:
                                                          _handleRemoteCanvasTap,
                                                    )),
                                            ),
                                          );
                                        }),
                                      ),
                              );
                            })
                          ],
                        )),
                        if (unifiedNow &&
                            !inputModel.isPhysicalMouse.value &&
                            gFFI.ffiModel.pi.isSet.isTrue &&
                            gFFI.ffiModel.waitForFirstImage.isFalse &&
                            !gFFI.ffiModel.viewOnly)
                          SilentResumeInputGuard(
                            ffi: gFFI,
                            child: MacVirtualMouseOverlay(
                              sink: _macDockSink,
                              peerPlatform: gFFI.ffiModel.pi.platform,
                              silentResume: gFFI.ffiModel.silentResumeReconnecting,
                            ),
                          ),
                        if (unifiedNow &&
                            MacGestureConfigStore
                                .instance.config.showFloatingMacros &&
                            !_macKeyboardPanelOpen &&
                            gFFI.ffiModel.pi.isSet.isTrue &&
                            gFFI.ffiModel.waitForFirstImage.isFalse &&
                            !gFFI.ffiModel.viewOnly)
                          SafeArea(
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                MacFloatingMacroPad(
                                  sink: _macDockSink,
                                  peerPlatform: gFFI.ffiModel.pi.platform,
                                  onDismiss: () {
                                    final cfg =
                                        MacGestureConfigStore.instance.config;
                                    unawaited(MacGestureConfigStore.instance
                                        .update(cfg.copyWith(
                                            showFloatingMacros: false)));
                                  },
                                ),
                              ],
                            ),
                          ),
                        if (showLandscapeHandle)
                          SafeArea(
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                MacLandscapeEdgeHandle(
                                  sink: _macDockSink,
                                  peerPlatform: gFFI.ffiModel.pi.platform,
                                  dockOnLeft: _landscapeHandleOnLeft,
                                  verticalRatio: MacGestureConfigStore.instance
                                      .config.landscapeHandleVerticalRatio,
                                  onVerticalRatioChanged: (ratio) {
                                    final cfg =
                                        MacGestureConfigStore.instance.config;
                                    unawaited(MacGestureConfigStore.instance
                                        .update(cfg.copyWith(
                                            landscapeHandleVerticalRatio:
                                                ratio)));
                                  },
                                  onDockSideChanged: (onLeft) {
                                    final cfg =
                                        MacGestureConfigStore.instance.config;
                                    unawaited(MacGestureConfigStore.instance
                                        .update(cfg.copyWith(
                                            landscapeHandleOnLeft: onLeft)));
                                  },
                                  onToggleKeyboard: _toggleMacKeyboardPanel,
                                  onOpenActions: _openMacActionDrawer,
                                  onOpenMonitors: () => _openMacActionDrawer(
                                    initialPage: MacActionDrawerPage.monitors,
                                  ),
                                  onOpenFileTransfer:
                                      gFFI.ffiModel.permissions['file'] != false
                                          ? _openInSessionFileTransfer
                                          : null,
                                  onToggleRotation: _toggleForcedRotation,
                                ),
                              ],
                            ),
                          ),
                        if (unifiedNow &&
                            gFFI.ffiModel.pi.isSet.isTrue &&
                            gFFI.ffiModel.waitForFirstImage.isFalse &&
                            MacGestureConfigStore.instance.config.showPerfCapsule)
                          SafeArea(
                            bottom: false,
                            child: ListenableBuilder(
                              listenable: Listenable.merge([
                                gFFI.qualityMonitorModel,
                                _orientationController,
                              ]),
                              builder: (_, __) {
                                if (gFFI.qualityMonitorModel.show) {
                                  return const SizedBox.shrink();
                                }
                                return MacPerfCapsule(
                                  metrics: MacPerfCapsuleMetrics
                                      .fromQualityMonitor(
                                    gFFI.qualityMonitorModel,
                                    targetFps: _currentCustomFps,
                                    viewStyle: _currentViewStyle,
                                  ),
                                  orientationController: _orientationController,
                                  sink: _macDockSink,
                                  topOffset: _shouldShowMobileLockScreenBanner
                                      ? 58.0
                                      : 8.0,
                                  onSelectFps: _applyCustomFps,
                                  onSelectViewStyle: _applyViewStyle,
                                  detailedMonitorVisible:
                                      gFFI.qualityMonitorModel.show,
                                  onToggleDetailedMonitor: () {
                                    unawaited(() async {
                                      await bind.sessionToggleOption(
                                        sessionId: sessionId,
                                        value: 'show-quality-monitor',
                                      );
                                      gFFI.qualityMonitorModel
                                          .checkShowQualityMonitor(sessionId);
                                    }());
                                  },
                                );
                              },
                            ),
                          ),
                        if (_shouldShowMobileLockScreenBanner)
                          KapiMobileLockScreenBanner(
                            state: _remoteAutoUnlockState!,
                            isZh: translate('Login') == '登录',
                            onUnlock: _remoteAutoUnlockState!.isPrelogin
                                ? null
                                : () => unawaited(
                                      _openKapiRemoteAutoUnlockDialog(
                                        initialState: _remoteAutoUnlockState,
                                      ),
                                    ),
                            onOpenKeyboard: _openKeyboardForLockScreen,
                            onDismiss: () {
                              if (mounted) {
                                setState(
                                    () => _lockScreenBannerDismissed = true);
                              }
                            },
                          ),
                        if (unifiedNow &&
                            _macKeyboardPanelOpen &&
                            orientation == Orientation.landscape)
                          Positioned(
                            left: 0,
                            right: 0,
                            top: (_macKeyboardTab ==
                                        MacKeyboardTab.pcKeyboard &&
                                    _landscapePcKeyboardAtTop)
                                ? outerTopSafeInset
                                : null,
                            bottom: (_macKeyboardTab ==
                                        MacKeyboardTab.pcKeyboard &&
                                    _landscapePcKeyboardAtTop)
                                ? null
                                : (_macKeyboardTab == MacKeyboardTab.ime
                                    ? outerBottomViewInset
                                    : 0.0),
                            child: MacKeyboardPanel(
                              key: _macKeyboardPanelKey,
                              activeTab: _macKeyboardTab,
                              controller: _macKeyboardController,
                              bottomSafeInset: outerBottomSafeInset,
                              sink: _macDockSink,
                              peerPlatform: gFFI.ffiModel.pi.platform,
                              showImeShortcutBar: true,
                              landscapeFloatingAtTop: _landscapePcKeyboardAtTop,
                              onToggleLandscapeFloatingPosition:
                                  _toggleLandscapePcKeyboardPosition,
                              onSelectTab: (tab) =>
                                  _openMacKeyboardPanel(tab: tab),
                              onClose: _closeMacKeyboardPanel,
                            ),
                          ),
                        if (gFFI.ffiModel.silentResumeReconnecting.value)
                          const SilentResumeTouchBarrier(),
                        if (gFFI.ffiModel.silentResumeReconnecting.value)
                          _silentResumeStatus(),
                      ],
                    ),
                  ),
                ),
                if (unifiedNow &&
                    _macKeyboardPanelOpen &&
                    orientation != Orientation.landscape)
                  MacKeyboardPanel(
                    key: _macKeyboardPanelKey,
                    activeTab: _macKeyboardTab,
                    controller: _macKeyboardController,
                    bottomSafeInset: outerBottomSafeInset,
                    sink: _macDockSink,
                    peerPlatform: gFFI.ffiModel.pi.platform,
                    showImeShortcutBar: true,
                    onSelectTab: (tab) => _openMacKeyboardPanel(tab: tab),
                    onClose: _closeMacKeyboardPanel,
                  ),
              ],
            );
          })),
            );
          })),
    );
  }

  Widget _silentResumeStatus() {
    return SilentResumeStatusBanner(
      label: translate('Connecting...'),
      cancelTooltip: translate('Cancel'),
      onCancel: closeConnection,
    );
  }

  bool _handleLocalKeyEvent(KeyEvent event) => handleMobileLocalKeyEvent(event,
      remoteFocused: _physicalFocusNode.hasPrimaryFocus, inputModel: inputModel);

  Widget getRawPointerAndKeyBody(Widget child) {
    final ffiModel = Provider.of<FfiModel>(context);
    return RawPointerMouseRegion(
      cursor: ffiModel.keyboard ? SystemMouseCursors.none : MouseCursor.defer,
      inputModel: inputModel,
      // Disable RawKeyFocusScope before the connecting is established.
      // The "Delete" key on the soft keyboard may be grabbed when inputting the password dialog.
      child: gFFI.ffiModel.pi.isSet.isTrue
          ? RawKeyFocusScope(
              focusNode: _physicalFocusNode,
              inputModel: inputModel,
              child: child)
          : child,
    );
  }

  Widget getBottomAppBar() {
    final ffiModel = Provider.of<FfiModel>(context);
    return BottomAppBar(
      elevation: 10,
      color: MyTheme.accent,
      child: Row(
        mainAxisSize: MainAxisSize.max,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: <Widget>[
          Row(
              children: <Widget>[
                    IconButton(
                      color: Colors.white,
                      icon: Icon(Icons.clear),
                      onPressed: () {
                        unawaited(_closeRemoteSessionWithThumbnail());
                      },
                    ),
                    IconButton(
                      color: Colors.white,
                      icon: Icon(Icons.tv),
                      onPressed: () {
                        setState(() => _showEdit = false);
                        showOptions(context, widget.id, gFFI.dialogManager);
                      },
                    )
                  ] +
                  (isWebDesktop || ffiModel.viewOnly || !ffiModel.keyboard
                      ? []
                      : gFFI.ffiModel.isPeerAndroid
                          ? [
                              IconButton(
                                  color: Colors.white,
                                  icon: Icon(Icons.keyboard),
                                  onPressed: openKeyboard),
                              IconButton(
                                color: Colors.white,
                                icon: const Icon(Icons.build),
                                onPressed: () => gFFI.dialogManager
                                    .toggleMobileActionsOverlay(ffi: gFFI),
                              )
                            ]
                          : [
                              IconButton(
                                  color: Colors.white,
                                  icon: Icon(Icons.keyboard),
                                  onPressed: openKeyboard),
                              IconButton(
                                color: Colors.white,
                                icon: Icon(gFFI.ffiModel.touchMode
                                    ? Icons.touch_app
                                    : Icons.mouse),
                                onPressed: () => setState(
                                    () => _showGestureHelp = !_showGestureHelp),
                              ),
                            ]) +
                  [
                    IconButton(
                      color: Colors.white,
                      icon: Icon(Icons.more_vert),
                      onPressed: () {
                        setState(() => _showEdit = false);
                        showActions(widget.id);
                      },
                    ),
                  ]),
          Obx(() => IconButton(
                color: Colors.white,
                icon: Icon(Icons.expand_more),
                onPressed: gFFI.ffiModel.waitForFirstImage.isTrue
                    ? null
                    : () {
                        setState(() => _showBar = !_showBar);
                      },
              )),
        ],
      ),
    );
  }

  bool get showCursorPaint =>
      !gFFI.ffiModel.isPeerAndroid &&
      !gFFI.canvasModel.cursorEmbedded &&
      !gFFI.inputModel.relativeMouseMode.value;

  // The key bar sits above the canvas, outside its gesture region: a touch on the bar must not
  // also reach the canvas recognizers, which would send it to the remote as a mouse event.
  // The cursor and the touch-mode virtual mouse stay above the bar, as they were inside the canvas
  // stack. The mouse-mode virtual mouse stays inside the region: see getBodyForMobile.
  Widget withKeyHelpTools(Widget body) => Stack(children: [
        Positioned.fill(child: body),
        Obx(() {
          final chatKeyboardRequested =
              gFFI.chatModel.softKeyboardRequested.value;
          if (_useMacUnifiedChrome() && !chatKeyboardRequested) {
            return const Offstage();
          }
          return KeyHelpTools(
              keyboardIsVisible: keyboardVisibilityController.isVisible &&
                  (_showEdit || chatKeyboardRequested),
              showGestureHelp: _showGestureHelp);
        }),
        Obx(() {
          // Always read both Rx observables unconditionally so GetX Obx never
          // throws when short-circuiting on Android peers or cursorEmbedded.
          final isRelativeMouse = gFFI.inputModel.relativeMouseMode.value;
          final isPhysicalMouse = inputModel.isPhysicalMouse.value;
          final canShowCursor = !gFFI.ffiModel.isPeerAndroid &&
              !gFFI.canvasModel.cursorEmbedded &&
              !isRelativeMouse &&
              (isPhysicalMouse || !_shouldHideLegacyCursorPaint());
          return canShowCursor
              ? RepaintBoundary(child: CursorPaint(widget.id))
              : const SizedBox.shrink();
        }),
        if (gFFI.ffiModel.touchMode)
          FloatingMouse(
            ffi: gFFI,
          ),
      ]);

  Widget getBodyForMobile() {
    return Container(
        color: MyTheme.canvasColor,
        child: Stack(children: () {
          final paints = [
            RepaintBoundary(
              child: ImagePaint(
                ffiModel: gFFI.ffiModel,
                thumbnailBoundaryKey: _thumbnailBoundaryKey,
              ),
            ),
            Positioned(
              top: 10,
              right: 10,
              child: RepaintBoundary(
                child: QualityMonitor(gFFI.qualityMonitorModel),
              ),
            ),
            SizedBox(
              width: 0,
              height: 0,
              child: !_showEdit
                  ? Container()
                  : TextFormField(
                      textInputAction: TextInputAction.newline,
                      autocorrect: false,
                      // Flutter 3.16.9 Android.
                      // `enableSuggestions` causes secure keyboard to be shown.
                      // https://github.com/flutter/flutter/issues/139143
                      // https://github.com/flutter/flutter/issues/146540
                      // enableSuggestions: false,
                      autofocus: true,
                      focusNode: _mobileFocusNode,
                      maxLines: null,
                      controller: _textController,
                      // trick way to make backspace work always
                      keyboardType: TextInputType.multiline,
                      // Full TextEditingValue (including IME composing range) is
                      // observed by `_imeBridge` via `_textController.addListener`.
                    ).workaroundFreezeLinuxMint(),
            ),
          ];
          // Holding a virtual button while another finger drags needs both pointers in the canvas
          // recognizers (isSpecialHoldDragActive), so these stay inside the gesture region.
          if (!gFFI.ffiModel.touchMode) {
            paints.add(FloatingMouseWidgets(
              ffi: gFFI,
            ));
          }
          if (_showEdit &&
              (keyboardVisibilityController.isVisible ||
                  MediaQuery.viewInsetsOf(context).bottom > 0 ||
                  _macKeyboardPanelOpen)) {
            final previewOrientation = MediaQuery.orientationOf(context);
            final previewBottomOffset = (_useMacUnifiedChrome() &&
                    _macKeyboardPanelOpen &&
                    previewOrientation == Orientation.landscape)
                ? _landscapeKeyboardOverlayHeight(
                    previewOrientation,
                    viewInsetBottom: MediaQuery.viewInsetsOf(context).bottom,
                    viewportHeight: MediaQuery.sizeOf(context).height,
                    bottomSafeInset: MacKeyboardPanel.bottomSafeInsetOf(context),
                  )
                : 0.0;
            paints.add(
              Positioned(
                left: 8,
                right: 8,
                bottom: 6 + previewBottomOffset,
                child: MacImePreviewPill(previewText: _imeBridge.previewText),
              ),
            );
          }
          return paints;
        }()));
  }

  Widget getBodyForDesktopWithListener() {
    final ffiModel = Provider.of<FfiModel>(context);
    var paints = <Widget>[ImagePaint(ffiModel: ffiModel)];
    if (showCursorPaint) {
      final cursor = bind.sessionGetToggleOptionSync(
          sessionId: sessionId, arg: 'show-remote-cursor');
      if (ffiModel.keyboard || cursor) {
        paints.add(CursorPaint(widget.id));
      }
    }
    return Container(
        color: MyTheme.canvasColor, child: Stack(children: paints));
  }

  List<TTextMenu> _getMobileActionMenus() {
    if (gFFI.ffiModel.pi.platform != kPeerPlatformAndroid ||
        !gFFI.ffiModel.keyboard) {
      return [];
    }
    final enabled = versionCmp(gFFI.ffiModel.pi.version, '1.2.7') >= 0;
    if (!enabled) return [];
    return [
      TTextMenu(
        child: Text(translate('Back')),
        onPressed: () => gFFI.inputModel.onMobileBack(),
      ),
      TTextMenu(
        child: Text(translate('Home')),
        onPressed: () => gFFI.inputModel.onMobileHome(),
      ),
      TTextMenu(
        child: Text(translate('Apps')),
        onPressed: () => gFFI.inputModel.onMobileApps(),
      ),
      TTextMenu(
        child: Text(translate('Volume up')),
        onPressed: () => gFFI.inputModel.onMobileVolumeUp(),
      ),
      TTextMenu(
        child: Text(translate('Volume down')),
        onPressed: () => gFFI.inputModel.onMobileVolumeDown(),
      ),
      TTextMenu(
        child: Text(translate('Power')),
        onPressed: () => gFFI.inputModel.onMobilePower(),
      ),
    ];
  }

  void showActions(String id) async {
    final size = MediaQuery.of(context).size;
    final x = 120.0;
    final y = size.height;
    final mobileActionMenus = _getMobileActionMenus();
    final menus = toolbarControls(context, id, gFFI);

    final List<PopupMenuEntry<int>> more = [
      ...mobileActionMenus
          .asMap()
          .entries
          .map((e) =>
              PopupMenuItem<int>(child: e.value.getChild(), value: e.key))
          .toList(),
      if (mobileActionMenus.isNotEmpty) PopupMenuDivider(),
      ...menus
          .asMap()
          .entries
          .map((e) => PopupMenuItem<int>(
              child: e.value.getChild(),
              value: e.key + mobileActionMenus.length))
          .toList(),
    ];
    () async {
      _openOwnedPopupCount++;
      int? index;
      try {
        index = await showMenu(
          context: context,
          position: RelativeRect.fromLTRB(x, y, x, y),
          items: more,
          elevation: 8,
        );
      } finally {
        _openOwnedPopupCount--;
      }
      if (index != null) {
        if (index < mobileActionMenus.length) {
          mobileActionMenus[index].onPressed?.call();
        } else if (index < mobileActionMenus.length + more.length) {
          menus[index - mobileActionMenus.length].onPressed?.call();
        }
      }
    }();
  }

  void _registerMobileChatShortcut() {
    // Text chat overlay is disabled in KapiDesk.
    gFFI.shortcutModel.unregister(kShortcutActionToggleChat);
  }

  onPressedTextChat(String id, {bool requestSoftKeyboard = true}) {
    if (gFFI.chatModel.chatWindowOverlayEntry == null) {
      setState(() => _showEdit = false);
    }
    gFFI.chatModel.changeCurrentKey(MessageKey(id, ChatModel.clientModeID));
    gFFI.chatModel.toggleChatOverlay(requestSoftKeyboard: requestSoftKeyboard);
  }

  showChatOptions(String id) async {
    onPressVoiceCall() => bind.sessionRequestVoiceCall(sessionId: sessionId);
    onPressEndVoiceCall() => bind.sessionCloseVoiceCall(sessionId: sessionId);

    makeTextMenu(String label, Widget icon, VoidCallback onPressed,
            {TextStyle? labelStyle}) =>
        TTextMenu(
          child: Text(translate(label), style: labelStyle),
          trailingIcon: Transform.scale(
            scale: (isDesktop || isWebDesktop) ? 0.8 : 1,
            child: IgnorePointer(
              child: IconButton(
                onPressed: null,
                icon: icon,
              ),
            ),
          ),
          onPressed: onPressed,
        );

    final isInVoice = [
      VoiceCallStatus.waitingForResponse,
      VoiceCallStatus.connected
    ].contains(gFFI.chatModel.voiceCallStatus.value);
    final menus = [
      makeTextMenu('Text chat', Icon(Icons.message, color: MyTheme.accent),
          () => onPressedTextChat(widget.id)),
      isInVoice
          ? makeTextMenu(
              'End voice call',
              SvgPicture.asset(
                'assets/call_wait.svg',
                colorFilter:
                    ColorFilter.mode(Colors.redAccent, BlendMode.srcIn),
              ),
              onPressEndVoiceCall,
              labelStyle: TextStyle(color: Colors.redAccent))
          : makeTextMenu(
              'Voice call',
              SvgPicture.asset(
                'assets/call_wait.svg',
                colorFilter: ColorFilter.mode(MyTheme.accent, BlendMode.srcIn),
              ),
              onPressVoiceCall),
    ];

    final menuItems = menus
        .asMap()
        .entries
        .map((e) => PopupMenuItem<int>(child: e.value.getChild(), value: e.key))
        .toList();
    Future.delayed(Duration.zero, () async {
      final size = MediaQuery.of(context).size;
      final x = 120.0;
      final y = size.height;
      _openOwnedPopupCount++;
      int? index;
      try {
        index = await showMenu(
          context: context,
          position: RelativeRect.fromLTRB(x, y, x, y),
          items: menuItems,
          elevation: 8,
        );
      } finally {
        _openOwnedPopupCount--;
      }
      if (index != null && index < menus.length) {
        menus[index].onPressed?.call();
      }
    });
  }

  /// aka changeTouchMode
  BottomAppBar getGestureHelp() {
    return BottomAppBar(
        child: SingleChildScrollView(
            controller: ScrollController(),
            padding: EdgeInsets.symmetric(vertical: 10),
            child: GestureHelp(
              touchMode: gFFI.ffiModel.touchMode,
              onTouchModeChange: (t) {
                gFFI.ffiModel.toggleTouchMode();
                final v = gFFI.ffiModel.touchMode ? 'Y' : 'N';
                bind.mainSetLocalOption(key: kOptionTouchMode, value: v);
              },
              virtualMouseMode: gFFI.ffiModel.virtualMouseMode,
              inputModel: gFFI.inputModel,
              peerPlatform: gFFI.ffiModel.pi.platform,
            )));
  }

  // * Currently mobile does not enable map mode
  // void changePhysicalKeyboardInputMode() async {
  //   var current = await bind.sessionGetKeyboardMode(id: widget.id) ?? "legacy";
  //   gFFI.dialogManager.show((setState, close) {
  //     void setMode(String? v) async {
  //       await bind.sessionSetKeyboardMode(id: widget.id, value: v ?? "");
  //       setState(() => current = v ?? '');
  //       Future.delayed(Duration(milliseconds: 300), close);
  //     }
  //
  //     return CustomAlertDialog(
  //         title: Text(translate('Physical Keyboard Input Mode')),
  //         content: Column(mainAxisSize: MainAxisSize.min, children: [
  //           getRadio('Legacy mode', 'legacy', current, setMode),
  //           getRadio('Map mode', 'map', current, setMode),
  //         ]));
  //   }, clickMaskDismiss: true);
  // }
}

class KeyHelpTools extends StatefulWidget {
  final bool keyboardIsVisible;
  final bool showGestureHelp;

  /// need to show by external request, etc [keyboardIsVisible] or [changeTouchMode]
  bool get requestShow => keyboardIsVisible || showGestureHelp;

  KeyHelpTools(
      {required this.keyboardIsVisible, required this.showGestureHelp});

  @override
  State<KeyHelpTools> createState() => _KeyHelpToolsState();
}

class _KeyHelpToolsState extends State<KeyHelpTools> {
  var _more = true;
  var _fn = false;
  var _pin = false;
  final _keyboardVisibilityController = KeyboardVisibilityController();
  final _key = GlobalKey();

  InputModel get inputModel => gFFI.inputModel;

  Widget wrap(String text, void Function() onPressed,
      {bool? active, IconData? icon}) {
    return TextButton(
        style: TextButton.styleFrom(
          minimumSize: Size(0, 0),
          padding: EdgeInsets.symmetric(vertical: 10, horizontal: 9.75),
          //adds padding inside the button
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          //limits the touch area to the button area
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(5.0),
          ),
          backgroundColor: active == true ? MyTheme.accent80 : null,
        ),
        child: icon != null
            ? Icon(icon, size: 14, color: Colors.white)
            : Text(translate(text),
                style: TextStyle(color: Colors.white, fontSize: 11)),
        onPressed: onPressed);
  }

  _updateRect() {
    RenderObject? renderObject = _key.currentContext?.findRenderObject();
    if (renderObject == null) {
      return;
    }
    if (renderObject is RenderBox) {
      final size = renderObject.size;
      Offset pos = renderObject.localToGlobal(Offset.zero);
      gFFI.cursorModel.keyHelpToolsVisibilityChanged(
          Rect.fromLTWH(pos.dx, pos.dy, size.width, size.height),
          widget.keyboardIsVisible);
    }
  }

  @override
  Widget build(BuildContext context) {
    final keyboard = HardwareKeyboard.instance;
    // Keep touch selections visible without physical modifiers opening the bar.
    final hasTouchModifier = (inputModel.ctrl && !keyboard.isControlPressed) ||
        (inputModel.alt && !keyboard.isAltPressed) ||
        (inputModel.shift && !keyboard.isShiftPressed) ||
        (inputModel.command && !keyboard.isMetaPressed);
    if (!_pin && !hasTouchModifier && !widget.requestShow) {
      gFFI.cursorModel
          .keyHelpToolsVisibilityChanged(null, widget.keyboardIsVisible);
      return Offstage();
    }
    final size = MediaQuery.of(context).size;

    final pi = gFFI.ffiModel.pi;
    final isMac = pi.platform == kPeerPlatformMacOS;
    final isWin = pi.platform == kPeerPlatformWindows;
    final isLinux = pi.platform == kPeerPlatformLinux;
    final modifiers = <Widget>[
      wrap('Ctrl ', () {
        setState(() => inputModel.ctrl = !inputModel.ctrl);
      }, active: inputModel.ctrl),
      wrap(' Alt ', () {
        setState(() => inputModel.alt = !inputModel.alt);
      }, active: inputModel.alt),
      wrap('Shift', () {
        setState(() => inputModel.shift = !inputModel.shift);
      }, active: inputModel.shift),
      wrap(isMac ? ' Cmd ' : ' Win ', () {
        setState(() => inputModel.command = !inputModel.command);
      }, active: inputModel.command),
    ];
    final keys = <Widget>[
      wrap(
          ' Fn ',
          () => setState(
                () {
                  _fn = !_fn;
                  if (_fn) {
                    _more = false;
                  }
                },
              ),
          active: _fn),
      wrap(
          '',
          () => setState(
                () => _pin = !_pin,
              ),
          active: _pin,
          icon: Icons.push_pin),
      wrap(
          ' ... ',
          () => setState(
                () {
                  _more = !_more;
                  if (_more) {
                    _fn = false;
                  }
                },
              ),
          active: _more),
    ];
    final fn = <Widget>[
      SizedBox(width: 9999),
    ];
    for (var i = 1; i <= 12; ++i) {
      final name = 'F$i';
      fn.add(wrap(name, () {
        inputModel.inputKey('VK_$name');
      }));
    }
    final more = <Widget>[
      SizedBox(width: 9999),
      wrap('Esc', () {
        inputModel.inputKey('VK_ESCAPE');
      }),
      wrap('Tab', () {
        inputModel.inputKey('VK_TAB');
      }),
      wrap('Home', () {
        inputModel.inputKey('VK_HOME');
      }),
      wrap('End', () {
        inputModel.inputKey('VK_END');
      }),
      wrap('Ins', () {
        inputModel.inputKey('VK_INSERT');
      }),
      wrap('Del', () {
        inputModel.inputKey('VK_DELETE');
      }),
      wrap('PgUp', () {
        inputModel.inputKey('VK_PRIOR');
      }),
      wrap('PgDn', () {
        inputModel.inputKey('VK_NEXT');
      }),
      // to-do: support PrtScr on Mac
      if (isWin || isLinux)
        wrap('PrtScr', () {
          inputModel.inputKey('VK_SNAPSHOT');
        }),
      if (isWin || isLinux)
        wrap('ScrollLock', () {
          inputModel.inputKey('VK_SCROLL');
        }),
      if (isWin || isLinux)
        wrap('Pause', () {
          inputModel.inputKey('VK_PAUSE');
        }),
      if (isWin || isLinux)
        // Maybe it's better to call it "Menu"
        // https://en.wikipedia.org/wiki/Menu_key
        wrap('Menu', () {
          inputModel.inputKey('Apps');
        }),
      wrap('Enter', () {
        inputModel.inputKey('VK_ENTER');
      }),
      SizedBox(width: 9999),
      wrap('', () {
        inputModel.inputKey('VK_LEFT');
      }, icon: Icons.keyboard_arrow_left),
      wrap('', () {
        inputModel.inputKey('VK_UP');
      }, icon: Icons.keyboard_arrow_up),
      wrap('', () {
        inputModel.inputKey('VK_DOWN');
      }, icon: Icons.keyboard_arrow_down),
      wrap('', () {
        inputModel.inputKey('VK_RIGHT');
      }, icon: Icons.keyboard_arrow_right),
      wrap(isMac ? 'Cmd+C' : 'Ctrl+C', () {
        unawaited(sendPrompt(isMac, 'VK_C'));
      }),
      wrap(isMac ? 'Cmd+V' : 'Ctrl+V', () {
        unawaited(sendPrompt(isMac, 'VK_V'));
      }),
      wrap(isMac ? 'Cmd+S' : 'Ctrl+S', () {
        unawaited(sendPrompt(isMac, 'VK_S'));
      }),
    ];
    final space = size.width > 320 ? 4.0 : 2.0;
    // 500 ms is long enough for this widget to be built!
    Future.delayed(Duration(milliseconds: 500), () {
      _updateRect();
    });
    return Container(
        key: _key,
        color: Color(0xAA000000),
        padding: EdgeInsets.only(
            top: _keyboardVisibilityController.isVisible ? 24 : 4, bottom: 8),
        child: Wrap(
          spacing: space,
          runSpacing: space,
          children: <Widget>[SizedBox(width: 9999)] +
              modifiers +
              keys +
              (_fn ? fn : []) +
              (_more ? more : []),
        ));
  }
}

class ImagePaint extends StatelessWidget {
  final FfiModel ffiModel;
  final GlobalKey? thumbnailBoundaryKey;
  ImagePaint({
    Key? key,
    required this.ffiModel,
    this.thumbnailBoundaryKey,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final m = Provider.of<ImageModel>(context);
    final c = Provider.of<CanvasModel>(context);
    final liveFfiModel = Provider.of<FfiModel>(context);
    var s = c.scale;
    final displays = liveFfiModel.pi.getCurDisplays();
    if (liveFfiModel.isPeerLinux && displays.isNotEmpty) {
      s = s / displays[0].scale;
    }
    final adjust = c.getAdjustY();
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final ffi = c.parent.target;
    if (m.useTextureRender && m.hasTextureFrame && ffi != null) {
      final rect = liveFfiModel.rect;
      final frameW = displays.length == 1 && displays[0].width > 0
          ? displays[0].width.toDouble()
          : (rect?.width ?? 0);
      final frameH = displays.length == 1 && displays[0].height > 0
          ? displays[0].height.toDouble()
          : (rect?.height ?? 0);
      final filterQuality = resolveRemoteImageFilterQuality(
        scale: s,
        devicePixelRatio: dpr,
        isMobilePlatform: isMobile,
        isWebPlatform: isWeb,
      );
      return Obx(() {
        final tid = ffi.textureModel.mobileTextureId.value;
        if (tid < 0 ||
            frameW <= 0 ||
            frameH <= 0 ||
            s <= 0 ||
            c.x.isNaN ||
            c.y.isNaN) {
          return CustomPaint(
            painter: ImagePainter(
              image: m.image,
              x: c.x / s,
              y: (c.y + adjust) / s,
              scale: s,
              devicePixelRatio: dpr,
            ),
          );
        }
        return SizedBox.expand(
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned(
                left: c.x,
                top: c.y + adjust,
                width: frameW * s,
                height: frameH * s,
                child: RepaintBoundary(
                  key: thumbnailBoundaryKey,
                  child: Texture(
                    textureId: tid,
                    filterQuality: filterQuality,
                  ),
                ),
              ),
            ],
          ),
        );
      });
    }
    return CustomPaint(
      painter: ImagePainter(
        image: m.image,
        x: c.x / s,
        y: (c.y + adjust) / s,
        scale: s,
        devicePixelRatio: dpr,
      ),
    );
  }
}

class CursorPaint extends StatelessWidget {
  late final String id;
  CursorPaint(this.id);

  @override
  Widget build(BuildContext context) {
    final m = Provider.of<CursorModel>(context);
    final c = Provider.of<CanvasModel>(context);
    final ffiModel = Provider.of<FfiModel>(context);
    final s = c.scale;
    double hotx = m.hotx;
    double hoty = m.hoty;
    var image = m.image;
    if (image == null) {
      if (preDefaultCursor.image != null) {
        image = preDefaultCursor.image;
        hotx = preDefaultCursor.image!.width / 2;
        hoty = preDefaultCursor.image!.height / 2;
      }
    }
    if (preForbiddenCursor.image != null &&
        !ffiModel.viewOnly &&
        !ffiModel.keyboard &&
        !ShowRemoteCursorState.find(id).value) {
      image = preForbiddenCursor.image;
      hotx = preForbiddenCursor.image!.width / 2;
      hoty = preForbiddenCursor.image!.height / 2;
    }
    if (image == null) {
      return Offstage();
    }

    final minSize = 12.0;
    double mins =
        minSize / (image.width > image.height ? image.width : image.height);
    double factor = 1.0;
    if (s < mins) {
      factor = s / mins;
    }
    final s2 = s < mins ? mins : s;
    final adjust = c.getAdjustY();
    return CustomPaint(
      painter: ImagePainter(
          image: image,
          x: (m.x - hotx) * factor + c.x / s2,
          y: (m.y - hoty) * factor + (c.y + adjust) / s2,
          scale: s2),
    );
  }
}

void showOptions(
    BuildContext context, String id, OverlayDialogManager dialogManager) async {
  var displays = <Widget>[];
  final pi = gFFI.ffiModel.pi;
  final image = gFFI.ffiModel.getConnectionImageText();
  if (image != null) {
    displays.add(Padding(padding: const EdgeInsets.only(top: 8), child: image));
  }
  final privacyModeState = PrivacyModeState.find(id);
  if (pi.displays.length > 1 &&
      pi.currentDisplay != kAllDisplayValue &&
      (privacyModeState.isEmpty ||
          allowDisplaySwitchInPrivacyMode(pi, privacyModeState.value))) {
    final cur = pi.currentDisplay;
    final children = <Widget>[];
    final isDarkTheme = MyTheme.currentThemeMode() == ThemeMode.dark;
    final numColorSelected = Colors.white;
    final numColorUnselected = isDarkTheme ? Colors.grey : Colors.black87;
    // We can't use `Theme.of(context).primaryColor` here, the color is:
    // - light theme: 0xff2196f3 (Colors.blue)
    // - dark theme: 0xff212121 (the canvas color?)
    final numBgSelected =
        Theme.of(context).colorScheme.primary.withOpacity(0.6);
    for (var i = 0; i < pi.displays.length; ++i) {
      children.add(InkWell(
          onTap: () {
            if (i == cur) return;
            openMonitorInTheSameTab(i, gFFI, pi);
            gFFI.dialogManager.dismissAll();
          },
          child: Ink(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                  border: Border.all(color: Theme.of(context).hintColor),
                  borderRadius: BorderRadius.circular(2),
                  color: i == cur ? numBgSelected : null),
              child: Center(
                  child: Text((i + 1).toString(),
                      style: TextStyle(
                          color:
                              i == cur ? numColorSelected : numColorUnselected,
                          fontWeight: FontWeight.bold))))));
    }
    displays.add(Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Wrap(
          alignment: WrapAlignment.center,
          spacing: 8,
          children: children,
        )));
  }
  if (displays.isNotEmpty) {
    displays.add(const Divider(color: MyTheme.border));
  }

  List<TRadioMenu<String>> viewStyleRadios =
      await toolbarViewStyle(context, id, gFFI);
  List<TRadioMenu<String>> imageQualityRadios =
      await toolbarImageQuality(context, id, gFFI);
  List<TRadioMenu<String>> codecRadios = await toolbarCodec(context, id, gFFI);
  List<TToggleMenu> cursorToggles = await toolbarCursor(context, id, gFFI);
  List<TToggleMenu> displayToggles =
      await toolbarDisplayToggle(context, id, gFFI);
  if (isMobile) {
    displayToggles.insert(
        0,
        TToggleMenu(
            child: Text(translate('Lock canvas')),
            value: gFFI.canvasModel.locked,
            onChanged: (value) => gFFI.canvasModel.setLocked(value == true)));
  }

  List<TToggleMenu> privacyModeList = [];
  if ((gFFI.ffiModel.pi.features.privacyMode && gFFI.ffiModel.keyboard) ||
      privacyModeState.isNotEmpty) {
    privacyModeList = toolbarPrivacyMode(privacyModeState, context, id, gFFI);
    if (privacyModeList.length == 1) {
      displayToggles.add(privacyModeList[0]);
    }
  }

  dialogManager.show((setState, close, context) {
    var viewStyle =
        (viewStyleRadios.isNotEmpty ? viewStyleRadios[0].groupValue : '').obs;
    var imageQuality =
        (imageQualityRadios.isNotEmpty ? imageQualityRadios[0].groupValue : '')
            .obs;
    var codec = (codecRadios.isNotEmpty ? codecRadios[0].groupValue : '').obs;
    final radios = [
      for (var e in viewStyleRadios)
        Obx(() => getRadio<String>(
            e.child,
            e.value,
            viewStyle.value,
            e.onChanged != null
                ? (v) {
                    e.onChanged?.call(v);
                    if (v != null) viewStyle.value = v;
                  }
                : null)),
      // Show custom scale controls when custom view style is selected
      Obx(() => viewStyle.value == kRemoteViewStyleCustom
          ? MobileCustomScaleControls(ffi: gFFI)
          : const SizedBox.shrink()),
      const Divider(color: MyTheme.border),
      for (var e in imageQualityRadios)
        Obx(() => getRadio<String>(
            e.child,
            e.value,
            imageQuality.value,
            e.onChanged != null
                ? (v) {
                    e.onChanged?.call(v);
                    if (v != null) imageQuality.value = v;
                  }
                : null)),
      const Divider(color: MyTheme.border),
      for (var e in codecRadios)
        Obx(() => getRadio<String>(
            e.child,
            e.value,
            codec.value,
            e.onChanged != null
                ? (v) {
                    e.onChanged?.call(v);
                    if (v != null) codec.value = v;
                  }
                : null)),
      if (codecRadios.isNotEmpty) const Divider(color: MyTheme.border),
    ];
    final rxCursorToggleValues = cursorToggles.map((e) => e.value.obs).toList();
    final cursorTogglesList = cursorToggles
        .asMap()
        .entries
        .map((e) => Obx(() => CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            value: rxCursorToggleValues[e.key].value,
            onChanged: e.value.onChanged != null
                ? (v) {
                    e.value.onChanged?.call(v);
                    if (v != null) rxCursorToggleValues[e.key].value = v;
                  }
                : null,
            title: e.value.child)))
        .toList();

    final rxToggleValues = displayToggles.map((e) => e.value.obs).toList();
    final displayTogglesList = displayToggles
        .asMap()
        .entries
        .map((e) => Obx(() => CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            value: rxToggleValues[e.key].value,
            onChanged: e.value.onChanged != null
                ? (v) {
                    e.value.onChanged?.call(v);
                    if (v != null) rxToggleValues[e.key].value = v;
                  }
                : null,
            title: e.value.child)))
        .toList();
    final toggles = [
      ...cursorTogglesList,
      if (cursorToggles.isNotEmpty) const Divider(color: MyTheme.border),
      ...displayTogglesList,
    ];

    Widget privacyModeWidget = Offstage();
    if (privacyModeList.length > 1) {
      privacyModeWidget = ListTile(
        contentPadding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        title: Text(translate('Privacy mode')),
        onTap: () => setPrivacyModeDialog(
            dialogManager, privacyModeList, privacyModeState),
      );
    }

    var popupDialogMenus = List<Widget>.empty(growable: true);
    final resolution = getResolutionMenu(gFFI, id);
    if (resolution != null) {
      popupDialogMenus.add(ListTile(
        contentPadding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        title: resolution.child,
        onTap: () {
          close();
          resolution.onPressed?.call();
        },
      ));
    }
    final virtualDisplayMenu = getVirtualDisplayMenu(gFFI, id);
    if (virtualDisplayMenu != null) {
      popupDialogMenus.add(ListTile(
        contentPadding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        title: virtualDisplayMenu.child,
        onTap: () {
          close();
          virtualDisplayMenu.onPressed?.call();
        },
      ));
    }
    if (popupDialogMenus.isNotEmpty) {
      popupDialogMenus.add(const Divider(color: MyTheme.border));
    }

    return CustomAlertDialog(
      content: Column(
          mainAxisSize: MainAxisSize.min,
          children: displays +
              radios +
              popupDialogMenus +
              toggles +
              [privacyModeWidget]),
    );
  }, clickMaskDismiss: true, backDismiss: true).then((value) {
    _disableAndroidSoftKeyboard();
  });
}

TTextMenu? getVirtualDisplayMenu(FFI ffi, String id) {
  if (!showVirtualDisplayMenu(ffi)) {
    return null;
  }
  return TTextMenu(
    child: Text(translate("Virtual display")),
    onPressed: () {
      ffi.dialogManager.show((setState, close, context) {
        final children = getVirtualDisplayMenuChildren(ffi, id, close);
        return CustomAlertDialog(
          title: Text(translate('Virtual display')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: children,
          ),
        );
      }, clickMaskDismiss: true, backDismiss: true).then((value) {
        _disableAndroidSoftKeyboard();
      });
    },
  );
}

TTextMenu? getResolutionMenu(FFI ffi, String id) {
  final ffiModel = ffi.ffiModel;
  final pi = ffiModel.pi;
  final resolutions = pi.resolutions;
  final display = pi.tryGetDisplayIfNotAllDisplay(display: pi.currentDisplay);

  final visible =
      ffiModel.keyboard && (resolutions.length > 1) && display != null;
  if (!visible) return null;

  return TTextMenu(
    child: Text(translate("Resolution")),
    onPressed: () {
      final pairs = resolutions
          .map((e) => RemoteResolutionPair(e.width, e.height))
          .toList(growable: false);
      final effective = resolveEffectiveDisplayResolution(
        width: display.width,
        height: display.height,
        scale: display.scale,
        peerPlatform: pi.platform,
        supportedResolutions: pairs,
      );
      final options = classifyResolutionOptions(
        resolutions: pairs,
        peerPlatform: pi.platform,
        current: effective,
        originalWidth: display.originalWidth,
        originalHeight: display.originalHeight,
      );
      final hiDpi = options.where((o) => o.isHiDpi).toList(growable: false);
      final phys = options.where((o) => o.isPhysical1x).toList(growable: false);
      final ordered = (hiDpi.isNotEmpty && phys.isNotEmpty)
          ? [...hiDpi, ...phys]
          : options;

      ffi.dialogManager.show((setState, close, context) {
        final children = <Widget>[
          if (effective.isHiDpi)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                '当前：${effective.summaryLabel}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          if (display.originalWidth > 0 &&
              display.originalHeight > 0 &&
              (display.originalWidth != effective.width ||
                  display.originalHeight != effective.height) &&
              options.any((o) =>
                  o.width == display.originalWidth &&
                  o.height == display.originalHeight))
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.restore_rounded, size: 18),
              title: Text(
                  '${translate('resolution_original_tip')} (${display.originalWidth}×${display.originalHeight})'),
              onTap: () {
                close();
                bind.sessionChangeResolution(
                  sessionId: ffi.sessionId,
                  display: pi.currentDisplay,
                  width: display.originalWidth,
                  height: display.originalHeight,
                );
                showToast(
                    '已请求恢复原始分辨率：${display.originalWidth}×${display.originalHeight}');
              },
            ),
          ...ordered.map((e) {
            final suffix = e.isHiDpi
                ? ' (HiDPI)'
                : (e.isPhysical1x ? ' (1x 物理)' : '');
            final origTag = e.isOriginal ? ' · 原始' : '';
            return getRadio<String>(
              Text('${e.width}×${e.height}$suffix$origTag'),
              e.key,
              effective.key,
              (value) {
                close();
                bind.sessionChangeResolution(
                  sessionId: ffi.sessionId,
                  display: pi.currentDisplay,
                  width: e.width,
                  height: e.height,
                );
                showToast('已请求切换分辨率：${e.width}×${e.height}');
              },
            );
          }),
        ];
        return CustomAlertDialog(
          title: Text(translate('Resolution')),
          content: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.55,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: children,
              ),
            ),
          ),
        );
      }, clickMaskDismiss: true, backDismiss: true).then((value) {
        _disableAndroidSoftKeyboard();
      });
    },
  );
}

Future<void> sendPrompt(bool isMac, String key) {
  return gFFI.inputModel.sendKeyCombo(
    key,
    command: isMac,
    ctrl: !isMac,
  );
}

class FABLocation extends FloatingActionButtonLocation {
  FloatingActionButtonLocation location;
  double offsetX;
  double offsetY;
  FABLocation(this.location, this.offsetX, this.offsetY);

  @override
  Offset getOffset(ScaffoldPrelayoutGeometry scaffoldGeometry) {
    final offset = location.getOffset(scaffoldGeometry);
    return Offset(offset.dx + offsetX, offset.dy + offsetY);
  }
}

/// Opaque full-screen stack barrier that intercepts all pointer and hover
/// events over the frozen remote canvas while a silent resume reconnect is in
/// progress, leaving only overlays stacked above it (such as
/// [SilentResumeStatusBanner]) interactive.
class SilentResumeTouchBarrier extends StatelessWidget {
  const SilentResumeTouchBarrier({super.key});

  @override
  Widget build(BuildContext context) {
    return const Positioned.fill(
      child: MouseRegion(
        opaque: true,
        child: AbsorbPointer(
          absorbing: true,
          child: SizedBox.expand(
            child: ColoredBox(color: Colors.transparent),
          ),
        ),
      ),
    );
  }
}

/// Non-blocking top status pill shown during silent mobile resume reconnect.
class SilentResumeStatusBanner extends StatelessWidget {
  const SilentResumeStatusBanner({
    super.key,
    required this.label,
    required this.cancelTooltip,
    required this.onCancel,
  });

  final String label;
  final String cancelTooltip;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Positioned(
      top: 8,
      left: 0,
      right: 0,
      child: SafeArea(
        bottom: false,
        child: Center(
          child: Material(
            color: colors.surface,
            elevation: 2,
            borderRadius: BorderRadius.circular(24),
            child: Padding(
              padding: const EdgeInsets.only(left: 14),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                const SizedBox.square(
                  dimension: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 8),
                Text(label),
                IconButton(
                  icon: const Icon(Icons.close, size: 18),
                  tooltip: cancelTooltip,
                  onPressed: onCancel,
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

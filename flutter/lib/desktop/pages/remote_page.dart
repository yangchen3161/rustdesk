import 'dart:async';
import 'dart:io' as io;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/scheduler.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:flutter_hbb/common/kapi_resolution_matcher.dart';
import 'package:flutter_hbb/models/kapi_peer_thumbnail_store.dart';
import 'package:flutter_hbb/models/state_model.dart';

import '../../consts.dart';
import '../../common/widgets/overlay.dart';
import '../../common/widgets/remote_input.dart';
import '../../common.dart';
import '../../common/widgets/dialog.dart';
import '../../common/widgets/toolbar.dart';
import '../../models/model.dart';
import '../../models/input_model.dart';
import '../../models/platform_model.dart';
import '../../models/shortcut_model.dart';
import '../../common/shared_state.dart';
import '../../utils/image.dart';
import '../kapidesk/kapi_desktop_ui_config.dart';
import '../kapidesk/kapi_remote_control_center.dart';
import '../widgets/remote_toolbar.dart';
import '../widgets/kb_layout_type_chooser.dart';
import '../widgets/tabbar_widget.dart';
import 'macos_full_screen_focus_recovery.dart';

import 'package:flutter_hbb/native/custom_cursor.dart'
    if (dart.library.html) 'package:flutter_hbb/web/custom_cursor.dart';

final SimpleWrapper<bool> _firstEnterImage = SimpleWrapper(false);

// Used to skip session close if "move to new window" is clicked.
final Map<String, bool> closeSessionOnDispose = {};

/// Returns true when local desktop UI (Control Center overlay scope, menus,
/// dialogs, text fields, buttons) currently owns focus so Windows focus-return
/// recovery must not steal it back to the remote canvas.
///
/// Passive scopes — the root scope, the page's route scope, and any
/// [RawKeyFocusScope] internal child scope (either this tab's or another tab's
/// after `_rawKeyFocusNode.unfocus()`) — return false.
@visibleForTesting
bool isLocalInteractiveFocusNode({
  required BuildContext context,
  required FocusNode remoteKeyFocusNode,
  FocusNode? primaryFocus,
}) {
  final primary = primaryFocus ?? FocusManager.instance.primaryFocus;
  if (primary == null || primary == remoteKeyFocusNode) return false;
  if (primary is FocusScopeNode) {
    final routeScope = FocusScope.of(context);
    final isRawKeyScope = primary == remoteKeyFocusNode.enclosingScope ||
        primary.context?.findAncestorWidgetOfExactType<RawKeyFocusScope>() !=
            null;
    return primary != FocusManager.instance.rootScope &&
        primary != routeScope &&
        !isRawKeyScope;
  }
  return true;
}

class RemotePage extends StatefulWidget {
  RemotePage({
    Key? key,
    required this.id,
    required this.toolbarState,
    this.sessionId,
    this.tabWindowId,
    this.password,
    this.loginMethod = '',
    this.display,
    this.displays,
    this.tabController,
    this.switchUuid,
    this.forceRelay,
    this.isSharedPassword,
    this.kapiJoinMode,
    this.kapiForceTakeover = false,
  }) : super(key: key) {
    initSharedStates(id);
  }

  final String id;
  final SessionID? sessionId;
  final int? tabWindowId;
  final int? display;
  final List<int>? displays;
  final String? password;
  final String loginMethod;
  final ToolbarState toolbarState;
  final String? switchUuid;
  final bool? forceRelay;
  final bool? isSharedPassword;
  final String? kapiJoinMode;
  final bool kapiForceTakeover;
  final SimpleWrapper<State<RemotePage>?> _lastState = SimpleWrapper(null);
  final ValueNotifier<FFI?> ffiNotifier = ValueNotifier<FFI?>(null);
  final DateTime sessionStartedAt = DateTime.now();
  final DesktopTabController? tabController;

  FFI get ffi => (_lastState.value! as _RemotePageState)._ffi;
  FFI? get ffiOrNull {
    final f = ffiNotifier.value;
    return (f == null || f.closed) ? null : f;
  }

  void releaseMacOSInputForTabTransfer() {
    if (!isMacOS) return;
    // Release before removing the source tab. Its delayed disposal must not
    // disable a native keyboard hook already acquired by the destination page.
    (_lastState.value! as _RemotePageState)._releaseMacOSRemoteInput();
  }

  @override
  State<RemotePage> createState() {
    final state = _RemotePageState(id);
    _lastState.value = state;
    return state;
  }
}

class _RemotePageState extends State<RemotePage>
    with
        AutomaticKeepAliveClientMixin,
        MultiWindowListener,
        WidgetsBindingObserver,
        TickerProviderStateMixin {
  Timer? _timer;
  String keyboardMode = "legacy";
  bool _isWindowBlur = false;
  // Known macOS remote-input trade-offs (kept simple intentionally):
  // 1. Dialogs rely on FocusNode loss plus middleBlocked, not mirrored dialog
  //    state. Reproduce: activate remote input, open a dialog, then type.
  // 2. Delayed fullscreen recovery can race a local-control focus change; no
  //    owner state is added. Reproduce: focus the toolbar during a Space switch.
  // 3. Input-source switching releases native input without updating this
  //    page's cache. Reproduce: switch sources, then type before and after
  //    clicking the remote image; the click reasserts input.
  // These latches compensate for out-of-order macOS focus events. Treat them
  // as coupled when changing a transition or _syncMacOSKeyboardGrab().
  AppLifecycleState? _macOSLifecycleState;
  bool _macOSLocalFocusLost = false;
  bool _macOSInputActive = false;
  bool _macOSInputSuppressed = false;
  final _macOSFullScreenFocusRecovery = MacOSFullScreenFocusRecovery();
  bool _macOSExplicitFocusRequestPending = false;
  StreamSubscription<DesktopTabState>? _tabStateSubscription;
  final _cursorOverImage = false.obs;
  late RxBool _showRemoteCursor;
  late RxBool _zoomCursor;
  late RxBool _remoteCursorMoved;
  late RxBool _keyboardEnabled;
  final _uniqueKey = UniqueKey();
  final GlobalKey _thumbnailBoundaryKey = GlobalKey();
  Timer? _thumbnailInitialTimer;
  Timer? _thumbnailPeriodicTimer;
  bool _thumbnailCaptureInFlight = false;
  late final int _thumbnailSessionStoreGen =
      KapiPeerThumbnailStore.instance.globalGeneration;

  final _blockableOverlayState = BlockableOverlayState();
  bool _lastImageReady = false;

  final FocusNode _rawKeyFocusNode = FocusNode(debugLabel: "rawkeyFocusNode");

  // Debounce timer for pointer lock center updates during window events.
  // Uses kDefaultPointerLockCenterThrottleMs from consts.dart for the duration.
  Timer? _pointerLockCenterDebounceTimer;
  Timer? _autoFitResolutionDebounceTimer;
  String? _lastAutoFitAppliedKey;
  bool _autoFitListenerAttached = false;
  bool _fileDropHovering = false;

  // We need `_instanceIdOnEnterOrLeaveImage4Toolbar` together with `_onEnterOrLeaveImage4Toolbar`
  // to identify the toolbar instance and its callback function.
  int? _instanceIdOnEnterOrLeaveImage4Toolbar;
  Function(bool)? _onEnterOrLeaveImage4Toolbar;

  late FFI _ffi;
  Worker? _waylandKeyboardModeWorker;
  bool _waylandKeyboardModeNormalized = false;
  bool _waylandKeyboardModeNormalizing = false;

  SessionID get sessionId => _ffi.sessionId;

  _RemotePageState(String id) {
    _initStates(id);
  }

  void _initStates(String id) {
    _zoomCursor = PeerBoolOption.find(id, kOptionZoomCursor);
    _showRemoteCursor = ShowRemoteCursorState.find(id);
    _keyboardEnabled = KeyboardEnabledState.find(id);
    _remoteCursorMoved = RemoteCursorMovedState.find(id);
  }

  @override
  void initState() {
    super.initState();
    _ffi = FFI(widget.sessionId);
    if (isMacOS) {
      // SchedulerBinding.instance.lifecycleState is null in the first connection in a new window.
      _macOSLifecycleState = SchedulerBinding.instance.lifecycleState;
      WidgetsBinding.instance.addObserver(this);
      _tabStateSubscription =
          widget.tabController?.state.listen(_onMacOSTabStateChanged);
    } else if (isWindows) {
      _tabStateSubscription =
          widget.tabController?.state.listen(_onWindowsTabStateChanged);
    }
    Get.put<FFI>(_ffi, tag: widget.id);
    // Defer notification past the current build/layout pass: DesktopTab builds
    // KapiRemoteTopBar (Child 0) before PageView (Child 1) inflates RemotePage.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_ffi.closed) {
        widget.ffiNotifier.value = _ffi;
      }
    });
    _ffi.imageModel.addCallbackOnFirstImage((String peerId) {
      _ffi.canvasModel.activateLocalCursor();
      showKBLayoutTypeChooserIfNeeded(
          _ffi.ffiModel.pi.platform, _ffi.dialogManager);
      _ffi.recordingModel
          .updateStatus(bind.sessionGetIsRecording(sessionId: _ffi.sessionId));
      // Seed shortcut action callbacks once the session is ready, so that
      // global keyboard shortcuts work even if the user never opens the
      // toolbar menu. The returned list is intentionally discarded — the
      // side effect of registering callbacks (inside toolbarControls) is
      // what we want here.
      if (mounted) {
        toolbarControls(context, widget.id, _ffi);
        registerSessionShortcutActions(_ffi,
            tabController: widget.tabController,
            toolbarState: widget.toolbarState);
        registerToolbarShortcuts(context, widget.id, _ffi);
        _scheduleDesktopThumbnailCapture();
        _scheduleAutoFitLocalResolution(const Duration(milliseconds: 250));
      }
    });
    _ffi.ffiModel.addListener(_onFfiModelChangedForAutoFit);
    _autoFitListenerAttached = true;
    _ffi.canvasModel.initializeEdgeScrollFallback(this);
    _ffi.start(
      widget.id,
      password: widget.password,
      loginMethod: widget.loginMethod,
      isSharedPassword: widget.isSharedPassword,
      switchUuid: widget.switchUuid,
      forceRelay: widget.forceRelay,
      tabWindowId: widget.tabWindowId,
      display: widget.display,
      displays: widget.displays,
      kapiJoinMode: widget.kapiJoinMode,
      kapiForceTakeover: widget.kapiForceTakeover,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
      if (_ffi.ffiModel.waitForFirstImage.isTrue && !_ffi.imageModel.hasFrame) {
        _ffi.dialogManager
            .showLoading(translate('Connecting...'), onCancel: closeConnection);
      }
    });
    WakelockManager.enable(_uniqueKey);

    _ffi.ffiModel.updateEventListener(sessionId, widget.id);
    _ffi.qualityMonitorModel.checkShowQualityMonitor(sessionId);
    _ffi.dialogManager.loadMobileActionsOverlayVisible();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Session option should be set after models.dart/FFI.start
      _showRemoteCursor.value = bind.sessionGetToggleOptionSync(
          sessionId: sessionId, arg: 'show-remote-cursor');
      _zoomCursor.value = bind.sessionGetToggleOptionSync(
          sessionId: sessionId, arg: kOptionZoomCursor);
    });
    DesktopMultiWindow.addListener(this);
    // if (!_isCustomCursorInited) {
    //   customCursorController.registerNeedUpdateCursorCallback(
    //       (String? lastKey, String? currentKey) async {
    //     if (_firstEnterImage.value) {
    //       _firstEnterImage.value = false;
    //       return true;
    //     }
    //     return lastKey == null || lastKey != currentKey;
    //   });
    //   _isCustomCursorInited = true;
    // }

    _blockableOverlayState.applyFfi(_ffi);
    // Call onSelected in post frame callback, since we cannot guarantee that the callback will not call setState.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.tabController?.onSelected?.call(widget.id);
    });

    // Register callback to cancel debounce timer when relative mouse mode is disabled
    _ffi.inputModel.onRelativeMouseModeDisabled =
        _cancelPointerLockCenterDebounceTimer;

    _waylandKeyboardModeWorker = ever(_ffi.ffiModel.pi.isSet, (bool isSet) {
      if (isSet) {
        unawaited(_normalizeWaylandKeyboardModeIfNeeded());
      }
    });
    if (_ffi.ffiModel.pi.isSet.value) {
      unawaited(_normalizeWaylandKeyboardModeIfNeeded());
    }
  }

  Future<void> _normalizeWaylandKeyboardModeIfNeeded() async {
    if (!mounted ||
        _waylandKeyboardModeNormalized ||
        _waylandKeyboardModeNormalizing) {
      return;
    }
    _waylandKeyboardModeNormalizing = true;
    try {
      final pi = _ffi.ffiModel.pi;
      if (pi.platform != kPeerPlatformLinux || !pi.isWayland) return;
      final mapSupported = bind.sessionIsKeyboardModeSupported(
          sessionId: sessionId, mode: kKeyMapMode);
      if (!mapSupported) return;
      final current = await bind.sessionGetKeyboardMode(sessionId: sessionId);
      if (!mounted) return;
      if (current == kKeyMapMode) {
        _waylandKeyboardModeNormalized = true;
        return;
      }
      await bind.sessionSetKeyboardMode(
          sessionId: sessionId, value: kKeyMapMode);
      if (!mounted) return;
      await _ffi.inputModel.updateKeyboardMode();
      if (!mounted) return;
      _waylandKeyboardModeNormalized = true;
    } catch (e, st) {
      debugPrint('Failed to normalize Wayland keyboard mode: $e');
      debugPrintStack(stackTrace: st);
    } finally {
      _waylandKeyboardModeNormalizing = false;
    }
  }

  /// Cancel the pointer lock center debounce timer
  void _cancelPointerLockCenterDebounceTimer() {
    _pointerLockCenterDebounceTimer?.cancel();
    _pointerLockCenterDebounceTimer = null;
  }

  bool get _isSelectedTab {
    final controller = widget.tabController;
    if (controller == null) return true;
    final tabState = controller.state.value;
    final selected = tabState.selected;
    return selected >= 0 &&
        selected < tabState.tabs.length &&
        tabState.tabs[selected].key == widget.id;
  }

  bool _windowsHadRemoteFocusBeforeBlur = false;

  // Every Windows requestFocus() must pass this, or a blocking dialog or an
  // inactive tab could hand remote input to this page.
  bool get _windowsCanFocusRemoteInput =>
      _isSelectedTab && _blockableOverlayState.middleBlocked.isFalse;

  bool _hasLocalInteractiveFocus() {
    if (!mounted) return false;
    return isLocalInteractiveFocusNode(
      context: context,
      remoteKeyFocusNode: _rawKeyFocusNode,
    );
  }

  bool get _isMacOSKeyboardContextActive {
    return stateGlobal.isFocused.value && !_isWindowBlur && _isSelectedTab;
  }

  void _onMacOSTabStateChanged(DesktopTabState _) {
    if (!_isSelectedTab) {
      _macOSFullScreenFocusRecovery.cancel();
      _syncMacOSKeyboardGrab();
      return;
    }
    // Tab listeners run synchronously. Defer the selected page so the previous
    // page releases first; a late leave from it can disable the new session.
    scheduleMicrotask(() {
      if (mounted) {
        _syncMacOSKeyboardGrab(reassert: true);
      }
    });
  }

  void _onWindowsTabStateChanged(DesktopTabState _) {
    if (!_isSelectedTab) {
      _windowsHadRemoteFocusBeforeBlur = false;
      _rawKeyFocusNode.unfocus();
      _ffi.inputModel.enterOrLeave(false);
      return;
    }
    scheduleMicrotask(() {
      if (mounted &&
          !_isWindowBlur &&
          _cursorOverImage.value &&
          _windowsCanFocusRemoteInput &&
          (ModalRoute.of(context)?.isCurrent ?? true) &&
          !_rawKeyFocusNode.hasFocus &&
          !_hasLocalInteractiveFocus()) {
        _rawKeyFocusNode.requestFocus();
      }
    });
  }

  void _releaseMacOSRemoteInput() {
    _macOSFullScreenFocusRecovery.cancel();
    _macOSExplicitFocusRequestPending = false;
    _macOSInputSuppressed = true;
    _macOSLocalFocusLost = true;
    _ffi.inputModel.enterOrLeave(false);
    _macOSInputActive = false;
    _rawKeyFocusNode.unfocus();
  }

  void _onMacOSFocusChange() {
    // requestFocus() notifies later; only a recorded explicit request may clear
    // the local-focus-loss latch.
    if (_rawKeyFocusNode.hasPrimaryFocus) {
      final explicitRequest = _macOSExplicitFocusRequestPending;
      _macOSExplicitFocusRequestPending = false;
      if (explicitRequest && _isMacOSKeyboardContextActive) {
        _macOSLocalFocusLost = false;
      }
      _syncMacOSKeyboardGrab(allowInactiveLifecycle: explicitRequest);
    } else {
      if (_macOSInputActive) {
        _ffi.inputModel.enterOrLeave(false);
        _macOSInputActive = false;
      }
      if (_isMacOSKeyboardContextActive) {
        _macOSLocalFocusLost = true;
      }
    }
  }

  // 1. Sync the keyboard grab state with the current context.
  // 2. Call enterOrLeave() to update the input state in the FFI layer.
  // 3. Request or unfocus the raw key focus node based on the current context.
  // Flutter focus and native input are separate; native input activates only
  // after the FocusNode has primary focus.
  void _syncMacOSKeyboardGrab({
    bool reassert = false,
    bool allowInactiveLifecycle = false,
  }) {
    if (!isMacOS) return;
    // A secondary engine may stay hidden while its window is visible, so
    // explicit pointer/fullscreen recovery must bypass the global lifecycle.
    final lifecycleAllowsInput = allowInactiveLifecycle ||
        _macOSLifecycleState == null ||
        _macOSLifecycleState == AppLifecycleState.resumed;
    // Input stays pointer-gated except for focused fullscreen recovery, which
    // compensates when macOS omits PointerEnter during a Space switch.
    final shouldFocus = lifecycleAllowsInput &&
        _isMacOSKeyboardContextActive &&
        !_macOSInputSuppressed &&
        _blockableOverlayState.middleBlocked.isFalse &&
        _cursorOverImage.value &&
        !_macOSLocalFocusLost;
    final hasFocus = _rawKeyFocusNode.hasPrimaryFocus;
    final shouldActivateInput = shouldFocus && hasFocus;

    if (shouldActivateInput != _macOSInputActive ||
        (shouldActivateInput && reassert)) {
      _ffi.inputModel.enterOrLeave(shouldActivateInput);
    }
    _macOSInputActive = shouldActivateInput;

    if (!shouldFocus) {
      _macOSExplicitFocusRequestPending = false;
      if (hasFocus) _rawKeyFocusNode.unfocus();
    } else if (!hasFocus) {
      _macOSExplicitFocusRequestPending = allowInactiveLifecycle;
      _rawKeyFocusNode.requestFocus();
    } else {
      _macOSExplicitFocusRequestPending = false;
    }
  }

  void _restoreMacOSKeyboardAfterFullScreen({
    required int generation,
    bool allowHiddenLifecycle = false,
  }) {
    // Fullscreen callbacks preserve recovery while hidden. Native window focus
    // may bypass a stale hidden lifecycle for the newly visible Space.
    if (!_macOSFullScreenFocusRecovery.isCurrent(generation) ||
        (!allowHiddenLifecycle &&
            _macOSLifecycleState == AppLifecycleState.hidden)) {
      return;
    }
    final contextActive =
        stateGlobal.isFocused.value && !_isWindowBlur && _isSelectedTab;
    // macOS can focus a fullscreen Space without sending PointerEnter. Native
    // window focus is authoritative here; a later blur cancels this generation
    // before an off-screen window can restore input.
    final shouldInferPointerInside = !_cursorOverImage.value &&
        allowHiddenLifecycle &&
        stateGlobal.fullscreen.isTrue &&
        contextActive;
    final canRestore = contextActive &&
        _blockableOverlayState.middleBlocked.isFalse &&
        (_cursorOverImage.value || shouldInferPointerInside);
    if (!_macOSFullScreenFocusRecovery.consume(generation)) return;
    if (!canRestore) {
      // Consuming recovery here requires a later pointer/window/tab event.
      return;
    }
    if (shouldInferPointerInside) {
      _cursorOverImage.value = true;
    }
    _macOSLocalFocusLost = false;
    stateGlobal.getInputSource(force: true);
    _syncMacOSKeyboardGrab(reassert: true, allowInactiveLifecycle: true);
  }

  void _scheduleMacOSKeyboardAfterFullScreen({
    required int generation,
    bool allowHiddenLifecycle = false,
  }) {
    // Fullscreen can deliver FocusNode loss after its callback; wait for frame
    // completion and then advance one event-loop turn before restoring.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Timer.run(() {
        if (mounted) {
          _restoreMacOSKeyboardAfterFullScreen(
            generation: generation,
            allowHiddenLifecycle: allowHiddenLifecycle,
          );
        }
      });
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _queueMacOSKeyboardAfterFullScreen({
    bool allowHiddenLifecycle = false,
  }) {
    final generation = _macOSFullScreenFocusRecovery.queue();
    if (_macOSLifecycleState == AppLifecycleState.paused ||
        _macOSLifecycleState == AppLifecycleState.detached) {
      _macOSFullScreenFocusRecovery.cancel();
      return;
    }
    _scheduleMacOSKeyboardAfterFullScreen(
      generation: generation,
      allowHiddenLifecycle: allowHiddenLifecycle,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (!isMacOS || _macOSLifecycleState == state) return;
    _macOSLifecycleState = state;
    if (state == AppLifecycleState.resumed) {
      _syncMacOSKeyboardGrab(reassert: true);
    } else if (_macOSInputActive) {
      _ffi.inputModel.enterOrLeave(false);
      _macOSInputActive = false;
    }

    final generation = _macOSFullScreenFocusRecovery.pendingGeneration;
    if (generation == null) return;
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.resumed) {
      _scheduleMacOSKeyboardAfterFullScreen(generation: generation);
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _macOSFullScreenFocusRecovery.cancel();
    }
  }

  @override
  void onWindowBlur() {
    super.onWindowBlur();
    // On windows, we use `focus` way to handle keyboard better.
    // Now on Linux, there's some rdev issues which will break the input.
    // We disable the `focus` way for Linux temporarily.
    if (isWindows || isMacOS) {
      _isWindowBlur = true;
    }
    if (isMacOS) {
      _macOSFullScreenFocusRecovery.cancel();
      // A blur or Space switch may not emit PointerExit, so cursor state alone
      // cannot prevent the old remote surface from reclaiming the keyboard.
      _macOSLocalFocusLost = true;
    }
    if (isWindows) {
      _windowsHadRemoteFocusBeforeBlur = _rawKeyFocusNode.hasFocus;
      // unfocus the primary-focus when the whole window is lost focus,
      // and let OS to handle events instead.
      _rawKeyFocusNode.unfocus();
      _ffi.inputModel.enterOrLeave(false);
    }
    stateGlobal.isFocused.value = false;
    _syncMacOSKeyboardGrab();

    // When window loses focus, temporarily release relative mouse mode constraints
    // to allow user to interact with other applications normally.
    // The cursor will be re-hidden and re-centered when window regains focus.
    if (_ffi.inputModel.relativeMouseMode.value) {
      _ffi.inputModel.onWindowBlur();
    }
  }

  @override
  void onWindowFocus() {
    super.onWindowFocus();
    // See [onWindowBlur].
    if (isWindows || isMacOS) {
      _isWindowBlur = false;
    }
    if (isMacOS) stateGlobal.getInputSource(force: true);
    stateGlobal.isFocused.value = true;

    // Normal macOS windows wait for PointerEnter or PointerDown. A focused
    // fullscreen Space queues delayed recovery; if this window blurs again, the
    // pending recovery is cancelled before native input can reactivate.
    // Regression: switch directly between fullscreen remote Spaces without
    // moving or clicking; only the newly focused session may receive input.
    if (isMacOS &&
        stateGlobal.fullscreen.isTrue &&
        !_ffi.inputModel.relativeMouseMode.value) {
      // Native window focus is authoritative when a secondary engine retains a
      // stale hidden lifecycle state after its fullscreen Space becomes visible.
      _queueMacOSKeyboardAfterFullScreen(allowHiddenLifecycle: true);
    }

    // Refocus immediately when the Windows remote window regains focus (e.g.
    // Alt+Tab after copying text in a local app) if the remote canvas previously
    // owned focus or the cursor is over the canvas, so WH_KEYBOARD_LL re-arms
    // before the user presses Ctrl+V / Win+V instead of dropping input. Control
    // Center, menus, modal dialogs, and local text fields retain focus safely.
    final shouldRestoreWindowsFocus = _windowsHadRemoteFocusBeforeBlur;
    _windowsHadRemoteFocusBeforeBlur = false;
    if (isWindows &&
        mounted &&
        !_isWindowBlur &&
        _windowsCanFocusRemoteInput &&
        (ModalRoute.of(context)?.isCurrent ?? true) &&
        !_rawKeyFocusNode.hasFocus &&
        !_hasLocalInteractiveFocus() &&
        (_cursorOverImage.value || shouldRestoreWindowsFocus)) {
      _rawKeyFocusNode.requestFocus();
    }

    // Restore relative mouse mode constraints when window regains focus.
    if (_ffi.inputModel.relativeMouseMode.value) {
      if (isMacOS) {
        // Native relative mode retains pointer capture and does not emit
        // PointerEnter after window focus returns. Restore both latches unless
        // a local overlay still owns input.
        if (_blockableOverlayState.middleBlocked.isFalse) {
          _cursorOverImage.value = true;
          _macOSLocalFocusLost = false;
        }
      } else if (!isWindows || _windowsCanFocusRemoteInput) {
        _rawKeyFocusNode.requestFocus();
      }
      _ffi.inputModel.onWindowFocus();
    }
    _syncMacOSKeyboardGrab(reassert: true, allowInactiveLifecycle: true);
  }

  @override
  void onWindowRestore() {
    super.onWindowRestore();
    // On windows, we use `onWindowRestore` way to handle window restore from
    // a minimized state.
    if (isWindows) {
      _isWindowBlur = false;
    }
    WakelockManager.enable(_uniqueKey);
    // Update pointer lock center when window is restored
    _updatePointerLockCenterIfNeeded();
  }

  // When the window is unminimized, onWindowMaximize or onWindowRestore can be called when the old state was maximized or not.
  @override
  void onWindowMaximize() {
    super.onWindowMaximize();
    WakelockManager.enable(_uniqueKey);
    // Update pointer lock center when window is maximized
    _updatePointerLockCenterIfNeeded();
  }

  @override
  void onWindowResize() {
    super.onWindowResize();
    // Update pointer lock center when window is resized
    _updatePointerLockCenterIfNeeded();
  }

  @override
  void onWindowMove() {
    super.onWindowMove();
    // Update pointer lock center when window is moved
    _updatePointerLockCenterIfNeeded();
    _scheduleAutoFitLocalResolution(const Duration(milliseconds: 450));
  }

  void _onFfiModelChangedForAutoFit() {
    _scheduleAutoFitLocalResolution(const Duration(milliseconds: 250));
  }

  void _scheduleAutoFitLocalResolution(Duration delay) {
    if (!mounted) return;
    _autoFitResolutionDebounceTimer?.cancel();
    _autoFitResolutionDebounceTimer = Timer(delay, () {
      unawaited(_maybeAutoFitLocalResolution());
    });
  }

  Future<void> _maybeAutoFitLocalResolution() async {
    if (!mounted || _ffi.connType != ConnType.defaultConn) return;
    final activeJoinMode = _ffi.ffiModel.kapiJoinMode ?? widget.kapiJoinMode;
    if (activeJoinMode == 'view_only' || activeJoinMode == 'co_connect') {
      return;
    }
    if (!_ffi.ffiModel.keyboard || _ffi.ffiModel.viewOnly) return;
    final pi = _ffi.ffiModel.pi;
    if (!pi.isSet.value || pi.currentDisplay == kAllDisplayValue) return;
    final display = pi.tryGetDisplayIfNotAllDisplay();
    if (display == null) return;
    final isVirtualDisplay = _ffi.ffiModel.isVirtualDisplayResolution;
    if (!isVirtualDisplay && pi.resolutions.length <= 1) return;

    final saved = await bind.mainGetPeerOption(
        id: widget.id, key: kOptionKapiAutoFitResolution);
    if (!mounted) return;
    if (saved.trim().toUpperCase() != 'Y') {
      _lastAutoFitAppliedKey = null;
      return;
    }

    final local = KapiResolutionMatcher.detectLocalDisplay(
      context,
      mainDisplayJsonProvider: isWeb ? null : () => bind.mainGetMainDisplay(),
      isWeb: isWeb,
    );
    if (local == null) return;

    final hostScale = pi.scaleOfDisplay(pi.currentDisplay);
    final best = KapiResolutionMatcher.pickBestFit(
      local: local,
      candidates: pi.resolutions,
      isVirtualDisplay: isVirtualDisplay,
      peerIsMacOS: pi.platform == kPeerPlatformMacOS,
      hostScale: hostScale,
    );
    if (best == null) return;

    final key =
        '${pi.currentDisplay}:${local.cacheKey}:${best.width}x${best.height}';
    final rawRect = _ffi.ffiModel.rect;
    if (rawRect != null &&
        KapiResolutionMatcher.isDisplayAlreadyAtResolution(
          displayWidth: rawRect.width.round(),
          displayHeight: rawRect.height.round(),
          hostScale: hostScale,
          target: best,
        )) {
      _lastAutoFitAppliedKey = key;
      return;
    }
    if (_lastAutoFitAppliedKey == key) return;
    _lastAutoFitAppliedKey = key;

    await bind.sessionChangeResolution(
      sessionId: _ffi.sessionId,
      display: pi.currentDisplay,
      width: best.width,
      height: best.height,
    );
  }

  /// Update pointer lock center with debouncing to avoid excessive updates
  /// during rapid window move/resize events.
  void _updatePointerLockCenterIfNeeded() {
    if (!_ffi.inputModel.relativeMouseMode.value) return;

    // Cancel any pending update and schedule a new one (debounce pattern)
    _pointerLockCenterDebounceTimer?.cancel();
    _pointerLockCenterDebounceTimer = Timer(
      const Duration(milliseconds: kDefaultPointerLockCenterThrottleMs),
      () {
        if (!mounted) return;
        if (_ffi.inputModel.relativeMouseMode.value) {
          _ffi.inputModel.updatePointerLockCenter();
        }
      },
    );
  }

  @override
  void onWindowMinimize() {
    super.onWindowMinimize();
    WakelockManager.disable(_uniqueKey);
    if (isMacOS) {
      _macOSFullScreenFocusRecovery.cancel();
      _isWindowBlur = true;
      _cursorOverImage.value = false;
      stateGlobal.isFocused.value = false;
      _syncMacOSKeyboardGrab();
    } else if (isWindows) {
      _isWindowBlur = true;
      _cursorOverImage.value = false;
      stateGlobal.isFocused.value = false;
      _rawKeyFocusNode.unfocus();
      _ffi.inputModel.enterOrLeave(false);
    }
    // Release cursor constraints when minimized
    if (_ffi.inputModel.relativeMouseMode.value) {
      _ffi.inputModel.onWindowBlur();
    }
  }

  @override
  void onWindowEnterFullScreen() {
    super.onWindowEnterFullScreen();
    if (isMacOS) {
      stateGlobal.setFullscreen(true);
      _queueMacOSKeyboardAfterFullScreen();
    }
    _scheduleAutoFitLocalResolution(const Duration(milliseconds: 450));
  }

  @override
  void onWindowLeaveFullScreen() {
    super.onWindowLeaveFullScreen();
    if (isMacOS) {
      stateGlobal.setFullscreen(false);
      _queueMacOSKeyboardAfterFullScreen();
    }
    _scheduleAutoFitLocalResolution(const Duration(milliseconds: 450));
  }

  @override
  Future<void> dispose() async {
    _thumbnailInitialTimer?.cancel();
    _thumbnailPeriodicTimer?.cancel();
    _autoFitResolutionDebounceTimer?.cancel();
    if (_autoFitListenerAttached) {
      _ffi.ffiModel.removeListener(_onFfiModelChangedForAutoFit);
      _autoFitListenerAttached = false;
    }
    final closeSession = closeSessionOnDispose.remove(widget.id) ?? true;
    final disposedFfi = _ffi;
    final notifier = widget.ffiNotifier;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(notifier.value, disposedFfi)) {
        notifier.value = null;
      }
    });

    // https://github.com/flutter/flutter/issues/64935
    if (isMacOS) {
      // Tab moves release before transfer to avoid a late retained-session leave.
      if (closeSession) {
        _releaseMacOSRemoteInput();
      }
      _tabStateSubscription?.cancel();
      WidgetsBinding.instance.removeObserver(this);
    } else if (isWindows) {
      _tabStateSubscription?.cancel();
    }
    super.dispose();
    debugPrint("REMOTE PAGE dispose session $sessionId ${widget.id}");

    // Defensive cleanup: ensure host system-key propagation is reset even if
    // MouseRegion.onExit never fired (e.g., tab closed while cursor inside).
    if (!isWeb) bind.hostStopSystemKeyPropagate(stopped: true);

    _pointerLockCenterDebounceTimer?.cancel();
    _pointerLockCenterDebounceTimer = null;
    _waylandKeyboardModeWorker?.dispose();
    // Clear callback reference to prevent memory leaks and stale references
    _ffi.inputModel.onRelativeMouseModeDisabled = null;
    // Relative mouse mode cleanup is centralized in FFI.close(closeSession: ...).
    _ffi.textureModel.onRemotePageDispose(closeSession);
    if (closeSession && !isMacOS) {
      // ensure we leave this session, this is a double check
      // enterOrLeave() is already called previously in _releaseMacOSRemoteInput() for macOS.
      _ffi.inputModel.enterOrLeave(false);
    }
    DesktopMultiWindow.removeListener(this);
    _ffi.dialogManager.hideMobileActionsOverlay();
    _ffi.imageModel.disposeImage();
    _ffi.cursorModel.disposeImages();
    _rawKeyFocusNode.dispose();
    if (closeSession) {
      clearWaylandKeyboardPromptSuppressedForConnection(sessionId.toString());
    }
    await _ffi.close(closeSession: closeSession);
    _timer?.cancel();
    _ffi.dialogManager.dismissAll();
    if (closeSession) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
          overlays: SystemUiOverlay.values);
    }
    WakelockManager.disable(_uniqueKey);
    await Get.delete<FFI>(tag: widget.id);
    removeSharedStates(widget.id);
  }

  Widget buildBody(BuildContext context) {
    remoteToolbar(BuildContext context) => RemoteToolbar(
          id: widget.id,
          ffi: _ffi,
          state: widget.toolbarState,
          onEnterOrLeaveImageSetter: (id, func) {
            _instanceIdOnEnterOrLeaveImage4Toolbar = id;
            _onEnterOrLeaveImage4Toolbar = func;
          },
          onEnterOrLeaveImageCleaner: (id) {
            // If _instanceIdOnEnterOrLeaveImage4Toolbar != id
            // it means `_onEnterOrLeaveImage4Toolbar` is not set or it has been changed to another toolbar.
            if (_instanceIdOnEnterOrLeaveImage4Toolbar == id) {
              _instanceIdOnEnterOrLeaveImage4Toolbar = null;
              _onEnterOrLeaveImage4Toolbar = null;
            }
          },
          setRemoteState: setState,
        );

    Widget cachedThumbnailBackdrop() {
      if (isWeb) return const SizedBox.shrink();
      final meta = KapiPeerThumbnailStore.instance.thumbnailFor(widget.id);
      if (meta == null || meta.filePath.isEmpty) {
        return const SizedBox.shrink();
      }
      return Stack(
        fit: StackFit.expand,
        children: [
          ImageFiltered(
            imageFilter: ui.ImageFilter.blur(sigmaX: 10, sigmaY: 10),
            child: Image.file(
              io.File(meta.filePath),
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, __, ___) => const SizedBox.shrink(),
            ),
          ),
          Container(color: Colors.black.withOpacity(0.32)),
        ],
      );
    }

    bool canDropFilesNow() =>
        !isWeb &&
        _isSelectedTab &&
        _blockableOverlayState.middleBlocked.isFalse &&
        _ffi.connType == ConnType.defaultConn &&
        !_ffi.closed &&
        _ffi.ffiModel.pi.isSet.isTrue &&
        _ffi.ffiModel.waitForFirstImage.isFalse &&
        !_ffi.ffiModel.viewOnly &&
        _ffi.ffiModel.permissions['file'] != false;

    bodyWidget() {
      final isZh = translate('Login') == '登录';

      final Widget baseCanvas = Container(
              color: kColorCanvas,
              child: RawKeyFocusScope(
                  focusNode: _rawKeyFocusNode,
                  onFocusChange: (bool imageFocused) {
                    debugPrint(
                        "onFocusChange(window active:${!_isWindowBlur}) $imageFocused");
                    // See [onWindowBlur].
                    if (isWindows) {
                      if (_isWindowBlur || !_windowsCanFocusRemoteInput) {
                        imageFocused = false;
                        Future.delayed(Duration.zero, () {
                          _rawKeyFocusNode.unfocus();
                        });
                      }
                      if (imageFocused) {
                        _ffi.inputModel.enterOrLeave(true);
                      } else {
                        _ffi.inputModel.enterOrLeave(false);
                      }
                    } else if (isMacOS) {
                      _onMacOSFocusChange();
                    }
                  },
                  inputModel: _ffi.inputModel,
                  child: getBodyForDesktop(context)));

      Widget wrapDropTarget(Widget inner) {
        if (isWeb || _ffi.connType != ConnType.defaultConn) {
          return inner;
        }
        return ListenableBuilder(
          listenable: _ffi.ffiModel,
          child: inner,
          builder: (_, child) => Obx(() {
            // Read Rx observables unconditionally so GetX Obx stays subscribed
            // to tab switches, blocking overlays, and first-image readiness.
            final isSelected = _isSelectedTab;
            final isMiddleBlocked = _blockableOverlayState.middleBlocked.value;
            final isPeerSet = _ffi.ffiModel.pi.isSet.value;
            final isWaitingImage = _ffi.ffiModel.waitForFirstImage.value;
            final canDropFiles = !isWeb &&
                isSelected &&
                !isMiddleBlocked &&
                _ffi.connType == ConnType.defaultConn &&
                !_ffi.closed &&
                isPeerSet &&
                !isWaitingImage &&
                !_ffi.ffiModel.viewOnly &&
                _ffi.ffiModel.permissions['file'] != false;
            return Stack(
              children: [
                DropTarget(
                  enable: canDropFiles,
                  onDragEntered: (_) {
                    if (!canDropFilesNow() || !mounted) return;
                    if (!_fileDropHovering) {
                      setState(() => _fileDropHovering = true);
                    }
                  },
                  onDragExited: (_) {
                    if (!mounted) return;
                    if (_fileDropHovering) {
                      setState(() => _fileDropHovering = false);
                    }
                  },
                  onDragDone: (detail) {
                    if (!mounted) return;
                    if (_fileDropHovering) {
                      setState(() => _fileDropHovering = false);
                    }
                    if (!canDropFilesNow()) return;
                    final paths = detail.files
                        .map((f) => f.path)
                        .where((p) => p.isNotEmpty)
                        .toList(growable: false);
                    if (paths.isEmpty) return;
                    final connToken =
                        bind.sessionGetConnToken(sessionId: _ffi.sessionId);
                    final loginMethod = bind.sessionGetCommonSync(
                          sessionId: _ffi.sessionId,
                          key: 'login_method',
                          param: '',
                        ) ??
                        widget.loginMethod;
                    showToast(
                      isZh
                          ? '正在打开文件传输并发送 ${paths.length} 个项目…'
                          : 'Transferring ${paths.length} item(s) to remote…',
                    );
                    unawaited(connect(
                      context,
                      widget.id,
                      isFileTransfer: true,
                      loginMethod: loginMethod,
                      password: widget.password,
                      isSharedPassword: widget.isSharedPassword,
                      forceRelay: widget.forceRelay ?? false,
                      connToken: connToken,
                      autoSendPaths: paths,
                    ));
                  },
                  child: child!,
                ),
                if (_fileDropHovering && canDropFiles)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: Container(
                        key: const Key('kapi_remote_file_drop_overlay'),
                        color: const Color(0xA60B1020),
                        padding: const EdgeInsets.all(24),
                        child: Container(
                          decoration: BoxDecoration(
                            color: const Color(0x283B82F6),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                              color: const Color(0xFF60A5FA),
                              width: 2,
                            ),
                          ),
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.drive_folder_upload_rounded,
                                  size: 40,
                                  color: Color(0xFF93C5FD),
                                ),
                                const SizedBox(height: 10),
                                Text(
                                  isZh
                                      ? '松开即可传输文件到远端电脑'
                                      : 'Drop files to send to remote computer',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            );
          }),
        );
      }

      return Stack(
        children: [
          wrapDropTarget(baseCanvas),
          Positioned.fill(
            child: IgnorePointer(
              child: Obx(() => _ffi.ffiModel.waitForFirstImage.isTrue
                  ? cachedThumbnailBackdrop()
                  : const SizedBox.shrink()),
            ),
          ),
          Stack(
            children: [
              !_ffi.ffiModel.isPeerAndroid ||
                      (_ffi.ffiModel.pi.isSet.isTrue &&
                          _ffi.ffiModel.waitForFirstImage.isTrue)
                  ? const Offstage()
                  : Obx(() => Offstage(
                        offstage: _ffi.dialogManager
                            .mobileActionsOverlayVisible.isFalse,
                        child: Overlay(initialEntries: [
                          makeMobileActionsOverlayEntry(
                            () => _ffi.dialogManager
                                .setMobileActionsOverlayVisible(false),
                            ffi: _ffi,
                          )
                        ]),
                      )),
              // Use Overlay to enable rebuild every time on menu button click.
              // Hide toolbar when relative mouse mode is active to prevent
              // cursor from escaping to toolbar area.
              Obx(() {
                if (_ffi.inputModel.relativeMouseMode.value) {
                  return const Offstage();
                }
                if (shouldUseKapiMacDesktopUi() &&
                    _ffi.connType == ConnType.defaultConn) {
                  if (stateGlobal.fullscreen.isFalse) {
                    return const Offstage();
                  }
                  return KapiRemoteFullscreenBar(
                    peerId: widget.id,
                    ffi: _ffi,
                    startedAt: widget.sessionStartedAt,
                    onExitFullscreen: () => stateGlobal.setFullscreen(false),
                    onCloseSession: () {
                      final tab = widget.tabController?.state.value.tabs
                          .firstWhereOrNull((t) => t.key == widget.id);
                      if (tab?.onTabCloseButton != null) {
                        tab!.onTabCloseButton!();
                      } else {
                        closeConnection();
                      }
                    },
                  );
                }
                return _ffi.ffiModel.pi.isSet.isTrue
                    ? Overlay(initialEntries: [
                        OverlayEntry(builder: remoteToolbar)
                      ])
                    : remoteToolbar(context);
              }),
            ],
          ),
        ],
      );
    }

    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.background,
      body: BlockableOverlay(
        state: _blockableOverlayState,
        underlying: Obx(() {
          final imageReady = _ffi.ffiModel.pi.isSet.isTrue &&
              _ffi.ffiModel.waitForFirstImage.isFalse;
          final becameReady = imageReady && !_lastImageReady;
          _lastImageReady = imageReady;
          if (becameReady &&
              DateTime.now().difference(togglePrivacyModeTime) >
                  const Duration(milliseconds: 3000)) {
            // Defer overlay mutation to post-frame so `dismissAll()` never
            // mutates Overlay entries synchronously during build.
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              if (_ffi.ffiModel.pi.isSet.isTrue &&
                  _ffi.ffiModel.waitForFirstImage.isFalse &&
                  DateTime.now().difference(togglePrivacyModeTime) >
                      const Duration(milliseconds: 3000)) {
                _ffi.dialogManager.dismissAll();
                _blockableOverlayState.setMiddleBlocked(false);
              }
            });
          }
          // Keep BlockableOverlay at a constant tree depth across reconnects so
          // toggling `waitForFirstImage` never unmounts/remounts the canvas.
          return bodyWidget();
        }),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return WillPopScope(
        onWillPop: () async {
          clientClose(sessionId, _ffi);
          return false;
        },
        child: MultiProvider(providers: [
          ChangeNotifierProvider.value(value: _ffi.ffiModel),
          ChangeNotifierProvider.value(value: _ffi.imageModel),
          ChangeNotifierProvider.value(value: _ffi.cursorModel),
          ChangeNotifierProvider.value(value: _ffi.canvasModel),
          ChangeNotifierProvider.value(value: _ffi.recordingModel),
        ], child: buildBody(context)));
  }

  void enterView(PointerEnterEvent evt) {
    _ffi.canvasModel.rearmEdgeScroll();

    _cursorOverImage.value = true;
    _firstEnterImage.value = true;
    if (_onEnterOrLeaveImage4Toolbar != null) {
      try {
        _onEnterOrLeaveImage4Toolbar!(true);
      } catch (e) {
        //
      }
    }

    // See [onWindowBlur].
    if (isMacOS) {
      _macOSLocalFocusLost = false;
      stateGlobal.getInputSource(force: true);
      _syncMacOSKeyboardGrab(reassert: true, allowInactiveLifecycle: true);
    } else if (isWindows) {
      // Blur unfocuses this node and nothing restores it, so the keyboard stayed
      // dead until a click. Focus only while the window is really active, or a
      // background window would grab system keys. onFocusChange does enterOrLeave.
      if (!_isWindowBlur &&
          _windowsCanFocusRemoteInput &&
          !_rawKeyFocusNode.hasFocus) {
        _rawKeyFocusNode.requestFocus();
      }
    } else {
      if (!_rawKeyFocusNode.hasFocus) {
        _rawKeyFocusNode.requestFocus();
      }
      _ffi.inputModel.enterOrLeave(true);
    }
  }

  void leaveView(PointerExitEvent evt) {
    _ffi.canvasModel.disableEdgeScroll();

    if (_ffi.ffiModel.keyboard) {
      _ffi.inputModel.tryMoveEdgeOnExit(evt.position);
    }

    _cursorOverImage.value = false;
    _firstEnterImage.value = false;
    if (_onEnterOrLeaveImage4Toolbar != null) {
      try {
        _onEnterOrLeaveImage4Toolbar!(false);
      } catch (e) {
        //
      }
    }

    // See [onWindowBlur].
    if (isMacOS) {
      _syncMacOSKeyboardGrab();
    } else if (!isWindows) {
      _ffi.inputModel.enterOrLeave(false);
    }
  }

  Widget _buildRawTouchAndPointerRegion(
    Widget child,
    PointerEnterEventListener? onEnter,
    PointerExitEventListener? onExit,
  ) {
    return RawTouchGestureDetectorRegion(
      child: _buildRawPointerMouseRegion(child, onEnter, onExit),
      ffi: _ffi,
    );
  }

  Widget _buildRawPointerMouseRegion(
    Widget child,
    PointerEnterEventListener? onEnter,
    PointerExitEventListener? onExit,
  ) {
    return RawPointerMouseRegion(
      onEnter: onEnter,
      onExit: onExit,
      onPointerDown: (event) {
        // A double check for blur status on Windows and macOS.
        // Note: If there's an `onPointerDown` event is triggered, `_isWindowBlur` is expected being false.
        // Sometimes the system does not send the necessary focus event to flutter. We should manually
        // handle this inconsistent status by setting `_isWindowBlur` to false. So we can
        // ensure the grab-key thread is running when our users are clicking the remote canvas.
        if ((isWindows || isMacOS) && _isWindowBlur) {
          debugPrint(
              "Unexpected status: onPointerDown is triggered while the remote window is in blur status");
          _isWindowBlur = false;
        }
        if (isMacOS) {
          // Regions without matching enter/exit callbacks cannot safely own
          // keyboard state.
          if (onEnter == null || onExit == null) return;
          if (!stateGlobal.isFocused.value) {
            stateGlobal.isFocused.value = true;
          }
          _cursorOverImage.value = true;
          _macOSLocalFocusLost = false;
          stateGlobal.getInputSource(force: true);
          _syncMacOSKeyboardGrab(
              reassert: !isInputSourceFlutter, allowInactiveLifecycle: true);
        } else if (!_rawKeyFocusNode.hasFocus) {
          _rawKeyFocusNode.requestFocus();
        }
      },
      inputModel: _ffi.inputModel,
      child: child,
    );
  }

  void _scheduleDesktopThumbnailCapture() {
    if (isWeb) return;
    _thumbnailInitialTimer?.cancel();
    _thumbnailPeriodicTimer?.cancel();
    _thumbnailInitialTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) unawaited(_captureDesktopThumbnail());
    });
    _thumbnailPeriodicTimer = Timer.periodic(
      const Duration(seconds: 45),
      (_) {
        if (mounted && _isSelectedTab) {
          unawaited(_captureDesktopThumbnail());
        }
      },
    );
  }

  Future<void> _captureDesktopThumbnail() async {
    if (_thumbnailCaptureInFlight || isWeb) return;
    if (_ffi.closed || _ffi.ffiModel.pi.isSet.isFalse) return;
    if (KapiPeerThumbnailStore.instance.globalGeneration !=
        _thumbnailSessionStoreGen) {
      return;
    }
    _thumbnailCaptureInFlight = true;
    try {
      Uint8List? rgbaBytes;
      int outWidth = 0;
      int outHeight = 0;

      final imageModel = _ffi.imageModel;
      final softImage = imageModel.image;
      final usingTexture =
          imageModel.useTextureRender || _ffi.ffiModel.pi.forceTextureRender;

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
          ui.Image? resized;
          try {
            resized = await picture.toImage(targetW, targetH);
            final byteData =
                await resized.toByteData(format: ui.ImageByteFormat.rawRgba);
            if (byteData != null) {
              rgbaBytes = byteData.buffer.asUint8List();
              outWidth = resized.width;
              outHeight = resized.height;
            }
          } finally {
            resized?.dispose();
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
          final ratio = math
              .min(
                kKapiThumbnailMaxWidth / renderObj.size.width,
                kKapiThumbnailMaxHeight / renderObj.size.height,
              )
              .clamp(0.05, 1.0)
              .toDouble();
          ui.Image? snapshot;
          try {
            snapshot = await renderObj.toImage(pixelRatio: ratio);
            final byteData =
                await snapshot.toByteData(format: ui.ImageByteFormat.rawRgba);
            if (byteData != null) {
              rgbaBytes = byteData.buffer.asUint8List();
              outWidth = snapshot.width;
              outHeight = snapshot.height;
            }
          } finally {
            snapshot?.dispose();
          }
        }
      }

      if (rgbaBytes != null &&
          outWidth > 0 &&
          outHeight > 0 &&
          KapiPeerThumbnailStore.instance.globalGeneration ==
              _thumbnailSessionStoreGen) {
        await KapiPeerThumbnailStore.instance.saveRgba(
          peerId: widget.id,
          rgba: rgbaBytes,
          width: outWidth,
          height: outHeight,
          expectedGlobalGeneration: _thumbnailSessionStoreGen,
        );
      }
    } catch (e) {
      debugPrint('[kapi_thumb] desktop capture skipped: $e');
    } finally {
      _thumbnailCaptureInFlight = false;
    }
  }

  Widget getBodyForDesktop(BuildContext context) {
    var paints = <Widget>[
      MouseRegion(
        onEnter: (evt) {
          if (!isWeb) bind.hostStopSystemKeyPropagate(stopped: false);
        },
        onExit: (evt) {
          if (!isWeb) bind.hostStopSystemKeyPropagate(stopped: true);
        },
        child: _ViewStyleUpdater(
          canvasModel: _ffi.canvasModel,
          inputModel: _ffi.inputModel,
          child: Builder(builder: (context) {
            final peerDisplay = CurrentDisplayState.find(widget.id);
            return Obx(
              () => _ffi.ffiModel.pi.isSet.isFalse
                  ? Container(color: Colors.transparent)
                  : Obx(() {
                      _ffi.textureModel.updateCurrentDisplay(peerDisplay.value);
                      return RepaintBoundary(
                        key: _thumbnailBoundaryKey,
                        child: ImagePaint(
                          id: widget.id,
                          zoomCursor: _zoomCursor,
                          cursorOverImage: _cursorOverImage,
                          keyboardEnabled: _keyboardEnabled,
                          remoteCursorMoved: _remoteCursorMoved,
                          listenerBuilder: (child) =>
                              _buildRawTouchAndPointerRegion(
                                  child, enterView, leaveView),
                          ffi: _ffi,
                        ),
                      );
                    }),
            );
          }),
        ),
      )
    ];

    if (!_ffi.canvasModel.cursorEmbedded) {
      paints
          .add(Obx(() => _showRemoteCursor.isFalse || _remoteCursorMoved.isFalse
              ? Offstage()
              : CursorPaint(
                  id: widget.id,
                  zoomCursor: _zoomCursor,
                )));
    }
    paints.add(
      shouldUseKapiMacDesktopUi()
          ? Positioned(
              right: 14,
              bottom: 14,
              child: KapiQualityMonitorHud(
                qualityMonitorModel: _ffi.qualityMonitorModel,
              ),
            )
          : Positioned(
              top: 10,
              right: 10,
              child: _buildRawTouchAndPointerRegion(
                  QualityMonitor(_ffi.qualityMonitorModel), null, null),
            ),
    );
    return Stack(
      children: paints,
    );
  }

  @override
  bool get wantKeepAlive => true;
}

/// Tracks view size and DPR to update CanvasModel.updateViewStyle()
/// and InputModel.updateImageWidgetSize() only when either changes.
/// This avoids scheduling post-frame callbacks on every LayoutBuilder rebuild.
class _ViewStyleUpdater extends StatefulWidget {
  final CanvasModel canvasModel;
  final InputModel inputModel;
  final Widget child;

  const _ViewStyleUpdater({
    Key? key,
    required this.canvasModel,
    required this.inputModel,
    required this.child,
  }) : super(key: key);

  @override
  State<_ViewStyleUpdater> createState() => _ViewStyleUpdaterState();
}

class _ViewStyleUpdaterState extends State<_ViewStyleUpdater> {
  Size? _lastSize;
  double? _lastDevicePixelRatio;
  bool _callbackScheduled = false;

  @override
  Widget build(BuildContext context) {
    final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth;
        final maxHeight = constraints.maxHeight;
        // Guard against infinite constraints (e.g., unconstrained ancestor).
        if (!maxWidth.isFinite || !maxHeight.isFinite) {
          return widget.child;
        }
        final newSize = Size(maxWidth, maxHeight);
        if (_lastSize != newSize || _lastDevicePixelRatio != devicePixelRatio) {
          _lastSize = newSize;
          _lastDevicePixelRatio = devicePixelRatio;
          // Schedule the update for after the current frame to avoid setState during build.
          // Use _callbackScheduled flag to prevent accumulating multiple callbacks
          // when size changes rapidly before any callback executes.
          if (!_callbackScheduled) {
            _callbackScheduled = true;
            SchedulerBinding.instance.addPostFrameCallback((_) {
              _callbackScheduled = false;
              final currentSize = _lastSize;
              if (mounted && currentSize != null) {
                widget.canvasModel.updateViewStyle();
                widget.inputModel.updateImageWidgetSize(currentSize);
              }
            });
          }
        }
        return widget.child;
      },
    );
  }
}

class ImagePaint extends StatefulWidget {
  final FFI ffi;
  final String id;
  final RxBool zoomCursor;
  final RxBool cursorOverImage;
  final RxBool keyboardEnabled;
  final RxBool remoteCursorMoved;
  final Widget Function(Widget)? listenerBuilder;

  ImagePaint(
      {Key? key,
      required this.ffi,
      required this.id,
      required this.zoomCursor,
      required this.cursorOverImage,
      required this.keyboardEnabled,
      required this.remoteCursorMoved,
      this.listenerBuilder})
      : super(key: key);

  @override
  State<StatefulWidget> createState() => _ImagePaintState();
}

class _ImagePaintState extends State<ImagePaint> {
  bool _lastRemoteCursorMoved = false;
  final _cursorDisplayScale = 1.0.obs;

  String get id => widget.id;
  RxBool get zoomCursor => widget.zoomCursor;
  RxBool get cursorOverImage => widget.cursorOverImage;
  RxBool get keyboardEnabled => widget.keyboardEnabled;
  RxBool get remoteCursorMoved => widget.remoteCursorMoved;
  Widget Function(Widget)? get listenerBuilder => widget.listenerBuilder;

  @override
  Widget build(BuildContext context) {
    final m = Provider.of<ImageModel>(context);
    var c = Provider.of<CanvasModel>(context);
    final s = c.scale;
    // Read the live DPR while the canvas's post-frame update is pending.
    final dpr = MediaQuery.devicePixelRatioOf(context);

    bool isViewOriginal() => c.viewStyle.style == kRemoteViewStyleOriginal;

    mouseRegion({child}) => Obx(() {
          double getCursorScale() {
            var c = Provider.of<CanvasModel>(context);
            if (isDesktop) {
              return _getDesktopCursorScale(c, dpr);
            } else {
              return zoomCursor.value || isViewOriginal() ? s : 1.0;
            }
          }

          return MouseRegion(
              cursor: cursorOverImage.isTrue
                  ? c.cursorEmbedded
                      ? SystemMouseCursors.none
                      // Hide cursor when relative mouse mode is active
                      : widget.ffi.inputModel.relativeMouseMode.value
                          ? SystemMouseCursors.none
                          : keyboardEnabled.isTrue
                              ? (() {
                                  if (remoteCursorMoved.isTrue) {
                                    _lastRemoteCursorMoved = true;
                                    return SystemMouseCursors.none;
                                  } else {
                                    if (_lastRemoteCursorMoved) {
                                      _lastRemoteCursorMoved = false;
                                      _firstEnterImage.value = true;
                                    }
                                    return _buildCustomCursor(
                                        context, getCursorScale());
                                  }
                                }())
                              : _buildDisabledCursor(context, getCursorScale())
                  : MouseCursor.defer,
              onHover: (evt) {},
              child: child);
        });
    if (c.imageOverflow.isTrue && c.scrollStyle != ScrollStyle.scrollauto) {
      final rawPaintWidth = c.getDisplayWidth() * s;
      final rawPaintHeight = c.getDisplayHeight() * s;
      // Snap sub-pixel rounding overshoot (<= 0.5px) on an exact-fit axis to
      // `c.size` so Row/Column in `_buildCrossScrollbarFromLayout` never
      // triggers Debug RenderFlex overflow warnings.
      final paintWidth = (rawPaintWidth > c.size.width &&
              rawPaintWidth - c.size.width <= 0.5)
          ? c.size.width
          : rawPaintWidth;
      final paintHeight = (rawPaintHeight > c.size.height &&
              rawPaintHeight - c.size.height <= 0.5)
          ? c.size.height
          : rawPaintHeight;
      final paintSize = Size(paintWidth, paintHeight);
      final paintWidget =
          m.useTextureRender || widget.ffi.ffiModel.pi.forceTextureRender
              ? _BuildPaintTextureRender(
                  c, s, Offset.zero, paintSize, isViewOriginal())
              : _buildScrollbarNonTextureRender(m, paintSize, s);
      return NotificationListener<ScrollNotification>(
          onNotification: (notification) {
            c.updateScrollPercent();
            return false;
          },
          child: mouseRegion(
            child: Obx(() => _buildCrossScrollbarFromLayout(
                  context,
                  _buildListener(paintWidget),
                  c.size,
                  paintSize,
                  c.scrollHorizontal,
                  c.scrollVertical,
                )),
          ));
    } else {
      if (c.size.width > 0 && c.size.height > 0) {
        final paintWidget =
            m.useTextureRender || widget.ffi.ffiModel.pi.forceTextureRender
                ? _BuildPaintTextureRender(
                    c,
                    s,
                    Offset(
                      isLinux ? c.x.toInt().toDouble() : c.x,
                      isLinux ? c.y.toInt().toDouble() : c.y,
                    ),
                    c.size,
                    isViewOriginal())
                : _buildScrollAutoNonTextureRender(m, c, s);
        return mouseRegion(child: _buildListener(paintWidget));
      } else {
        return Container();
      }
    }
  }

  /// Matches desktop cursors to the rendered image and native pixel units.
  ///
  /// Windows cursor pixels are physical; NSCursor/GdkCursor use logical pixels.
  /// Unzoomed Adaptive/Custom views preserve macOS cursors' point dimensions.
  double _getDesktopCursorScale(CanvasModel c, double dpr) {
    final peer = widget.ffi.ffiModel;
    if (!zoomCursor.value &&
        peer.pi.platform == kPeerPlatformMacOS &&
        (c.viewStyle.style == kRemoteViewStyleAdaptive ||
            c.viewStyle.style == kRemoteViewStyleFill ||
            c.viewStyle.style == kRemoteViewStyleCustom)) {
      return isWindows ? dpr : 1.0;
    }
    if (peer.isPeerLinux && peer.pi.currentDisplay == kAllDisplayValue) {
      if (!zoomCursor.value || c.viewStyle.style == kRemoteViewStyleOriginal) {
        // Remove the host output's density without applying canvas zoom.
        final scale = 1.0 / _cursorDisplayScale.value;
        return isWindows ? scale : scale / dpr;
      }
      final scale = c.scale / _cursorDisplayScale.value;
      return isWindows ? scale * dpr : scale;
    }
    if (!zoomCursor.value || c.viewStyle.style == kRemoteViewStyleOriginal) {
      // Original and unzoomed views do not apply canvas zoom.
      final scale = _getCursorScaleForDisplay(1.0);
      return isWindows ? scale : scale / dpr;
    }
    final scale = _getCursorScaleForDisplay(c.scale);
    return isWindows ? scale * dpr : scale;
  }

  double _getCursorScaleForDisplay(double scale) {
    final peer = widget.ffi.ffiModel;
    // All Displays can mix densities; no single display scale applies.
    if (peer.pi.currentDisplay == kAllDisplayValue) return scale;
    final displays = peer.pi.getCurDisplays();
    if (displays.isEmpty) return scale;
    if (peer.pi.platform == kPeerPlatformMacOS) {
      // macOS sends NSImage.size in points (src/platform/macos.rs:640,682),
      // while HiDPI screen frames use backing pixels (libs/scrap/src/quartz/display.rs:37).
      return scale * displays.first.scale;
    }
    if (!peer.isPeerLinux) return scale;
    // Match rendering when a Wayland host
    // with multiple outputs reports a display scale > 1.
    // A single-output host keeps scale at 1.0 to preserve physical uinput
    // coordinates, even with OS scaling enabled. This counts host outputs,
    // not the selected displays.length.
    // See src/server/display_service.rs:650 (update_sync_displays) and
    // src/server/drm_capturer.rs:1523 (DRM's matching convention).
    return scale / displays.first.scale;
  }

  Widget _buildScrollbarNonTextureRender(
      ImageModel m, Size imageSize, double s) {
    double sizeScale = s;
    if (widget.ffi.ffiModel.isPeerLinux) {
      final displays = widget.ffi.ffiModel.pi.getCurDisplays();
      if (displays.isNotEmpty) {
        sizeScale = s / displays[0].scale;
      }
    }
    return CustomPaint(
      size: imageSize,
      painter: ImagePainter(image: m.image, x: 0, y: 0, scale: sizeScale),
    );
  }

  Widget _buildScrollAutoNonTextureRender(
      ImageModel m, CanvasModel c, double s) {
    double sizeScale = s;
    if (widget.ffi.ffiModel.isPeerLinux) {
      final displays = widget.ffi.ffiModel.pi.getCurDisplays();
      if (displays.isNotEmpty) {
        sizeScale = s / displays[0].scale;
      }
    }
    return CustomPaint(
      size: Size(c.size.width, c.size.height),
      painter: ImagePainter(
          image: m.image,
          x: c.x / sizeScale,
          y: c.y / sizeScale,
          scale: sizeScale),
    );
  }

  Widget _BuildPaintTextureRender(
      CanvasModel c, double s, Offset offset, Size size, bool isViewOriginal) {
    final ffiModel = c.parent.target!.ffiModel;
    final displays = ffiModel.pi.getCurDisplays();
    final children = <Widget>[];
    final rect = ffiModel.rect;
    if (rect == null) {
      return Container();
    }
    final isPeerLinux = ffiModel.isPeerLinux;
    final curDisplay = ffiModel.pi.currentDisplay;
    for (var i = 0; i < displays.length; i++) {
      final textureId = widget.ffi.textureModel
          .getTextureId(curDisplay == kAllDisplayValue ? i : curDisplay);
      if (true) {
        // both "textureId.value != -1" and "true" seems ok
        final sizeScale = isPeerLinux ? s / displays[i].scale : s;
        children.add(Positioned(
          left: (displays[i].x - rect.left) * s + offset.dx,
          top: (displays[i].y - rect.top) * s + offset.dy,
          width: displays[i].width * sizeScale,
          height: displays[i].height * sizeScale,
          child: _trackCursorDisplay(
            Obx(() => Texture(
                  textureId: textureId.value,
                  filterQuality:
                      isViewOriginal ? FilterQuality.none : FilterQuality.low,
                )),
            displays[i],
          ),
        ));
      }
    }
    return SizedBox(
      width: size.width,
      height: size.height,
      child: Stack(children: children),
    );
  }

  Widget _trackCursorDisplay(Widget child, Display display) {
    final peer = widget.ffi.ffiModel;
    if (!isDesktop ||
        !peer.isPeerLinux ||
        peer.pi.currentDisplay != kAllDisplayValue) {
      return child;
    }
    return MouseRegion(
      onEnter: (_) => _cursorDisplayScale.value = display.scale,
      onHover: (_) => _cursorDisplayScale.value = display.scale,
      child: child,
    );
  }

  MouseCursor _buildCustomCursor(BuildContext context, double scale) {
    final cursor = Provider.of<CursorModel>(context);
    final cache = cursor.cache ?? preDefaultCursor.cache;
    return buildCursorOfCache(cursor, scale, cache);
  }

  MouseCursor _buildDisabledCursor(BuildContext context, double scale) {
    final cursor = Provider.of<CursorModel>(context);
    final cache = preForbiddenCursor.cache;
    return buildCursorOfCache(cursor, scale, cache);
  }

  Widget _buildCrossScrollbarFromLayout(
    BuildContext context,
    Widget child,
    Size layoutSize,
    Size size,
    ScrollController horizontal,
    ScrollController vertical,
  ) {
    // Match CanvasModel's 0.5px overflow epsilon so exact-fit axes in `fill` /
    // `adaptive` never attach a phantom sub-pixel SingleChildScrollView/Scrollbar.
    const double overflowEpsilon = 0.5;
    final bool overflowX = size.width - layoutSize.width > overflowEpsilon;
    final bool overflowY = size.height - layoutSize.height > overflowEpsilon;
    var widget = child;
    if (overflowX) {
      widget = ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
        child: SingleChildScrollView(
          controller: horizontal,
          scrollDirection: Axis.horizontal,
          physics: cursorOverImage.isTrue
              ? const NeverScrollableScrollPhysics()
              : null,
          child: widget,
        ),
      );
    } else {
      widget = Row(
        children: [
          Container(
            width: (math.max(0.0, layoutSize.width - size.width) ~/ 2).toDouble(),
          ),
          widget,
        ],
      );
    }
    if (overflowY) {
      widget = ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
        child: SingleChildScrollView(
          controller: vertical,
          physics: cursorOverImage.isTrue
              ? const NeverScrollableScrollPhysics()
              : null,
          child: widget,
        ),
      );
    } else {
      widget = Column(
        children: [
          Container(
            height:
                (math.max(0.0, layoutSize.height - size.height) ~/ 2).toDouble(),
          ),
          widget,
        ],
      );
    }
    if (overflowX) {
      widget = RawScrollbar(
        thickness: kScrollbarThickness,
        thumbColor: Colors.grey,
        controller: horizontal,
        thumbVisibility: false,
        trackVisibility: false,
        notificationPredicate: overflowY
            ? (notification) => notification.depth == 1
            : defaultScrollNotificationPredicate,
        child: widget,
      );
    }
    if (overflowY) {
      widget = RawScrollbar(
        thickness: kScrollbarThickness,
        thumbColor: Colors.grey,
        controller: vertical,
        thumbVisibility: false,
        trackVisibility: false,
        child: widget,
      );
    }

    return Container(
      child: widget,
      width: layoutSize.width,
      height: layoutSize.height,
    );
  }

  Widget _buildListener(Widget child) {
    if (listenerBuilder != null) {
      return listenerBuilder!(child);
    } else {
      return child;
    }
  }
}

class CursorPaint extends StatelessWidget {
  final String id;
  final RxBool zoomCursor;

  const CursorPaint({
    Key? key,
    required this.id,
    required this.zoomCursor,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final m = Provider.of<CursorModel>(context);
    final c = Provider.of<CanvasModel>(context);
    double hotx = m.hotx;
    double hoty = m.hoty;
    if (m.image == null) {
      if (preDefaultCursor.image != null) {
        hotx = preDefaultCursor.image!.width / 2;
        hoty = preDefaultCursor.image!.height / 2;
      }
    }

    double cx = c.x;
    double cy = c.y;
    if ((c.viewStyle.style == kRemoteViewStyleOriginal ||
            c.viewStyle.style == kRemoteViewStyleFill ||
            c.viewStyle.style == kRemoteViewStyleCustom) &&
        c.scrollStyle != ScrollStyle.scrollauto) {
      final rect = c.parent.target!.ffiModel.rect;
      if (rect == null) {
        // unreachable!
        debugPrint('unreachable! The displays rect is null.');
        return Container();
      }
      if (cx < 0) {
        final imageWidth = rect.width * c.scale;
        cx = -imageWidth * c.scrollX;
      }
      if (cy < 0) {
        final imageHeight = rect.height * c.scale;
        cy = -imageHeight * c.scrollY;
      }
    }

    double x = (m.x - hotx) * c.scale + cx;
    double y = (m.y - hoty) * c.scale + cy;
    double scale = 1.0;
    final isViewOriginal = c.viewStyle.style == kRemoteViewStyleOriginal;
    if (zoomCursor.value || isViewOriginal) {
      x = m.x - hotx + cx / c.scale;
      y = m.y - hoty + cy / c.scale;
      scale = c.scale;
    }

    return CustomPaint(
      painter: ImagePainter(
        image: m.image ?? preDefaultCursor.image,
        x: x,
        y: y,
        scale: scale,
      ),
    );
  }
}

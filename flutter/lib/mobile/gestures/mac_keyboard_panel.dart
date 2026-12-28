import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_actions.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_key_repeat.dart';

/// Active tab of the unified bottom keyboard panel.
enum MacKeyboardTab {
  /// System native IME (Chinese / English / Voice input) with clean top header bar.
  ime,

  /// Two-page macOS virtual PC keyboard with sticky modifier combos, symbols,
  /// F1-F12, editing keys, and inverted-T arrow keys.
  pcKeyboard,
}

/// Modifier keys on the virtual PC keyboard that either fire as standalone
/// single keys (when [MacVirtualKeyboardController.comboMode] is false) or
/// latch for key/mouse combos (when `comboMode` is true).
enum MacVirtualModifierKey {
  ctrl('VK_CONTROL'),
  shift('VK_SHIFT'),
  option('VK_MENU'),
  command('Meta');

  final String vkName;
  const MacVirtualModifierKey(this.vkName);
}

/// Pure, unit-testable modifier & combo state machine for the Mac virtual keyboard.
class MacVirtualKeyboardController extends ChangeNotifier {
  bool comboMode = false;
  bool ctrl = false;
  bool shift = false;
  bool option = false;
  bool command = false;

  bool get hasAnyModifier => ctrl || shift || option || command;

  ({bool alt, bool ctrl, bool shift, bool command}) get activeModifiers =>
      (alt: option, ctrl: ctrl, shift: shift, command: command);

  /// Returns active modifiers and clears one-shot modifiers when [comboMode]
  /// is false (used when a modifier is consumed by a remote mouse click/scroll).
  ({bool alt, bool ctrl, bool shift, bool command}) consumeModifiersForAction() {
    final mods = activeModifiers;
    if (!comboMode && hasAnyModifier) {
      clearModifiers();
    }
    return mods;
  }

  void toggleComboMode() {
    comboMode = !comboMode;
    if (!comboMode) {
      ctrl = false;
      shift = false;
      option = false;
      command = false;
    }
    notifyListeners();
  }

  void toggleCtrl() {
    ctrl = !ctrl;
    notifyListeners();
  }

  void toggleShift() {
    shift = !shift;
    notifyListeners();
  }

  void toggleOption() {
    option = !option;
    notifyListeners();
  }

  void toggleCommand() {
    command = !command;
    notifyListeners();
  }

  /// Handles tapping a modifier button on the virtual PC keyboard.
  ///
  /// When [comboMode] is false (default single-key mode), tapping a modifier
  /// sends it immediately as a standalone key press without latching.
  /// When [comboMode] is true, tapping latches/toggles the modifier for
  /// subsequent key combos, repeats, or mouse actions until unchecked.
  Future<void> tapModifierKey(
    MacGestureActionSink sink,
    MacVirtualModifierKey modifier, {
    bool haptic = true,
  }) async {
    if (comboMode) {
      if (haptic) {
        sink.triggerHaptic(MacHapticType.selection);
      }
      switch (modifier) {
        case MacVirtualModifierKey.ctrl:
          toggleCtrl();
          break;
        case MacVirtualModifierKey.shift:
          toggleShift();
          break;
        case MacVirtualModifierKey.option:
          toggleOption();
          break;
        case MacVirtualModifierKey.command:
          toggleCommand();
          break;
      }
      return;
    }

    if (hasAnyModifier) {
      clearModifiers();
    }
    if (haptic) {
      sink.triggerHaptic(MacHapticType.selection);
    }
    await sink.sendMacCombo(modifier.vkName);
  }

  void clearModifiers({bool notify = true}) {
    if (!hasAnyModifier && !comboMode) return;
    ctrl = false;
    shift = false;
    option = false;
    command = false;
    comboMode = false;
    if (notify) {
      notifyListeners();
    }
  }

  /// Dispatches [vkName] to [sink] with the currently active modifiers.
  ///
  /// When [comboMode] is false, one-shot modifiers are automatically cleared
  /// after sending the key so single-thumb shortcuts (e.g. `⌘` then `C`) work
  /// effortlessly without sticky surprises. When [comboMode] is true, modifiers
  /// remain latched for repeated shortcuts until manually unchecked.
  Future<void> dispatchKey(
    MacGestureActionSink sink,
    String vkName, {
    bool extraShift = false,
    bool haptic = true,
  }) async {
    final useCtrl = ctrl;
    final useShift = shift || extraShift;
    final useAlt = option;
    final useCommand = command;

    if (!comboMode && hasAnyModifier) {
      clearModifiers();
    }

    if (haptic) {
      sink.triggerHaptic(MacHapticType.selection);
    }
    await sink.sendMacCombo(
      vkName,
      ctrl: useCtrl,
      shift: useShift,
      alt: useAlt,
      command: useCommand,
    );
  }
}

class _KeySpec {
  final String label;
  final String? shiftedLabel;
  final String vkName;
  final int flex;
  final bool accent;

  const _KeySpec(
    this.label,
    this.vkName, {
    this.shiftedLabel,
    this.flex = 10,
    this.accent = false,
  });
}

/// Unified bottom keyboard bar & 2-page macOS virtual PC keyboard.
///
/// Replaces the top-occluding legacy `KeyHelpTools` and floating close `FAB`:
/// - Header strip (`输入法` | `电脑键盘` | `✕`) sits directly above the system IME
///   or the virtual PC keyboard, leaving the entire top viewport unobstructed.
/// - Page 1: symbols, numbers, QWERTY, Space, Enter, Backspace.
/// - Page 2: Esc, Tab, `~`, PrtScr, ScrLK, Pause, F1-F12, Ins/Home/PgUp/Del/End/PgDn,
///   Caps, and inverted-T arrow keys.
class MacKeyboardPanel extends StatefulWidget {
  final MacKeyboardTab activeTab;
  final MacGestureActionSink sink;
  final ValueChanged<MacKeyboardTab> onSelectTab;
  final VoidCallback onClose;
  final MacVirtualKeyboardController? controller;
  final String peerPlatform;
  final double? bottomSafeInset;
  final bool showImeShortcutBar;
  /// When true in landscape PC keyboard mode, the floating panel is docked at
  /// the top of the screen so the remote desktop's bottom-most row stays 100%
  /// unobstructed.
  final bool landscapeFloatingAtTop;
  final VoidCallback? onToggleLandscapeFloatingPosition;

  const MacKeyboardPanel({
    super.key,
    required this.activeTab,
    required this.sink,
    required this.onSelectTab,
    required this.onClose,
    this.controller,
    this.peerPlatform = kPeerPlatformMacOS,
    this.bottomSafeInset,
    this.showImeShortcutBar = false,
    this.landscapeFloatingAtTop = false,
    this.onToggleLandscapeFloatingPosition,
  });

  /// Header strip height adapted per orientation (36pt portrait, 32pt landscape).
  static double headerHeightFor(Orientation orientation) {
    return orientation == Orientation.landscape ? 32.0 : kHeaderHeight;
  }

  /// Height of the scrollable shortcut accessory bar shown above the system IME
  /// in portrait mode (landscape merges tabs + shortcuts into a single 32pt bar).
  static const double kImeShortcutBarHeight = 36.0;

  /// Unified compact top bar height for the floating landscape PC keyboard.
  static const double kLandscapePcHeaderHeight = 28.0;

  /// Maximum logical width of the centered floating landscape PC keyboard card.
  static const double kLandscapePcMaxWidth = 580.0;

  /// Compact bottom clearance under the floating landscape PC keyboard so the
  /// bottom row (`Space`/`Enter`) clears the iOS landscape Home Indicator.
  static double landscapeBottomPaddingFor(double bottomSafeInset) {
    return bottomSafeInset > 0 ? math.min(bottomSafeInset, 16.0) : 4.0;
  }

  /// Total height of the IME-mode accessory header (plus optional shortcut bar).
  ///
  /// In landscape mode the tab switcher, scrollable shortcut chips, and close
  /// button merge into a single 32pt bar so the system keyboard does not lose
  /// another 36pt of viewport height.
  static double imePanelHeightFor(
    Orientation orientation, {
    bool showShortcutBar = false,
  }) {
    if (orientation == Orientation.landscape) {
      return headerHeightFor(orientation);
    }
    return headerHeightFor(orientation) +
        (showShortcutBar ? kImeShortcutBarHeight : 0.0);
  }

  /// Estimated total height occupied by the panel when in [MacKeyboardTab.pcKeyboard]
  /// mode, used to compute vertical cursor avoidance above the keyboard.
  ///
  /// In landscape mode the keyboard renders as a compact floating translucent
  /// overlay sized proportionally (~41% of screen height, clamped to 148-178pt)
  /// instead of a 239pt opaque block.
  static double estimatedPcKeyboardHeight(
    Orientation orientation, {
    double bottomSafeInset = 0,
    double? viewportHeight,
  }) {
    if (orientation == Orientation.landscape) {
      final bottomPad = landscapeBottomPaddingFor(bottomSafeInset);
      if (viewportHeight != null && viewportHeight > 0) {
        return (viewportHeight * 0.41).clamp(150.0, 180.0);
      }
      return 154.0 + bottomPad;
    }
    return headerHeightFor(orientation) +
        _portraitPcBodyHeight(bottomSafeInset);
  }

  static double _portraitPcBodyHeight(double bottomSafeInset) {
    return 278.0 + (bottomSafeInset > 0 ? bottomSafeInset : 6.0);
  }

  static double bottomSafeInsetOf(BuildContext context) {
    return math.max(MediaQuery.paddingOf(context).bottom,
        MediaQuery.viewPaddingOf(context).bottom);
  }

  /// Portrait header bar height when using the system IME tab.
  static const double kHeaderHeight = 36.0;

  @override
  State<MacKeyboardPanel> createState() => _MacKeyboardPanelState();
}

class _MacKeyboardPanelState extends State<MacKeyboardPanel> {
  late MacVirtualKeyboardController _ctrl;
  late bool _ownsController;
  late PageController _pageController;
  int _currentPage = 0;
  int _inFlightDispatches = 0;
  bool _landscapeTranslucent = true;
  bool? _lastPcLayoutWasLandscape;

  void _replacePageController(int initialPage) {
    final old = _pageController;
    _pageController = PageController(initialPage: initialPage);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      old.dispose();
    });
  }

  static const List<_KeySpec> _symbolRow = [
    _KeySpec('-', 'VK_MINUS', shiftedLabel: '_'),
    _KeySpec('=', 'VK_PLUS', shiftedLabel: '+'),
    _KeySpec('[', 'VK_LBRACKET', shiftedLabel: '{'),
    _KeySpec(']', 'VK_RBRACKET', shiftedLabel: '}'),
    _KeySpec(r'\', 'VK_BACKSLASH', shiftedLabel: '|'),
    _KeySpec(';', 'VK_SEMICOLON', shiftedLabel: ':'),
    _KeySpec("'", 'VK_QUOTE', shiftedLabel: '"'),
    _KeySpec(',', 'VK_COMMA', shiftedLabel: '<'),
    _KeySpec('.', '.', shiftedLabel: '>'),
    _KeySpec('/', 'VK_SLASH', shiftedLabel: '?'),
  ];

  static const List<_KeySpec> _numberRow = [
    _KeySpec('1', 'VK_1', shiftedLabel: '!'),
    _KeySpec('2', 'VK_2', shiftedLabel: '@'),
    _KeySpec('3', 'VK_3', shiftedLabel: '#'),
    _KeySpec('4', 'VK_4', shiftedLabel: r'$'),
    _KeySpec('5', 'VK_5', shiftedLabel: '%'),
    _KeySpec('6', 'VK_6', shiftedLabel: '^'),
    _KeySpec('7', 'VK_7', shiftedLabel: '&'),
    _KeySpec('8', 'VK_8', shiftedLabel: '*'),
    _KeySpec('9', 'VK_9', shiftedLabel: '('),
    _KeySpec('0', 'VK_0', shiftedLabel: ')'),
  ];

  static const List<_KeySpec> _qwertyRow1 = [
    _KeySpec('Q', 'VK_Q'),
    _KeySpec('W', 'VK_W'),
    _KeySpec('E', 'VK_E'),
    _KeySpec('R', 'VK_R'),
    _KeySpec('T', 'VK_T'),
    _KeySpec('Y', 'VK_Y'),
    _KeySpec('U', 'VK_U'),
    _KeySpec('I', 'VK_I'),
    _KeySpec('O', 'VK_O'),
    _KeySpec('P', 'VK_P'),
  ];

  static const List<_KeySpec> _qwertyRow2 = [
    _KeySpec('A', 'VK_A'),
    _KeySpec('S', 'VK_S'),
    _KeySpec('D', 'VK_D'),
    _KeySpec('F', 'VK_F'),
    _KeySpec('G', 'VK_G'),
    _KeySpec('H', 'VK_H'),
    _KeySpec('J', 'VK_J'),
    _KeySpec('K', 'VK_K'),
    _KeySpec('L', 'VK_L'),
    _KeySpec('⌫', 'VK_BACK', flex: 12, accent: true),
  ];

  static const List<_KeySpec> _qwertyRow3 = [
    _KeySpec('Z', 'VK_Z'),
    _KeySpec('X', 'VK_X'),
    _KeySpec('C', 'VK_C'),
    _KeySpec('V', 'VK_V'),
    _KeySpec('B', 'VK_B'),
    _KeySpec('N', 'VK_N'),
    _KeySpec('M', 'VK_M'),
    _KeySpec('Space', 'VK_SPACE', flex: 16, accent: true),
    _KeySpec('Enter', 'VK_RETURN', flex: 16, accent: true),
  ];

  void _onControllerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _ownsController = widget.controller == null;
    _ctrl = widget.controller ?? MacVirtualKeyboardController();
    if (widget.activeTab == MacKeyboardTab.ime && _ctrl.comboMode) {
      _ctrl.comboMode = false;
    }
    _ctrl.addListener(_onControllerChanged);
    _pageController = PageController();
  }

  @override
  void didUpdateWidget(covariant MacKeyboardPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _ctrl.removeListener(_onControllerChanged);
      if (_ownsController) {
        _ctrl.dispose();
      }
      _ownsController = widget.controller == null;
      _ctrl = widget.controller ?? MacVirtualKeyboardController();
      _ctrl.addListener(_onControllerChanged);
    }
    if (widget.activeTab == MacKeyboardTab.ime &&
        oldWidget.activeTab != MacKeyboardTab.ime) {
      if (_ctrl.comboMode) {
        _ctrl.comboMode = false;
      }
      _currentPage = 0;
      _lastPcLayoutWasLandscape = null;
      _replacePageController(0);
    } else if (widget.activeTab == MacKeyboardTab.pcKeyboard &&
        oldWidget.activeTab != MacKeyboardTab.pcKeyboard &&
        !_ctrl.comboMode &&
        _ctrl.hasAnyModifier) {
      _ctrl.clearModifiers(notify: false);
    }
  }

  @override
  void dispose() {
    _ctrl.removeListener(_onControllerChanged);
    _ctrl.clearModifiers(notify: false);
    if (_ownsController) {
      _ctrl.dispose();
    }
    _pageController.dispose();
    super.dispose();
  }

  void _pressKey(String vkName) {
    unawaited(_dispatchPanelKey(vkName));
    setState(() {});
  }

  void _pressModifierKey(MacVirtualModifierKey modifier) {
    if (_ctrl.comboMode) {
      unawaited(_ctrl.tapModifierKey(widget.sink, modifier, haptic: false));
      return;
    }
    unawaited(_dispatchStandaloneModifierKey(modifier));
  }

  Future<void> _dispatchStandaloneModifierKey(
      MacVirtualModifierKey modifier) async {
    _inFlightDispatches++;
    try {
      await _ctrl.tapModifierKey(widget.sink, modifier, haptic: false);
    } finally {
      _inFlightDispatches--;
    }
  }

  @override
  Widget build(BuildContext context) {
    final orientation = MediaQuery.orientationOf(context);
    final isLandscape = orientation == Orientation.landscape;
    final screenSize = MediaQuery.sizeOf(context);
    final mediaPadding = MediaQuery.paddingOf(context);
    final viewPadding = MediaQuery.viewPaddingOf(context);
    final leftSafe = math.max(mediaPadding.left, viewPadding.left);
    final rightSafe = math.max(mediaPadding.right, viewPadding.right);
    final bottomInset = widget.activeTab == MacKeyboardTab.pcKeyboard
        ? widget.bottomSafeInset ?? MacKeyboardPanel.bottomSafeInsetOf(context)
        : 0.0;

    if (widget.activeTab == MacKeyboardTab.pcKeyboard) {
      if (_lastPcLayoutWasLandscape != null &&
          _lastPcLayoutWasLandscape != isLandscape) {
        // Switching between floating landscape and docked portrait mounts a new
        // PageView; allocate a fresh controller anchored at [_currentPage] so
        // Page 2 does not desync with the top-bar toggle or page dots.
        _replacePageController(_currentPage);
      }
      _lastPcLayoutWasLandscape = isLandscape;
    }

    if (isLandscape && widget.activeTab == MacKeyboardTab.pcKeyboard) {
      return _buildLandscapeFloatingPcKeyboard(
        leftSafe: leftSafe,
        rightSafe: rightSafe,
        bottomInset: bottomInset,
        viewportHeight: screenSize.height,
      );
    }

    if (isLandscape &&
        widget.activeTab == MacKeyboardTab.ime &&
        widget.showImeShortcutBar) {
      return _buildLandscapeUnifiedImeBar(
        leftSafe: leftSafe,
        rightSafe: rightSafe,
      );
    }

    return Material(
      color: const Color(0xFF16181F),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildHeaderStrip(
            orientation,
            leftSafe: leftSafe,
            rightSafe: rightSafe,
          ),
          if (widget.activeTab == MacKeyboardTab.ime &&
              widget.showImeShortcutBar)
            _buildImeShortcutBar(
              leftSafe: leftSafe,
              rightSafe: rightSafe,
            ),
          if (widget.activeTab == MacKeyboardTab.pcKeyboard)
            Container(
              width: double.infinity,
              color: const Color(0xFF101218),
              padding: EdgeInsets.fromLTRB(
                leftSafe,
                0,
                rightSafe,
                bottomInset > 0 ? bottomInset : 6,
              ),
              height: MacKeyboardPanel._portraitPcBodyHeight(bottomInset),
              child: Column(
                children: [
                  _buildModifierRow(compact: isLandscape),
                  Expanded(
                    child: PageView(
                      controller: _pageController,
                      onPageChanged: (idx) =>
                          setState(() => _currentPage = idx),
                      children: [
                        _buildMainTypingPage(),
                        _buildFunctionAndNavPage(),
                      ],
                    ),
                  ),
                  _buildPageIndicator(),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// Landscape single-row IME bar merging compact tab switcher, scrollable
  /// shortcut chips, and close button into one 32pt strip above the OS keyboard.
  Widget _buildLandscapeUnifiedImeBar({
    required double leftSafe,
    required double rightSafe,
  }) {
    final headerHeight = MacKeyboardPanel.headerHeightFor(Orientation.landscape);
    return Material(
      color: const Color(0xE81B1E27),
      child: Container(
        width: double.infinity,
        height: headerHeight,
        foregroundDecoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: Colors.white.withOpacity(0.12), width: 0.6),
          ),
        ),
        padding: EdgeInsets.only(left: leftSafe + 6.0, right: rightSafe + 4.0),
        child: Row(
          children: [
            _buildCompactTabPill(
              label: '输入法',
              selected: true,
              onTap: () => widget.onSelectTab(MacKeyboardTab.ime),
            ),
            const SizedBox(width: 4),
            _buildCompactTabPill(
              label: '电脑键盘',
              selected: false,
              onTap: () => widget.onSelectTab(MacKeyboardTab.pcKeyboard),
            ),
            Container(
              width: 1,
              height: 16,
              margin: const EdgeInsets.symmetric(horizontal: 6),
              color: Colors.white.withOpacity(0.14),
            ),
            Expanded(
              child: SizedBox(
                height: headerHeight,
                child: ListView(
                  key: const ValueKey('mac-ime-shortcut-bar'),
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  children: _buildImeShortcutChips(compact: true),
                ),
              ),
            ),
            const SizedBox(width: 2),
            InkWell(
              key: const ValueKey('mac-keyboard-close-btn'),
              onTap: () {
                widget.sink.triggerHaptic(MacHapticType.selection);
                widget.onClose();
              },
              borderRadius: BorderRadius.circular(6),
              child: SizedBox(
                width: 34.0,
                height: headerHeight,
                child: Center(
                  child: Icon(
                    Icons.keyboard_hide_rounded,
                    color: Colors.white.withOpacity(0.86),
                    size: 19.0,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Centered, compact, translucent floating PC keyboard for landscape mode.
  ///
  /// Uses [Align] with `heightFactor: 1.0` so exposed left/right canvas margins
  /// stay visible and pass touches directly through to the remote desktop.
  Widget _buildLandscapeFloatingPcKeyboard({
    required double leftSafe,
    required double rightSafe,
    required double bottomInset,
    required double viewportHeight,
  }) {
    final totalHeight = MacKeyboardPanel.estimatedPcKeyboardHeight(
      Orientation.landscape,
      bottomSafeInset: bottomInset,
      viewportHeight: viewportHeight,
    );
    final edgePad = widget.landscapeFloatingAtTop
        ? 4.0
        : MacKeyboardPanel.landscapeBottomPaddingFor(bottomInset);
    final cardHeight = math.max(120.0, totalHeight - edgePad);
    final shellColor =
        _landscapeTranslucent ? const Color(0xB8101218) : const Color(0xF5101218);
    final headerColor =
        _landscapeTranslucent ? const Color(0xCC1B1E27) : const Color(0xFA1F222B);

    return Align(
      alignment: widget.landscapeFloatingAtTop
          ? Alignment.topCenter
          : Alignment.bottomCenter,
      heightFactor: 1.0,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          leftSafe + 8.0,
          widget.landscapeFloatingAtTop ? edgePad : 0,
          rightSafe + 8.0,
          widget.landscapeFloatingAtTop ? 0 : edgePad,
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: MacKeyboardPanel.kLandscapePcMaxWidth,
          ),
          child: SizedBox(
            height: cardHeight,
            child: Material(
              key: const ValueKey('mac-kb-landscape-floating-card'),
              color: shellColor,
              elevation: 8,
              shadowColor: Colors.black.withOpacity(0.45),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(
                  color: Colors.white.withOpacity(
                    _landscapeTranslucent ? 0.16 : 0.12,
                  ),
                  width: 0.7,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: [
                  _buildLandscapePcTopBar(backgroundColor: headerColor),
                  Expanded(
                    child: PageView(
                      controller: _pageController,
                      onPageChanged: (idx) =>
                          setState(() => _currentPage = idx),
                      children: [
                        _buildMainTypingPage(
                          compactLandscape: true,
                          translucent: _landscapeTranslucent,
                        ),
                        _buildFunctionAndNavPage(
                          compactLandscape: true,
                          translucent: _landscapeTranslucent,
                        ),
                      ],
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

  Widget _buildLandscapePcTopBar({required Color backgroundColor}) {
    final platform = resolveDesktopPlatform(widget.peerPlatform);
    final ctrlLabel =
        platform == RemoteDesktopPlatform.macos ? 'Control' : 'Ctrl';
    final altLabel = platform == RemoteDesktopPlatform.macos ? 'Option' : 'Alt';
    final metaLabel = platform == RemoteDesktopPlatform.macos
        ? '⌘'
        : (platform == RemoteDesktopPlatform.windows ? 'Win' : 'Super');

    Widget compactModChip({
      required String label,
      required bool active,
      required VoidCallback onTap,
    }) {
      return Padding(
        padding: const EdgeInsets.only(right: 4),
        child: Material(
          color: active
              ? const Color(0xFF3378FF)
              : (_landscapeTranslucent
                  ? const Color(0xC02B2E38)
                  : const Color(0xFF2B2E38)),
          borderRadius: BorderRadius.circular(5),
          child: InkWell(
            onTap: () {
              widget.sink.triggerHaptic(MacHapticType.selection);
              onTap();
            },
            borderRadius: BorderRadius.circular(5),
            child: Container(
              height: 22,
              padding: const EdgeInsets.symmetric(horizontal: 7),
              alignment: Alignment.center,
              child: Text(
                label,
                maxLines: 1,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: label == '⌘' ? 13 : 11,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      key: const ValueKey('mac-kb-landscape-top-bar'),
      height: MacKeyboardPanel.kLandscapePcHeaderHeight,
      color: backgroundColor,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Row(
        children: [
          _buildCompactTabPill(
            label: '输入法',
            selected: false,
            onTap: () => widget.onSelectTab(MacKeyboardTab.ime),
          ),
          const SizedBox(width: 4),
          _buildCompactTabPill(
            label: '电脑键盘',
            selected: true,
            onTap: () => widget.onSelectTab(MacKeyboardTab.pcKeyboard),
          ),
          Container(
            width: 1,
            height: 14,
            margin: const EdgeInsets.symmetric(horizontal: 5),
            color: Colors.white.withOpacity(0.14),
          ),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  InkWell(
                    key: const ValueKey('mac-kb-combo-toggle'),
                    onTap: () {
                      widget.sink.triggerHaptic(MacHapticType.selection);
                      setState(_ctrl.toggleComboMode);
                    },
                    borderRadius: BorderRadius.circular(5),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 2,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _ctrl.comboMode
                                ? Icons.check_box_rounded
                                : Icons.check_box_outline_blank_rounded,
                            color: _ctrl.comboMode
                                ? const Color(0xFF4C8DFF)
                                : Colors.white.withOpacity(0.75),
                            size: 15,
                          ),
                          const SizedBox(width: 2),
                          Text(
                            '组合',
                            style: TextStyle(
                              color: Colors.white.withOpacity(0.88),
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  compactModChip(
                    label: ctrlLabel,
                    active: _ctrl.ctrl,
                    onTap: () => _pressModifierKey(MacVirtualModifierKey.ctrl),
                  ),
                  compactModChip(
                    label: 'Shift',
                    active: _ctrl.shift,
                    onTap: () => _pressModifierKey(MacVirtualModifierKey.shift),
                  ),
                  compactModChip(
                    label: altLabel,
                    active: _ctrl.option,
                    onTap: () => _pressModifierKey(MacVirtualModifierKey.option),
                  ),
                  compactModChip(
                    label: metaLabel,
                    active: _ctrl.command,
                    onTap: () =>
                        _pressModifierKey(MacVirtualModifierKey.command),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 4),
          Material(
            color: const Color(0xFF282D3A),
            borderRadius: BorderRadius.circular(5),
            child: InkWell(
              key: const ValueKey('mac-kb-page-toggle'),
              onTap: () {
                widget.sink.triggerHaptic(MacHapticType.selection);
                final activePage = (_pageController.hasClients &&
                        _pageController.page != null)
                    ? _pageController.page!.round()
                    : _currentPage;
                final nextPage = activePage == 0 ? 1 : 0;
                if (_pageController.hasClients) {
                  _pageController.animateToPage(
                    nextPage,
                    duration: const Duration(milliseconds: 160),
                    curve: Curves.easeOut,
                  );
                } else {
                  setState(() => _currentPage = nextPage);
                }
              },
              borderRadius: BorderRadius.circular(5),
              child: Container(
                height: 22,
                padding: const EdgeInsets.symmetric(horizontal: 6),
                alignment: Alignment.center,
                child: Text(
                  _currentPage == 0 ? '功能键' : '主键盘',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.9),
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 2),
          if (widget.onToggleLandscapeFloatingPosition != null)
            InkWell(
              key: const ValueKey('mac-kb-position-toggle'),
              onTap: () {
                widget.sink.triggerHaptic(MacHapticType.selection);
                widget.onToggleLandscapeFloatingPosition!();
              },
              borderRadius: BorderRadius.circular(5),
              child: SizedBox(
                width: 26,
                height: MacKeyboardPanel.kLandscapePcHeaderHeight,
                child: Center(
                  child: Icon(
                    widget.landscapeFloatingAtTop
                        ? Icons.vertical_align_bottom_rounded
                        : Icons.vertical_align_top_rounded,
                    color: widget.landscapeFloatingAtTop
                        ? const Color(0xFF4C8DFF)
                        : Colors.white.withOpacity(0.76),
                    size: 16.0,
                  ),
                ),
              ),
            ),
          InkWell(
            key: const ValueKey('mac-kb-opacity-toggle'),
            onTap: () {
              widget.sink.triggerHaptic(MacHapticType.selection);
              setState(() => _landscapeTranslucent = !_landscapeTranslucent);
            },
            borderRadius: BorderRadius.circular(5),
            child: SizedBox(
              width: 26,
              height: MacKeyboardPanel.kLandscapePcHeaderHeight,
              child: Center(
                child: Icon(
                  Icons.opacity_rounded,
                  color: _landscapeTranslucent
                      ? const Color(0xFF4C8DFF)
                      : Colors.white.withOpacity(0.76),
                  size: 15.5,
                ),
              ),
            ),
          ),
          InkWell(
            key: const ValueKey('mac-keyboard-close-btn'),
            onTap: () {
              widget.sink.triggerHaptic(MacHapticType.selection);
              widget.onClose();
            },
            borderRadius: BorderRadius.circular(5),
            child: SizedBox(
              width: 28,
              height: MacKeyboardPanel.kLandscapePcHeaderHeight,
              child: Center(
                child: Icon(
                  Icons.keyboard_hide_rounded,
                  color: Colors.white.withOpacity(0.86),
                  size: 17.5,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCompactTabPill({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Material(
      color: selected
          ? const Color(0xFF3370FF).withOpacity(0.24)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(5),
      child: InkWell(
        onTap: () {
          widget.sink.triggerHaptic(MacHapticType.selection);
          onTap();
        },
        borderRadius: BorderRadius.circular(5),
        child: Container(
          height: 22,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          alignment: Alignment.center,
          child: Text(
            label,
            maxLines: 1,
            style: TextStyle(
              color: selected
                  ? const Color(0xFF60A5FA)
                  : Colors.white.withOpacity(0.8),
              fontSize: 11.5,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeaderStrip(
    Orientation orientation, {
    required double leftSafe,
    required double rightSafe,
  }) {
    final isLandscape = orientation == Orientation.landscape;
    final headerHeight = MacKeyboardPanel.headerHeightFor(orientation);
    return Container(
      width: double.infinity,
      height: headerHeight,
      color: const Color(0xFF1F222B),
      foregroundDecoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: Colors.white.withOpacity(0.1), width: 0.6),
        ),
      ),
      child: Padding(
        padding: EdgeInsets.only(
          left: leftSafe + 8.0,
          right: rightSafe + 8.0,
        ),
        child: Row(
          children: [
            SizedBox(
              width: widget.activeTab == MacKeyboardTab.pcKeyboard ? 56.0 : 40.0,
              child: widget.activeTab == MacKeyboardTab.pcKeyboard
                  ? Center(
                      child: Material(
                        color: const Color(0xFF282D3A),
                        borderRadius: BorderRadius.circular(6),
                        child: InkWell(
                          key: const ValueKey('mac-kb-page-toggle'),
                          onTap: () {
                            widget.sink.triggerHaptic(MacHapticType.selection);
                            final activePage = (_pageController.hasClients &&
                                    _pageController.page != null)
                                ? _pageController.page!.round()
                                : _currentPage;
                            final nextPage = activePage == 0 ? 1 : 0;
                            if (_pageController.hasClients) {
                              _pageController.animateToPage(
                                nextPage,
                                duration: const Duration(milliseconds: 160),
                                curve: Curves.easeOut,
                              );
                            } else {
                              setState(() => _currentPage = nextPage);
                            }
                          },
                          borderRadius: BorderRadius.circular(6),
                          child: Container(
                            height: 24,
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            alignment: Alignment.center,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                _currentPage == 0 ? '功能键' : '主键盘',
                                maxLines: 1,
                                style: TextStyle(
                                  color: Colors.white.withOpacity(0.9),
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            Expanded(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _tabHeaderButton(
                    label: '输入法',
                    selected: widget.activeTab == MacKeyboardTab.ime,
                    headerHeight: headerHeight,
                    onTap: () => widget.onSelectTab(MacKeyboardTab.ime),
                  ),
                  const SizedBox(width: 24),
                  _tabHeaderButton(
                    label: '电脑键盘',
                    selected: widget.activeTab == MacKeyboardTab.pcKeyboard,
                    headerHeight: headerHeight,
                    onTap: () => widget.onSelectTab(MacKeyboardTab.pcKeyboard),
                  ),
                ],
              ),
            ),
            InkWell(
              key: const ValueKey('mac-keyboard-close-btn'),
              onTap: () {
                widget.sink.triggerHaptic(MacHapticType.selection);
                widget.onClose();
              },
              borderRadius: BorderRadius.circular(8),
              child: SizedBox(
                width: 40.0,
                height: headerHeight,
                child: Center(
                  child: Icon(
                    Icons.keyboard_hide_rounded,
                    color: Colors.white.withOpacity(0.84),
                    size: isLandscape ? 20.0 : 22.0,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildImeShortcutChips({bool compact = false}) {
    final platform = resolveDesktopPlatform(widget.peerPlatform);
    final isMac = platform == RemoteDesktopPlatform.macos;
    final primaryMod = isMac ? '⌘' : 'Ctrl';
    final altLabel = isMac ? '⌥' : 'Alt';
    final metaLabel =
        isMac ? '⌘' : (platform == RemoteDesktopPlatform.windows ? 'Win' : 'Super');
    final switchAppLabel = isMac ? '⌘Tab' : 'Alt+Tab';

    Future<void> sendPrimaryCombo(String vkName) async {
      widget.sink.triggerHaptic(MacHapticType.selection);
      await widget.sink.sendMacCombo(
        vkName,
        command: isMac,
        ctrl: !isMac,
      );
    }

    Future<void> sendDirectKey(String vkName, {bool alt = false, bool command = false}) async {
      if (alt || command) {
        widget.sink.triggerHaptic(MacHapticType.selection);
        await widget.sink.sendMacCombo(vkName, alt: alt, command: command);
        return;
      }
      await _ctrl.dispatchKey(widget.sink, vkName);
    }

    Widget chip(
      String label, {
      required VoidCallback onTap,
      bool active = false,
      Key? key,
    }) {
      return Padding(
        padding: EdgeInsets.only(right: compact ? 5 : 6),
        child: Material(
          color: active ? const Color(0xFF3370FF) : const Color(0xFF282D3A),
          borderRadius: BorderRadius.circular(compact ? 6 : 7),
          child: InkWell(
            key: key,
            onTap: onTap,
            borderRadius: BorderRadius.circular(compact ? 6 : 7),
            child: Container(
              height: compact ? 24 : 26,
              padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 10),
              alignment: Alignment.center,
              child: Text(
                label,
                maxLines: 1,
                style: TextStyle(
                  color: active ? Colors.white : Colors.white.withOpacity(0.9),
                  fontSize: compact ? 11.5 : 12,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return [
      chip(
        'Esc',
        key: const ValueKey('ime-shortcut-esc'),
        onTap: () => unawaited(sendDirectKey('VK_ESCAPE')),
      ),
      chip(
        'Tab',
        key: const ValueKey('ime-shortcut-tab'),
        onTap: () => unawaited(sendDirectKey('VK_TAB')),
      ),
      chip(
        '$primaryMod+C',
        key: const ValueKey('ime-shortcut-copy'),
        onTap: () => unawaited(sendPrimaryCombo('VK_C')),
      ),
      chip(
        '$primaryMod+V',
        key: const ValueKey('ime-shortcut-paste'),
        onTap: () => unawaited(sendPrimaryCombo('VK_V')),
      ),
      chip(
        '$primaryMod+Z',
        key: const ValueKey('ime-shortcut-undo'),
        onTap: () => unawaited(sendPrimaryCombo('VK_Z')),
      ),
      chip(
        '$primaryMod+A',
        key: const ValueKey('ime-shortcut-select-all'),
        onTap: () => unawaited(sendPrimaryCombo('VK_A')),
      ),
      chip(
        switchAppLabel,
        key: const ValueKey('ime-shortcut-switch-app'),
        onTap: () => unawaited(sendDirectKey(
          'VK_TAB',
          command: isMac,
          alt: !isMac,
        )),
      ),
      chip(
        '←',
        key: const ValueKey('ime-shortcut-left'),
        onTap: () => unawaited(sendDirectKey('VK_LEFT')),
      ),
      chip(
        '↑',
        key: const ValueKey('ime-shortcut-up'),
        onTap: () => unawaited(sendDirectKey('VK_UP')),
      ),
      chip(
        '↓',
        key: const ValueKey('ime-shortcut-down'),
        onTap: () => unawaited(sendDirectKey('VK_DOWN')),
      ),
      chip(
        '→',
        key: const ValueKey('ime-shortcut-right'),
        onTap: () => unawaited(sendDirectKey('VK_RIGHT')),
      ),
      chip(
        'Del',
        key: const ValueKey('ime-shortcut-del'),
        onTap: () => unawaited(sendDirectKey('VK_DELETE')),
      ),
      chip(
        metaLabel,
        key: const ValueKey('ime-shortcut-mod-meta'),
        active: _ctrl.command,
        onTap: () {
          widget.sink.triggerHaptic(MacHapticType.selection);
          setState(_ctrl.toggleCommand);
        },
      ),
      chip(
        'Ctrl',
        key: const ValueKey('ime-shortcut-mod-ctrl'),
        active: _ctrl.ctrl,
        onTap: () {
          widget.sink.triggerHaptic(MacHapticType.selection);
          setState(_ctrl.toggleCtrl);
        },
      ),
      chip(
        altLabel,
        key: const ValueKey('ime-shortcut-mod-alt'),
        active: _ctrl.option,
        onTap: () {
          widget.sink.triggerHaptic(MacHapticType.selection);
          setState(_ctrl.toggleOption);
        },
      ),
      chip(
        'Shift',
        key: const ValueKey('ime-shortcut-mod-shift'),
        active: _ctrl.shift,
        onTap: () {
          widget.sink.triggerHaptic(MacHapticType.selection);
          setState(_ctrl.toggleShift);
        },
      ),
    ];
  }

  Widget _buildImeShortcutBar({
    required double leftSafe,
    required double rightSafe,
  }) {
    return Container(
      key: const ValueKey('mac-ime-shortcut-bar'),
      width: double.infinity,
      height: MacKeyboardPanel.kImeShortcutBarHeight,
      color: const Color(0xFF171A22),
      foregroundDecoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: Colors.white.withOpacity(0.06), width: 0.5),
        ),
      ),
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.fromLTRB(leftSafe + 8, 5, rightSafe + 8, 5),
        children: _buildImeShortcutChips(),
      ),
    );
  }

  Widget _tabHeaderButton({
    required String label,
    required bool selected,
    required double headerHeight,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: () {
        widget.sink.triggerHaptic(MacHapticType.selection);
        onTap();
      },
      child: SizedBox(
        height: headerHeight,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Text(
                label,
                maxLines: 1,
                style: TextStyle(
                  color: selected
                      ? const Color(0xFF4C8DFF)
                      : Colors.white.withOpacity(0.84),
                  fontSize: 14.0,
                  height: 1.1,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
            Positioned(
              left: 4,
              right: 4,
              bottom: 0,
              child: Container(
                height: 2.0,
                decoration: BoxDecoration(
                  color:
                      selected ? const Color(0xFF4C8DFF) : Colors.transparent,
                  borderRadius: BorderRadius.circular(1.5),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildModifierRow({required bool compact}) {
    final height = compact ? 32.0 : 40.0;
    return Container(
      height: height,
      padding: const EdgeInsets.fromLTRB(6, 4, 6, 3),
      child: Row(
        children: [
          InkWell(
            key: const ValueKey('mac-kb-combo-toggle'),
            onTap: () {
              widget.sink.triggerHaptic(MacHapticType.selection);
              setState(_ctrl.toggleComboMode);
            },
            borderRadius: BorderRadius.circular(6),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    _ctrl.comboMode
                        ? Icons.check_box_rounded
                        : Icons.check_box_outline_blank_rounded,
                    color: _ctrl.comboMode
                        ? const Color(0xFF4C8DFF)
                        : Colors.white.withOpacity(0.75),
                    size: 18,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '组合键模式',
                    style: TextStyle(
                      color: Colors.white.withOpacity(0.88),
                      fontSize: compact ? 11 : 12,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 4),
          ...() {
            final platform = resolveDesktopPlatform(widget.peerPlatform);
            final ctrlLabel =
                platform == RemoteDesktopPlatform.macos ? 'Control' : 'Ctrl';
            final altLabel =
                platform == RemoteDesktopPlatform.macos ? 'Option' : 'Alt';
            final metaLabel = platform == RemoteDesktopPlatform.macos
                ? '⌘'
                : (platform == RemoteDesktopPlatform.windows ? 'Win' : 'Super');
            return [
              _modifierKey(
                label: ctrlLabel,
                active: _ctrl.ctrl,
                onTap: () => _pressModifierKey(MacVirtualModifierKey.ctrl),
              ),
              _modifierKey(
                label: 'Shift',
                active: _ctrl.shift,
                onTap: () => _pressModifierKey(MacVirtualModifierKey.shift),
              ),
              _modifierKey(
                label: altLabel,
                active: _ctrl.option,
                onTap: () => _pressModifierKey(MacVirtualModifierKey.option),
              ),
              _modifierKey(
                label: metaLabel,
                active: _ctrl.command,
                onTap: () => _pressModifierKey(MacVirtualModifierKey.command),
              ),
            ];
          }(),
        ],
      ),
    );
  }

  Widget _modifierKey({
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Material(
          color: active ? const Color(0xFF3378FF) : const Color(0xFF2B2E38),
          borderRadius: BorderRadius.circular(6),
          child: InkWell(
            onTap: () {
              widget.sink.triggerHaptic(MacHapticType.selection);
              onTap();
            },
            borderRadius: BorderRadius.circular(6),
            child: Center(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: label == '⌘' ? 15 : 11.5,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMainTypingPage({
    bool compactLandscape = false,
    bool translucent = false,
  }) {
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: compactLandscape ? 3 : 4,
        vertical: compactLandscape ? 1.5 : 2,
      ),
      child: Column(
        children: [
          _buildKeyRow(_symbolRow,
              compactLandscape: compactLandscape, translucent: translucent),
          _buildKeyRow(_numberRow,
              compactLandscape: compactLandscape, translucent: translucent),
          _buildKeyRow(_qwertyRow1,
              compactLandscape: compactLandscape, translucent: translucent),
          _buildKeyRow(_qwertyRow2,
              compactLandscape: compactLandscape, translucent: translucent),
          _buildKeyRow(_qwertyRow3,
              compactLandscape: compactLandscape, translucent: translucent),
        ],
      ),
    );
  }

  Widget _buildFunctionAndNavPage({
    bool compactLandscape = false,
    bool translucent = false,
  }) {
    const row1 = [
      _KeySpec('Esc', 'VK_ESCAPE', accent: true),
      _KeySpec('Tab', 'VK_TAB', accent: true),
      _KeySpec('`', '`', shiftedLabel: '~'),
      _KeySpec('PrtScr', 'VK_SNAPSHOT'),
      _KeySpec('ScrLK', 'VK_SCROLL'),
      _KeySpec('Pause', 'VK_PAUSE'),
    ];
    const row2 = [
      _KeySpec('F1', 'VK_F1'),
      _KeySpec('F2', 'VK_F2'),
      _KeySpec('F3', 'VK_F3'),
      _KeySpec('Ins', 'VK_INSERT'),
      _KeySpec('Home', 'VK_HOME'),
      _KeySpec('PgUp', 'VK_PRIOR'),
    ];
    const row3 = [
      _KeySpec('F4', 'VK_F4'),
      _KeySpec('F5', 'VK_F5'),
      _KeySpec('F6', 'VK_F6'),
      _KeySpec('Del', 'VK_DELETE', accent: true),
      _KeySpec('End', 'VK_END'),
      _KeySpec('PgDn', 'VK_NEXT'),
    ];
    const row4 = [
      _KeySpec('F7', 'VK_F7'),
      _KeySpec('F8', 'VK_F8'),
      _KeySpec('F9', 'VK_F9'),
      _KeySpec('Caps', 'VK_CAPITAL'),
      _KeySpec('▲', 'VK_UP', accent: true),
      _KeySpec('', ''), // spacer to form inverted-T arrow layout
    ];
    const row5 = [
      _KeySpec('F10', 'VK_F10'),
      _KeySpec('F11', 'VK_F11'),
      _KeySpec('F12', 'VK_F12'),
      _KeySpec('◀', 'VK_LEFT', accent: true),
      _KeySpec('▼', 'VK_DOWN', accent: true),
      _KeySpec('▶', 'VK_RIGHT', accent: true),
    ];

    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: compactLandscape ? 3 : 4,
        vertical: compactLandscape ? 1.5 : 2,
      ),
      child: Column(
        children: [
          _buildKeyRow(row1,
              compactLandscape: compactLandscape, translucent: translucent),
          _buildKeyRow(row2,
              compactLandscape: compactLandscape, translucent: translucent),
          _buildKeyRow(row3,
              compactLandscape: compactLandscape, translucent: translucent),
          _buildKeyRow(row4,
              compactLandscape: compactLandscape, translucent: translucent),
          _buildKeyRow(row5,
              compactLandscape: compactLandscape, translucent: translucent),
        ],
      ),
    );
  }

  Future<void> _dispatchPanelKey(String vkName, {bool haptic = true}) async {
    _inFlightDispatches++;
    try {
      await _ctrl.dispatchKey(widget.sink, vkName, haptic: haptic);
    } finally {
      _inFlightDispatches--;
    }
  }

  Future<void> _pressRepeatableKey(String vkName,
      {required bool isRepeat}) async {
    final clearsModifiers = !_ctrl.comboMode && _ctrl.hasAnyModifier;
    final dispatch = _dispatchPanelKey(vkName, haptic: !isRepeat);
    if (clearsModifiers && mounted) {
      setState(() {});
    }
    await dispatch;
  }

  Widget _buildKeyRow(
    List<_KeySpec> keys, {
    bool compactLandscape = false,
    bool translucent = false,
  }) {
    return Expanded(
      child: Row(
        children: keys.map((k) {
          if (k.vkName.isEmpty) {
            return Expanded(flex: k.flex, child: const SizedBox.shrink());
          }
          final displayLabel =
              (_ctrl.shift && k.shiftedLabel != null) ? k.shiftedLabel! : k.label;
          final showDualSymbol = k.shiftedLabel != null && !_ctrl.shift;
          final keyColor = translucent
              ? (k.accent ? const Color(0xCC2D313C) : const Color(0xBF22252E))
              : (k.accent ? const Color(0xFF2D313C) : const Color(0xFF22252E));
          final keyContent = Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: showDualSymbol
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          k.shiftedLabel!,
                          style: TextStyle(
                            color: Colors.white.withOpacity(0.55),
                            fontSize: compactLandscape ? 8.5 : 9,
                            height: 1.0,
                          ),
                        ),
                        Text(
                          k.label,
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: compactLandscape ? 11.5 : 12.5,
                            height: 1.05,
                          ),
                        ),
                      ],
                    )
                  : Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: Text(
                        displayLabel,
                        maxLines: 1,
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: displayLabel.length > 3
                              ? (compactLandscape ? 10 : 11)
                              : (compactLandscape ? 12 : 13.5),
                          fontWeight: FontWeight.w400,
                        ),
                      ),
                    ),
            ),
          );
          final repeatProfile = macKeyRepeatProfileFor(k.vkName);
          return Expanded(
            flex: k.flex,
            child: Padding(
              padding: EdgeInsets.all(compactLandscape ? 1.4 : 2.0),
              child: repeatProfile != null
                  ? MacRepeatableKeyButton(
                      key: ValueKey('mac-kb-repeat-${k.vkName}'),
                      vkName: k.vkName,
                      profile: repeatProfile,
                      canFireRepeat: () => _inFlightDispatches == 0,
                      backgroundColor: keyColor,
                      borderRadius: BorderRadius.circular(5),
                      onFire: (isRepeat) =>
                          _pressRepeatableKey(k.vkName, isRepeat: isRepeat),
                      child: keyContent,
                    )
                  : Material(
                      color: keyColor,
                      borderRadius: BorderRadius.circular(5),
                      child: InkWell(
                        onTap: () => _pressKey(k.vkName),
                        borderRadius: BorderRadius.circular(5),
                        child: keyContent,
                      ),
                    ),
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildPageIndicator() {
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: List.generate(2, (idx) {
          final active = _currentPage == idx;
          return GestureDetector(
            onTap: () => _pageController.animateToPage(
              idx,
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOut,
            ),
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 4),
              width: active ? 22 : 16,
              height: 3.5,
              decoration: BoxDecoration(
                color: active ? Colors.white : Colors.white.withOpacity(0.32),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          );
        }),
      ),
    );
  }
}

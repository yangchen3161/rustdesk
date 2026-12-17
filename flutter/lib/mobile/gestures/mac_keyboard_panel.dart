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
  });

  /// Header strip height adapted per orientation (36pt portrait, 32pt landscape).
  static double headerHeightFor(Orientation orientation) {
    return orientation == Orientation.landscape ? 32.0 : kHeaderHeight;
  }

  /// Height of the scrollable shortcut accessory bar shown above the system IME.
  static const double kImeShortcutBarHeight = 36.0;

  /// Total height of the IME-mode accessory header (plus optional shortcut bar).
  static double imePanelHeightFor(
    Orientation orientation, {
    bool showShortcutBar = false,
  }) {
    return headerHeightFor(orientation) +
        (showShortcutBar ? kImeShortcutBarHeight : 0.0);
  }

  /// Estimated total height occupied by the panel when in [MacKeyboardTab.pcKeyboard]
  /// mode, used to compute vertical cursor avoidance above the keyboard.
  static double estimatedPcKeyboardHeight(Orientation orientation,
      {double bottomSafeInset = 0}) {
    return headerHeightFor(orientation) +
        _pcBodyHeight(orientation, bottomSafeInset);
  }

  static double _pcBodyHeight(Orientation orientation, double bottomSafeInset) {
    return (orientation == Orientation.landscape ? 186.0 : 278.0) +
        (bottomSafeInset > 0 ? bottomSafeInset : 6.0);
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
  late final PageController _pageController;
  int _currentPage = 0;
  int _inFlightDispatches = 0;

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
        oldWidget.activeTab != MacKeyboardTab.ime &&
        _ctrl.comboMode) {
      _ctrl.comboMode = false;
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

  @override
  Widget build(BuildContext context) {
    final orientation = MediaQuery.orientationOf(context);
    final isLandscape = orientation == Orientation.landscape;
    final mediaPadding = MediaQuery.paddingOf(context);
    final viewPadding = MediaQuery.viewPaddingOf(context);
    final leftSafe = math.max(mediaPadding.left, viewPadding.left);
    final rightSafe = math.max(mediaPadding.right, viewPadding.right);
    final bottomInset = widget.activeTab == MacKeyboardTab.pcKeyboard
        ? widget.bottomSafeInset ?? MacKeyboardPanel.bottomSafeInsetOf(context)
        : 0.0;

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
              height: MacKeyboardPanel._pcBodyHeight(orientation, bottomInset),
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
            const SizedBox(width: 40.0),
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

  Widget _buildImeShortcutBar({
    required double leftSafe,
    required double rightSafe,
  }) {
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
        padding: const EdgeInsets.only(right: 6),
        child: Material(
          color: active ? const Color(0xFF3370FF) : const Color(0xFF282D3A),
          borderRadius: BorderRadius.circular(7),
          child: InkWell(
            key: key,
            onTap: onTap,
            borderRadius: BorderRadius.circular(7),
            child: Container(
              height: 26,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              alignment: Alignment.center,
              child: Text(
                label,
                maxLines: 1,
                style: TextStyle(
                  color: active ? Colors.white : Colors.white.withOpacity(0.9),
                  fontSize: 12,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      );
    }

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
        children: [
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
            isMac ? 'Ctrl' : 'Ctrl',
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
        ],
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
                onTap: () => setState(_ctrl.toggleCtrl),
              ),
              _modifierKey(
                label: 'Shift',
                active: _ctrl.shift,
                onTap: () => setState(_ctrl.toggleShift),
              ),
              _modifierKey(
                label: altLabel,
                active: _ctrl.option,
                onTap: () => setState(_ctrl.toggleOption),
              ),
              _modifierKey(
                label: metaLabel,
                active: _ctrl.command,
                onTap: () => setState(_ctrl.toggleCommand),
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

  Widget _buildMainTypingPage() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      child: Column(
        children: [
          _buildKeyRow(_symbolRow),
          _buildKeyRow(_numberRow),
          _buildKeyRow(_qwertyRow1),
          _buildKeyRow(_qwertyRow2),
          _buildKeyRow(_qwertyRow3),
        ],
      ),
    );
  }

  Widget _buildFunctionAndNavPage() {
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
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      child: Column(
        children: [
          _buildKeyRow(row1),
          _buildKeyRow(row2),
          _buildKeyRow(row3),
          _buildKeyRow(row4),
          _buildKeyRow(row5),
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

  Widget _buildKeyRow(List<_KeySpec> keys) {
    return Expanded(
      child: Row(
        children: keys.map((k) {
          if (k.vkName.isEmpty) {
            return Expanded(flex: k.flex, child: const SizedBox.shrink());
          }
          final displayLabel =
              (_ctrl.shift && k.shiftedLabel != null) ? k.shiftedLabel! : k.label;
          final showDualSymbol = k.shiftedLabel != null && !_ctrl.shift;
          final keyColor = k.accent
              ? const Color(0xFF2D313C)
              : const Color(0xFF22252E);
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
                            color: Colors.white.withOpacity(0.5),
                            fontSize: 9,
                            height: 1.0,
                          ),
                        ),
                        Text(
                          k.label,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12.5,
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
                          fontSize: displayLabel.length > 3 ? 11 : 13.5,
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
              padding: const EdgeInsets.all(2),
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

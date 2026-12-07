import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:get/get.dart';
import 'package:toggle_switch/toggle_switch.dart';

class GestureIcons {
  static const String _family = 'gestureicons';

  GestureIcons._();

  static const IconData iconMouse = IconData(0xe65c, fontFamily: _family);
  static const IconData iconTabletTouch = IconData(0xe9ce, fontFamily: _family);
  static const IconData iconGestureFDrag =
      IconData(0xe686, fontFamily: _family);
  static const IconData iconMobileTouch = IconData(0xe9cd, fontFamily: _family);
  static const IconData iconGesturePress =
      IconData(0xe66c, fontFamily: _family);
  static const IconData iconGestureTap = IconData(0xe66f, fontFamily: _family);
  static const IconData iconGesturePinch =
      IconData(0xe66a, fontFamily: _family);
  static const IconData iconGesturePressHold =
      IconData(0xe66b, fontFamily: _family);
  static const IconData iconGestureFDragUpDown_ =
      IconData(0xe685, fontFamily: _family);
  static const IconData iconGestureFTap_ =
      IconData(0xe68e, fontFamily: _family);
  static const IconData iconGestureFSwipeRight =
      IconData(0xe68f, fontFamily: _family);
  static const IconData iconGestureFdoubleTap =
      IconData(0xe691, fontFamily: _family);
  static const IconData iconGestureFThreeFingers =
      IconData(0xe687, fontFamily: _family);
}

typedef OnTouchModeChange = void Function(bool);

class GestureHelp extends StatefulWidget {
  GestureHelp(
      {Key? key,
      required this.touchMode,
      required this.onTouchModeChange,
      required this.virtualMouseMode,
      this.inputModel,
      this.peerPlatform = ''})
      : super(key: key);
  final bool touchMode;
  final OnTouchModeChange onTouchModeChange;
  final VirtualMouseMode virtualMouseMode;
  final InputModel? inputModel;
  final String peerPlatform;

  @override
  State<StatefulWidget> createState() =>
      _GestureHelpState(touchMode, virtualMouseMode);
}

class _GestureHelpState extends State<GestureHelp> {
  late int _selectedIndex;
  late bool _touchMode;
  final VirtualMouseMode _virtualMouseMode;

  _GestureHelpState(bool touchMode, VirtualMouseMode virtualMouseMode)
      : _virtualMouseMode = virtualMouseMode {
    _touchMode = touchMode;
    _selectedIndex = _touchMode ? 1 : 0;
  }

  MacGestureConfigStore get _macStore => MacGestureConfigStore.instance;

  @override
  void initState() {
    super.initState();
    _macStore.addListener(_onMacConfigChanged);
  }

  @override
  void dispose() {
    _macStore.removeListener(_onMacConfigChanged);
    super.dispose();
  }

  void _onMacConfigChanged() {
    if (mounted) setState(() {});
  }

  Widget _buildMacGestureControls(MacGestureConfig cfg, bool macEnabled) {
    return Container(
      width: 310,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface.withOpacity(0.55),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: macEnabled
              ? MyTheme.accent.withOpacity(0.6)
              : Theme.of(context).dividerColor,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Expanded(
                child: Text(
                  '桌面触屏滑动增强（Mac/Win/Linux）',
                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                ),
              ),
              Switch(
                value: macEnabled,
                onChanged: (v) {
                  unawaited(_macStore.update(cfg.copyWith(enabledOverride: v)));
                },
              ),
            ],
          ),
          if (macEnabled) ...[
            const SizedBox(height: 6),
            Center(
              child: ToggleSwitch(
                initialLabelIndex:
                    cfg.preset == MacGesturePreset.directTouchScroll ? 0 : 1,
                activeFgColor: Colors.white,
                inactiveFgColor: Colors.white60,
                activeBgColor: [MyTheme.accent],
                inactiveBgColor: Theme.of(context).hintColor,
                totalSwitches: 2,
                minWidth: 132,
                fontSize: 13,
                iconSize: 16,
                labels: const ['直觉触屏', '增强妙控板'],
                icons: const [Icons.swipe_vertical, Icons.touch_app],
                onToggle: (index) {
                  final next = index == 0
                      ? MacGesturePreset.directTouchScroll
                      : MacGesturePreset.enhancedTrackpad;
                  unawaited(_macStore.update(cfg.copyWith(preset: next)));
                },
              ),
            ),
            if (cfg.preset == MacGesturePreset.directTouchScroll) ...[
              const SizedBox(height: 8),
              const Text(
                '触屏滑动方式',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 4),
              Center(
                child: ToggleSwitch(
                  initialLabelIndex: cfg.directTouchLayout ==
                          DirectTouchScrollLayout
                              .singleFingerPanTwoFingerScroll
                      ? 0
                      : 1,
                  activeFgColor: Colors.white,
                  inactiveFgColor: Colors.white60,
                  activeBgColor: [MyTheme.accent],
                  inactiveBgColor: Theme.of(context).hintColor,
                  totalSwitches: 2,
                  minWidth: 132,
                  fontSize: 11.5,
                  labels: const ['单指移屏·双指滚动', '单指滚动·双指移屏'],
                  onToggle: (index) {
                    final next = index == 0
                        ? DirectTouchScrollLayout
                            .singleFingerPanTwoFingerScroll
                        : DirectTouchScrollLayout
                            .singleFingerScrollTwoFingerPan;
                    unawaited(_macStore
                        .update(cfg.copyWith(directTouchLayout: next)));
                  },
                ),
              ),
            ],
            const SizedBox(height: 8),
            const Text(
              '光标显示方式',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
            ),
            const SizedBox(height: 4),
            Center(
              child: ToggleSwitch(
                initialLabelIndex: cfg.cursorVisibility.index,
                activeFgColor: Colors.white,
                inactiveFgColor: Colors.white60,
                activeBgColor: [MyTheme.accent],
                inactiveBgColor: Theme.of(context).hintColor,
                totalSwitches: 3,
                minWidth: 88,
                fontSize: 12,
                labels: const ['智能隐身', '纯隐身', '经典箭头'],
                onToggle: (index) {
                  final mode = MacCursorVisibilityMode.values[index ?? 0];
                  unawaited(
                      _macStore.update(cfg.copyWith(cursorVisibility: mode)));
                },
              ),
            ),
            const SizedBox(height: 6),
            if (cfg.preset == MacGesturePreset.directTouchScroll)
              _macSwitchRow(
                '长按精准微调松手自动点击',
                cfg.precisionAutoClickOnRelease,
                (v) => unawaited(_macStore
                    .update(cfg.copyWith(precisionAutoClickOnRelease: v))),
              ),
            _macSwitchRow(
              '自然滚动方向',
              cfg.naturalScroll,
              (v) => unawaited(_macStore.update(cfg.copyWith(naturalScroll: v))),
            ),
            _macSwitchRow(
              '悬浮灵动手势条（单手切桌面）',
              cfg.showFloatingCapsule,
              (v) => unawaited(
                  _macStore.update(cfg.copyWith(showFloatingCapsule: v))),
            ),
            _macSwitchRow(
              '系统返回手势 → Mac 后退',
              cfg.backGestureToMacBack,
              (v) => unawaited(
                  _macStore.update(cfg.copyWith(backGestureToMacBack: v))),
            ),
            _macSwitchRow(
              '三指下滑 App Exposé（可能触发截屏）',
              cfg.enableThreeFingerSwipeDown,
              (v) => unawaited(
                  _macStore.update(cfg.copyWith(enableThreeFingerSwipeDown: v))),
            ),
          ],
        ],
      ),
    );
  }

  Widget _macSwitchRow(String label, bool value, ValueChanged<bool> onChanged) {
    return SizedBox(
      height: 34,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Text(
              label,
              style: const TextStyle(fontSize: 12),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Switch(
            value: value,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }

  List<Widget> _buildMacGestureLegend(double width, MacGestureConfig cfg) {
    final isDirect = cfg.preset == MacGesturePreset.directTouchScroll;
    final isScroll1 = isDirect &&
        cfg.directTouchLayout ==
            DirectTouchScrollLayout.singleFingerScrollTwoFingerPan;
    return [
      GestureInfo(
        width,
        GestureIcons.iconGestureFSwipeRight,
        '单指滑动',
        !isDirect ? '加速度移光标' : (isScroll1 ? '双向惯性滚动' : '移动屏幕画布'),
      ),
      GestureInfo(
        width,
        GestureIcons.iconGestureFDrag,
        '双指同向滑',
        isScroll1 ? '纯移动画布' : '双向惯性滚动',
      ),
      GestureInfo(
        width,
        GestureIcons.iconGesturePressHold,
        '长按抬手 / 移动',
        isDirect ? '右键 / 精准微调' : '右键 / 左键拖选',
      ),
      GestureInfo(
        width,
        GestureIcons.iconGesturePinch,
        '双指捏合',
        '原地缩放画布',
      ),
      GestureInfo(
        width,
        GestureIcons.iconGestureFThreeFingers,
        '胶囊 / 三指滑',
        '切桌面 / 调度中心',
      ),
      GestureInfo(
        width,
        GestureIcons.iconMobileTouch,
        '双指轻点 / 侧滑返回',
        '右键 / Mac后退',
      ),
    ];
  }

  /// Helper to exit relative mouse mode when certain conditions are met.
  /// This reduces code duplication across multiple UI callbacks.
  void _exitRelativeMouseModeIf(bool condition) {
    if (condition) {
      widget.inputModel?.setRelativeMouseMode(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final space = 12.0;
    var width = size.width - 2 * space;
    final minWidth = 90;
    if (size.width > minWidth + 2 * space) {
      final n = (size.width / (minWidth + 2 * space)).floor();
      width = size.width / n - 2 * space;
    }
    final macCfg = _macStore.config;
    final macEnabled = macCfg.isEffectiveForPeer(widget.peerPlatform);
    return Center(
        child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12.0),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Center(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildMacGestureControls(macCfg, macEnabled),
                      if (!macEnabled) ...[
                      ToggleSwitch(
                        initialLabelIndex: _selectedIndex,
                        activeFgColor: Colors.white,
                        inactiveFgColor: Colors.white60,
                        activeBgColor: [MyTheme.accent],
                        inactiveBgColor: Theme.of(context).hintColor,
                        totalSwitches: 2,
                        minWidth: 150,
                        fontSize: 15,
                        iconSize: 18,
                        labels: [
                          translate("Mouse mode"),
                          translate("Touch mode")
                        ],
                        icons: [Icons.mouse, Icons.touch_app],
                        onToggle: (index) {
                          setState(() {
                            if (_selectedIndex != index) {
                              _selectedIndex = index ?? 0;
                              _touchMode = index == 0 ? false : true;
                              widget.onTouchModeChange(_touchMode);
                              // Exit relative mouse mode when switching to touch mode
                              _exitRelativeMouseModeIf(_touchMode);
                            }
                          });
                        },
                      ),
                      Transform.translate(
                        offset: const Offset(-10.0, 0.0),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Checkbox(
                              value: _virtualMouseMode.showVirtualMouse,
                              onChanged: (value) async {
                                if (value == null) return;
                                await _virtualMouseMode.toggleVirtualMouse();
                                // Exit relative mouse mode when virtual mouse is hidden
                                _exitRelativeMouseModeIf(
                                    !_virtualMouseMode.showVirtualMouse);
                                setState(() {});
                              },
                            ),
                            InkWell(
                              onTap: () async {
                                await _virtualMouseMode.toggleVirtualMouse();
                                // Exit relative mouse mode when virtual mouse is hidden
                                _exitRelativeMouseModeIf(
                                    !_virtualMouseMode.showVirtualMouse);
                                setState(() {});
                              },
                              child: Text(translate('Show virtual mouse')),
                            ),
                          ],
                        ),
                      ),
                      if (_touchMode && _virtualMouseMode.showVirtualMouse)
                        Padding(
                          // Indent "Virtual mouse size"
                          padding: const EdgeInsets.only(left: 24.0),
                          child: SizedBox(
                            width: 260,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.only(
                                      top: 0.0, bottom: 0),
                                  child: Text(translate('Virtual mouse size')),
                                ),
                                Transform.translate(
                                  offset: Offset(-0.0, -6.0),
                                  child: Row(
                                    children: [
                                      Padding(
                                        padding:
                                            const EdgeInsets.only(left: 0.0),
                                        child: Text(translate('Small')),
                                      ),
                                      Expanded(
                                        child: Slider(
                                          value: _virtualMouseMode
                                              .virtualMouseScale,
                                          min: 0.8,
                                          max: 1.8,
                                          divisions: 10,
                                          onChanged: (value) {
                                            _virtualMouseMode
                                                .setVirtualMouseScale(value);
                                            setState(() {});
                                          },
                                        ),
                                      ),
                                      Padding(
                                        padding:
                                            const EdgeInsets.only(right: 16.0),
                                        child: Text(translate('Large')),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      if (!_touchMode && _virtualMouseMode.showVirtualMouse)
                        Transform.translate(
                          offset: const Offset(-10.0, -12.0),
                          child: Padding(
                              // Indent "Show virtual joystick"
                              padding: const EdgeInsets.only(left: 24.0),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Checkbox(
                                    value:
                                        _virtualMouseMode.showVirtualJoystick,
                                    onChanged: (value) async {
                                      if (value == null) return;
                                      await _virtualMouseMode
                                          .toggleVirtualJoystick();
                                      // Exit relative mouse mode when joystick is hidden
                                      _exitRelativeMouseModeIf(
                                          !_virtualMouseMode
                                              .showVirtualJoystick);
                                      setState(() {});
                                    },
                                  ),
                                  InkWell(
                                    onTap: () async {
                                      await _virtualMouseMode
                                          .toggleVirtualJoystick();
                                      // Exit relative mouse mode when joystick is hidden
                                      _exitRelativeMouseModeIf(
                                          !_virtualMouseMode
                                              .showVirtualJoystick);
                                      setState(() {});
                                    },
                                    child: Text(
                                        translate("Show virtual joystick")),
                                  ),
                                ],
                              )),
                        ),
                      // Relative mouse mode option - only visible when joystick is shown
                      if (!_touchMode &&
                          _virtualMouseMode.showVirtualMouse &&
                          _virtualMouseMode.showVirtualJoystick &&
                          widget.inputModel != null)
                        Obx(() => Transform.translate(
                              offset: const Offset(-10.0, -24.0),
                              child: Padding(
                                  // Indent further for 'Relative mouse mode'
                                  padding: const EdgeInsets.only(left: 48.0),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Checkbox(
                                        value: widget.inputModel!
                                            .relativeMouseMode.value,
                                        onChanged: (value) {
                                          if (value == null) return;
                                          widget.inputModel!
                                              .setRelativeMouseMode(value);
                                        },
                                      ),
                                      InkWell(
                                        onTap: () {
                                          widget.inputModel!
                                              .toggleRelativeMouseMode();
                                        },
                                        child: Text(
                                            translate('Relative mouse mode')),
                                      ),
                                    ],
                                  )),
                            )),
                      ],
                    ],
                  ),
                ),
                Container(
                    child: Wrap(
                  spacing: space,
                  runSpacing: 2 * space,
                  children: macEnabled
                      ? _buildMacGestureLegend(width, macCfg)
                      : (_touchMode
                      ? [
                          GestureInfo(
                              width,
                              GestureIcons.iconMobileTouch,
                              translate("One-Finger Tap"),
                              translate("Left Mouse")),
                          GestureInfo(
                              width,
                              GestureIcons.iconGesturePressHold,
                              translate("One-Long Tap"),
                              translate("Right Mouse")),
                          GestureInfo(
                              width,
                              GestureIcons.iconGestureFSwipeRight,
                              translate("One-Finger Move"),
                              translate("Mouse Drag")),
                          GestureInfo(
                              width,
                              GestureIcons.iconGestureFThreeFingers,
                              translate("Three-Finger vertically"),
                              translate("Mouse Wheel")),
                          GestureInfo(
                              width,
                              GestureIcons.iconGestureFDrag,
                              translate("Two-Finger Move"),
                              translate("Canvas Move")),
                          GestureInfo(
                              width,
                              GestureIcons.iconGesturePinch,
                              translate("Pinch to Zoom"),
                              translate("Canvas Zoom")),
                        ]
                      : [
                          GestureInfo(
                              width,
                              GestureIcons.iconMobileTouch,
                              translate("One-Finger Tap"),
                              translate("Left Mouse")),
                          GestureInfo(
                              width,
                              GestureIcons.iconGesturePressHold,
                              translate("One-Long Tap"),
                              translate("Right Mouse")),
                          GestureInfo(
                              width,
                              GestureIcons.iconGestureFSwipeRight,
                              translate("Double Tap & Move"),
                              translate("Mouse Drag")),
                          GestureInfo(
                              width,
                              GestureIcons.iconGestureFThreeFingers,
                              translate("Three-Finger vertically"),
                              translate("Mouse Wheel")),
                          GestureInfo(
                              width,
                              GestureIcons.iconGestureFDrag,
                              translate("Two-Finger Move"),
                              translate("Canvas Move")),
                          GestureInfo(
                              width,
                              GestureIcons.iconGesturePinch,
                              translate("Pinch to Zoom"),
                              translate("Canvas Zoom")),
                        ]),
                )),
              ],
            )));
  }
}

class GestureInfo extends StatelessWidget {
  const GestureInfo(this.width, this.icon, this.fromText, this.toText,
      {Key? key})
      : super(key: key);

  final String fromText;
  final String toText;
  final IconData icon;
  final double width;

  final iconSize = 35.0;
  final iconColor = MyTheme.accent;

  @override
  Widget build(BuildContext context) {
    return Container(
        width: width,
        child: Column(
          children: [
            Icon(
              icon,
              size: iconSize,
              color: iconColor,
            ),
            SizedBox(height: 6),
            Text(fromText,
                textAlign: TextAlign.center,
                style:
                    TextStyle(fontSize: 9, color: Theme.of(context).hintColor)),
            SizedBox(height: 3),
            Text(toText,
                textAlign: TextAlign.center,
                style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).textTheme.bodySmall?.color))
          ],
        ));
  }
}

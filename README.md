# RustDesk Touch（Android 远控桌面触屏手势增强版）

本仓库基于上游 [RustDesk](https://github.com/rustdesk/rustdesk)（基线版本 [`1.5.3`](https://github.com/rustdesk/rustdesk/tree/1.5.3)，分支 `feat/android-mac-touch-gestures`）进行客户端定制，专注于优化 **Android 手机远控 macOS / Windows / Linux 桌面** 的触屏交互体验。所有改动均位于 Flutter 移动端，**无需修改桌面被控端**，直接兼容官方 RustDesk 服务端。

- **共存安装**：Android 应用名为 **RustDesk Touch**，包名为 `com.carriez.flutter_hbb.mactouch`，可与官方 RustDesk 客户端同机共存。
- **全桌面自动适配**：连接 **macOS / Windows / Linux** 被控端时默认统一启用新 UI、双 Tab 键盘与增强手势引擎，并自动按被控端系统切换对应的快捷键、修饰键名称与滚动步进；连接 Android 手机或使用物理/相对鼠标时保持原版行为。

## 核心改动

### 1. 零延迟 Mac 触屏手势引擎
- 移除原版 200ms 触控防抖延迟，采用底层 `Listener` 状态机直接处理多点触控。
- **双向像素级平滑滚动与惯性甩动**：通过 `trackpad` 事件发送像素级滚动增量，支持主轴锁定滤波、自然滚动方向开关与惯性衰减（任意落指立即刹停）。
- **高可靠点击链路**：采用 16px 拇指防抖容差、落指即预悬停（pre-hover）与 25ms 左键脉冲，避免 macOS / Electron / 网页应用丢点击或只聚焦不触发。
- **防误触机制**：多指手势抬手不同步时不会误触单指点击或拖拽；三指下滑（App Exposé）默认关闭，避免与 Android OEM 三指截屏冲突。

### 2. 两级操控模式与手势对照

可在远控底栏「操作」抽屉或首页「设置 → 触控手势」中随时切换（同一配置实时同步）：

| 手势操作 | 直觉触屏：单指移屏 · 双指滚动（默认） | 直觉触屏：单指滚动 · 双指移屏 | 增强妙控板 |
| --- | --- | --- | --- |
| 单指轻点 | 左键点击（落指处） | 左键点击（落指处） | 左键点击（当前光标处） |
| 单指滑动 | 移动屏幕画布（未放大锁定） | 双向惯性滚动 | 非线性加速移光标（贴边自动推视野） |
| 双指同向滑动 | 双向惯性滚动（绝不触发缩放） | 纯移动画布（绝不触发缩放） | 双向惯性滚动（绝不触发缩放） |
| 双指捏合 | 原地纯缩放（锁定初始中点不移屏） | 原地纯缩放（锁定初始中点不移屏） | 原地纯缩放（锁定初始中点不移屏） |
| 轻点后按住拖动 | 左键拖拽 / 框选 | 左键拖拽 / 框选 | 左键拖拽 / 框选 |
| 长按后抬手 / 移动 | 右键 / 上偏 36px 精准微调光标 | 右键 / 上偏 36px 精准微调光标 | 右键 / 精准微调光标 |
| 双指轻点 | 右键点击 | 右键点击 | 右键点击 |
| 三指左右 / 上滑 | 切换桌面 / 窗口概览（自动适配 Mac/Win/Linux） | 同左 | 同左 |
| Android 侧滑返回 | 单次＝远端后退；1.8 秒内连滑两次＝断开连接 | 同左 | 同左 |

### 3. 无光标原生触控视觉反馈
- 提供三种光标显示模式：**智能隐身（默认）**、**纯隐身**、**经典箭头**。
- 智能隐身模式下隐藏传统 PC 箭头，点击时呈现左/右键触控涟漪，长按呈现蓄力环，拖拽呈现光环；仅在精准微调、单手胶囊触控板或妙控板模式下按需浮现 iPadOS 风格磨砂圆点光标并自动淡出。
- 长按精准微调支持可选开关「松手自动点击」，便于单手点选 macOS 小控件。

### 4. 横竖屏差异化操作栏与统一「操作」抽屉
- **竖屏纯黑 4 键极简底栏**：融入竖屏底部黑边区，对画面零遮挡，一级提供「退出远控」「旋转屏幕」「键盘」「操作」；底栏顶部无缝融合单手手势灵动条（左右轻扫切桌面、上滑所有窗口、下滑切换窗口、长按拖动临时进入单手精准触控板）。
- **横屏贴边半透明迷你拉手**：横屏时自动隐藏常驻底栏，释放 100% 底部高度给 Mac Dock；仅在屏幕侧边保留闲置自动淡化的半透明拉手（支持贴左/右侧切换、四向轻扫、长按单手触控板与轻点呼出快捷条）。
- **两级深色「操作」抽屉**：一级半屏仅保留高频 5 键（「已静音/声音」「锁画布」「复位视野」「所有窗口」「显示桌面」）、操控模式切换与 4 个单行二级入口，点击在同一半屏内平滑切入对应子页：
  - **显示**：光标显示、画质清晰度、画面适配、连接质量浮窗、远端光标跟随与多屏/编码高级选项；
  - **安全**：彻底解耦的「远程开始，自动解锁」与「远程结束，自动锁屏」独立开关、本机操作系统密码管理、立即解锁/锁屏、隐私模式与仅观看模式；
  - **系统快捷操作**：窗口/桌面切换、导航与剪贴板编辑、键入剪贴板、刷新画面与重启设备；
  - **更多**：文字聊天、录屏、原生菜单与全部触控手势偏好设置。

### 5. 底部双 Tab 键盘、无偏视野避让与连接质量增强
- **底部超窄键盘切换条（`输入法` | `电脑键盘` | `✕`）**：移除原版遮挡画面顶部的辅助键条与多余悬浮收起球，以紧凑单行高度直接贴合系统软键盘正上方。
  - **输入法 Tab**：呼出系统原生中文/语音输入法，顶部零遮挡。
  - **电脑键盘 Tab**：同区域原地展开 2 页式定制键盘，顶部常驻「组合键模式」粘滞开关与按平台自适应的修饰键（macOS：`Control/Shift/Option/⌘`；Windows：`Ctrl/Shift/Alt/Win`；Linux：`Ctrl/Shift/Alt/Super`）；第 1 页含符号、数字与 QWERTY 键区，第 2 页含 `Esc / Tab / ~`、`F1~F12`、编辑导航键与独立倒 T 方向键。
- **弹键盘视野稳定避让**：修复竖屏弹键盘误判横屏重置缩放的问题；未放大时自动整屏上推贴合键盘切换条上方，已放大时锁定水平位置与缩放、仅在光标被遮挡时垂直轻推。
- **连接质量监控增强**：在 `QualityMonitor` 新增单行 `Conn` 指标，直接显示直连/中转及底层传输协议（如绿色 `P2P (UDP)` / `P2P (TCP)`，橙色 `Relay (TCP)`）。

## 核心改动代码结构

- `flutter/lib/mobile/gestures/mac_touch_gesture_controller.dart`：零延迟多点触控状态机、惯性滚动、非线性加速与点击脉冲逻辑
- `flutter/lib/mobile/gestures/mac_touch_gesture_surface.dart`：手势识别层、视觉反馈叠加层与顶部瞬态状态提示
- `flutter/lib/mobile/gestures/mac_touch_feedback.dart`：触控涟漪、长按蓄力环、拖拽光环与 iPadOS 风格圆点光标渲染
- `flutter/lib/mobile/gestures/mac_bottom_dock.dart`：竖屏 4 键手势底栏、横屏贴边半透明拉手、强制旋转与统一「操作」抽屉
- `flutter/lib/mobile/gestures/mac_keyboard_panel.dart`：底部双 Tab 键盘栏（输入法 / 2 页式 Mac 电脑键盘）与粘滞组合键控制器
- `flutter/lib/mobile/gestures/mac_gesture_config.dart`：手势配置持久化模型、返回键防误退守卫与键盘垂直避让算法
- `flutter/lib/mobile/gestures/mac_gesture_actions.dart`：macOS 快捷语义分发与可测试输入抽象
- `flutter/lib/models/model.dart` / `flutter/lib/models/input_model.dart` / `flutter/lib/common/widgets/remote_input.dart` / `flutter/lib/mobile/pages/remote_page.dart` / `flutter/lib/mobile/widgets/gesture_help.dart`：协议扩展、画布避让、页面接入与手势配置面板
- `flutter/test/mac_touch_gesture_test.dart`：手势引擎、底栏/拉手、双 Tab 键盘、视野避让与视觉反馈单元测试

## 上游项目与维护

- 本项目的其余基础能力、协议说明与使用许可请参考原版上游仓库：[rustdesk/rustdesk](https://github.com/rustdesk/rustdesk)。
- 长期跟随上游 Release Tag 的同步与维护规范见 [docs/MACTOUCH_UPSTREAM_SYNC.md](docs/MACTOUCH_UPSTREAM_SYNC.md)。

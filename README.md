# RustDesk Touch（Android 远控 macOS 触屏手势增强版）

本仓库基于上游 [RustDesk](https://github.com/rustdesk/rustdesk)（基线版本 [`1.5.3`](https://github.com/rustdesk/rustdesk/tree/1.5.3)，分支 `feat/android-mac-touch-gestures`）进行客户端定制，专注于优化 **Android 手机远控 macOS** 的触屏交互体验。所有改动均位于 Flutter 移动端，**无需修改 macOS 被控端**，直接兼容官方 RustDesk macOS 服务端。

- **共存安装**：Android 应用名为 **RustDesk Touch**，包名为 `com.carriez.flutter_hbb.mactouch`，可与官方 RustDesk 客户端同机共存。
- **自动启用**：连接 macOS 被控端时自动生效（也可在远控界面的手势帮助面板中随时开关或调整参数）；连接非 macOS 设备、物理鼠标或相对鼠标模式下保持原版行为。

## 核心改动

### 1. 零延迟 Mac 触屏手势引擎
- 移除原版 200ms 触控防抖延迟，采用底层 `Listener` 状态机直接处理多点触控。
- **双向像素级平滑滚动与惯性甩动**：通过 `trackpad` 事件发送像素级滚动增量，支持主轴锁定滤波、自然滚动方向开关与惯性衰减（任意落指立即刹停）。
- **高可靠点击链路**：采用 16px 拇指防抖容差、落指即预悬停（pre-hover）与 25ms 左键脉冲，避免 macOS / Electron / 网页应用丢点击或只聚焦不触发。
- **防误触机制**：多指手势抬手不同步时不会误触单指点击或拖拽；三指下滑（App Exposé）默认关闭，避免与 Android OEM 三指截屏冲突。

### 2. 两套交互预设与手势对照

可在悬浮胶囊或手势帮助面板中一键切换：

| 手势操作 | 直觉触屏滑（默认） | 增强妙控板 |
| --- | --- | --- |
| 单指轻点 | 左键点击（落指处） | 左键点击（当前光标处） |
| 单指滑动 | 双向像素级惯性滚动 | 非线性加速移动光标 |
| 轻点后按住拖动 | 左键拖拽 / 框选 | 左键拖拽 / 框选 |
| 长按后抬手 | 右键点击 | 右键点击 |
| 长按后移动 | 精准微调光标（上偏 36px 防遮挡） | 精准微调光标 |
| 双指轻点 | 右键点击 | 右键点击 |
| 双指滑动 / 捏合 | 平移与缩放画布；锁画布后触发远程 `⌘+`/`⌘-` | 同向滑＝双向惯性滚动；捏合＝画布/远程缩放 |
| 三指左右滑 | 切换 macOS 桌面空间（`Ctrl + ← / →`） | 同左 |
| 三指上滑 | Mission Control（`Ctrl + ↑`） | 同左 |
| 三指下滑（默认关） | App Exposé（`Ctrl + ↓`） | 同左 |
| Android 侧滑返回 | 单次＝macOS 后退（`⌘[`）；1.8 秒内连滑两次＝断开连接 | 同左 |

### 3. 无光标原生触控视觉反馈
- 提供三种光标显示模式：**智能隐身（默认）**、**纯隐身**、**经典箭头**。
- 智能隐身模式下隐藏传统 PC 箭头，点击时呈现左/右键触控涟漪，长按呈现蓄力环，拖拽呈现光环；仅在精准微调、单手胶囊触控板或妙控板模式下按需浮现 iPadOS 风格磨砂圆点光标并自动淡出。
- 长按精准微调支持可选开关「松手自动点击」，便于单手点选 macOS 小控件。

### 4. 单手悬浮灵动手势胶囊
- **四向轻扫**：左/右滑切桌面，上滑 Mission Control，下滑 App Exposé（单手即可完成多指动作，规避系统手势冲突）。
- **长按拖动**：临时进入单手精准触控板移动光标。
- **点击展开快捷托盘**：切换直觉滑/妙控板、切换隐形光标/经典箭头、呼出键盘、隐藏/显示底栏（全屏视野）、锁定画布、复位视野、后退/前进、Spotlight、切应用、复制/粘贴/撤销，以及左下/中下/右下停靠换位。

## 核心改动代码结构

- `flutter/lib/mobile/gestures/mac_touch_gesture_controller.dart`：零延迟多点触控状态机、惯性滚动、非线性加速与点击脉冲逻辑
- `flutter/lib/mobile/gestures/mac_touch_gesture_surface.dart`：手势识别层、视觉反馈叠加层与顶部瞬态状态提示
- `flutter/lib/mobile/gestures/mac_touch_feedback.dart`：触控涟漪、长按蓄力环、拖拽光环与 iPadOS 风格圆点光标渲染
- `flutter/lib/mobile/gestures/mac_gesture_capsule.dart`：单手悬浮胶囊、单手触控板与快捷操作托盘
- `flutter/lib/mobile/gestures/mac_gesture_config.dart`：手势配置持久化模型与 Android 返回键防误退守卫
- `flutter/lib/mobile/gestures/mac_gesture_actions.dart`：macOS 快捷语义分发与可测试输入抽象
- `flutter/lib/models/input_model.dart` / `flutter/lib/common/widgets/remote_input.dart` / `flutter/lib/mobile/pages/remote_page.dart` / `flutter/lib/mobile/widgets/gesture_help.dart`：协议扩展、页面接入与手势配置面板
- `flutter/test/mac_touch_gesture_test.dart`：手势引擎、胶囊分类、布局与视觉反馈单元测试

## 上游项目与维护

- 本项目的其余基础能力、协议说明与使用许可请参考原版上游仓库：[rustdesk/rustdesk](https://github.com/rustdesk/rustdesk)。
- 长期跟随上游 Release Tag 的同步与维护规范见 [docs/MACTOUCH_UPSTREAM_SYNC.md](docs/MACTOUCH_UPSTREAM_SYNC.md)。

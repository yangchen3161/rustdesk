# RustDesk Touch 上游同步与维护策略

本仓库采用 **长期维护独立定制 Fork** 的路线：基于官方 [rustdesk/rustdesk](https://github.com/rustdesk/rustdesk) 的正式 Release Tag 维护 `RustDesk Touch` 的移动端手势增强层。

## 1. 分支与版本约定

- **只追官方正式 Release Tag**（如 `1.5.3` → `1.5.4` → `1.6.0`），不日常跟随上游 `master`，降低不稳定改动与合并冲突风险。
- **远端分工**：
  - `origin`：指向官方仓库 `https://github.com/rustdesk/rustdesk.git`（已禁用 push，仅用于拉取上游 Tag）。
  - `fork`：指向个人定制仓库 `https://github.com/yangchen3161/rustdesk.git`（日常开发与发布推送目标）。
- **线性定制层**：升级上游版本时优先使用 `git rebase --onto`，使所有定制提交始终线性叠加在最新官方 Release Tag 之上，方便随时用 `git diff <官方tag>..HEAD` 审查完整定制差异。
- **里程碑 Tag**：每个已验证可用的定制基线打上 `mactouch-<上游版本>-r<序号>`（例如 `mactouch-1.5.3-r1`），便于随时回滚。

## 2. 上游升级标准流程（适配浅克隆）

本地仓库默认按官方 Tag 浅克隆（`.git/shallow`），升级到新上游版本时无需拉取全量历史。以下以从 `1.5.3` 升级到 `1.5.4` 为例：

```sh
# 1. 确保工作区干净，并给当前稳定状态打备份 tag
git status
git tag backup/mactouch-1.5.3

# 2. 仅拉取目标上游 Release Tag
git fetch origin tag 1.5.4 --depth=1

# 3. 切出临时升级分支，将 1.5.3..HEAD 的定制提交变基到 1.5.4 之上
git checkout -b upgrade/1.5.4
git rebase --onto 1.5.4 1.5.3 upgrade/1.5.4

# 4. 如遇冲突，按第 3 节清单处理后继续：
# git add <已解决文件>
# git rebase --continue

# 5. 更新基线版本号并验证单测通过后，切回主分支并更新 fork
git checkout feat/android-mac-touch-gestures
git reset --hard upgrade/1.5.4
git push fork feat/android-mac-touch-gestures --force-with-lease

# 6. 验证新版可用后打新的里程碑 tag 并推送
git tag mactouch-1.5.4-r1
git push fork mactouch-1.5.4-r1
```

## 3. 升级冲突与回归检查清单

定制逻辑高度集中在独立目录 `flutter/lib/mobile/gestures/` 与 `flutter/test/mac_touch_gesture_test.dart`，通常无冲突。每次升级重点核对以下 5 项：

1. **文档与版本号**
   - `README.md`：若发生冲突，保留我方版本（`git checkout --ours README.md`），仅更新文中基线版本号链接。
2. **5 个核心薄接入点**
   - `flutter/lib/consts.dart`（`kOptionMacGestureConfig` 配置键）
   - `flutter/lib/models/input_model.dart`（`sendTrackpadScroll`、`sendKeyCombo`）
   - `flutter/lib/common/widgets/remote_input.dart`（`MacTouchGestureSurface` 条件接入）
   - `flutter/lib/mobile/pages/remote_page.dart`（返回键守卫、悬浮胶囊叠加、隐藏旧箭头光标、`StackFit.expand`）
   - `flutter/lib/mobile/widgets/gesture_help.dart`（手势配置开关与图例）
   - 检查上游是否调整了 `CursorPaint`、`InputModel`、`CanvasModel` 或 `RawTouchGestureDetectorRegion` 接口签名。
3. **Android 共存配置**
   - `flutter/android/app/build.gradle`：确认 `applicationId` 保持 `com.carriez.flutter_hbb.mactouch`。
   - `flutter/android/app/src/main/AndroidManifest.xml` 与 `flutter/android/app/src/main/res/values/strings.xml`：确认应用名保持 `RustDesk Touch`。
4. **自动化工作流工具链参数**
   - 对照上游 `.github/workflows/flutter-build.yml`，同步更新 `.github/workflows/android-arm64-mac-gestures.yml` 中的 `VERSION` 以及可能变更的 `ANDROID_FLUTTER_VERSION`、`RUST_VERSION`、`NDK_VERSION`、`VCPKG_COMMIT_ID` 与 Flutter patch。
5. **单元测试与实机回归**
   - 确认 `flutter/test/mac_touch_gesture_test.dart` 全部通过，并在真机上快速回归点击、惯性滚动、精准微调、悬浮胶囊与共存覆盖安装。

## 4. 长期开发原则

- **保持最小侵入**：新增手势、视觉反馈与配置逻辑一律放在 `flutter/lib/mobile/gestures/` 下，避免在官方原有大文件中堆积业务逻辑。
- **隔离第三方影响**：保持对非 macOS 设备、物理鼠标、相对鼠标模式的原版回退路径不被破坏。

# KapiDesk 移动端 (`rustdesk-touch`) 协作指南

本仓库维护 KapiDesk 移动端（Android / iOS，基于 RustDesk 1.5.3），当前主开发分支为 `feat/android-mac-touch-gestures`。

## 1. 分支与提交流程

- `feat/android-mac-touch-gestures` 为受保护分支，禁止直接 push，所有改动均通过 **Merge Request (MR)** 合入。
- 首次拉取请同步初始化子模块：
  ```sh
  git clone https://gitlab.bj.sensetime.com/zhangyang10/rustdesk-touch.git
  cd rustdesk-touch
  git submodule update --init --recursive
  ```
- 每个需求从主分支切独立特性分支：
  ```sh
  git checkout feat/android-mac-touch-gestures && git pull
  git checkout -b feat/your-feature-name   # 或 fix/your-bug-name
  ```
- 建议 **1 个体验优化 1 个 MR**，MR 描述中写明改动点、影响平台（Android / iOS）以及自测结果，指派给 Maintainer（`zhangyang10`）评审。

## 2. 本地调试说明

- **Android**：本地直接使用 Debug 包调试（`flutter run` 或 `flutter build apk --debug`），无需正式发布 Keystore。
- **iOS**：本地使用个人 Apple ID 在真机或模拟器运行调试，无需团队 TestFlight 证书。
- Rust 侧基础代码规范与 FFI 约定详见仓库根目录 `AGENTS.md`。

## 3. 4 条协作约定（请务必遵守）

1. **不要改动 `flutter/pubspec.yaml` 中的版本号与构建号**：正式构建号（如 `1.5.3+214`）由 Maintainer 发版时统一递增，避免 MR 间版本号冲突。
2. **不要修改 `libs/hbb_common` 子模块**：该目录指向官方上游仓库，客户端逻辑请写在 `src/`、`libs/base/` 或 `flutter/lib/`。
3. **不运行 `flutter_rust_bridge_codegen`**：如需新增 FFI 接口，请按 `AGENTS.md` 约定手动补齐对应封装，避免大面积生成文件冲突。
4. **兼容性与安全**：
   - 通信协议与配置改动必须**向后兼容官方桌面端 RustDesk 1.5.3**（macOS / Windows）。
   - 禁止提交任何签名证书、Keystore、Token、密码、个人设备 ID 或未脱敏的真实屏幕截图。

## 4. 发布流程

MR 评审合入主分支后，由 Maintainer 统一递增构建号、编译签名正式 Android APK 与 iOS TestFlight 并发布上线。

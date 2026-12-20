# AGENTS.md

分贝（Decibel）：macOS 菜单栏按应用调音量的原生小工具（SwiftUI 界面 + Core Audio 引擎，零第三方依赖）。

## Commands

- Build:   `./VolumeMixerSwift/build.sh`（产物 `VolumeMixerSwift/build/VolumeMixer.app`；需要 macOS 14.2+ 与 Xcode 命令行工具）
- Test:    `./tests/run.sh`（编译 `tests/engine_tests.m` + 引擎源码，纯逻辑断言，不创建 tap）
- Install: `cp -R VolumeMixerSwift/build/VolumeMixer.app "/Applications/分贝.app"`
- Lint:    无独立 linter；改完至少保证 `build.sh` 与 `tests/run.sh` 都通过

单测文件 `tests/engine_tests.m` 通过 `#include "../VolumeMixerSwift/Sources/engine.m"` 直接访问引擎静态函数，新增引擎逻辑时在这里补 CHECK 断言。

## Project layout

- `VolumeMixerSwift/` — macOS App 工程
  - `Sources/Main.swift` — SwiftUI 界面、Store 状态、面板布局、AX 权限检查
  - `Sources/engine.h` / `engine.m` — Core Audio 引擎：进程 tap、私有聚合设备、IOProc 增益平滑、状态持久化、输出设备列表、媒体键
  - `Info.plist` — Bundle 配置（名称「分贝」、Bundle ID `local.volumemixer.swift`、`NSAudioCaptureUsageDescription`）
  - `build.sh` — 编译 + 打包 + 签名（优先本地证书 `Decibel Local Signing`，否则 ad-hoc）
  - `AppIcon.icns` — 应用图标（缺失时 build.sh 会自动跳过）
- `tests/` — 引擎单元测试与 `run.sh`
- `docs/icon.png` — README 图标素材
- `README.md` / `LICENSE` — 文档与 MIT 许可

## Architecture notes

- 每个正在输出音频的应用：一个 `CATapDescription`（`CATapMutedWhenTapped`）+ 一个私有聚合设备（主设备与时钟设备是该应用的输出设备，默认系统输出或按应用指定的 UID）+ 一个 IOProc，把 tap 音频乘以增益写回输出设备。
- 移动滑块只改 IOProc 的 `gain`（逐样本一阶平滑，系数 0.003），**绝不重建管道**（重建会造成 100%→99% 的断音）。
- 应用身份按 bundle ID 归并（主进程 + Helper 是一行）；`VMAppState.input`（正在用麦克风）的应用不建 tap，避免通话音频叠加。
- 失败的应用加入 `gBlocked` 黑名单，由 watchdog（1.5s 无回调）和 `startPipe` 失败分支写入。
- 状态存 `~/Library/Application Support/VolumeMixer/state.tsv`，4 列制表符：`key\tvolume\tmuted\tdeviceUID`（deviceUID 可空 = 跟随系统默认）。
- 权限：音频捕获走私有 TCC SPI（`kTCCServiceAudioCapture`）；媒体键用 `NSEvent` 合成 `NX_SYSDEFINED`，需要辅助功能权限（`AXIsProcessTrusted`）。

## Conventions

- 注释只写代码表达不了的「为什么」；已知上限的取舍用 `// shortcut: <上限>, <何时该升级>`。
- 内存由 C 侧 `vm_free` 释放；C 字符串进 JSON 前一律 `jsonEscape`。
- 界面文案为中文；SwiftUI 面板宽 312，风格为浅色毛玻璃 + 系统蓝滑块。
- 提交前检查：不要把 `/Users/...` 路径、用户名、凭据、构建产物（`build/`、`*.app`、`*.zip`、`AppIcon.iconset/`）带进仓库。
- 分支从 `main` 切；远端 `github`（GitHub）与 `origin`（Gitea）保持同步。

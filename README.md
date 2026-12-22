<p align="center">
  <img src="docs/icon.png" width="128" alt="Decibel icon" />
</p>

<h1 align="center">分贝 · Decibel</h1>

<p align="center">一个好看、轻量、零依赖的 macOS 菜单栏按应用调音量工具</p>

<p align="center">
  <a href="#快速开始"><img src="https://img.shields.io/badge/platform-macOS%2014.2%2B-blue?style=flat-square" alt="platform" /></a>
  <a href="#"><img src="https://img.shields.io/badge/Swift-6%20·%20SwiftUI-orange?style=flat-square" alt="swift" /></a>
  <a href="#"><img src="https://img.shields.io/badge/Core%20Audio-process%20tap-9cf?style=flat-square" alt="coreaudio" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green?style=flat-square" alt="license" /></a>
</p>

---

分贝常驻菜单栏，给每个正在发声的应用一行独立滑块：拖动即时生效，不中断、不卡顿。支持静音、搜索、排序、按应用指定输出设备，以及系统媒体键控制正在播放的内容。

## ✨ 特性

- **按应用独立音量**：每个应用一套进程 tap + 私有聚合设备，滑块直接改 IOProc 内的平滑增益，不重建音频管线，100% → 99% 不会断音或卡顿。
- **未播放也能先调**：已注册音频能力的应用（如浏览器、音乐、聊天软件）常驻列表，先设好音量、开始播放即生效。
- **静音 / 再调音量自动取消静音**：点静音键一键静音，再拖滑块时自动恢复出声。
- **搜索与排序**：搜索框即时过滤；排序支持常用优先、名称 A→Z / Z→A、最近播放，选项持久化。
- **输出设备切换**：顶部卡片切换系统默认输出设备；每一行右侧的路由按钮可为单个应用指定输出设备（例如浏览器走耳机、音乐走扬声器），按钮图标直接显示设备类型（耳机 / 喇叭），拔掉设备自动回退系统默认。
- **正在播放条**：显示当前正在出声的应用，带上一首 / 播放暂停 / 下一首按钮（系统媒体键）。
- **点击跳转**：点应用图标或名字即可把该应用切到前台；标题栏右侧一键退出。
- **真实图标**：直接读取应用图标；Helper 子进程（如 Chrome 的音频进程）归并到所属 App，显示同一行、同一个图标。
- **原生界面**：SwiftUI 实现的控制中心风格面板，浅色毛玻璃、系统蓝滑块。
- **蓝牙连接动画**：设备连上时弹出小浮窗，可按设备选择图标脉冲、像素小猫、小狗，也能上传自己的动图（`.gif` / `.webp` / `.mov` / `.mp4`，或一组 `.png` 按文件名排序播放）；每台设备还能设一个 emoji / 短文字图标，默认的图标脉冲动效就用它。连接过的设备会自动记住，可提前配置好再连接。
- **零第三方依赖**：只使用系统自带的 AppKit / SwiftUI / Core Audio。

## 🚀 快速开始

### 环境要求

- macOS 14.2 及以上（使用 Core Audio Process Tap API）
- Xcode 命令行工具（提供 `clang`、`swiftc`、`codesign`）

### 构建

```bash
git clone https://github.com/txbxxx/decibel.git
cd decibel/VolumeMixerSwift
./build.sh
# 产物：VolumeMixerSwift/build/VolumeMixer.app
```

### 安装

```bash
cp -R VolumeMixerSwift/build/VolumeMixer.app /Applications/分贝.app
open /Applications/分贝.app
```

启动后点击菜单栏的喇叭图标即可打开面板。

### 权限

| 权限 | 作用 | 在哪开启 |
| --- | --- | --- |
| 系统音频录制 | 捕获并重放各应用音频（必需） | 首次启动会弹窗；系统设置 → 隐私与安全性 → 屏幕与系统音频录制 |
| 辅助功能 | 发送系统媒体键（仅播放控制需要） | 面板出现橙色提示时点击跳转；系统设置 → 隐私与安全性 → 辅助功能 |

## 🎛 使用说明

| 操作 | 说明 |
| --- | --- |
| 拖动滑块 | 调该应用的音量 |
| 喇叭按钮 | 静音 / 取消静音 |
| 点击图标或名字 | 切换到该应用 |
| 隔空播放音频图标 | 为这个应用单独选择输出设备 |
| 顶部设备卡片 | 切换系统默认输出设备 |
| 搜索框 | 按名称过滤应用 |
| 排序按钮 | 常用优先 / 名称 A→Z / Z→A / 最近播放 |
| 播放条按钮 | 上一首 / 播放暂停 / 下一首 |
| 齿轮按钮 | 打开连接动画设置：按设备选样式、上传自定义动效 |
| 电源按钮 | 退出分贝 |

各应用的音量、静音和输出设备保存在 `~/Library/Application Support/VolumeMixer/state.tsv`；连接动画配置在同目录的 `animations.json`，上传的动图拆成 PNG 序列后存在 `assets/` 里。

## 🧪 测试

```bash
./tests/run.sh
```

引擎层单元测试（只验证逻辑，不创建 tap、不触碰真实音频输出）：状态文件解析与保存、按 bundle 分组修改音量 / 静音 / 输出设备、失败黑名单、输入峰值计算、快照 JSON 转义与代表性行选择、可听状态判断、输出设备接口参数校验。

## 🔍 实现原理

- 通过 Core Audio 的进程对象列表发现应用，授权后为正在输出音频的应用创建 `CATapDescription`（`CATapMutedWhenTapped`），再为每个应用创建私有聚合设备，把 tap 输出经 IOProc 写回同一个输出设备。
- 音量变化只更新 IOProc 中的目标增益（逐样本一阶平滑，约 7 ms），因此拖动滑块不会重建管线。
- 同一 App 的主进程与 Helper 以 bundle ID 归并：共享一行 UI、共享音量与输出设备设置，实际 tap 指向正在出声的那个进程。
- 使用系统私有 TCC SPI（`kTCCServiceAudioCapture`）申请音频录制权限。

## ⚠️ 已知限制

- 使用私有 TCC SPI 申请音频捕获权限，仅适合本地自用，**不适用于 Mac App Store**。
- 正在使用麦克风的应用（如语音通话）不参与混音，保持系统原生直出，避免通话音频叠加。
- 蓝牙耳机进入通话模式时整机输出会被系统切到 16 kHz 单声道，此时媒体声音发闷，属于系统与蓝牙的限制。
- 媒体键是系统级事件，作用于系统当前“正在播放”的应用。
- 聚合设备统一开启漂移补偿，未针对蓝牙设备单独区分。

## 🤝 参与贡献

欢迎提交 Issue 和 Pull Request。改动后请先运行 `./tests/run.sh` 并确认通过。

## 📄 许可

本项目基于 [MIT License](LICENSE) 开源。

连接动画中的像素猫狗角色来自 OpenGameArt 的 [Cat & Dog - Free Sprites](https://opengameart.org/content/cat-dog-free-sprites)（作者 pzUH，授权 [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/)），详见 VolumeMixerSwift/Resources/pet/NOTICE.md。

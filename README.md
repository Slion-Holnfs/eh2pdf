<div align="center">
  <img src="app/assets/icons/app.svg" width="80" height="80" alt="EH To PDF" />
  <h1>EH To PDF</h1>
  <p>跨平台多图源下载与 PDF / CBZ 合成工具（Android / Linux / Windows）</p>
  <p>
    <a href="https://github.com/Slion-Holnfs/eh2pdf/releases"><img src="https://img.shields.io/github/v/release/Slion-Holnfs/eh2pdf?display_name=tag" alt="GitHub Release" /></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MITNC--1.0-red.svg" alt="License: MITNC-1.0" /></a>
    <img src="https://img.shields.io/badge/platform-Android%20%7C%20Linux%20%7C%20Windows-blue" alt="Platforms" />
  </p>
</div>

> [!IMPORTANT]
> **项目声明：本项目是一个纯 AI 编写的个人玩具项目**，主要用于个人自用与折腾实验。代码、架构与文档均由 AI 协作生成，**不承诺长期维护、响应时效或逐站兼容性**，使用前请自行评估风险。
>
> **合规与安全提示**：请仅用于你有权访问和保存的内容，遵守各图源站点规则并合理控制并发；账号凭据、Cookie 与 AAH 密钥均属敏感信息，切勿提交到仓库或粘贴到公开 Issue / 日志中；自定义 Venera 图源仓库请仅选择可信来源。

## 功能特性

- **多图源与离线本地合成**：支持 [Venera](https://github.com/Slion-Holnfs/venera-configs) 配置源（默认 jsDelivr CDN，可自定义或清空仓库）以及独立本地图片文件夹入口（可选读取 `ComicInfo.xml`，无需联网或登录即可离线封装）。
- **E-Hentai / ExHentai 完整支持**：在官方图源目录中选择 `ehentai` 后，支持 `gid/token` 与链接批量导入、直下（原图 / 1280px 重采样）、归档下载（AAH 密钥池 / 官方归档，1–16 路 Range 并发与断点续传）、下载前预览及 EhTagTranslation 中文标签。
- **灵活的 PDF / CBZ 导出**：支持按主流图片尺寸等比例规范化、可选图片压缩、自动生成含标题/作者/标签/彩色 Emoji 的信息扉页、合成前页面校序与可选 PDF 密码加密，并可同步导出 CBZ。
- **多账号隔离与本地加密**：各图源共用统一账号管理页，账号、收藏、搜索历史与图源设置按源严格隔离；配置、Cookie、会话与密钥默认采用 **AES-256-GCM** 加密存储。
- **持久化后台队列与网络增强**：支持批量入队、暂停/续传、重启恢复、桌面托盘与 Android 前台服务；内置全局代理、账号独立代理、加密 DNS（DoH）/ ECH 图源直连、EhViewer 画廊直连与自动切换连接。
- **Material 3 跨端界面**：适配手机竖屏与桌面宽屏双栏布局，支持浅色/深色/跟随系统、系统动态取色与自定义主题色。

## 下载与安装

请前往 [GitHub Releases](https://github.com/Slion-Holnfs/eh2pdf/releases) 下载对应平台的构建产物：

| 平台 | 产物说明 | 运行要求与备注 |
|---|---|---|
| **Android** | 分架构 APK（`arm64-v8a` / `armeabi-v7a` / `x86_64`）与 `SHA256SUMS` | 现代真机优先选 `arm64-v8a`，旧 32 位设备选 `armeabi-v7a`，模拟器/x86 平板选 `x86_64` |
| **Linux** | `EH-To-PDF-<版本>-Linux-x86_64.AppImage` | `chmod +x` 赋予执行权限后运行；内置网页登录依赖系统 WebKitGTK 环境 |
| **Windows** | Windows 桌面发布包（或本地构建） | 内置网页登录需安装 Windows WebView2 Runtime（Windows 10/11 通常已预装） |

> [!TIP]
> 本项目**未逐站验证所有 Venera 图源**，具体可用性取决于当前网络环境、目标站点策略以及对应图源脚本版本。官方归档仅在官方 `ehentai` 图源中提供，可能消耗 GP。

## 数据目录与安全

### 默认数据路径

| 平台 | 配置与运行数据 | 缓存与输出 |
|---|---|---|
| **Linux / Windows** | `~/.config/eh2pdf/`、`~/.local/share/eh2pdf/`（遵循 `XDG_CONFIG_HOME` / `XDG_DATA_HOME`） | 默认缓存位于 `~/.local/share/eh2pdf/cache/`，可在应用设置中调整 |
| **Android** | 应用私有支持目录 | 默认位于应用外部目录，可在「设置 → 目录与缓存」中修改 |

### 凭据加密说明

- **加密范围**：`config.json`、图源 Cookie/会话、脚本凭据、代理认证信息、AAH 密钥与恢复链接均以 AES-256-GCM 加密保存，请通过应用界面修改，**切勿手工编辑明文配置**。
- **密钥保管**：Android 使用 Keystore，Windows 使用当前用户 DPAPI，Linux 优先使用 Secret Service（无可用密钥环时在首次启动设置至少 10 位主密码，通过 Argon2id 派生）。
- **丢失不可恢复**：如系统密钥环不可用或遗忘主密码，应用不会覆盖现有数据，但已加密凭据无法找回；迁移配置时须保留原系统密钥环境或主密码。已生成的普通图片、PDF 和 CBZ 文件本身不受此加密影响。

## 从源码构建

本项目采用 **Flutter + Dart 核心库 + Rust 原生引擎** 架构（`app/` 为客户端，`packages/eh2pdf_core/` 为核心与原生模块）。

### 环境要求

- **通用**：Flutter SDK、Dart SDK、稳定版 Rust / Cargo、C/C++ 工具链、CMake 3.22+、Ninja（首次构建需联网拉取依赖及 `ech_http` 预编译校验组件）。
- **Linux**：安装 WebKitGTK 4.1 与 libsoup 3.0 开发包（Debian/Ubuntu：`sudo apt install libwebkit2gtk-4.1-dev libsoup-3.0-dev`）。
- **Windows**：需 MSVC 工具链与 Windows WebView2 Runtime。
- **Android**：JDK 17、Android SDK、对应版本 NDK，并安装 Rust 目标：
  ```bash
  rustup target add aarch64-linux-android armv7-linux-androideabi x86_64-linux-android
  ```

### 运行与打包

```bash
# 安装依赖并运行
dart pub get
cd app
flutter run -d linux   # 或 windows / 已连接的 Android 设备
```

```bash
# 打包 Linux AppImage（仓库根目录执行）
./scripts/build_appimage.sh

# 构建并校验 Android 分架构发布包（需 Python 3 与发布签名配置）
python3 scripts/release_android.py

# 手动构建单平台 Release（在 app/ 目录执行）
flutter build linux --release
flutter build windows --release
flutter build apk --release --split-per-abi
```

- **Android 签名**：可通过环境变量 `EH2PDF_ANDROID_KEYSTORE`、`EH2PDF_ANDROID_KEY_ALIAS`、`EH2PDF_ANDROID_STORE_PASSWORD`、`EH2PDF_ANDROID_KEY_PASSWORD` 注入，或复制 `app/android/key.properties.example` 为 `app/android/key.properties` 配置仓库外部的 keystore。切勿提交签名文件或口令。
- **符号链接限制**：若在共享目录遇到 `.plugin_symlinks` 报错，请将代码同步至 ext4 / NTFS 等原生文件系统后构建。

### 测试与代码检查

```bash
dart format --output=none --set-exit-if-changed packages
dart analyze packages/eh2pdf_core
dart test packages/eh2pdf_core

cd app
flutter analyze
flutter test
```

## 问题反馈

提交 Bug 或建议前，请先阅读 [GitHub Issues 提交规范](.github/ISSUE_GUIDELINES.md)，并优先通过 [Issue 模板](https://github.com/Slion-Holnfs/eh2pdf/issues/new/choose) 填写版本号、系统环境、复现步骤与**脱敏后的运行日志**。

## 致谢与许可

本项目借鉴或使用了以下开源项目与服务：

- [Venera](https://github.com/venera-app/venera-configs) — 图源脚本生态与默认配置目录
- [JHenTai](https://github.com/jiangtian616/JHenTai) — E-Hentai 工作流参考
- [Seal](https://github.com/JunkFood02/Seal) — 视觉与下载配置交互参考
- [CFluxDo](https://github.com/1molchuan/CFluxDo) & [ech_http](https://github.com/ech-research/ech_http) — 加密 DNS 与 ECH 直连能力
- [EhTagTranslation](https://github.com/EhTagTranslation/Database) — 中文标签翻译数据
- [Archive at Home](https://archive-at-home.org/) — 第三方归档服务

完整第三方组件清单与许可证可在应用内「设置 → 关于 → 开源软件 / 软件许可」中查看。

本项目基于 [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE) 协议发布（源码可用，非 OSI 开源许可证，`LicenseRef-MITNC-1.0`）。

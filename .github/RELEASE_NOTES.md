# EH To PDF v1.13.4 (`1.13.4+54`)

> [!IMPORTANT]
> 本项目是一个**纯 AI 编写的个人玩具项目**，仅供个人自用与折腾实验，不保证长期维护、问题响应速度或逐站兼容性。使用前请自行评估风险，并仅用于你有权访问和保存的内容。

## ✨ 本版本亮点

EH To PDF 是一款跨平台（Android / Linux / Windows）多图源下载与 PDF / CBZ 合成工具，支持 [Venera](https://github.com/venera-app/venera-configs) 配置源（含官方 `ehentai` 图源的直下、AAH / 官方归档与中文标签）以及独立本地图片文件夹离线合成，底层采用 **Flutter + Dart + Rust** 架构，并以 **AES-256-GCM** 加密存储本地凭据与配置。

### v1.13.4 更新内容

- **队列清理与导出保护**：限制批量清理仅作用于已确认的任务集合，保护共享导出文件不被误删，并统一单任务与批量删除行为。
- **直下调度与重试收敛**：直下模式严格遵循设定的请求间隔，并对重采样重试次数加以约束。
- **Venera 图源图片恢复修复**：修复图片请求恢复阶段的状态与上下文丢失问题。
- **发布构建流程优化**：隔离 Android 发布签名工作目录并改进临时构建目录回收机制。

## 📦 下载与选择指南

请根据设备系统与架构选择对应安装包：

| 平台 | 文件名 | 适用设备 / 说明 |
|---|---|---|
| **Android (ARM64)** | `EH-To-PDF-1.13.4-54-Android-arm64-v8a-release.apk` | **绝大多数现代 Android 手机（推荐）** |
| **Android (ARMv7)** | `EH-To-PDF-1.13.4-54-Android-armeabi-v7a-release.apk` | 老旧 32 位 ARM Android 设备 |
| **Android (x86_64)** | `EH-To-PDF-1.13.4-54-Android-x86_64-release.apk` | x86_64 Android 模拟器或平板 |
| **Android 校验文件** | `SHA256SUMS` | Android 分架构 APK 的 SHA-256 校验清单 |
| **Linux (x86_64)** | `EH-To-PDF-1.13.4-Linux-x86_64.AppImage` | 赋予可执行权限后运行：`chmod +x EH-To-PDF-1.13.4-Linux-x86_64.AppImage` |
| **Windows (x64)** | Windows 发布压缩包（若本版本随附） | 解压后运行 `eh2pdf_app.exe`；内置网页登录需 Windows WebView2 Runtime（Win10/11 通常已预装） |

### 完整性校验（可选）

```bash
# Linux / macOS 校验 Android APK
sha256sum -c --ignore-missing SHA256SUMS
```

```powershell
# Windows PowerShell 计算文件 SHA-256
Get-FileHash .\EH-To-PDF-1.13.4-54-Android-arm64-v8a-release.apk -Algorithm SHA256
```

## ⚠️ 使用与升级提示

- **首次联网组件**：首次使用在线图源时，应用会按需拉取经校验的 Venera SDK 及图源脚本；系统缺少彩色 Emoji 字体时也会按代理配置自动下载缓存。本地图片文件夹离线合成无需联网。
- **凭据与密钥保管**：`config.json` 与图源凭据默认加密存储（Android Keystore / Windows DPAPI / Linux Secret Service 或 Argon2id 主密码）。**请勿手工编辑 `config.json`**；丢失主密码或原系统密钥环将无法恢复已加密凭据（已导出的 PDF / CBZ 文件不受影响）。
- **图源兼容性说明**：默认对接 Venera 官方 CDN 仓库，未逐站验证全部社区图源。官方归档仅在官方 `ehentai` 图源中提供，可能消耗 GP。
- **问题反馈**：遇到问题请先阅读 [GitHub Issues 提交规范](https://github.com/Slion-Holnfs/eh2pdf/blob/main/.github/ISSUE_GUIDELINES.md)，附上版本号、复现步骤与**脱敏后的运行日志**（严禁泄露 Cookie、账号密码或 AAH 密钥）。

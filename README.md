# EH To PDF

EH To PDF 是一套把 E-Hentai / ExHentai 图廊下载并封装为 PDF 的跨平台工具。仓库包含 Flutter 客户端、纯 Dart 核心库和命令行客户端；当前应用版本为 `1.7.7+15`。

支持 Android、Linux 和 Windows。Linux 可构建 AppImage；Windows 工程已纳入仓库，但需在 Windows 主机上构建。

> 仅用于你有权访问和保存的内容。请遵守站点规则，谨慎设置并发；官方归档可能消耗 GP。账号 Cookie 和 AAH 密钥属于敏感信息，不要提交到仓库或粘贴到公开日志。

## 功能概览

- 输入单个或多行画廊 URL，创建可暂停、继续、重试、取消和删除的持久化任务。
- 支持 E-Hentai / ExHentai 画廊链接及 `/s/` 图片页链接。
- 支持直下、自动和归档三种模式，以及原图或 1280px 重采样图片。
- 支持 Archive at Home（AAH）密钥池和官方归档；单个归档可配置 1–16 路 Range 并发，分段可跨暂停和重启续传，完成后校验 ZIP 完整性。
- PDF 默认按画廊中出现次数最多的图片尺寸等比例规范化，保持横竖方向和宽高比；也可关闭规范化、保留每张图的原始尺寸。
- 非 JPEG、灰度图和兼容性风险图片转换为标准 RGB JPEG，避免阅读器显示红色错误页；可同时导出 CBZ。
- 可生成与画廊主流尺寸一致的元信息封面，并使用 EhTagTranslation 汉化标签。
- 封面保留 emoji，以彩色图标嵌入 PDF，支持常见肤色、旗帜及 ZWJ 组合；优先使用 Android/Linux 系统 NotoColorEmoji，没有时按全局代理设置下载并缓存到数据目录的 `fonts/`。首次下载需要网络，之后可离线使用。
- 支持多账号、Cookie 导入、账号校验、收藏夹/搜索导入、日语原题和搜索历史。
- Material 3 自适应界面，支持日间/夜间/跟随系统、动态取色和自定义主题色。
- 下载时显示实时速度，PDF 阶段显示已处理图片数和百分比；另提供分级日志、缓存清理、系统通知、桌面托盘和 Android 前台任务。

## 首页输入与合成

EH To PDF 首页支持三种输入方式：

- **原站点链接**：直接输入或粘贴原站点地址。
- **Venera 图源库**：默认使用官方图源库，也可自定义 GitHub 仓库首页或 `index.json` 地址，支持解析索引目录中的相对 `fileName` 与 `url`。请选择可信来源：应用会按需下载图源 JS，并在首次运行时从 GitHub 下载经校验的 Venera Prime SDK。只有提供表单或 Cookie 登录的源支持手动登录，暂不具备依赖网页交互的能力；各站点可用性取决于网络和图源版本。
- **本地文件夹**：仅读取当前层图片并按文件名自然排序，不会改写原图；Android 端通过系统选择器导入。

本地任务会等待校序，在线任务可在首页切换是否开启“合成前校序”。在队列中打开待校序任务，预览并调整顺序，确认后即可合成 PDF，也可选择输出 CBZ。

## 界面使用

**印本工作台**面向 360dp 手机竖屏、横屏短窗口及 1100dp+ 桌面宽屏提供自适应布局：桌面与横屏短窗口采用左栏输入配置、右栏惰性任务队列的双栏结构，窄屏采用单栏滚动视图。输入区支持多行 URL 录入、单主按钮提交及 `Ctrl/Cmd + Enter` 快捷键。

**下载策略与输出开关**按当前模式精确展开：
- **直下**：可选择 `重采样 1280px` 或 `原图`。
- **自动**：固定按 `直下重采样 → AAH 原图 → 官方原图` 顺序回退，与归档模式区分。
- **归档**：可选来源 `自动`、`AAH` 或 `官方`，所有来源均可配置归档尺寸（`原图归档` / `重采样归档`）；`自动` 来源下 AAH 与官方归档均遵循所选尺寸。AAH 选重采样需服务端返回含尺寸段的归档地址，不支持时单独 `AAH` 模式报错，`自动` 模式自动回退。
- **输出与确认**：PDF 始终必选输出，另提供相互独立的 `导出 CBZ`、`保留封面` 与 `下载前确认`（逐画廊预览确认）开关。站点收藏夹与搜索导入直接复用首页当前配置入队。

**惰性队列与结果处理**采用按需构建的 `SliverList.builder` 承载数百个活动或历史任务，支持状态筛选、多选批量暂停/继续/取消/删除及单任务控制。下载阶段展示页数/字节与实时速率，PDF 合成阶段实时展示已处理图片数与百分比进度。导出完成后，桌面端可直接打开 PDF 或 CBZ，Android 端支持调用系统分享；取消、清空与删除任务均保留破坏性操作确认语义，删除时可勾选是否同步删除本地缓存与输出文件。

## 下载模式

下载模式的语义是稳定接口，修改时必须同步更新测试和 [DESIGN.md](DESIGN.md)：

| 首页模式 | 实际顺序 | 说明 |
|---|---|---|
| 直下 | 直下 | `resample` 下载 1280px 重采样；`original` 优先原图，站点限制时可降级 |
| 自动 | 直下重采样 → AAH 原图 → 官方原图归档 | 先使用成本较低的通道；官方归档为最后手段，可能消耗 GP |
| 归档 / 来源自动 | 所选 AAH 归档 → 所选官方归档 → 直下 | AAH 与官方归档均遵循首页原图/重采样选项；AAH 选重采样需服务端返回含尺寸段的归档地址，不支持时自动回退 |
| 归档 / 来源 AAH | AAH | 遵循首页原图/重采样选项，不回退，便于得到准确的密钥错误；重采样需服务端返回含尺寸段的归档地址，不支持时报错 |
| 归档 / 来源官方 | 官方归档 | 不回退，可能消耗 GP |

暂停或取消属于控制信号，不应触发回退。恢复 AAH 任务时优先复用已保存的下载链接、连续 `.part` 和并发分段文件；链接失效后仅重新请求一次 AAH，再由所属模式决定是否继续回退。服务器不支持 Range 或归档太小时自动使用单连接续传。

服务器忽略 Range 时立即取消响应和其他分段请求，再降级单连接；切回单线程会复用分段中连续的已下载前缀。首页下载选项自动保存，重启后恢复。开启“转换完成后清除缓存”后，每项成功转换即清理对应图廊缓存，失败和未完成任务仍可续传；输出文件位于缓存目录内时跳过清理。

恢复时以实际缓存接续；单连接续传若仍被服务器或代理拒绝，会保留断点并暂停提示原因，不再静默归零重下。PDF/CBZ 封装阶段支持取消与删除：终止当前任务及其子线程，清理未完成的临时产物，保留已有成品和其他任务。

归档请求保留 `Range` 请求头大小写，以兼容对小写头处理异常的节点；HEAD 信息不完整时使用 1 字节 GET 探测，避免误判为不支持多线程续传。

## 快速开始

### Flutter 客户端

需要 Flutter、Dart，以及目标平台对应的构建工具。Android 构建还需要 JDK 17、Android SDK 和项目指定的 NDK。

```bash
dart pub get
cd app
flutter run -d linux        # 或 windows / 已连接的 Android 设备
```

常用构建命令：

```bash
cd app
flutter build linux --release --no-tree-shake-icons
flutter build apk --release --no-tree-shake-icons

# 在仓库根目录运行；自动构建 Linux release 并封装 AppImage
./scripts/build_appimage.sh
```

AppImage 输出到 `app/build/linux/EH-To-PDF-<版本>-Linux-x86_64.AppImage`。APK 输出到 Flutter 默认的 `app/build/app/outputs/flutter-apk/`。

Android release 签名前，复制 `app/android/key.properties.example` 为 `app/android/key.properties` 并填写仓库外部的 keystore 信息。不要提交签名文件或口令；丢失发布 keystore 后无法用同一签名升级已安装应用。

某些共享文件系统不支持 Flutter 插件使用的符号链接。遇到 `.plugin_symlinks` 错误时，将仓库同步到 ext4、NTFS 等原生文件系统后再构建。

### 命令行客户端

```bash
dart pub get
dart run packages/eh2pdf_cli/bin/eh2pdf.dart --help

dart run packages/eh2pdf_cli/bin/eh2pdf.dart accounts
dart run packages/eh2pdf_cli/bin/eh2pdf.dart accounts test
dart run packages/eh2pdf_cli/bin/eh2pdf.dart keys add --label AAH --key sk-...
dart run packages/eh2pdf_cli/bin/eh2pdf.dart keys refresh
dart run packages/eh2pdf_cli/bin/eh2pdf.dart tags update

dart run packages/eh2pdf_cli/bin/eh2pdf.dart convert \
  'https://e-hentai.org/g/<gid>/<token>/' \
  --mode direct --size resample --cbz
```

查看某个命令的完整参数，例如：

```bash
dart run packages/eh2pdf_cli/bin/eh2pdf.dart convert --help
```

## 配置与数据

桌面端和 CLI 共用以下默认位置；遵循 `XDG_CONFIG_HOME` / `XDG_DATA_HOME`：

| 内容 | 默认位置 |
|---|---|
| 账号、密钥、全局设置 | `~/.config/eh2pdf/config.json` |
| 任务、日志、搜索历史、标签库 | `~/.local/share/eh2pdf/` |
| 下载缓存 | `~/.local/share/eh2pdf/cache/<gid>/` |
| CLI 默认输出 | 当前工作目录 |

Android 的配置和运行数据位于应用私有支持目录；默认缓存和输出位于系统为该应用分配的外部目录，并可在设置中更改。

最小配置示例：

```json
{
  "accounts": [
    {
      "id": "1",
      "name": "主账号",
      "ipb_member_id": "...",
      "ipb_pass_hash": "...",
      "igneous": "...",
      "enabled": true
    }
  ],
  "aah_keys": [],
  "settings": {}
}
```

配置保存采用临时文件替换；POSIX 平台尽力将文件权限设为 `0600`。日志只记录阶段和终态，不应写入 Cookie、密钥或完整授权请求头。

## 项目结构

```text
eh2pdf/
├── app/                         Flutter 客户端与平台集成
├── packages/eh2pdf_core/       不依赖 Flutter 的解析、下载、任务、PDF/CBZ 核心
├── packages/eh2pdf_cli/        复用 core 的命令行入口
├── scripts/build_appimage.sh   Linux AppImage 构建脚本
├── DESIGN.md                   架构、UI 规范、状态机和功能设计
├── PLAN.md                     当前基线、后续计划和发布门禁
└── AUDIT_JHENTAI.md            历史参考实现审计，不代表当前源码状态
```

运行时主链路：

```text
Flutter UI → CoordinatorHost → Coordinator isolate
                              ├─ async 网络下载
                              ├─ 归档解包 isolate
                              └─ PDF/CBZ 封装 isolate 池 → 输出文件
```

核心库是业务规则的唯一实现；App 和 CLI 不应各自复制下载、回退或 PDF 逻辑。详细模块职责、事件协议和修改入口见 [DESIGN.md](DESIGN.md)。

## 开发与验证

```bash
dart format --output=none --set-exit-if-changed packages
dart analyze packages/eh2pdf_core
dart analyze packages/eh2pdf_cli
dart test packages/eh2pdf_core
dart test packages/eh2pdf_cli

cd app
flutter analyze
flutter test
```

按改动风险选择额外验证：

- 下载或回退：重点运行 `manager_auto_test.dart`、`direct_resume_test.dart`、`official_archive_test.dart` 和 `aah_test.dart`。
- PDF、归档续传或页序：重点运行 `parallel_archive_test.dart`、`unpack_test.dart`、`pdf_test.dart`、`pdf_normalization_test.dart`、`pdf_cover_test.dart` 和 `pdf_pack_test.dart`。
- 设置或主题：运行 App 全量测试，并人工验证“未保存的主题只影响主题页预览”。
- 平台集成：至少在目标平台完成 release 构建；Android 还应验证前台服务、截屏和后台恢复。

提交前执行 `git diff --check`，不要提交构建产物、账号数据、密钥、日志、缓存或签名材料。

## 给 LLM / 新贡献者的阅读顺序

1. 先读 [DESIGN.md](DESIGN.md) 的“不变量”和“按需求定位文件”。
2. 再读 [PLAN.md](PLAN.md)，确认功能是已完成、正在做还是仅候选。
3. 从 `packages/eh2pdf_core/lib/tasks/coordinator.dart` 理解任务状态机。
4. 从 `packages/eh2pdf_core/lib/download/manager.dart` 理解下载模式和回退。
5. 从 `app/lib/state.dart`、`app/lib/workers/coordinator_host.dart` 理解 UI 与 worker 的边界。
6. 修改前查找同目录测试；源码和测试优先于历史文档。

文档可信度顺序为：可执行源码与测试 → [DESIGN.md](DESIGN.md) → 本 README → [PLAN.md](PLAN.md) → [AUDIT_JHENTAI.md](AUDIT_JHENTAI.md)。若文档与行为不一致，应在同一次变更中修正文档和测试。

## 参考与许可

项目借鉴了 [JHenTai](https://github.com/jiangtian616/JHenTai) 的 E-Hentai 工作流，以及 [Seal](https://github.com/JunkFood02/Seal) 的部分视觉和下载配置交互；归档服务来自 [Archive at Home](https://archive-at-home.org/)，标签翻译数据来自 [EhTagTranslation](https://github.com/EhTagTranslation/Database)。完整第三方组件许可可在应用“设置 → 关于 → 开源软件 / 软件许可”中查看。

本项目授权许可请参阅仓库根目录下的 LICENSE 文件，相关第三方依赖与资源的授权说明请参阅项目内对应的第三方许可声明。

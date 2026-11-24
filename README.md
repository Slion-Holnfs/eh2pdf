# EH To PDF

EH To PDF 是一个跨平台的**多图源下载与 PDF 合成工具**，支持从原生 E-Hentai / ExHentai、可自定义仓库的 Venera JS 图源或本地图片文件夹封装 PDF 与 CBZ；E-Hentai / ExHentai 为可选内置源，本地文件夹无需联网或登录即可离线合成。仓库包含 Flutter 客户端、纯 Dart 核心库与命令行客户端（多图源支持以图形客户端为准，CLI 并非支持所有图源）；当前应用版本为 `1.9.0+17`。

支持 Android、Linux 和 Windows。Linux 可构建 AppImage；Windows 工程已纳入仓库，但需在 Windows 主机上构建。

> 仅用于你有权访问和保存的内容。请遵守各图源站点规则并谨慎设置并发；官方归档仅在使用 E-Hentai / ExHentai 时提供，可能消耗 GP。各图源的登录凭据、Cookie、手工提交的会话字段及 AAH 密钥均属于敏感信息，不要提交到仓库或粘贴到公开日志；第三方 Venera 图源库请仅选择可信来源。

## 功能概览

- **多图源同级与主页快捷切换**：内置可选原生 E-Hentai / ExHentai 与自定义 Venera JS 图源同级展示，并独立提供本地文件夹离线入口。主页展示最近使用的三项图源，按需快速切换，不强制依赖 E-Hentai / ExHentai。
- **统一页面与按源展示**：原生 EH 与 Venera JS 图源按当前源能力展示 **ID** 与 **链接** 录入；**账号**、**搜索/收藏**、**图源设置** 与 **应用设置** 使用统一页面，按源支持 **分页**、**收藏文件夹** 与 **章节** 浏览及入队，且配置 `search.enableTagsSuggestions` 的 Venera 图源支持本地 EhTagTranslation 搜索联想。
- **登录隔离与多账号管理**：不同图源的登录态、凭据与源级设置互相隔离。各图源支持维护多个账号，可改名、启用或停用、清除并切换当前账号，新入队任务固定绑定入队时选定的账号。
- **登录方式与可用性边界**：支持图源声明的表单、Cookie 与网页登录。应用内默认网页登录由 Android 系统 WebView、Linux WebKitGTK 4.1（或 4.0）与 Windows WebView2 运行时支撑（桌面使用应用拥有的网页窗口），仅提交给当前选定图源账号，按图源实现支持 `checkStatus`、`onLoginSuccess`、Cookie 与同源 `localStorage`（并非所有图源均具备这些能力）；也可明确选用外部系统浏览器（平台不可用时亦可手动选择外部），登录后需回到应用按页面导入会话或填写源提供字段，不保证自动读取任何外部浏览器或本地存储，也**未逐站登录验证所有站点账号**。
- **本地文件夹独立合成**：无需任何在线站点或登录凭据，直接读取当前层图片按文件名自然排序且不改写原图，校序后独立合成 PDF，并可同时导出 CBZ。
- **原生 E-Hentai / ExHentai 通道与 AAH 重采样**：支持 `gid/token` 画廊标识、`/g/<gid>/<token>/` 画廊链接及 `/s/` 图片页链接，支持日语原题与搜索历史。App 界面提供直下与归档两种模式，直下可选 1280px 重采样或原图，归档可选重采样或原图。归档还可在主页直接选定 Archive at Home（AAH）密钥池或官方归档并调节 1–16 路 Range 并发，支持跨暂停或重启断点续传与 ZIP 完整性校验。自动回退模式不再出现在 App 界面，仍由 CLI 与已入队旧任务保留。
- **预览校序与确认机制**：**下载前站点确认仅原生 E-Hentai / ExHentai 提供**；其余图源与本地任务通用**合成前校序**（本地默认待校序，在线可按需开关），在队列中预览调序后再封装 PDF/CBZ。
- **持久化后台队列**：支持单条或多行录入创建可暂停、继续、重试、取消、删除和重启续传的持久化任务；惰性列表承载数百条任务，实时显示下载速度以及 PDF 阶段已处理图片数和百分比，配合系统通知、桌面托盘与 Android 前台任务在后台持续运行。
- **PDF 排版、封面与高级选项**：默认按图集/画廊中出现次数最多的图片尺寸等比例规范化，保持横竖方向和宽高比，也可关闭规范化保留原始尺寸；非 JPEG、灰度图和兼容性风险图片自动转为标准 RGB JPEG，避免阅读器出现红色错误页；可同时导出 CBZ，并生成与主流尺寸一致的元信息封面（原生 EH 支持 EhTagTranslation 标签汉化）。
- **彩色 emoji、主题与运维工具**：封面保留 emoji 并以彩色图标嵌入 PDF，支持常见肤色、旗帜及 ZWJ 组合（优先使用 Android/Linux 系统 NotoColorEmoji，缺失时按全局代理下载并缓存至数据目录 `fonts/`，首次下载需网络，之后可离线使用）；Material 3 自适应界面支持日间/夜间/跟随系统、动态取色和自定义主题色；另提供全局代理、转换后自动清缓存、分级日志与缓存清理。

## 多图源与输入方式

主页展示最近使用的三项图源，内置原生图源与自定义 Venera JS 图源同级展示。切换来源后，主页仅展示当前源支持的录入与配置项，账号、搜索/收藏、图源设置与应用设置均使用统一页面。多图源界面能力以 App 为准，CLI 主要面向原生 E-Hentai / ExHentai 流程：

| 来源类型 | 定位 | 可用入口与能力 |
|---|---|---|
| **原生 E-Hentai / ExHentai** | 内置可选在线图源（与自定义源同级） | 按 `gid/token` 或画廊与 `/s/` 链接录入，统一页面提供账号管理与搜索/收藏（分页、历史、日语原题与收藏文件夹）。App 支持直下与归档（AAH 或官方，各自选尺寸，含 AAH 重采样）及下载前站点确认，自动模式仅保留给 CLI 与已入队旧任务 |
| **Venera JS 图源** | 可自定义仓库的在线图源（与内置源同级） | 默认官方图源库，可自定义仓库或 `index.json`。按源能力开放 ID 与链接录入，并在统一页面提供账号、搜索/收藏与图源设置，按源支持分页、收藏文件夹、章节选择与本地标签联想；仅源声明画质选项时在首页显示画质选择 |
| **本地文件夹** | 独立离线合成入口 | 不依赖在线站点或账号，读取当前层图片自然排序且不改写原图，无下载画质选项，校序后合成 PDF 或 CBZ |

### 原生 E-Hentai / ExHentai（可选图源）

- **画廊 ID（`gid/token`）与链接**：E-Hentai / ExHentai 的画廊由数字编号 `gid` 与校验令牌 `token` 共同标识，直接对应画廊链接中的 `https://e-hentai.org/g/<gid>/<token>/` 或 `https://exhentai.org/g/<gid>/<token>/`。
  - 按 **ID** 录入时需填写完整的 `gid/token`（如 `1234567/abcdef1234`；仅填写 `gid` 而缺少 `token` 无法定位画廊）。
  - 按 **链接** 录入时支持单条或多行画廊链接（`/g/<gid>/<token>/`）及 `/s/` 图片页链接。
- **统一页面与多账号**：站内搜索/收藏（含分页、搜索历史、日语原题与收藏文件夹）以及账号管理均使用统一页面。多账号支持 Cookie 导入校验、改名、启用或停用、清除以及切换选用，任务入队时会固定绑定当前选中的账号。
- **模式、尺寸与站点确认**：App 仅提供直下与归档（直接选定 AAH 或官方），直下与归档各自可选 1280px 重采样或原图尺寸，归档下载线程也直接在主页调整。**下载前站点确认**仅原生 EH 提供，自动模式仅由 CLI 与已入队旧任务保留。

### Venera JS 图源（可自定义仓库）

- **图源库与 SDK**：默认使用官方图源库，也可自定义 GitHub 仓库首页或 `index.json` 地址，支持解析索引目录中的相对 `fileName` 与 `url`。应用会按需下载图源 JS，并在首次运行时从 GitHub 下载经校验的 Venera Prime SDK；请选择可信来源。
- **按当前源动态展示与统一页面**：自定义 Venera JS 图源与内置图源同级管理，选中后按该源声明的能力开放 **ID** 与 **链接** 录入，并在统一页面提供 **账号**、**搜索/收藏**（含分页与收藏文件夹）、**图源设置** 及 **章节** 选择。配置 `search.enableTagsSuggestions` 的图源可用本地 EhTagTranslation 联想（支持手动输入），并按图源 `search.onTagSuggestionSelected` 的语法拼接查询；用户可在应用设置中更新标签库。
- 工作台按图源配置显示全部画质选项与真实名称/值，并非固定两档；如 HotManga/拷贝漫画为 800、1200、1500 三档，自定义仓库按脚本声明。主页已提供的画质选择只保留在首页工作区，图源设置不再重复提供该项，保留其它图源选项与各账号各自取值；已入队任务沿用入队时档位。本地图片无下载画质选择，PDF 统一页面尺寸属于导出设置。
- **登录方式与验证边界**：支持图源声明的表单、Cookie 与网页登录。应用内默认网页登录由 Android 系统 WebView、Linux WebKitGTK 4.1（或 4.0）与 Windows WebView2 运行时支撑（桌面使用应用拥有的网页窗口），内置浏览器仅提交给选定图源账号，按图源实现支持 `checkStatus`、`onLoginSuccess`、Cookie 与同源 `localStorage`（并非所有图源都提供或支持上述全部能力）。也可明确选择外部系统浏览器（平台不可用时亦可手动选择外部），外部登录后需回到应用按页面导入会话或填写图源提供的字段，不保证自动读取任何外部浏览器或本地存储。本项目**未逐站登录验证所有站点账号，也不宣称每个外部图源均已验证**，可用性取决于网络、站点策略与图源脚本版本。

### 本地文件夹（独立离线合成）

- 无需启用或登录任何在线图源，仅读取当前层图片按文件名自然排序且不改写原图，校序后合成 PDF 并可同时输出 CBZ。桌面端仍使用系统选择器，Android 端默认在应用内全屏浏览可访问目录并在底部确认（本地导入、输出与缓存三处入口共用），其他文档提供方可经系统选择器导入并暂存其图片。
- **无下载画质选项**：本地文件直接读取原图，**PDF 规范化**是独立的导出设置，与下载画质无关。

### 登录隔离与多账号管理

- 不同图源的**登录状态、会话凭据与源级设置互相隔离**，切换图源不会混用账号，调整单个图源设置也不会影响其他图源。
- **统一账号页面与凭据隔离**：各图源通过统一的**账号管理页面**维护多个账号，可随时改名、启用或停用、清除凭据以及切换选用，并分别保存各自的专属配置与选项取值；内置浏览器登录仅提交给当前选定图源的选定账号。
- **任务固定账号**：任务在入队时固定绑定所选账号，后续在图源页面切换、停用、修改或清除账号都不会改变已入队任务的绑定账号。

## 工作台操作与高级选项

**自适应布局与快捷录入**：主界面面向 360dp 手机竖屏、横屏短窗口及 1100dp+ 桌面宽屏提供自适应布局，桌面与横屏短窗口采用左栏图源输入配置、右栏惰性任务队列的双栏结构，窄屏采用单栏滚动视图。主页快捷切换区展示最近使用的三项图源，内置与自定义图源处于同级，账号、搜索/收藏、图源设置与应用设置均使用统一页面。输入区支持单条或多行 ID 或链接录入、单主按钮提交及 `Ctrl/Cmd + Enter` 快捷键，通过搜索、收藏夹（含分页与文件夹）或章节列表导入的任务会自动复用主页当前的输出配置与选定账号。

**下载策略、画质与校序确认**：配置区按当前图源精确展开，共享导出设置位于当前源操作区下方。
- **原生 E-Hentai / ExHentai**（仅选用原生 EH 时展示，App 与 CLI 差异见下文“下载模式”）：
  - **直下与归档各自选尺寸**：App 主页仅提供 **直下** 与 **归档** 两种模式。直下可选 `重采样 1280px` 或 `原图`，归档直接在主页选定来源 **AAH** 或 **官方**、配置 `原图归档` 或 `重采样归档` 并调节 1–16 路归档下载线程（AAH 重采样需服务端返回含尺寸段地址，不支持时会直接报错）。
  - **自动模式范围**：App 界面不再提供自动模式与归档自动来源，避免未显式确认时回退到官方归档。CLI 与已入队的旧任务仍按历史自动回退规则执行。
  - **下载前站点确认**：仅原生 EH 提供，用于在下载前逐画廊确认站点信息。
- **Venera JS 图源与本地文件**：Venera 图源仅在声明画质选项时在首页提供画质选择（主页已提供的画质不在图源设置中重复展示，图源设置保留其它选项与各账号各自取值），本地文件夹没有下载画质选项。
- **共享导出与合成前校序**：PDF 默认输出，共享提供 `导出 CBZ`、`保留封面` 与通用 `合成前校序` 开关（本地默认等待校序，在线可按需开启，在队列中预览调序后再封装 PDF 或 CBZ）。**PDF 规范化**为独立导出设置，与来源下载画质无关。

**后台队列与结果处理**：采用按需构建的 `SliverList.builder` 惰性队列承载数百个活动或历史任务，支持状态筛选、多选批量暂停/继续/取消/删除及单任务控制。下载阶段展示页数/字节与实时速率，PDF 合成阶段实时展示已处理图片数与百分比进度，并在封装阶段支持取消与删除。配合系统通知、桌面托盘与 Android 前台任务，队列可在后台持续执行。导出完成后，桌面端可直接打开 PDF 或 CBZ，Android 端支持调用系统分享；取消、清空与删除任务均保留破坏性操作确认语义，删除时可勾选是否同步删除本地缓存与输出文件。

**高级选项**：
- **PDF 规范化与兼容转换**：独立于下载画质的导出设置，默认按主流图片尺寸等比例规范化并保留横竖方向与宽高比，也可关闭以保留原图尺寸；自动将非 JPEG、灰度图及兼容性风险图片转为标准 RGB JPEG；支持元信息封面、在应用设置中更新本地 EhTagTranslation 标签库（用于封面汉化及配置 `search.enableTagsSuggestions` 的 Venera 图源搜索联想）与彩色 emoji 字体缓存。
- **归档并发与缓存策略**：原生 EH 的归档来源与单归档 1–16 路 Range 并发已在主页直接调整，设置页不再保留独立归档区。支持配置 AAH 密钥池、断点续传以及“转换完成后清除缓存”，成功项自动清理，失败与未完成任务保留断点，输出文件位于缓存目录内时跳过清理。
- **多本并发与适用范围（含 Android）**：在设置页调整 **同时下载任务** 与 **同时封装任务** 并按常规保存即可在 Android 上同时处理多本，无需额外开关；**同时封装任务** 在 Android 端按设备内存与 CPU 动态限额（常见上限为 2 或 4，低内存设备锁定为 1；桌面端上限为 16），多本独立图集共用有限的转码 worker 池，单本内转码与多本封装均受该池约束；**单任务图片并发** 同时适用于原生直下与普通图源的图片请求，有状态的图源钩子仍按顺序处理。
- **网络、源级隔离与界面设置**：支持全局代理、各图源多账号与隔离设置、自定义 Venera 图源库地址、分级日志、手动缓存清理，以及日间或夜间或跟随系统、动态取色和自定义主题色。

## 下载模式

以下下载与回退模式适用于原生 **E-Hentai / ExHentai** 图源，其核心语义是稳定接口，修改时必须同步更新测试和 [DESIGN.md](DESIGN.md)。App 界面只提供显式的 **直下** 与 **归档（AAH 或官方）**，不再展示自动模式与归档自动来源。CLI 与已入队的旧任务仍完整保留历史自动行为：

| 模式 | 适用范围 | 实际顺序 | 说明 |
|---|---|---|---|
| 直下 | App / CLI | 直下 | `resample` 下载 1280px 重采样，`original` 优先原图并在站点限制时允许降级 |
| 归档 / 来源 AAH | App / CLI | AAH | 遵循原图或重采样选项且不回退，便于得到准确的密钥或地址错误，重采样需服务端返回含尺寸段的归档地址否则报错 |
| 归档 / 来源官方 | App / CLI | 官方归档 | 遵循原图或重采样选项且不回退，可能消耗 GP |
| 自动 | 仅 CLI 与已入队旧任务 | 直下重采样 → AAH 原图 → 官方原图归档 | 历史兼容模式，App 界面已移除。优先使用成本较低的通道，官方归档为最后手段并可能消耗 GP |
| 归档 / 来源自动 | 仅 CLI 与已入队旧任务 | 所选 AAH 归档 → 所选官方归档 → 直下 | 历史兼容来源，App 界面已移除。AAH 与官方归档均遵循所选原图或重采样选项，AAH 不支持重采样地址时自动回退 |

暂停或取消属于控制信号，不应触发回退。恢复 AAH 任务时优先复用已保存的下载链接、连续 `.part` 和并发分段文件；链接失效后仅重新请求一次 AAH，再由所属模式决定是否继续回退。服务器不支持 Range 或归档太小时自动使用单连接续传。

服务器忽略 Range 时立即取消响应和其他分段请求，再降级单连接；切回单线程会复用分段中连续的已下载前缀。首页下载选项自动保存，重启后恢复。开启“转换完成后清除缓存”后，每项成功转换即清理对应图廊缓存，失败和未完成任务仍可续传；输出文件位于缓存目录内时跳过清理。

恢复时以实际缓存接续；单连接续传若仍被服务器或代理拒绝，会保留断点并暂停提示原因，不再静默归零重下。PDF/CBZ 封装阶段支持取消与删除：终止当前任务及其子线程，清理未完成的临时产物，保留已有成品和其他任务。

归档请求保留 `Range` 请求头大小写，以兼容对小写头处理异常的节点；HEAD 信息不完整时使用 1 字节 GET 探测，避免误判为不支持多线程续传。

## 快速开始

### Flutter 客户端

需要 Flutter、Dart，以及目标平台对应的构建工具。Android 构建还需要 JDK 17、Android SDK 和项目指定的 NDK；Linux 构建还需安装 WebKitGTK 4.1 与 libsoup 3.0 开发包（Debian/Ubuntu：`libwebkit2gtk-4.1-dev`、`libsoup-3.0-dev`）；Windows 需安装 Windows WebView2 Runtime（用于应用内默认网页登录）。

```bash
# Debian/Ubuntu（Linux 构建依赖）
sudo apt install libwebkit2gtk-4.1-dev libsoup-3.0-dev
```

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

CLI 面向原生 E-Hentai / ExHentai 流程，不涵盖 Venera JS 多图源界面，并保留 `--mode auto` 等历史自动回退模式与旧配置字段兼容。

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

Android 的配置和运行数据位于应用私有支持目录，默认缓存和输出位于系统为该应用分配的外部目录，可在设置中通过同一应用内全屏目录浏览器更改并在底部确认。输出和缓存须为真实可写的文件系统路径，不保证公共目录均可写。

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

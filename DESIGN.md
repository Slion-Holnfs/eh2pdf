# EH To PDF 设计规范与功能设计

> 适用版本：`1.7.7+15`
>
> 最后核对：2026-09-05
>
> 目标读者：维护者、贡献者和需要快速理解仓库的 LLM。

本文是当前实现的设计契约，描述“系统为什么这样分层、每个功能在哪里、哪些行为不能被无意改变”。源码和测试始终是最终事实；规划与未实现事项只写在 [PLAN.md](PLAN.md)。

## 1. 一分钟理解项目

EH To PDF 接受 E-Hentai / ExHentai 图廊 URL，取得元数据和图片，把图片按原页序封装为 PDF，并可额外生成 CBZ。用户可选择直下、Archive at Home（AAH）或官方归档。Flutter App 负责交互和平台能力，纯 Dart core 负责全部业务规则，CLI 直接复用 core。

```text
用户输入 / 站点导入
        │
        ▼
AppState ──JSON 命令──▶ Coordinator isolate ──▶ 解析元数据
   ▲                         │                     │
   └────JSON 事件────────────┘                     ▼
                                          预览确认（可选）
                                                   │
                                                   ▼
                          直下 / AAH / 官方归档 + 缓存与续传
                                                   │
                                  ┌────────────────┴───────────────┐
                                  ▼                                ▼
                         归档解包 isolate                  直下页面缓存
                                  └────────────────┬───────────────┘
                                                   ▼
                                        PDF/CBZ 封装 isolate 池
                                                   ▼
                                               输出文件
```

最重要的五个入口：

| 问题 | 首先阅读 |
|---|---|
| 任务为什么进入某个状态 | `packages/eh2pdf_core/lib/tasks/coordinator.dart` |
| 下载顺序或回退为什么这样走 | `packages/eh2pdf_core/lib/download/manager.dart` |
| 直下、尺寸与页面缓存 | `packages/eh2pdf_core/lib/download/direct.dart`、`manifest.dart` |
| PDF 为什么慢、页尺寸如何决定 | `packages/eh2pdf_core/lib/pdf/build.dart`、`cover.dart` |
| UI 如何向 worker 发命令 | `app/lib/state.dart`、`app/lib/workers/coordinator_host.dart` |

## 2. 设计目标与非目标

### 2.1 目标

- 正确：页面不缺失、不重复、顺序稳定，图片尺寸选择真正作用于下载结果。
- 可恢复：暂停、取消、瞬态网络错误或进程重启后尽量复用缓存和分片。
- 成本可知：不同归档来源和回退顺序清晰，官方归档不会被隐藏成无提示的首选。
- 移动端可用：网络、解包、转码和 PDF 序列化不阻塞 UI，控制峰值并发和内存。
- 可观察：任务展示阶段、进度、真实失败原因、实际下载来源，并写入分级日志。
- 跨端一致：Android、Linux、Windows 与 CLI 共用业务语义。

### 2.2 非目标

- 不绕过站点登录、配额、GP、访问控制或内容权限。
- 不保证第三方归档服务始终可用。
- 当前没有服务器端 Web UI、云队列或跨设备同步。
- 当前没有 iOS/macOS 发布目标。
- 当前不把多个画廊合并为一个 PDF，也不拆分单个超大画廊。

## 3. 不变量

任何修改都不得在没有明确产品决策和测试更新的情况下破坏以下规则：

1. `eh2pdf_core` 不依赖 Flutter；App 和 CLI 不复制核心下载规则。
2. 同一图廊不能同时存在两个活动任务，因为它们会竞争同一个 `cache/<gid>` 和输出文件。
3. 队列按创建时间 FIFO 调度；账号忙时跳过其任务，不占用下载槽空等。
4. 暂停和取消是中断，不是下载失败：必须立即停止当前链，不触发下一来源。
5. AAH 暂停后保留任务专属链接状态与 `.part`，继续时先 Range 续传；链接失败才重新解析一次。
6. 删除任务默认只删除队列记录；只有用户明确选择时才删除缓存和输出。
7. 归档页序来自文件名中的页码，不来自 ZIP 条目顺序；落盘统一命名为 `001.ext`、`002.ext`……。
8. PDF 正文页严格沿用 `imagePaths` 顺序；开启规范化时以原始尺寸众数为基准且不旋转、不裁切、不改变宽高比，封面使用同一基准。关闭规范化时不统计页面尺寸众数，保留各页原始尺寸；若内嵌栅格超出兼容上限，仍会按上限缩小后再写入。
9. 普通且无需缩放的 JPEG 直接嵌入 PDF；需转码的灰度、索引和非 JPEG 图片统一输出 8-bit RGB JPEG，避免查看器显示红页。
10. Android PDF/CBZ 封装并发固定为 1；设置中的封装并发只完整作用于桌面端。
11. 未保存的主题选择只能改变主题页内部预览；全局主题只在保存后刷新。
12. 搜索页只显示搜索结果，收藏夹页只显示收藏；搜索结果优先显示 `title_jpn`，历史最多 10 条。
13. 清理缓存只能删除缓存根目录下名称为纯数字的 `gid` 子目录。
14. 日志、错误文本和诊断输出不得包含 Cookie、AAH 密钥、Authorization 头或其他凭据。
15. 错误对话框必须始终有可用的关闭路径；设置页和主题页有未保存内容时离开必须询问。

## 4. 工程与模块边界

### 4.1 Workspace

```text
.
├── packages/eh2pdf_core/       纯 Dart 业务层
├── packages/eh2pdf_cli/        命令行适配层
├── app/                         Flutter 表现层与平台适配
├── scripts/                     发布辅助脚本
├── README.md                    用户入口
├── PLAN.md                      路线图、风险和发布门禁
└── AUDIT_JHENTAI.md             历史参考审计
```

根 `pubspec.yaml` 声明 Dart workspace。依赖由根 `pubspec.lock` 固定。

### 4.2 Core 目录职责

| 目录/文件 | 职责 |
|---|---|
| `config.dart` | 配置目录、默认缓存/输出目录、容错加载、原子保存与权限 |
| `models.dart` | Cookie、账号、AAH 密钥、图廊元数据、列表条目、全局设置 |
| `parser.dart` | EH/EX 画廊 URL 与 `/s/` URL 识别 |
| `client/session.dart` | Cookie、代理、User-Agent 和 Dio 会话基础 |
| `client/eh.dart` | gdata、gtoken、页面请求与 HTML 解析 |
| `client/retry.dart` | 瞬态网络错误判定和重试 |
| `client/limiter.dart` | 每账号请求最小间隔 |
| `download/direct.dart` | 图页解析、原图/重采样选择、并发下载和分片 |
| `download/manifest.dart` | 页面哈希、尺寸模式和增量缓存清单 |
| `download/aah.dart` | AAH parse、余额和归档下载协议 |
| `download/keypool.dart` | 多密钥轮询、租约、余额与冷却 |
| `download/official_archive.dart` | 官方 archiver 准备、下载和续传 |
| `download/manager.dart` | 下载模式分派与唯一的回退链实现 |
| `download/unpack.dart` | ZIP 安全解包、图片过滤与页序修正 |
| `download/cbz.dart` | CBZ 与 `ComicInfo.xml` |
| `pdf/build.dart` | 页面尺寸、转码流水线、PDF/CBZ worker 封装 |
| `pdf/cover.dart` | 与首图同尺寸的元信息封面 |
| `pdf/fonts.dart` | CJK 字体查找/下载回退 |
| `tags/` | EhTagTranslation 缓存、翻译与搜索联想 |
| `tasks/coordinator.dart` | 队列、状态机、账号租约、持久化、事件协议和流水线 |
| `tasks/pools.dart` | 可复用 isolate 池 |

### 4.3 App 目录职责

| 目录/文件 | 职责 |
|---|---|
| `main.dart` | 平台目录初始化、日志、worker、动态主题和生命周期 |
| `state.dart` | UI 可观察状态、任务/浏览结果缓存、用户命令门面、首页选项 |
| `workers/coordinator_host.dart` | 创建 worker isolate，转换 JSON 命令与事件 |
| `platform/services.dart` | 通知、前台服务、托盘、关闭行为和目录选择等平台能力 |
| `services/app_log.dart` | 分级 JSON Lines 日志，内存 1000 条、文件约 2MiB 轮转 |
| `services/cache_service.dart` | 安全清理数字 gid 缓存目录 |
| `services/search_history.dart` | 最近 10 条搜索词 |
| `services/app_appearance.dart` | 已保存主题的全局运行时状态 |
| `services/tagdb_updater.dart` | 标签库定时检查 |
| `ui/home_page.dart` | 印本工作台、任务列表、批量操作和下载选项 |
| `ui/browse_sheet.dart` | 收藏夹/搜索双页、无限滚动、标签联想与批量导入 |
| `ui/settings_page.dart` | 非主题设置、保存和未保存离开确认 |
| `ui/theme_page.dart` | 主题模式、动态色、HCT 预设、自定义色与局部预览 |
| `ui/preview_sheet.dart` | 转换前元数据、标签与确认 |
| `ui/accounts_page.dart` / `keys_page.dart` | 账号与 AAH 密钥管理 |
| `ui/log_page.dart` / `about_page.dart` | 日志、版本、许可和参考项目 |
| `ui/adaptive.dart` / `app_theme.dart` | 断点、内容宽度与 Material 3 组件主题 |

CLI 的入口为 `packages/eh2pdf_cli/bin/eh2pdf.dart`，只负责参数、终端输出和调用 core。

## 5. 任务状态机

### 5.1 状态

`TaskState` 包含：

```text
queued → running ────────────────→ done
           │  │                     ▲
           │  └→ awaitingConfirm ───┘（确认后回 running）
           ├────────→ paused ─→ queued（继续）
           ├────────→ failed ─→ queued（重试）
           └────────→ cancelled ─→ queued（重试）
```

`stage` 是用户可见的细粒度阶段，典型值为 `queued`、`parsing`、`downloading`、`building`、`packing`、`paused`、`done`、`failed`、`cancelled`。状态用于控制操作合法性，阶段用于进度与日志；不要用字符串阶段代替状态判断。

### 5.2 行为规则

- 提交：非法 URL 直接生成 `failed` 任务，不阻断批量中的其他 URL。
- 活动任务按相同 gid 跨 EH/EX 自动去重，避免同一画廊重复执行。
- 仅在启用「下载前确认」且当前画廊尚未确认时，才会生成该画廊预览。
- 确认：设置 `confirmed=true`。暂停、重试或重启后不再次弹出已确认预览。
- 暂停：排队任务立即暂停；下载中取消在途请求，在边界落入 `paused`，分片保留。封装排队及执行阶段不支持暂停，但支持取消和删除。
- 取消：终止活动任务并保留可复用缓存；封装中只终止该任务的 worker 及其转码/CBZ 子 worker，释放槽位，不影响其他任务。终态任务不能再取消。
- 重试：只允许 `failed` / `cancelled`，清除错误并递增 `retryCount`，缓存保留。
- 删除：运行中先取消再移除；`deleteFiles=true` 时额外删除该图廊缓存及 PDF/CBZ。
- 重启恢复：活动状态从 `jobs.json` 恢复为可调度状态；轻量元数据和 `confirmed` 一并保留。

### 5.3 两段式调度

Coordinator 将流水线分成互不占槽的两段：

1. 下载段：最多 `maxConcurrency` 个画廊并行，每个直下任务内部最多 `directConcurrency` 张图片并行。
2. 封装段：最多 `packConcurrency` 个画廊并行；Android 通过 `effectivePdfPackConcurrency` 强制为 1。

下载完成立即释放下载槽，再把任务送入封装队列。因此慢 PDF 不应阻塞后续画廊下载。每个账号同一时刻只租给一个活动任务，AAH 密钥池则在 Coordinator 生命周期内共享。

## 6. 下载功能设计

### 6.1 模式矩阵

`ConvertOptions` 的关键字段：

| 字段 | 值 | 含义 |
|---|---|---|
| `mode` | `direct` / `auto` / `archive` | 顶层下载策略 |
| `source` | `auto` / `aah` / `official` | 仅归档模式使用 |
| `dltype` | `org` / `res` | 官方原图 / 官方重采样归档 |
| `imageSize` | `original` / `resample` | 直下图片尺寸 |
| `cover` | bool | 生成封面 |
| `cbz` | bool | 同时生成 CBZ |
| `requireConfirm` | bool | 元数据后等待用户确认 |

精确回退链：

| 条件 | 顺序 |
|---|---|
| `mode=direct` | 直下 |
| `mode=auto` | 直下 → AAH → 官方 `org` |
| `mode=archive, source=auto` | AAH → 官方 `dltype` → 直下 |
| `mode=archive, source=aah` | 仅 AAH |
| `mode=archive, source=official` | 仅官方 `dltype` |

没有启用的 AAH 密钥时跳过 AAH。每一级普通失败才进入下一级；`DownloadInterrupt` 必须重新抛出。全部失败时错误应说明链路并保留最后原因。

首页“自动”强制直下阶段使用 `resample`，避免隐藏的旧尺寸选择改变自动策略；“直下”才使用用户显式的 `imageSize`。

### 6.2 直下

- 解析每个图片页，重采样使用页面 `#img`；原图优先 `fullimg`。
- 原图遇到 GP、配额或高峰限制时允许降级到重采样图。
- 页面下载写入 `.part`，完成后校验图片魔数和已知 SHA-1，再原子进入页面缓存。
- `manifest.json` 记录页、哈希和尺寸模式；尺寸切换时不能误用另一模式的缓存。
- 网络重试只针对可恢复的瞬态错误；站点返回的 HTML 错误页必须分类，不能当图片写入。

### 6.3 AAH

- 密钥由共享 `AahKeyPool` 轮询；认证失败、限流、余额和冷却分别处理。
- 分片路径为 `cache/<gid>/.aah-<taskId>.part`，状态为同目录 `.aah-<taskId>.json`。
- 状态只保存与当前 `gid/token` 匹配的 HTTPS 归档 URL。
- 暂停/取消释放密钥租约但不报告密钥失败，保留状态和分片。
- 恢复先使用旧 URL 发 Range 请求。下载失败后删除旧状态、强制 parse 一次，再尝试新 URL；之后失败交给模式上层。
- 成功解包后删除 AAH 状态和分片，报告密钥成功。

### 6.4 官方归档

- `dltype=org` 为原图归档，`res` 为重采样归档，可能消耗账号 GP。
- 准备页面的“正在定位归档服务器”不是成功下载地址；客户端需轮询到真实链接。
- 分片按 `cache/<gid>/.official-<dltype>.part` 保存并支持续传。
- 成功解包后才清理分片；失败或中断时保留。

### 6.5 归档并发与续传

- `archiveConcurrency` 控制单个归档的 Range worker 数，配置读取时限制在 1–16，默认 4。
- 大归档使用固定 8MiB 分段；每段独立写入 `.segment.<index>`，线程数变化不改变分段边界，因此暂停或重启后仍可复用。
- 已存在的连续 `.part` 会按固定边界迁移为分段；单流降级后若连续文件比旧分段更新，先补齐旧分段再上报进度。未完成分段从实际落盘长度继续请求。
- HEAD 与每次重定向都执行地址校验；HEAD 不声明大小或 Range 能力时，再用 `GET Range: bytes=0-0` 探测。GET 不返回合法 `206 Content-Range` 或归档不足两个分段时，才由来源客户端退回原单连接续传。
- 每个 GET 使用独立、受任务令牌控制的取消令牌；放弃响应时同时取消令牌和订阅，避免 Dio 包装流仍在后台接收整包。Range 使用 `Accept-Encoding: identity` 和 `Cache-Control: no-cache`。
- 归档 GET 强制 `preserveHeaderCase: true`，保留线上 `Range` 拼写：实测部分 H@H 节点会忽略 Dio 默认发出的 `range` 小写头并返回 200。回归测试必须包含真实 TCP 传输，不能只用绕过 IO 适配层的 mock。
- 有断点的单流请求收到 200 时先尝试带结束位置的 Range；仍被忽略、416 大小不符或 206 起点不符时，保留缓存并暂停提示，不截断、不重新 parse、不自动切源。分段总大小改变也不覆盖旧缓存。
- 所有 worker 结束后按索引合并，并校验总长度及 ZIP 中每个文件的 CRC；校验失败不得进入解包或 PDF 阶段。

封装产物先写入输出目录下的任务专属临时目录，全部完成后才发布 PDF/CBZ。取消和失败会清理临时产物，保留旧成品；“删除文件”仍遵循显式选项清理缓存与产物。

### 6.6 归档解包与页序

解包在独立 isolate 中完成，大字节通过 `TransferableTypedData` 传输。规则如下：

- 解压后声明大小和实际大小都受 8GiB 上限保护。
- 只接收支持扩展名且图片魔数有效的文件，忽略 `ComicInfo.xml` 和目录项。
- 写入前校验归档条目的 CRC；损坏图片不能静默进入缓存。
- 从 `001.jpg`、`01_hash.jpg`、`image_1.jpg`、`<gid>-1-title.jpg` 等名称提取页码。
- 按解析页码排序；无法解析的项目放在有页码项目之后并稳定排序。
- 输出统一重编号，最多 4 个并行写入，不逐页 `flush`，降低移动端外置存储开销。

## 7. PDF 与 CBZ 设计

### 7.1 PDF

- 输入路径必须已经按页面顺序排列。
- `normalizeImageSize=true`（默认）时，先统计所有图片的原始 `宽×高`，取首次出现的众数作为稳定基准。相同方向图片等比例适配基准方向的边界；横竖混排时，横图宽度对齐规范后竖图宽度，高度按原比例计算。全程不旋转、不裁切、不非等比拉伸。
- 关闭规范化时不统计页面尺寸众数，保留各页原始尺寸；若内嵌栅格超出兼容上限，仍会按上限缩小后再写入。
- 图片像素按 96dpi 转为 PDF 点（72dpi），PDF `MediaBox` 使用规范化后的实际图片尺寸；开启规范化时，超出 14,000pt 兼容上限的结果再等比收缩。
- PDF 打包采用逐页流式写入，普通 JPEG 图像直接嵌入而不重编码；关闭规范化时保持原页面版面尺寸，但超大栅格图像即使关闭规范化仍会按兼容上限缩小。CBZ 导出直接保留原始图像，图像按需转码在后台 Isolate 中执行，单任务默认设 2 GiB 累计输入限制。
- 普通 `build` 使用约 `2 × pool.size` 的有界预取窗口；协调器使用 `buildInWorker` 把整个封装移出任务 isolate。
- 默认关闭 PDF 对象流压缩，因为主体 JPEG 已压缩，开启会增加 CPU 而收益很小。
- 累计输入默认有 2GiB 护栏，超过时明确失败，避免静默 OOM。
- Coordinator 按完成图片数更新 `正在转换 PDF：68%（68 / 100）`；完成时必须上报 100%。
- 输出文件名优先日语标题，过滤 Windows 非法字符，最大 80 字符，无法使用时回退 `gid`。

### 7.2 封面

- 封面包含标题、链接、分类、页数、上传者、评分与标签等可用元数据。
- 开启尺寸规范化时，封面使用画廊众数基准的 `PdfPageFormat`；关闭时沿用第一张原图尺寸。字号与内容间距按页面短边相对 A4 等比缩放。
- CJK 字体不可用时允许跳过封面，不能让正文转换整体失败。
- 标签库不可用时显示原始标签。

### 7.3 CBZ

- CBZ 与 PDF 共用同一组有序 `imagePaths`。
- 可写入带元数据和标签翻译的 `ComicInfo.xml`。
- 在 worker 路径中，CBZ 可与 PDF 构建并行，但任务只有两者均完成后才进入 `done`。

## 8. 配置、数据与安全

### 8.1 路径

桌面/CLI：

```text
${XDG_CONFIG_HOME:-~/.config}/eh2pdf/config.json
${XDG_DATA_HOME:-~/.local/share}/eh2pdf/jobs.json
${XDG_DATA_HOME:-~/.local/share}/eh2pdf/search_history.json
${XDG_DATA_HOME:-~/.local/share}/eh2pdf/eh2pdf.log
${XDG_DATA_HOME:-~/.local/share}/eh2pdf/cache/<gid>/
```

Android 启动时设置 `Config.dirOverride` 为应用支持目录，设置 `Config.androidExternalDir` 为应用外部文件目录。worker isolate 的静态变量不共享，因此 `CoordinatorHost.start()` 必须把两个路径显式传给 worker。

### 8.2 `AppSettings`

| 分组 | 当前字段 |
|---|---|
| 路径 | `downloadDir`、`cacheDir` |
| 调度 | `maxConcurrency`、`packConcurrency` |
| 网络 | `retry`、`timeoutSeconds`、`directConcurrency`、`delayJitter`、`globalProxy`、`userAgent` |
| 归档 | `archiveSource`、`archiveDltype`、`archiveConcurrency`（1–16） |
| PDF | `jpegQuality`、`normalizeImageSize`、`cjkFont`；历史 `pdfCover` 仍可反序列化，App 以首页任务开关为准，CLI 仍将它与 `--no-cover` 组合使用 |
| 内容 | `preferJapaneseTitle`、`tagDbAutoUpdateHours`、`enablePreview` |
| 外观 | `themeMode`、`dynamicColor`、`themeSeedColor` |
| 诊断/维护 | `logLevel`、`clearCacheOnExit` |

`domainFronting` 字段仍存在于模型兼容层，但从 UI 移除，并在读取旧配置时强制为 `false`。不要重新暴露它，除非先解决安全性、可维护性和产品需求。

配置解析按条目容错：一条坏账号或密钥不能清空整个配置。保存使用同目录临时文件和 rename；POSIX 临时文件先设 `0600`。

### 8.3 敏感数据规则

- Cookie 三要素：`ipb_member_id`、`ipb_pass_hash`、`igneous`。
- AAH 密钥、Cookie、代理认证和画廊 token 不得写入日志、测试 fixture、截图或提交信息。
- 文档和测试只使用明显占位符或完全虚构值。
- `config.json`、`key.properties`、keystore、`*.cookie` 和本地测试凭据不得入库。

## 9. App 与 worker 协议

App 不直接持有 `Coordinator`。`CoordinatorHost` 启动 worker isolate，以可发送的 Map/List/基础类型传输 JSON 形态消息。

### 9.1 UI → worker 命令

| 命令 | 用途 |
|---|---|
| `submit` | URL + `ConvertOptions` 入队 |
| `confirm` | 接受转前预览 |
| `pause` / `resume` / `cancel` / `retry` | 单任务控制 |
| `pause_all` / `resume_all` / `retry_failed` | 全局队列控制 |
| `remove` | 删除记录，可带 `delete_files` |
| `clear_finished` / `clear_all` | 清理队列 |
| `browse` | 收藏夹或搜索页请求 |
| `reload_config` | 设置、账号或密钥保存后使新任务加载新配置 |
| `shutdown` | 正常关闭 worker |

### 9.2 worker → UI 事件

| 事件 | 用途 |
|---|---|
| `snapshot` | worker 就绪后的任务快照 |
| `task` | 状态、阶段或进度变化 |
| `preview` | 转前预览数据 |
| `done` / `failed` / `cancelled` | 终态与通知 |
| `removed` | 从 UI 状态删除任务 |
| `browse_result` / `browse_error` | 站点导入结果 |
| `log` / `error` | 通用诊断事件 |

新增字段必须保持向后兼容：接收方对缺失字段使用默认值，对未知字段忽略。新增命令或事件时同时修改 host、worker 分派、AppState 和测试。

## 10. 功能设计

### 10.1 首页与下载配置

- 首页是任务工作台，输入框支持一行一个 URL，提供单一主提交动作（`开始转换`）并支持 `Ctrl/Cmd + Enter` 快捷提交。
- 下载方式支持「自动」「直下」「归档」，界面按所选方式动态展示对应的可见参数：
  - 「直下」显示图片尺寸（`重采样 1280px` / `原图`）；
  - 「自动」按固定低成本回退链执行，不展示直下尺寸或归档来源；
  - 「归档」显示「归档来源」（自动 / AAH / 官方），当来源为「自动」或「官方」时显示归档尺寸（`原图归档` / `重采样归档`），「AAH」下隐藏尺寸选项。
- PDF 始终作为必选产物输出；`导出 CBZ`、`保留封面`、`下载前确认` 三个开关彼此独立，作为每个新任务的快照保存，任务创建后不随首页开关变化。
- 站点导入创建的任务也必须使用同一个 `HomeSettings.toOptions()`，不能维护第二套默认值。

### 10.2 任务队列

- 队列使用 `SliverList.builder`（关闭自动 keep-alive）惰性构建，支持数百个任务流畅滚动与按状态筛选。
- 卡片展示标题/URL、状态徽标、确定性进度条、页数或字节进度（PDF 合成阶段实时显示 `正在转换 PDF：X%（done / total）`）、错误详情和输出路径。
- 可用操作由 `TaskState` 决定；终态任务的批量操作末项为删除，不显示“取消任务”。
- 多选操作只对支持该动作的选中任务执行，混合状态允许显示多个适用动作；取消、清空、删除等破坏性操作始终先经确认对话框，删除可选是否连带清理缓存与成品文件。
- 错误必须提供关闭、重试或删除路径，不能用不可消失的遮罩阻止整个应用。

### 10.3 转前预览

- 展示封面图、标题、分类、页数、大小、上传者、评分和标签。
- 标签与分类/页数使用一致的块状信息层级，并保留 My Tags 颜色与投票状态。
- 取消确认不会误标为失败；暂停后恢复已确认任务时不重复预览。

### 10.4 站点导入

- 收藏夹和搜索是相互独立的结果域，不在搜索页混入收藏。
- 列表到达底部自动请求下一页；无底部手动翻页按钮。
- 切换查询或页签时，旧请求结果不得追加到新查询。
- 搜索结果批量 gdata 补全 `title_jpn`，失败时降级到 HTML 标题而不是让整页失败。
- 搜索词去空白、去重，最近使用优先，最多保存 10 条，可手动清空。
- 标签联想支持命名空间、中文译名和精确匹配插入；标签数据库不可用时普通搜索仍可用。

### 10.5 账号与密钥

- 账号支持三字段、完整 Cookie 文本和剪贴板解析；`igneous` 缺失时不宣称具有 ExHentai 权限。
- 账号校验对话框无论成功失败都可关闭；检查登录态和 EX 权限分别展示。
- 桌面浏览器导入读取本机已支持浏览器 Cookie；现代浏览器应用绑定加密无法解密时给出明确替代方案。
- Android 使用应用内 WebView 完成登录并提取 Cookie。
- AAH 密钥管理展示标签、启用状态、余额和冷却；来源地址统一为 `https://archive-at-home.org/`。

### 10.6 设置、主题、日志和关于

- 设置页只放全局行为；封面开关属于首页任务配置，不在设置中重复。
- 普通设置与主题设置均使用草稿模型；离开有改动的页面时选择保存、放弃或继续编辑。
- 主题页支持跟随系统/浅色/深色、系统动态色、HCT 三色阶圆形预设和自定义种子色。
- HCT 预设圆必须完整显示三段，选择态清晰；草稿只驱动页面内 `_ThemePreview`。
- 日志入口位于设置，等级为 `debug`、`info`、`warning`、`error`；列表支持查看和清空。
- 日志文件是 JSON Lines，主要记录阶段变化和终态，不记录每个下载 chunk。
- 关于页展示版本；开源软件页列出 Flutter、JHenTai、Seal、EhTagTranslation、Archive at Home、Dio 和 dart_pdf。
- 手动清除缓存显示清理目录数和容量；自动清理改为每项转换成功后删除该图廊缓存，保留失败、暂停和未完成任务。输出位于该缓存目录内时跳过清理；旧配置键 `clearCacheOnExit` 保留兼容，但不再在退出时清理。

## 11. UI 视觉规范

### 11.1 原则

- 使用 Material 3 语义色和组件，结合纸张/墨色表面层级与 1px 结构边框，不硬编码只适用于浅色模式的前景/背景组合。
- 一个页面只突出一个主动作，避免同一功能入口在同一视口重复出现三处，剔除纯装饰性插画、无效标语与过量留白。
- 文字保持短、主动、可执行；进度、百分比、页码与计数器启用等宽数字（`tabularFigures`），并配置跨平台 CJK 字体回退链。
- 同一动作在移动端与桌面端名称、图标和结果一致，只调整位置与密度。

### 11.2 响应式布局

界面采用明暗自适应主题配色，以中性表面层级区分主次信息，并以克制的主色调标识核心操作与任务状态；卡片、面板及控件遵循紧凑圆角规范，导航随视口在紧凑导航与侧边导航间自适应切换。响应式布局覆盖 360dp 窄屏手机、横屏短窗口（宽 `>= 720` 且高 `< 500` 时自动启用左右分栏）与 `1100+` 桌面双栏工作台（带 `NavigationRail`），整体容器最大宽度为 1480，单栏内容区限宽 720，桌面双栏左栏宽度限定于 380–480 区间。

### 11.3 间距与尺寸

以 4px 为最小网格，推荐：

- 页面水平边距：移动端 16–20px，桌面端 24–32px。
- 同组控件间距：8–12px；不同信息组：16–24px；大章节：24–32px。
- 输入框垂直间距不得小于 12px，避免标签、帮助文字和错误文字相互挤压。
- 卡片圆角遵循主题，主要容器约 16–24px；嵌套容器不要层层加阴影。
- 触控目标至少 48×48 逻辑像素；仅桌面可在不影响可访问性的前提下更紧凑。

### 11.4 颜色与主题

- 所有组件从 `ColorScheme` 取色，错误使用 `error/errorContainer`，警告避免只依赖颜色传意。
- `themeMode` 决定亮暗；动态色启用且系统提供色板时优先系统色，否则从保存的 seed 生成。
- 预设色用 HCT 生成主色/辅色/第三色三段预览，兼顾感知亮度和 Material 3 色调关系。
- 自定义颜色输入保存不透明 ARGB；透明度不作为用户主题参数。
- 选中、禁用、悬停、聚焦与按下状态必须可区分，并在亮暗主题检查对比度。

### 11.5 文案与反馈

- 状态文案统一使用：等待、解析、下载、封装、已暂停、已完成、失败、已取消。
- “取消任务”表示终止活动任务；“删除”表示移除记录；“删除文件”必须明确包含缓存和产物。
- 耗时操作即时显示加载/进度，不让按钮看似无响应。
- 可恢复错误提供“重试”，需要设置的错误给出准确入口；不要直接展示整段 HTML 响应。
- Snackbar 用于轻量结果；需要选择或确认的情形用可关闭 Dialog；复杂配置用 BottomSheet 或页面。

## 12. 错误、重试与日志

错误分三层：

1. 网络瞬态：连接重置、TLS 握手中断、部分超时等，在请求层按配置次数退避重试。
2. 来源失败：AAH、官方或直下本身失败，由 `DownloadManager` 根据模式决定回退。
3. 任务失败：所有允许来源用尽、数据损坏、权限/空间/解析错误，Coordinator 标记 `failed`。

控制信号 `DownloadInterrupt` 独立于错误体系。任何宽泛 `catch` 都必须先保证它被重新抛出，否则暂停会意外触发付费回退。

日志等级最低阈值由设置控制。内存保留最近 1000 条，文件超过约 2MiB 后保留近期约 500 条重写。Coordinator 相同任务的相同状态/阶段不重复记录，以免进度事件刷屏。

## 13. 测试设计

### 13.1 分层

- Core 单元测试：解析、错误分类、下载分派、断点、页序、PDF 尺寸、配置兼容和 isolate 池。
- CLI 测试：默认子命令和参数行为。
- Flutter widget/service 测试：首页选项、多选、账号/密钥、浏览、主题、设置、日志、缓存。
- 平台人工测试：系统通知、托盘、前台服务、WebView、目录选择、截屏和 release 安装。

### 13.2 高风险改动的最低测试

| 改动 | 必须覆盖 |
|---|---|
| 回退链 | 每个模式的成功顺序、各级失败、无 AAH 密钥、中断不回退 |
| 断点 | 首次下载、Range、并发分段、部分分段恢复、服务器忽略 Range、旧 URL 失效、暂停继续、任务隔离 |
| 归档 | 文件名变体、乱序条目、非图片、CRC/总长度、重复/缺失页码、安全上限 |
| PDF | JPEG 直嵌、灰度/非 JPEG RGB 转码、众数与并列规则、横竖混合、关闭规范化、页序、封面同尺寸、进度、内存护栏 |
| Coordinator | 全部状态转换、重启恢复、去重、删除文件、账号租约、两段并发 |
| 设置 | 旧 JSON 兼容、clamp、保存、放弃、未保存拦截、worker 重载 |
| 主题 | 草稿隔离、保存后全局应用、亮暗/动态色、预设完整渲染 |

网络测试优先使用本地 mock server 或脱敏 fixture，不能依赖真实 Cookie 才能通过常规测试。

## 14. 按需求定位文件

| 想修改 | 入口 | 同步检查 |
|---|---|---|
| 新下载来源或回退 | `download/manager.dart` | 对应 client、Coordinator、首页选项、manager 测试、README/DESIGN |
| TLS/代理/重试 | `client/session.dart`、`client/retry.dart` | direct/AAH/official 是否共用、凭据脱敏 |
| 图片尺寸 | `download/direct.dart`、`manifest.dart` | `HomeSettings`、CLI 参数、缓存失效测试 |
| 暂停/继续/删除 | `tasks/coordinator.dart` | host 命令、AppState、任务卡、多选、恢复测试 |
| 归档页序 | `download/unpack.dart` | `unpack_test.dart`、PDF/CBZ 顺序 |
| PDF 性能 | `pdf/build.dart`、`tasks/pools.dart` | Android 峰值内存、页序、封面、两段调度 |
| 封面 | `pdf/cover.dart`、Coordinator post-process | 首图尺寸、字体失败、标签库失败 |
| 站点搜索/收藏 | `client/eh.dart`、Coordinator browse、`browse_sheet.dart` | 日语标题、分页竞争、历史、导入设置 |
| 设置字段 | `models.dart`、`settings_page.dart` | JSON 兼容、保存草稿、worker reload、文档 |
| 主题 | `theme_page.dart`、`app_theme.dart`、`app_appearance.dart` | 草稿隔离、动态色、亮暗主题、widget 测试 |
| 日志/缓存 | `services/app_log.dart`、`cache_service.dart` | 安全删除、脱敏、退出生命周期 |
| Android 平台行为 | `main.dart`、`platform/services.dart`、`app/android/` | worker 路径传递、前台服务、权限与 release manifest |
| Linux AppImage | `scripts/build_appimage.sh`、`app/linux/assets/` | release bundle、图标、桌面文件、产物命名 |

## 15. 修改流程

LLM 或贡献者处理功能变更时使用以下顺序：

1. 用文件搜索确认真实入口和现有测试，不依据旧计划猜实现。
2. 写出会受影响的不变量、状态转换、缓存格式和平台差异。
3. 先扩展或修正 core；UI/CLI 只做适配。
4. 为成功、失败、中断、恢复和旧配置至少选择相关边界测试。
5. 运行格式化、静态分析和受影响测试；跨模块改动运行全量测试。
6. 若改变用户可见语义，同步 README；若改变契约，同步 DESIGN；若产生后续工作，同步 PLAN。
7. `git diff --check` 并检查仓库中没有凭据、缓存、日志和构建产物。

不要将历史参考文档中的未实现架构（例如 server、数据库 isolate 或独立下载 isolate 池）直接写入代码。先从当前源码确认约束，再用测试驱动迁移。

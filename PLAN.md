# eh2pdf v2 — 多端客户端工程规划(E-Hentai 图廊转 PDF)

> 状态:v2 重写版(2026-08-24) · 相对 v1 的重大变更:编程语言、产品形态、并发模型。
> 外部事实沿用 v1 调研并已再次核实,引用见文末。

---

## 0. 重写决策摘要(v1 → v2)

| 维度 | v1(旧) | v2(新) | 变更理由 |
|---|---|---|---|
| 编程语言 | Python | **Dart**(Flutter 3.x / Dart 3) | 三端客户端需求;真多线程;生态可借鉴 |
| 产品形态 | 网站 + CLI | **Windows / Linux / Android 三端原生应用** + Dart CLI + 可选 headless server(带 Web UI) | 原生客户端为主,原"网页"降级为可选服务器形态 |
| 并发模型 | asyncio | **isolate 真多线程(CPU)+ async(IO)** | 显式多线程,无 GIL |
| 前端 | 浏览器 Jinja2 | Flutter 原生 UI(一套代码三端) | 见下 |

**为什么选 Dart/Flutter(备选已评估):**

1. **一套代码三端**:`flutter build windows | linux | apk` 直接产出三端安装包,正好命中新需求;
2. **生态直接可借鉴**:参考项目 [JHenTai](https://github.com/jiangtian616/JHenTai) 本身就是 Flutter 应用——EH 登录 cookie、画廊/图页解析、官方归档表单、AAH 集成全是现成 Dart 代码,它甚至维护了带断点续传(append 模式)的 dio fork,并已在用 drift(sqlite)与 executor(isolate)——我们的核心模块可大量借鉴,风险极低;
3. **真多线程**:CPU 密集(图像解码/转码/EXIF/封面渲染/PDF 组装)用 isolate 池并行,IO 密集(下载)用 async 并发,没有 Python GIL 的约束;
4. **打包分发成熟**:Windows(MSIX/exe/便携版)、Linux(AppImage/deb)、Android(apk/aab)均有成熟工具链。

**被否掉的备选**:Kotlin Compose Multiplatform(PDF 生态弱、桌面分发杂);Rust + Tauri 2(三端可行但移动端是 WebView、PDF 轮子要自己造、工具链重);保留 Python(BeeWare/Kivy 移动端体验差)。将来若 CPU 性能成为瓶颈,可把核心下沉 Rust 经 flutter_rust_bridge 接入,**无需重写 UI**——这是预留升级口,不预先实现。

**原需求保留情况**:网页功能 → 保留为可选 `eh2pdf_server`(shelf 服务 + 简单 Web UI,用于 NAS/远程场景,即原需求 9 的"服务器处理");命令行 → 保留为 Dart CLI;其余 8 条需求全部保留,见 §1。

## 1. 需求 → 方案映射(v2)

| # | 需求 | 落地方案 |
|---|------|----------|
| 1 | (原)Python | 已获授权改为 Dart;核心库纯 Dart,不依赖 Flutter |
| 2 | 网页 + 命令行 | Dart CLI(`eh2pdf_cli`)+ 可选服务器(`eh2pdf_server`,shelf + Web UI);原生 app 为主 |
| 3 | 多账号配置 | 账号管理页(三端通用 UI):cookie 粘贴、登录校验、EX 权限探测、每账号限速/代理 |
| 4 | 自动识别 EH/EX | parser:主机名判定;EX 走 `exhentai.org/api.php` + 自动选有 EX 权限的账号 |
| 5 | 混合页面方向 | PDF 每页尺寸 = 该图片宽高(横向图→横页);JPEG 经 `PdfImage.jpeg` 直嵌不重压缩 |
| 6 | 归档 or 直下 | 任务选项 `archive \| direct`;默认归档(AAH 优先,风控小) |
| 7 | 官方+第三方归档、多密钥自动切换 | 官方 `archiver.php`;AAH `/api/v1/parse`;密钥池余额快照 + 429 冷却 + 轮询 |
| 8 | 封面:标题/链接/汉化标签 | pdf 包文本页渲染封面(真文本、可选中、自动换行;无需 Canvas/isolate 渲染),双字体方案:CJK 字体 + Helvetica 回退链 + 字符净化(CJK 回退字体通常不含拉丁字形,pw.Text 会静默丢弃不支持的字符,已修复并有回归测试);EhTagTranslation 汉化库本地 JSON 缓存 |
| 9 | 本地/服务器处理(默认本地) | 默认本地处理(app 内);可选提交给 `eh2pdf_server`(局域网/NAS)执行,任务 API 相同 |
| ★ | **多线程(新)** | 见 §3:下载池 / CPU 池 / PDF 构建 isolate / 数据库单写 |
| ★ | **Windows/Linux/Android 客户端(新)** | 见 §6 平台矩阵 |

## 2. 事实基线(沿用 v1 调研,摘要)

- **官方 API**:`POST api.e-hentai.org/api.php` `{"method":"gdata","gidlist":[[gid,token]],"namespace":1}` → 全量元数据;**25 条目/请求、约 5 连发后停 5s**;图页链接用 `gtoken` 换 token;EX 站 API 端点为 `exhentai.org/api.php`;登录态 = `ipb_member_id` + `ipb_pass_hash` cookie(支持粘贴完整 Cookie 串)。
- **官方归档**:`POST archiver.php?gid=&token=` 表单 `dltype=org|res`、`dlcheck="Download Original Archive"/"Download Resample Archive"`;20 GP/MiB(重建 ×3),免费配额/奖励账户可免;链接 1 周过期,最多 4 路流。
- **AAH 第三方归档**:`Authorization: Bearer sk-…`;`POST /api/v1/parse {gallery_id,gallery_key,force}` → `{cached, gp_cost?, archive_url}`;7 天缓存命中免 GP;`GET /api/v1/me/balance`;余额不足返回 `rate limited`;`X-Client` 标记来源。
- **汉化库**:`db.text.json.gz`(Release 资产,~1.3MB,直链 latest/download),13 命名空间含 `rows`;CC BY-NC-SA 3.0(个人非商业 OK,README 署名)。
- **直下图廊**:画廊页 `?p={n}`(每页约 40 缩略图)→ 图页 `/s/{key}/{gid}-{n}` → `<img id="img">`(hath.network);风控严格须限速。
- **Android 平台约束(新调研)**:Android 14+ 长任务须声明前台服务类型 `dataSync`;Android 15 起 dataSync 前台服务**每 24h 限 6 小时** → 超长任务必须分块 + 持久化续跑;导出文件用 SAF/`share_plus`(app 私有目录外人不可见)。
- **Dart PDF 能力**:`pdf` 包(v3.13)提供 `PdfImage.jpeg`(JPEG 以 DCTDecode 直嵌、不重压缩);后备方案:自写最小 PDF writer(JPEG 页结构简单)。

## 3. 多线程设计(核心新增)

### 3.1 并发模型说明
- **isolate = Dart 的真并行线程**(独立内存堆,消息传递通信,天然免锁);
- **async/await = 单线程事件循环上的 IO 并发**(适合网络等待,不是 CPU 并行);
- 原则:**CPU 密集进 isolate 池,IO 密集用 async 并发,共享可变状态集中到 coordinator**,UI 线程永不阻塞。

### 3.2 线程拓扑

```
┌─ UI isolate(Flutter,每端各一)
│    只做界面:任务列表/进度渲染/设置表单
│    │ 命令(Stream)
│    ▼
┌─ Coordinator isolate(任务编排中枢)
│    · 任务状态机(queued→parsing→downloading→building→packing→done|failed|cancelled)
│    · 账号限速仲裁 + 账号分配(一个账号同一时刻只租给一个下载 isolate → 限速器无需跨线程锁)
│    · 进度事件汇总 → 广播(UI/通知/CLI)
│    · 密钥池状态(AAH 余额快照/冷却)
│    ├──▶ Download Pool:N 个下载 isolate(N=min(可用账号数,可配上限))
│    │       每个 isolate 内部 async 并发 M 路(默认 2~4),.part 断点续传
│    ├──▶ CPU Pool:Isolate.run 任务池(池大小 = 物理核数 − 1)
│    │       EXIF 校正 / WebP·PNG·GIF→JPEG / 封面渲染 / 缩略图
│    ├──▶ PDF Builder isolate:流式逐页写(JPEG 直通,页面尺寸=图片宽高)
│    └──▶ DB isolate:drift + SQLite(WAL 模式),全部读写经消息队列串行 → 单写防锁
└─ (Android)前台服务承载 Coordinator,桌面端为进程内 isolate,CLI 直接复用 core
```

### 3.3 各环节的"多线程"落点(必要的地方才加)

| 环节 | 并行方式 | 说明 |
|---|---|---|
| 逐图下载 | 下载池 + async 并发 | 瓶颈是网络与站点风控,受每账号限速约束,async 比堆线程更高效可控 |
| 图像转码/EXIF | CPU 池 | 解码 JPEG/WebP 是纯 CPU 活,核数级并行;JPEG 直通时零 CPU 成本 |
| PDF 组装 | 单构建 isolate | 逐页流式写,避免 UI/下载抖动;页面尺寸按图宽高 → 混合方向天然正确 |
| 封面渲染 | CPU 池一次性任务 | Canvas 渲染 + 文字排版放后台线程 |
| 标签库更新 | 后台 isolate | 下载 1.3MB JSON → 解析 → 写 drift,不阻塞主流程 |
| 多任务并发 | 全局调度(默认 2,可配) | coordinator 排队 + 优先级,防风控、保证单任务速率 |
| 数据库 | 单写 isolate | SQLite WAL + 消息队列串行写,重启恢复靠 jobs 表 |

### 3.4 线程安全与协调要点
- **账号与下载 isolate 绑定**:每账号的令牌桶限速器只被一个 isolate 持有,杜绝跨线程共享;coordinator 按"账号空闲/冷却"分配租约,账号被限速(429/封禁页)→ 回收租约、换号重试。
- **取消与恢复**:取消令牌经消息广播到所有池;每张图 `.part` + 完成标记落盘,任务级持久化 → 进程/设备重启后 coordinator 扫描恢复,只补缺失页。
- **Android 长任务**:前台服务(`foregroundServiceType="dataSync"`)+ 常驻进度通知;接近 Android 15 的 6h/24h 上限时自动"分块收尾",剩余部分下次续跑。

## 4. 工程结构(Dart monorepo)

```
eh2pdf/
├── pubspec.yaml                    # workspace(可选 melos 编排)
├── packages/
│   ├── eh2pdf_core/                # ★ 纯 Dart 核心库(不依赖 Flutter,CLI/server/app 共用)
│   │   ├── lib/
│   │   │   ├── config.dart         # 配置模型:账号/密钥/全局设置(JSON,权限 0600)
│   │   │   ├── models.dart         # Gallery/ImageRef/Task/Account/AahKey/进度事件
│   │   │   ├── parser.dart         # URL 识别:E-H/EX 画廊页、/s/ 图页、gid/token 提取
│   │   │   ├── client/             # session.dart(cookie/代理/UA/重试)、limiter.dart(令牌桶)
│   │   │   │                      # eh.dart(gdata/gtoken + 页面解析兜底)、account.dart(校验/EX探测)
│   │   │   ├── download/           # direct.dart、official_archive.dart、aah.dart、
│   │   │   │                      # keypool.dart(余额快照+冷却+轮询)、unpack.dart(zip校验)
│   │   │   ├── tags/               # db.dart(db.text.json.gz→drift)、translate.dart
│   │   │   ├── pdf/                # build.dart(流式逐页+PdfImage.jpeg直通)、cover.dart、
│   │   │   │                      # fonts.dart(Noto Sans SC 子集)、meta.dart(pdf元数据)
│   │   │   └── tasks/              # coordinator.dart、pools.dart(下载/CPU/PDF/DB isolate)
│   │   └── test/                   # 单元 + PDF 尺寸断言 + fixture 回放
│   ├── eh2pdf_cli/                 # Dart CLI:convert/accounts/keys/tags/serve/config
│   └── eh2pdf_server/              # 可选:shelf 服务 + 简单 Web UI(远程/NAS 场景,需求9)
├── app/                            # ★ Flutter 应用(android / linux / windows)
│   ├── lib/
│   │   ├── main.dart
│   │   ├── ui/                     # 任务 / 账号 / 密钥 / 设置 / 图廊预览 页面
│   │   ├── platform/               # 平台差异封装:前台服务/托盘/通知/分享/文件对话框
│   │   └── workers/                # isolate 池启动与生命周期管理
│   └── android/ · linux/ · windows/
├── assets/fonts/                   # Noto Sans SC 子集(封面中文)
└── .github/workflows/              # 三端 CI:build apk / AppImage / MSIX
```

## 5. 核心库模块设计(`eh2pdf_core`,与 v1 同思路按 Dart 重写)

- **parser**:正则匹配 `/(g|s)/(\d+)/([0-9a-f]+)(?:-(\d+))?/`,主机判 EH/EX;`/s/` 链接先 `gtoken`。
- **client**:每账号一个会话(注入 cookie/代理/UA)+ 令牌桶限速(默认 ≥3s/请求,可配);元数据 gdata 优先、画廊页 HTML 兜底;账号校验(登录有效、EX 权限 sad-panda 探测、免费配额查询)。
- **download/direct**:画廊页枚举 → 图页 URL → 逐图限速下载(`cache/{gid}/{n:03d}.jpg`,`.part` 续传、随机抖动、指数退避);按 `filecount` 核对补缺。
- **download/archive**:回退链 `AAH 密钥池 → 官方 archiver(有免费配额或用户确认)→ 直下`;AAH 用 `force=false` 吃 7 天缓存;密钥池:余额快照(TTL)+ `rate limited`/401 → 冷却切换 + UI 展示余额;zip 解包校验(文件数/命名重排/防炸弹)。
- **tags**:下载 `db.text.json.gz` → 本地 JSON 缓存(整表载入内存 O(1) 查询);`"female:tanlines"` → `{ns:女性, tag:晒痕}`,未命中保留原文;断网不阻塞。**偏差**:数据集只读约 1.3MB,JSON 替代原计划 drift/SQLite,免原生依赖、三端一致。
- **pdf/build**:逐页流式:JPEG 直通(`PdfImage.jpeg`,无损)、其它格式转 JPEG(CPU 池、EXIF 校正、动图取首帧);每页尺寸 = 图片宽高 → 混合方向自动正确;`downscale_max_edge` 可选;最后写 PDF 元数据(Title)。
- **pdf/cover**:Flutter Canvas 在 CPU isolate 渲染封面 PNG(A4 @150dpi):标题自动换行/截断、画廊链接、元信息、按命名空间分组的多列标签区(`命名空间(汉化): 标签(汉化)`);字体解析链:内置 Noto Sans SC 子集 → 系统字体。
- **tasks**:状态机 + 进度事件流(UI 订阅、CLI 进度条、系统通知三路复用);SQLite(drift)持久化 jobs;重启恢复;全局调度与优先级。

## 6. 平台实现矩阵

| 能力 | Windows | Linux | Android |
|---|---|---|---|
| 运行形态 | 桌面应用(可最小化到托盘、可选开机自启) | 同左 | 前台服务(dataSync)+ 常驻进度通知 |
| 输出目录 | 用户下载/自选目录(文件对话框) | 同左 | app 私有目录 → 完成后 `share_plus` 导出/SAF 存到公共目录 |
| 打包分发 | MSIX / 便携 exe | AppImage / deb | apk / aab |
| 多线程 | isolate 全可用 | 同左 | 同左(FGS 承载 coordinator;注意 6h/24h 上限→分块续跑) |
| 通知 | 系统通知(完成/失败) | 同左 | FGS 常驻通知 + 完成通知 |
| 网络 | 直连/代理(每账号可配) | 同左 | 同左(Wi-Fi/蜂窝均可) |

## 7. 主流程时序(标注执行线程)

```
1. UI/CLI 提交 URL ──▶ [coordinator] parser 识别 gid/token/site(E-H/EX)
2. [coordinator 租借账号] gdata 元数据(失败回退页面解析)
3. 下载策略:
   ├─ archive+auto: [coordinator→下载 isolate] AAH parse(缓存免 GP)
   │    失败/余额不足 → 密钥池切键 → 全挂 → 官方 archiver(免费配额确认)
   │    → 再挂 → 降级直下
   └─ direct: [下载池] 页枚举 → [下载池 async M 路] 逐图限速下载(.part 续传)
4. [下载 isolate] zip 解包校验 / 数量核对补缺
5. [CPU 池] 非 JPEG 转码 + EXIF 校正;[CPU 池] 封面渲染(汉化标签)
6. [PDF isolate] 流式逐页组装(混合方向)+ 元数据
7. [coordinator] 完成事件 → UI/通知/CLI;文件落盘或 Android 导出分享
```

## 8. 风险与对策

| 风险 | 对策 |
|---|---|
| EH 风控封号/封 IP | 每账号令牌桶 + 随机抖动;多账号池轮换;代理;归档优先;失败指数退避 |
| 官方归档耗 GP | auto 优先 AAH;官方仅在有免费配额或用户确认时;`res` 省量 |
| 官方 API 年久失修 | gdata + 页面解析双路;fixture 锁行为 |
| AAH 余额/限流 | 密钥池自动切换 + UI 余额展示 |
| **Android 15 FGS 6h/24h 上限** | 任务分块 + 持久化续跑;长图廊自动分段 |
| Android 导出限制 | 私有目录 + share_plus/SAF;文档说明 |
| isolate 通信开销 | 大对象(图片字节)走 Transferable/文件路径传递,不经消息复制 |
| SQLite 并发 | 单写 isolate + WAL;所有模块经队列访问 |
| 三端差异维护 | `platform/` 接口封装;CI 三端同时构建防漂移 |
| 封面中文乱码 | 内置字体子集 + 系统字体解析链 |
| 超大图廊 | 流式逐页、不解码 JPEG 直通;可选降采样/res 归档 |
| 标签库许可 | CC BY-NC-SA:个人非商业合规;README 署名 |
| Dart `pdf` 直嵌行为不符预期 | 后备:自写最小 JPEG PDF writer(百行级),或 Rust `pdf-writer` FFI |

## 9. 测试策略

- **core 单元**(dart test):parser 矩阵;HTML fixture 解析;密钥池切换/冷却;标签翻译;限速器行为。
- **PDF 断言**:每页宽高比 == 对应图片宽高比(直接验证混合方向需求);JPEG 直通字节不变。
- **并发测试**:下载池租约/账号回收;取消广播;断点续传(中断后只补缺页)。
- **集成**:录制真实 EH/AAH 响应 fixture 离线回放;2~3 页迷你图廊端到端(直下 + 归档双路径)。
- **三端冒烟**:integration_test + CI 构建产物安装冒烟。

## 10. 里程碑

| 里程碑 | 内容 | 验收 |
|---|---|---|
| **M0 核心闭环** ✅ 完成 | Dart workspace 骨架;parser/EH 客户端/元数据;账号校验;直下图廊(断点续传);Content Warning 跳过;pdf/build;Dart CLI | 11 项单测 + analyze 全绿;真实图廊端到端验证通过(画廊 URL + /s/ 图页链接,含 exhentai 账号) |
| **M1 多线程与归档** ✅ 完成 | isolate 池(转码多线程)+ 官方归档 + AAH 密钥池(余额快照/冷却/轮询)+ zip 解包 + 封面(纯文本页,CJK 字体解析链)+ 标签汉化(43939 条)+ CBZ 导出 | 24 项单测全绿;实测:封面 31 标签全汉化、WebP 转码后 PDF 20.8MB→5.2MB;待实网验证:AAH 密钥池与官方归档(需你的密钥/确认消耗 GP) |
| **M2 三端应用** ✅ 完成 | Flutter UI(任务队列/账号/密钥/设置/转前预览/收藏夹搜索导入);coordinator 任务编排(队列/状态机/账号租约/取消/重启恢复);Android 前台服务(dataSync);托盘/通知;Android 完成分享(share_plus) | Linux 构建+渲染冒烟 ✓;Android APK 构建+清单校验 ✓(minSdk24/compileSdk36/dataSync 服务);Windows 工程已生成待 Windows 主机构建;Android 真机 FGS 续跑待设备验证(M3) |
| **M3 加固发布** | 断点续传/重启恢复;调度优先级;可选 server + Web UI;三端 CI;测试补齐 | 任务中断可恢复;CI 三端产物;关键路径测试覆盖 ≥80% |

## 11. 依赖清单(草案)

- **core**:`dio`(支持 append 续传的 fork 或自带实现)、`html`、`drift`+`sqlite3`、`pdf`、`image`(转码/EXIF)、`archive`(zip 解包)、`retry`、`logging`、`crypto`
- **app**:Flutter SDK、`path_provider`、`share_plus`、`file_picker`、`flutter_local_notifications`、`permission_handler`(Android 通知)、`window_manager`(桌面托盘)、`sqlite3_flutter_libs`
- **CLI**:`args`、`mason_logger` 或 `cli_completion`
- **server(可选)**:`shelf`、`shelf_router`
- **dev**:`test`、`mocktail`、`integration_test`、`very_good_analysis`(lint)

## 12. 扩展功能建议(已与用户确认,2026-08-24)

以下功能经确认纳入规划,按里程碑排布;均设计为**可选开关**,不侵入核心流程:

| 功能 | 设计要点 | 里程碑 |
|---|---|---|
| 批量队列 | 输入框支持多 URL(每行一个);任务列表按队列展示;全局调度器排队执行 | M2 |
| 收藏夹/搜索页解析 | 用账号 cookie 请求收藏夹页/搜索结果页,解析出图廊列表供勾选入队(复用画廊页解析器) | M2 |
| 增量更新 | 按 gid 缓存上次转换的页清单(manifest),ongoing 图廊重转时只下载缺失页;输出选项:追加为新 PDF 或生成增量卷 | M3 |
| 双格式导出 CBZ/ZIP | 下载阶段原图已落盘,导出 PDF 时按开关顺手打包 CBZ(零额外下载);动图保留原始 GIF/APNG 进 CBZ;写入 ComicRack 标准 ComicInfo.xml(Title/Writer/Genre/Tags/LanguageISO/Manga/PageCount 等) | M1 |
| 转前预览 | 元数据解析完成后、开始下载前展示:封面缩略图、标题、页数、体积、标签(汉化)、预计 GP 消耗(官方归档时),用户确认后才进入下载 | M2 |
| PDF 元数据 | pypdf 等价物:写入 Title/Author(上传者)/Subject(标签)/Keywords;阅读器可检索 | M1 |
| 通知/托盘/开机自启 | 三端完成/失败系统通知;桌面端最小化到托盘(window_manager);开机自启为桌面端可选开关 | M2/M3 |
| 统计面板 | 记录每次任务的下载量、归档来源、AAH 密钥消耗(parse gp_cost)、官方 GP 消耗;本地图表展示(fl_chart) | M3 |
| 动图保留(CBZ) | PDF 路径:动图取首帧;CBZ 路径:保留原 GIF/APNG 原文件;清单中注明 | M1 |

未采纳(按用户选择):PDF 书签/缩略图索引(8)、局域网遥控(9,可由 server 形态后续自然覆盖)、OCR 文字层(12)。

## 12.5 M2 实现偏差记录(2026-08-25)

- **下载"isolate 池" → coordinator 内 async 并发**:下载为 IO 密集,按 §3.3 原则
  由单 coordinator isolate 内 N 任务槽 × M 路 async 完成(与 PLAN §3.2 的
  "每账号一 isolate"相比少一层进程隔离,但限速器本就每账号独立实例,
  无共享锁问题);CPU 转码仍走 IsolatePool 真并行。预留升级口:若观测到
  下载抖动影响编排,再把下载下沉 isolate。
- **jobs.json 替代 M3 的 SQLite 持久化(先行轻量版)**:任务快照 JSON 落盘,
  重启恢复 running/queued 为排队态,`.part` 断点续传保证增量;M3 换 drift 时
  迁移成本低(数据仅任务记录,非关键路径)。
- **构建环境(本机)**:`/home/rumia/Code` 为 VMware 共享目录(vmhgfs-fuse),
  不支持符号链接 → Flutter 构建在 `~/eh2pdf-build` 镜像目录(rsync)进行;
  详见 README。另有两处本地补丁:tray_manager 0.5.3 的 app_indicator_new
  废弃告警加 pragma 抑制;`build/native_assets/linux` 占位目录(jni 包在
  Linux 无 native assets 产物导致 cmake install 找不到目录)。
- **Android 前台服务**:flutter_foreground_task v11(dataSync 类型),按钮
  「取消全部任务」经 sendDataToMain 回 UI;Android 15 的 6h/24h 限制仍在
  §8 风险表中,分块续跑待 M3。

## 12.6 M2.5 增量记录(2026-08-25,按用户反馈)

- **修复:worker isolate 配置目录不一致(「已配置账号仍报无可用账号」)**:
  `Config.dirOverride` 是 isolate 本地静态量,Android 上主 isolate 设置后
  worker 读不到 → 读 XDG 空配置 → 任务报无可用账号。现 `Isolate.spawn`
  携带 `dir_override` 初始消息,worker 入口注入;ready 回包带 `config_dir`
  供诊断,并有回归测试。
- **队列管理**:coordinator 新增 removeTask(运行中先取消、阶段边界移除)/
  clearFinished/clearAll + `removed` 事件;主页加单任务删除与「清空已完成/
  失败」「清空全部」菜单,均带确认。
- **账号页 cookie 三字段**:UI 拆为 ipb_member_id / ipb_pass_hash / igneous;
  `EhCookie` 模型负责解析(`k=v` 与 `k: v` 两种格式、igneous 特殊值处理,
  规则参考 JHenTai 的 CookieUtil);空白名称自动「账号 N」。
- **浏览器登录(参考 JHenTai)**:Android 应用内 WebView 打开论坛登录页,
  从 WebView CookieStore 取回三要素(webview_flutter + webview_cookie_manager);
  桌面端无统一 WebView,改为「系统浏览器打开登录页 + 读取本机浏览器 Cookie 库」
  (sqlite3 直读 Firefox cookies.sqlite 明文;Chromium v10 值 AES-128-CBC
  解密,Linux 口令 keyring/"peanuts",Windows DPAPI;v11/v20 应用绑定加密
  无法读取时提示改用剪切板导入)。另加剪切板一键导入。
- **输出路径系统选择器**:桌面端 file_selector 原生目录选择框;Android 保持
  应用私有目录(提示无需选择)。
- **品牌**:显示名「EH To PDF」(窗口标题/AppBar/通知/Android label);
  包名 org.slion.eh2pdf(applicationId/namespace/APPLICATION_ID/WM_CLASS/
  Windows AUMID);图标取根目录 icon.png,flutter_launcher_icons 生成
  Android mipmap + Windows ico,Linux 窗口图标由 runner C 代码从
  flutter_assets 加载;托盘图标同步重生成。
- 依赖新增:file_selector、url_launcher、sqlite3 + sqlite3_flutter_libs、
  pointycastle、ffi、win32(仅 Windows DPAPI 路径)、webview_flutter +
  webview_cookie_manager(仅 Android 登录)、flutter_launcher_icons(dev)。
- **webview_cookie_manager 本地补丁**:2.0.6 停更,AGP8 无 namespace 且
  v1 embedding `registerWith` 依赖已被现代 Flutter 移除的
  `PluginRegistry.Registrar` → pub 缓存打补丁(加 namespace/compileSdk、
  删 v1 注册),README 已记录。

## 12.7 M2.6 增量记录(2026-08-25,暂停/批量/AppImage)

- **暂停/继续(参考 JHenTai)**:coordinator 新增 `TaskState.paused` 与
  pause/resume/pauseAll/resumeAll;排队立即暂停,运行中任务在下载循环
  onProgress 里抛内部中断信号,页面粒度生效(与 JHenTai 逐图检查同粒度),
  继续后 `.part` 断点续传;待确认任务暂停后回到 paused,继续时重新排队。
- **确认后执行(镜像 JHenTai EHDialog)**:`showEhConfirm` 统一确认框,
  暂停/取消/删除(单任务与批量)均先确认,确认后立即执行。
- **批量管理(参考 JHenTai MultiSelect 模式)**:任务卡复选框多选 +
  底部批量栏(暂停/继续/取消/删除 + 全选),AppBar 队列菜单加全部暂停/继续。
- **路径选择器对齐 JHenTai**:file_selector → file_picker(12.0.0 平台化
  拆分版,Linux 走 XDG Desktop Portal;JHenTai 用 8.1.3,因 8.x 与
  win32 6.x/share_plus 13 依赖冲突取同 API 的 12.x);输出与缓存目录均可
  系统选择,未设置时 hintText 显示当前默认路径(输出=当前目录,
  缓存=dataDir/cache)。
- **Linux AppImage(镜像 JHenTai CI)**:scripts/build_appimage.sh +
  linux/assets/{AppImageBuilder.yml,eh2pdf.desktop,eh2pdf.png},用
  AppImageCrafters appimage-builder v1.1.0 --skip-tests 组装单文件包;
  无 FUSE 环境用 APPIMAGE_EXTRACT_AND_RUN=1。
- 依赖变更:+file_picker(及平台包),-file_selector;win32 6.x 保留(仅
  Windows DPAPI 路径)。

## 12.8 审计重写记录(2026-08-25,JHenTai 对齐)

委托子代理完成 13 功能域审计(产物 AUDIT_JHENTAI.md 已入库),按报告
+ 人工复核重写以下部分(其余域判定已对齐/保留,理由见审计报告):

- **图页解析**(client/eh.dart extractImagePage,移植 imagePage2GalleryImage):
  显示图 + 原图(fullimg,#i6 loadfail 锚点后兄弟链)+ 图片哈希(f_shash)+
  reloadKey + 尺寸;509 配额页抛 EHParseException(exceedLimit)。测试夹具
  按真实 EH 图页结构构造(实抓 gid 4143087 图页核验选择器语义)。
- **错误页分类**(download/error_page.dart,移植 EHImageExceptionMatcher):
  peak-hours GP 不足 / 老图廊 GP / 配额耗尽 / Invalid token / Invalid
  request / An error has occurred → pause/pauseAll/reParse;空内容 →
  blankImage。直下在字节魔数非图片时走分类,GP 类错误自动回退 #img
  重采样图(比 JHenTai 多一级降级,已在代码注释注明)。
- **类型化异常**(exceptions.dart,移植 EHParse/EHSite/EHImageException):
  _get 对空响应/封禁文案/配额文案/fatal error 分类;403→cloudflare、
  404→画廊删除提示;coordinator 捕获后按 shouldPauseAllDownloadTasks /
  operation==pauseAll 暂停其余任务(移植 _pauseOnSiteError 语义)。
- **retry 工具**(client/retry.dart,移植 package:retry 模式):gdata/gtoken
  3 次、图页抓取 5 次(与 JHenTai _maxRetryTimes 一致),仅瞬态网络错误重试。
- **域名前置**(client/fronting.dart,移植 RoundRobinIpProvider +
  NetworkSetting.host2IPs):设置项 domain_fronting(默认 false,同 JHenTai),
  dio 拦截器直连 IP + Host 头,失败 IP 拉黑 5 分钟;TLS 证书仅对前置 IP 池
  豁免(badCertificateCallback,与 JHenTai 一致)。审计报告列为低优先,但
  考虑到本工具用户网络环境(DNS/SNI 封锁常见)与既有代理字段实为死代码,
  按高价值实现(默认关闭,不影响既有行为)。
- **代理接线**(EhClient IOHttpClientAdapter.createHttpClient):findProxy
  支持 http/socks5/direct(全局或每账号),此前 proxy 字段从未生效——本轮
  修复为真接线;直下图下载统一复用 client.dio(代理/前置/超时一致生效)。
- **账号校验补强**(client/account.dart):追加论坛 showuser profile 页,
  .pcen 判未登录、#profilename/.home>b>a 取昵称(镜像 profilePage2UserInfo),
  首页文案启发式仅作兜底。
- **超时接线**:connectTimeout/receiveTimeout = timeoutSeconds(单旋钮,
  JHenTai 为 6s/6s 双旋钮,此处简化),此前该设置项同样未生效。
- 未采纳(理由见审计报告):EhArBot(依赖 JHenTai 私有服务)、令牌桶限速
  (我们每账号 3s+抖动更保守)、getx/hive 持久化、优先级/分组队列。

## 12.9 图片哈希校验(本地实现,2026-08-25)

审计时"图片哈希服务端校验"被列为未采纳——JHenTai 依赖其私有 HMAC 服务器
(jhentai.top /api/gallery/fetchImageHash,APP_ID+HMAC-SHA256 签名,密钥内置
客户端),第三方工具不应借用。但实测发现 **EH 图片服务本身是 SHA-1 内容寻址**,
可本地实现等价且更强的校验:

- 实证(实抓 gid 4143087 图页 + 下载字节比对):
  - `f_shash`(图页 #i6 图片查询哈希)= **原图文件的 SHA-1**
    (fullimg 下载 720952 字节,sha1 与 f_shash 逐位一致);
  - 「复制图片地址」的 `/r/<sha1>` token = **重采样图(1280px)的 SHA-1**
    (img#img 下载 267160 字节,sha1 与 token 逐位一致)。
- 实现(download/manifest.dart + direct.dart + ImagePageInfo):
  - 图页解析分别提取 originalHash(f_shash)与 resampleHash(r/ token);
  - 下载完成后按候选层级校验 sha1,不符 → EHImageException「哈希校验失败」;
  - 每页写入 {gid}/manifest.json(sha1 + file + fshash);再次转换时清单
    命中且文件 sha1 一致 → 直接复用,不发任何请求(增量更新);
  - 旧缓存无清单时回填清单(向后兼容)。
- 实测:全新下载 6 页原图逐页校验 ALL-OK;二次转换 29s(仅画廊页请求 +
  PDF 组装),缓存文件 mtime 零变动。
- 注意:首次实现曾把两个哈希挂反对象导致误报"校验失败",经实抓字节比对
  修正(测试夹具注释了该坑)。

## 12.10 M2.7 队列体验与设置增量(2026-08-25,按用户反馈 7 项 + 1 BUG)

均按"JHenTai 有近似功能则用其方案"审计(AUDIT_JHENTAI.md §14-18):

- **BUG 修复:暂停后恢复需二次确认 + 进度归零**。`ConvertTask.confirmed`
  首轮确认后置 true 并持久化,`_run` 仅在 `requireConfirm && !confirmed`
  时进入 awaitingConfirm → 暂停/恢复、应用重启不再二次确认;`direct.dart`
  下载进度以 `manifest.pages.length` 为起点(复用缓存页不重复计数),
  恢复后进度条从既有进度继续而非归零。
- **暂停/恢复不弹确认**(JHenTai 下载页同款,非破坏性):卡片按钮/全部暂停/
  批量暂停全部直行。
- **删除可选连带删除文件**(JHenTai deleteTask/deleteTaskAndImages):
  `showEhDeleteConfirm` 复选框 → `Coordinator.removeTask(deleteFiles:)`
  删除 cache/{gid} 目录与 PDF/CBZ 产物(运行中任务在阶段边界排空后删除)。
- **标题默认日语原版,设置可改**(JHenTai SiteSetting.preferJapaneseTitle,
  默认 true):`AppSettings.preferJapaneseTitle` + `GalleryMeta.withDisplayTitle`;
  任务卡/封面页/PDF 元数据/CBZ ComicInfo 统一生效;`parseGalleryPage` 补 #gj 提取。
- **确认窗口与收藏夹/搜索导入显示封面**(JHenTai #gd1 style 正则 + 缩略图加载):
  `EhClient.extractCoverUrl`(img[data-src] 优先,回退 #gd1 > div style 正则);
  `CoverFetcher` 复用 `EhClient.buildDio`(代理/前置/Cookie 同栈)+ 内存缓存;
  `EhCoverImage` 组件用于 PreviewSheet(画廊封面)与 BrowseSheet(列表缩略图)。
- **EhTagTranslation 手动更新 + 自动更新间隔 + 版本显示**(JHenTai
  tag_translation_service + 设置页 `_buildTagTranslate`):`TagDb` 缓存附加
  `updated_at`;设置页显示版本/更新时间、手动更新按钮、间隔下拉
  (从不/每天/每3天/每周/每两周/每月,默认 24h);启动后 `TagDbAutoUpdater`
  按间隔静默检查(失败不打扰)。
- **并发上限 16、默认 4**(用户指定,非照搬 JHenTai 默认 6):设置滑杆与
  coordinator clamp 同步放宽。
- **默认下载方式 = 直下图廊**:`ConvertOptions.mode` 默认 direct、主页下拉
  默认直下、CLI `--mode` 默认 direct(自动/归档仍可选)。

验证:core 95 项测试全绿(新增 confirmed 持久化/删除含文件/标题偏好/封面
解析/TagDb 时间戳等),app 4 项测试全绿,analyze 零问题;Linux/Android 构建
与产物冒烟见发布说明。

## 12.11 M2.8 搜索 tag 联想 / 列表标签 / My Tags 高亮(2026-08-25,4 项)

均按 JHenTai 方案审计(AUDIT_JHENTAI.md §19):

- **搜索 tag 联想(支持中文)**:`TagDb.searchTags`(移植 tag_translation_service.searchTags
  语义,裁剪为末 token):操作符 -/~、`ns:key`、引号与 `$` 后缀解析;命名空间缩写直通,
  官方 rows 中文译名 + JHenTai `EHNamespace.chineseDesc` 别名表(作者/画师/艺术家→artist 等)
  反查;键/汉化名按 前缀键<前缀汉化<包含键<包含汉化 打分,limit 50;
  点选按 JHenTai 同款格式插入 `ns:"key$" `(EH 精确匹配)。UI 300ms 防抖
  (waitAndSearchTags 同款)+ 联想面板(命名空间中文名·键 + 汉化名)。
  实测本地 43,943 标签库:画师:/作者:/小樱/-female:big 均正确联想。
- **收藏夹/搜索结果显示封面和 Tag**:`parseGalleryEntries` 提取条目容器内 `.gt`
  (title=ns:key,移植 _parseCompactGalleryTags)+ 深链选择器兜底
  (_parseExtendedGalleryTags);`GalleryEntry.tags/tagStyles` JSON 化;
  BrowseSheet 列表项显示封面(上轮)+ 前 6 个标签 chip(汉化 + 高亮),超出 +N。
- **My Tags 高亮**:EH 对「我的标签」注入内联样式(列表页 `.gt` style、
  画廊页 `#taglist` 的 `td_` div);移植 JHenTai 的 `color:#...` /
  `background:radial-gradient(#…,#…)` 正则 + 锚点 class tup/tdn 投票 →
  `GalleryTagStyle{color,background,vote}`;coordinator 在元数据阶段顺带
  解析画廊页样式注入 preview → PreviewSheet chip 按颜色/背景/▲▼ 高亮。
- **添加账号/添加密钥对话框固定大小**:内容 SizedBox 宽 400(镜像 JHenTai
  UIConfig 固定尺寸对话框),输入文本长短不再影响对话框尺寸。

验证:core 105 项测试全绿(新增 searchTags×8/列表标签样式/extractTagStyles/
GalleryEntry JSON 等 11 项),app 4 项全绿,analyze 零问题;
Linux/Android/AppImage 构建与产物见发布说明。

## 12.12 M2.9 封面修复 / My Tags / 版本号 / 转前预览开关(2026-08-25,4 项)

按 JHenTai 方案审计(AUDIT_JHENTAI.md §20),含实测驱动修复:

- **收藏夹/搜索封面不显示(实测修复)**:两个根因——
  ① `_listItemContainer` 对无 gtr 类的收藏夹行误取标题单元格(gl2c/gl3c
  是单元格类),thumb 为 null → 增加 `<tr>` 回退(tr 优先于 gl);
  ② `CoverFetcher.fetch` 的 `whenComplete(() => _inflight.remove(url))`
  箭头体返回被移除的 Future(=自身),whenComplete 等待回调返回值 → 自等待
  死锁,所有封面请求永久挂起 → 改块体丢弃返回值。
  另:缩略图 URL 协议相对(`//`)归一化 https;列表项改为自定义行布局,
  **封面在标题与标签左端**,整行可点选(替换 CheckboxListTile secondary)。
- **转前预览 Tag 高亮(实测补全)**:实抓发现画廊页 #taglist 的 td_ div 无
  颜色(仅 opacity),颜色只在列表页 .gt 与 **My Tags 配置**里 → 移植 JHenTai
  my_tags_setting:拉取 mytags.php(tagset_enable/tagcolor/usertags 的
  watch/hide/color/weight),coordinator 按账号缓存,preview 对关注标签
  补色(标签色 ?? 标签集色 ?? 0xFF3377FF,文字色按亮度分支)。
  E2E 验证:preview 标签输出 bg=#DA85FF fg=#090909(账号关注色)。
- **设置页软件版本号**:package_info_plus 10.x(win32 ^6 兼容;
  JHenTai setting_about_page 同款),「关于」区显示 `EH To PDF x.y.z+构建号`。
- **转前预览开关**:`AppSettings.enablePreview`(默认 true);关闭后
  requireConfirm 任务直接下载,主页「确认后开始」不再生效;设置页开关。
- 实测:真实收藏夹 thumb=ehgt URL + CoverFetcher 31KB 秒取;真实 #gd1
  `width:250px; height:339px; background:transparent url(...)` 封面提取
  与抓取 OK;mytags.php 解析 OK(enabled/1 关注标签 color=#DA85FF)。

验证:core 110 项测试全绿(新增 MyTags 解析/亮度配色/收藏夹 tr 回退/
协议相对 URL/enablePreview 等 5 项),app 4 项全绿,analyze 零问题;
Linux/Android/AppImage 构建与产物见发布说明。

## 13. 参考链接

- EH 官方 API:<https://ehwiki.org/wiki/API> · 归档系统:<https://ehwiki.org/wiki/Archives>
- JHenTai(Flutter 参考实现):<https://github.com/jiangtian616/JHenTai>
- Archive at Home API:<https://archive-at-home.org/api/>
- EhTagTranslation Database:<https://github.com/EhTagTranslation/Database>
- Dart pdf 包(PdfImage.jpeg 直嵌):<https://pub.dev/documentation/pdf/latest/pdf/PdfImage/PdfImage.jpeg.html>
- Android 前台服务类型(dataSync 限制):<https://developer.android.com/develop/background-work/services/fgs/service-types>
- Stirling-PDF(可选后处理参考):<https://github.com/Stirling-Tools/stirling-pdf>

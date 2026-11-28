# EH To PDF

EH To PDF 是一个跨平台的**多图源下载与 PDF 合成工具**，支持从可自定义仓库的 Venera 配置源或独立本地图片文件夹封装 PDF 与 CBZ。图形客户端仅展示 Venera 配置源与本地图片文件夹入口（如需下载 E-Hentai / ExHentai，可在官方配置中选择 `ehentai` 图源），本地文件夹无需联网、配置仓库或登录即可离线合成。仓库包含 Flutter 客户端、共享核心库与命令行客户端（多图源能力以图形客户端为准，CLI 仍按旧版 E-Hentai / ExHentai 模式运行）。当前应用版本为 `1.12.0+41`。

支持 Android、Linux 和 Windows。Linux 可构建 AppImage；Windows 工程已纳入仓库，但需在 Windows 主机上构建。

> 仅用于你有权访问和保存的内容。请遵守各图源站点规则并谨慎设置并发；官方归档仅在选择官方配置中的 `ehentai` 图源（或使用 CLI）时提供，可能消耗 GP，部分支持 `comic.archive` 的图源也会在归档规格中展示收费提示。各图源的登录凭据、Cookie、手工提交的会话字段及 AAH 密钥均属于敏感信息，不要提交到仓库或粘贴到公开日志；自定义 Venera 图源仓库请仅选择可信来源。

## 功能概览

- **Venera 配置源与独立本地入口**：图形应用只显示 Venera 配置源与独立的本地图片文件夹，主页展示最近使用的三项图源便于快速切换。默认配置仓库为 `https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/index.json`，支持自定义或清空；原有基于 GitHub `raw` 默认源的缓存与账号可在切换至 CDN 后继续使用。
- **统一工作台与源间能力隔离**：所有 Venera 配置源共用统一的账号、搜索/收藏与图源设置页面，并按当前源能力展示 **ID**、**链接**、**分页**、**收藏文件夹**、**章节** 与 **多选批量** 操作；搜索与收藏列表呈现图源已提供的封面、作者/上传者、评分与标签，打开详情可补齐信息（具体字段以各站点实际返回为准，不保证所有站点都会提供）。各图源的独立账号、收藏夹、标签、搜索历史与源级设置彼此隔离，账号不会自动共享给其他图源。配置 `search.enableTagsSuggestions` 的图源支持本地 EhTagTranslation 搜索联想；仅在图源实现 `comic.archive` 时，可浏览该图源提供的归档规格与收费提示（可交给 H@H 自行处理）。
- **统一账号管理与历史兼容**：图形应用账号全部走统一 Venera 账号页面（多账号支持改名、启停、清除、切换及任务入队绑定），旧原生账号可手动逐个导入，历史队列仍可继续执行。支持图源声明的表单、Cookie 与网页登录（内置网页登录或外部浏览器回填，并修复图源自带偏好 Cookie 导致登录态丢失的问题），且**未逐站验证所有图源账号**。
- **官方 `ehentai` 源专属站点能力**：在官方配置中选择 `ehentai` 后，保留完整的 E-Hentai / ExHentai 站点能力——支持 `gid/token`、`/g/<gid>/<token>/`、`/s/` 链接及单条/多行批量导入，直下可选原图或 1280px 重采样，归档可在主页直选 **AAH**（含密钥池）或 **官方归档** 并各自选择原图或重采样、调节 1–16 路 Range 并发与断点续传/ZIP 校验，支持下载前预览（含标签与日文原题）、元信息封面及合成前校序；支持展示站点及已启用的个人关注标签样式，并修复画廊可选收藏标记缺失的问题。上述站点能力仅属官方 `ehentai` 源，并非所有图源通用；自动回退模式不再出现在 App 界面，仍由 CLI 与历史队列保留。
- **本地文件夹独立合成**：无需任何在线图源或登录凭据，读取当前层图片按文件名自然排序且不改写原图，校序后合成 PDF 并可同时导出 CBZ。
- **下载前预览与合成前校序**：图源任务的**下载前预览**按首页预览设置显示站点提供的信息，**站点归档费用/额度确认**仅适用于官方 `ehentai` 源；其余图源与本地文件夹通用**合成前校序**（本地默认待校序，在线可按需开关），在队列中预览并通过拖动或上下按钮调序后再封装 PDF/CBZ。转换前预览保留任务所选图源/账号的元数据（按图源实际提供的字段呈现，不保证所有站点都会返回完整信息）。
- **持久化后台队列**：支持单条或多行批量入队，提供暂停、继续、重试、取消、删除与重启续传；惰性列表承载数百条任务，实时展示下载速率以及 PDF 封装已处理图片数与百分比，配合系统通知、桌面托盘与 Android 前台任务在后台持续运行。
- **PDF 排版、扉页与高级选项**　默认按图集/画廊中出现次数最多的图片尺寸等比例规范化，保持横竖方向与宽高比，也可关闭以保留原始尺寸。非 JPEG、灰度图及兼容性风险图片自动转为标准 RGB JPEG，避免阅读器出现红色错误页。可同时导出 CBZ，并可选生成与主流尺寸一致的文字扉页（正文第一页即首张插画），自适应横竖、方形与极端比例页面，展示标题、作者、实际正文页数、基础信息、可点击来源链接及按命名空间分组的完整标签，精简作品保持单页，标签较多时在首张插画前自动延展为同风格续页。官方 `ehentai` 源支持 EhTagTranslation 标签汉化。
- **PDF 加密（可选）**：在「设置 → 下载与 PDF」开启 **PDF 加密**（默认关闭）后，合成前可在任务卡中手动输入、随机生成或选用已记住/收藏的密码加密；仅对 PDF 生效，CBZ 为独立输出。
- **彩色 emoji、主题与运维工具**：封面保留 emoji 并以彩色图标嵌入 PDF，支持常见肤色、旗帜及 ZWJ 组合（优先使用 Android/Linux 系统 NotoColorEmoji，缺失时按全局代理下载并缓存至数据目录 `fonts/`，首次下载需网络，之后可离线使用）；Material 3 自适应界面支持日间/夜间/跟随系统、动态取色和自定义主题色，设置与主题页面均在顶部提供统一的「保存」操作；另提供全局代理、转换后自动清缓存、分级日志与缓存清理。

## 多图源与输入方式

图形应用只展示 **Venera 配置源** 与独立的 **本地图片文件夹** 入口，主页保留最近使用的三项图源以便快捷切换。切换来源后，主页仅展示当前源支持的配置与录入项，账号、搜索/收藏、图源设置与应用设置均使用统一页面。多图源界面能力以图形客户端为准，CLI 仍按旧版 E-Hentai / ExHentai 模式运行：

| 来源类型 | 定位 | 可用入口与能力 |
|---|---|---|
| **Venera 配置源**（含官方配置 `ehentai`） | 在线图源统一入口（默认官方 CDN 仓库，支持自定义或清空） | 统一管理独立账号、收藏夹、标签、搜索历史、多选批量与分源设置，按源能力开放 ID/链接录入、分页、收藏文件夹、章节、画质选择与本地标签联想；搜索与收藏列表展示站点提供的封面、日文原题（缺失时回退默认标题）、作者/上传者、评分、页数、标签中文翻译（缺失时回退原词）及个人标签高亮，未返回的字段可在详情补齐，未提供页数时可见行会自动读取图源详情提供的页数，详情仍不提供时才通过「获取页数」手动读取章节页面清单（不下载图片，无需逐项打开）；转换前预览保留任务所选图源与账号的元数据；支持归档的图源可查看归档规格与收费提示（可交由 H@H 处理）；选用官方 **`ehentai`** 时额外开放专属站点能力（见下文） |
| **本地图片文件夹** | 独立离线合成入口 | 不依赖在线图源、仓库或账号，读取当前层图片按文件名自然排序且不改写原图，无下载画质选项，校序后合成 PDF 或 CBZ |

### Venera 配置源与仓库管理

- **默认仓库与自定义/清空**：默认配置仓库为 `https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/index.json`，支持在设置中自定义 GitHub 仓库首页或 `index.json` 地址（解析索引中的相对 `fileName` 与 `url`），也支持清空仓库地址。原有使用 GitHub `raw` 默认仓库的 Venera 缓存与账号，在切换至 jsDelivr CDN 默认源后可继续直接使用。应用按需下载图源 JS，并在首次运行时从 GitHub 下载经校验的 Venera Prime SDK；自定义仓库请仅选择可信来源。
- **按源能力动态展示与源间共用能力**：各 Venera 配置源共用一套统一的独立账号、收藏夹（按源支持文件夹）、标签、搜索历史、多选批量导入及单独图源设置，所有数据按源严格隔离。选中图源后按其声明开放 **ID** 与 **链接** 录入、**分页** 及 **章节** 选择；配置 `search.enableTagsSuggestions` 的图源可使用本地 EhTagTranslation 联想（支持手动输入），并按 `search.onTagSuggestionSelected` 的语法拼接查询，标签库可在应用设置中更新。
- **画质选项**：工作台按图源配置展示全部真实画质名称与取值，并非固定两档（例如 HotManga/拷贝漫画为 800、1200、1500 三档，自定义仓库按脚本声明）。主页已提供的画质选择只保留在首页工作区，图源设置不再重复展示，保留其它图源选项与各账号各自取值；已入队任务沿用入队时档位。
- **归档规格浏览（`comic.archive`）**：仅在图源实现 `comic.archive` 时，才可浏览该图源提供的归档规格与收费提示，并可交给 H@H 自行处理；未实现该接口的图源不会提供此项，不要将其与官方 `ehentai` 源的内置归档下载混淆。

### 官方配置中的 `ehentai` 图源

在官方 Venera 配置仓库中选择 **`ehentai`** 即可使用完整的 E-Hentai / ExHentai 站点能力。**以下站点能力仅适用于官方 `ehentai` 源，并非所有 Venera 图源通用**：

- **画廊 ID（`gid/token`）、链接与批量导入**：画廊由数字编号 `gid` 与校验令牌 `token` 共同标识，对应 `https://e-hentai.org/g/<gid>/<token>/` 或 `https://exhentai.org/g/<gid>/<token>/`。
  - 按 **ID** 录入时需填写完整的 `gid/token`（如 `1234567/abcdef1234`；缺少 `token` 无法定位画廊）。
  - 按 **链接** 录入时支持单条或多行批量导入画廊链接（`/g/<gid>/<token>/`）与 `/s/` 图片页链接。
- **直下与归档通道**：App 主页仅提供显式的 **直下** 与 **归档** 两种模式，自动回退模式与归档自动来源仅保留给 CLI 与已入队历史任务。
  - **直下**：可选 `原图` 或 `重采样 1280px`。
  - **归档**：直接在主页选定 **AAH**（支持配置密钥池，可按需刷新单个或全部密钥余额）或 **官方归档**，各自可选 `原图归档` 或 `重采样归档`，并直接调节 1–16 路归档并发线程（AAH 重采样需服务端支持，不支持时会直接报错）。
- **预览、标签、日文原题、封面与校序**：支持 **下载前预览 / 站点确认**、元信息封面以及通用 **合成前校序**；默认显示图源提供的日语标题、中文标签（基于 EhTagTranslation 汉化，无翻译保留原词）及个人标签高亮。

### 本地图片文件夹（独立离线合成）

- 无需启用任何在线图源或登录凭据，仅读取当前层图片按文件名自然排序且不改写原图。可选读取同层不区分大小写的 `ComicInfo.xml` 元数据（`Title` 缺失或为空时回退为当前文件夹名，页数以实际图片数为准），校序后合成 PDF 并可同时导出 CBZ。
- 桌面端使用系统目录选择器；Android 端默认在应用内全屏浏览可访问目录并在底部确认（本地导入、输出与缓存三处入口共用），其他文档提供方可经系统选择器导入并暂存其图片。
- 本地文件夹没有下载画质选项，**PDF 规范化**是独立的导出设置，与下载画质无关。

### 统一账号管理、旧账号迁移与隔离

- **全部走统一 Venera 账号页面**：图形应用中所有在线图源（含官方 `ehentai`）的账号都在统一账号页面维护，各图源支持多账号管理，可随时改名、启用或停用、清除凭据及切换当前账号，并分别保存各自的源级配置与选项取值。
- **旧原生账号迁移与历史队列**：旧版原生 E-Hentai 账号可在统一账号页面按需**手动逐个导入**到 `ehentai` 图源；已存在的历史任务队列仍可继续下载、续传或封装，无需重新入队。
- **严格隔离与任务固定账号**：不同图源的登录态、会话凭据、收藏夹、搜索历史与源级设置完全隔离，**账号不会自动共享或提供给其他图源**。任务在入队时固定绑定当前选定账号，后续切换、停用、修改或清除账号均不影响已入队任务。
- **登录方式与可用性边界**：支持图源声明的表单、Cookie 与网页登录。应用内默认网页登录由 Android 系统 WebView、Linux WebKitGTK 4.1（或 4.0）与 Windows WebView2 运行时支撑（桌面使用应用拥有的网页窗口），内置浏览器仅提交给当前选定图源的选定账号，按图源实现支持 `checkStatus`、`onLoginSuccess`、Cookie 与同源 `localStorage`（并非所有图源都具备这些能力）。也可明确改用外部系统浏览器（平台不可用时亦可手动选择外部），登录后需回到应用按页面导入会话或填写图源字段，不保证自动读取外部浏览器或本地存储。其中，官方 Picacg 表单登录除遇 TLS 连接或证书异常会提示对应主机外，站点返回错误时也会按失败原因分类并显示 HTTP 状态与可用站点错误码，必要时可直达「图源设置」核对 API 地址或在账号卡片检查「独立代理」；官方 WNACG 默认走应用内浏览器登录，可在原页手工完成验证码与登录后自动观察识别或点「完成登录」验证，也可改用外部浏览器粘贴完整 Cookie 值。本项目**未逐站登录验证所有站点账号，也不宣称每个图源均已验证**，可用性取决于网络、站点策略与图源脚本版本。
- **图源测试、账号检查与登录入口**：所有图源（含官方 `ehentai`）的工作台均提供「测试图源」；其他源每张账号卡片提供「测试账号」，官方 `ehentai`（EH）每张账号卡片提供「账号检查」（校验该卡账号而非当前选中账号，并可查询余额），另提供刷新 `igneous`；账号均通过单一登录入口完成表单或网页登录，仅 EH 支持专用 Cookie 导入。
- **Venera 图源设置** 图源设置按账号独立保存。官方 `ehentai` 的两项可选设置 `ehevent` 与 `hvevent` 均默认关闭。开启 `ehevent` 后，在常规搜索、收藏夹或图集详情请求时按账号每个 UTC 日检查一次 EH 新闻页，若站点实际返回奖励消息则予以显示。开启 `hvevent` 后，仅在图集详情出现实际遭遇时显示「打开」操作，且仅在用户点击后打开 HentaiVerse。JM 与 Zaimanhua 的自动签到在启用且已登录时，于使用对应图源期间按各自图源定义的日期执行。JM 手动签到会显示站点给出的限制原因，自动签到对同一账号同一天的同类问题仅提醒一次。若返回 HTTP 200 空数据且无法确认签到结果，可前往 JM 官方客户端核对账号状态。

## 工作台操作与高级选项

**自适应布局与快捷录入**：主界面面向 360dp 手机竖屏、横屏短窗口及 1100dp+ 桌面宽屏提供自适应布局，桌面与横屏短窗口采用左栏图源输入配置、右栏惰性任务队列的双栏结构，窄屏采用单栏滚动视图。输入区支持单条或多行批量录入 ID 或链接、单主按钮提交及 `Ctrl/Cmd + Enter` 快捷键；通过搜索、收藏夹（含分页与文件夹）或章节列表多选批量导入的任务会自动复用主页当前的输出配置与选定账号。

**配置区与导出选项** 首页操作区下方的共享「导出设置」随时可见，默认输出 PDF，可选导出 CBZ、添加作品信息页（标题、作者、标签等）。开启「转换前确认」时，新在线任务会在下载前等待用户核对作品信息，关闭时跳过此步。在线任务还可另选「合成前校序」，调整顺序后再封装 PDF 或 CBZ，而本地文件夹会直接进入「合成前校序」。官方 ehentai 的直下/归档、尺寸、AAH 或官方服务、1–16 路归档并发均在图源面板配置，其他 Venera 图源按源能力显示画质。

**后台队列与结果处理**：采用按需构建的 `SliverList.builder` 惰性队列承载数百个活动或历史任务，支持状态筛选、多选批量暂停/继续/取消/删除及单任务控制。下载阶段展示页数/字节与实时速率，PDF 合成阶段实时展示已处理图片数与百分比进度，并在封装阶段支持取消与删除。配合系统通知、桌面托盘与 Android 前台任务，队列可在后台持续执行。导出完成后，桌面端可直接打开 PDF 或 CBZ，Android 端支持调用系统分享；取消、清空与删除任务均保留破坏性操作确认语义，删除时可勾选是否同步删除本地缓存与输出文件。

**高级选项**：
- **PDF 规范化与兼容转换**：独立于下载画质的导出设置，默认按主流图片尺寸等比例规范化并保留横竖方向与宽高比，也可关闭以保留原图尺寸；自动将非 JPEG、灰度图及兼容性风险图片转为标准 RGB JPEG；支持元信息封面、在「设置 → 标签翻译」中更新本地 EhTagTranslation 标签库（用于官方 `ehentai` 封面汉化及配置 `search.enableTagsSuggestions` 的图源搜索联想）与彩色 emoji 字体缓存。
- **AAH 密钥与缓存策略**：支持配置 AAH 密钥池（归档额度按每秒 1 GP 自动恢复，无需签到）、断点续传以及“转换完成后清除缓存”，成功项自动清理，失败与未完成任务保留断点，输出文件位于缓存目录内时跳过清理。
- **多本并发与适用范围（含 Android）**：在「设置 → 下载与 PDF」调整 **同时下载任务** 与 **同时封装任务** 并按常规保存即可在 Android 上同时处理多本，无需额外开关；**同时封装任务** 在 Android 端按设备内存与 CPU 动态限额（常见上限为 2 或 4，低内存设备锁定为 1；桌面端上限为 16），多本独立图集共用有限的转码 worker 池，单本内转码与多本封装均受该池约束；**单任务图片并发** 同时适用于官方 `ehentai` 直下与其余 Venera 图源的图片请求，有状态的图源钩子仍按顺序处理。
- **网络、源级隔离与界面设置**：支持全局代理、按图源启用直连（所选图源可使用加密 DNS 并在支持 ECH 的域名启用 ECH，内置阿里公共 DNS、腾讯 DNSPod、360 安全 DNS、AdGuard DNS（无过滤）、Cloudflare、Google、Control D（无过滤）、Cisco OpenDNS（标准）、Wikimedia DNS 与 CleanBrowsing（安全过滤），支持自定义 HTTPS DoH、可选引导 IP 与 DNS 测试，未开启自动切换连接时固定直连并绕过全局代理，账号独立代理优先，浏览器登录使用系统网络）、各图源多账号与隔离设置、自定义或清空 Venera 图源仓库地址、分级日志、手动缓存清理，以及日间/夜间/跟随系统、动态取色和自定义主题色。同时开启“自动切换连接”与图源直连后，访问 E-Hentai/ExHentai 官方站点域名时，若所选加密 DNS 不可达、缓慢或返回不可用线路，应用可通过 HTTPS 向 Cloudflare 或 Control D 查询该域名。备用解析或线路不可用时，会尝试使用按原域名验证 TLS 的内置站点地址。关闭“自动切换连接”时，自定义 DNS 固定仅使用所选解析器，阿里公共 DNS、腾讯 DNSPod 和 360 安全 DNS 仍保留原有图源备用解析。所有查询均保持 TLS 校验，DNS 测试仅检测所选解析器。此外，“网络与请求”提供独立且默认关闭的“EhViewer 画廊直连”开关，用于官方 E-Hentai / ExHentai 画廊连接，不影响“图源直连”中 EH 图源的勾选。手动配置的账号独立代理或全局代理优先于此项。未手动设置代理时，关闭“自动切换连接”固定使用“EhViewer 画廊直连”，开启时若 VPN 接管本应用（不含已排除 EH To PDF 的 VPN）或系统代理能连接该站点，则通过系统网络访问官方域名，否则直接使用 EhViewer 直连。EhViewer 无法建连且同时在“图源直连”中勾选 EH 项时，可回退至所选 DoH 线路。内置浏览器登录仍使用系统网络。

**自动切换连接**（默认关闭）可在「设置 → 网络与连接」独立开启（未开启图源直连也生效）。开启后，若 VPN 接管本应用（不含已排除 EH To PDF 的 VPN）或系统代理能连接该站点，则通过系统网络正常访问。否则，启用“EhViewer 画廊直连”时符合条件的 E-Hentai / ExHentai 连接直接走 EhViewer（若同时开启 EH DoH，仍先走 EhViewer，建连失败再回退所选 DoH），“图源直连”中其余所选图源与仅开启 DoH 的 EH 连接即使站点原本可达也会直接走所选 DoH/ECH，未选中的其他图源仍走普通系统网络。已手动设置的账号与全局代理始终优先。关闭时，已启用的所选直连图源以固定直连使用加密 DNS/ECH 并绕过全局代理。

## 下载模式

以下下载与回退模式仅适用于官方配置中的 **`ehentai`** 图源及 CLI 的 E-Hentai / ExHentai 流程（不适用于其他 Venera 图源）。App 界面只提供显式的 **直下** 与 **归档（AAH 或官方）**，不再展示自动模式与归档自动来源。CLI 与已入队的历史任务仍完整保留历史自动行为。

| 模式 | 适用范围 | 实际顺序 | 说明 |
|---|---|---|---|
| 直下 | App (`ehentai`) / CLI | 直下 | `resample` 下载 1280px 重采样，`original` 优先原图并在站点限制时允许降级 |
| 归档 / 来源 AAH | App (`ehentai`) / CLI | AAH | 遵循原图或重采样选项且不回退，便于得到准确的密钥或地址错误，重采样需服务端返回含尺寸段的归档地址否则报错 |
| 归档 / 来源官方 | App (`ehentai`) / CLI | 官方归档 | 遵循原图或重采样选项且不回退，可能消耗 GP |
| 自动 | 仅 CLI 与已入队历史任务 | 直下重采样 → AAH 原图 → 官方原图归档 | 历史兼容模式，App 界面已移除。优先使用成本较低的通道，官方归档为最后手段并可能消耗 GP |
| 归档 / 来源自动 | 仅 CLI 与已入队历史任务 | 所选 AAH 归档 → 所选官方归档 → 直下 | 历史兼容来源，App 界面已移除。AAH 与官方归档均遵循所选原图或重采样选项，AAH 不支持重采样地址时自动回退 |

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
flutter build apk --release --split-per-abi --no-tree-shake-icons

# 在仓库根目录运行；自动构建 Linux release 并封装 AppImage
./scripts/build_appimage.sh
```

AppImage 输出到 `app/build/linux/EH-To-PDF-<版本>-Linux-x86_64.AppImage`。APK 输出到 Flutter 默认的 `app/build/app/outputs/flutter-apk/`，包含 `app-arm64-v8a-release.apk`、`app-armeabi-v7a-release.apk` 和 `app-x86_64-release.apk`，请按设备架构选择其中一个安装。发布归档安装包保留在仓库外，位于系统下载目录下的 `eh2pdf/releases`。

本地源码构建 Flutter 和 Dart CLI 需要 Go+cgo、稳定版 Rust/Cargo、C/C++ 工具链、CMake 3.22+ 与 Ninja。Windows 平台的 cgo 使用对应架构的 MinGW-w64 GCC（可通过 `CC` 设置），Rust 使用 MSVC。Android 平台需要 Android NDK 并执行 `rustup target add aarch64-linux-android armv7-linux-androideabi x86_64-linux-android`。在开发机准备好上述工具后，Dart 构建钩子会自动编译并打包每个平台的原生库，首次拉取锁定的依赖需要网络。

构建 `ech_http` 原生 ECH 传输需要 CMake 3.22+ 和 Ninja。首次构建时需访问 GitHub Releases，用于下载并校验目标架构的依赖。

Android release 签名前，复制 `app/android/key.properties.example` 为 `app/android/key.properties` 并填写仓库外部的 keystore 信息。不要提交签名文件或口令；丢失发布 keystore 后无法用同一签名升级已安装应用。

某些共享文件系统不支持 Flutter 插件使用的符号链接。遇到 `.plugin_symlinks` 错误时，将仓库同步到 ext4、NTFS 等原生文件系统后再构建。

### 命令行客户端

CLI 仍按旧版 E-Hentai / ExHentai 模式运行，不涵盖图形客户端的 Venera 配置源界面，继续兼容旧配置字段与 `--mode auto` 等历史自动回退模式。

```bash
dart pub get
dart run packages/eh2pdf_cli/bin/eh2pdf.dart --help

dart run packages/eh2pdf_cli/bin/eh2pdf.dart accounts
dart run packages/eh2pdf_cli/bin/eh2pdf.dart accounts add --name demo  # 交互输入 Cookie（无回显）
dart run packages/eh2pdf_cli/bin/eh2pdf.dart accounts test
dart run packages/eh2pdf_cli/bin/eh2pdf.dart keys add --label AAH
dart run packages/eh2pdf_cli/bin/eh2pdf.dart keys refresh
dart run packages/eh2pdf_cli/bin/eh2pdf.dart tags update

dart run packages/eh2pdf_cli/bin/eh2pdf.dart convert \
  'https://e-hentai.org/g/<gid>/<token>/' \
  --mode direct --size resample --cbz
```

添加 AAH 密钥时省略 `--key`（如上方 `keys add --label AAH`）：在交互终端中会无回显读取密钥，通过管道输入时则从标准输入读取一行；旧版 `--key` 参数仍继续兼容，日常建议省略以减少密钥留在命令历史或进程参数中的风险。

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

正式版 `config.json` 为认证加密文件，请勿手工编写或直接编辑明文 JSON；配置、图源账号与密钥请通过应用内界面或已提供的 CLI 命令维护。若本地已有旧版配置，程序会在首次加载时自动迁移为加密格式；原生 CLI 账号与密钥继续与此前兼容，图形客户端中官方 `ehentai` 图源的 Venera 账号可在统一账号页按需单独导入旧原生账号。

配置保存采用临时文件替换，POSIX 平台尽力将文件权限设为 `0600`。运行日志会先脱敏再加密持久化存储，避免写入 Cookie、密钥或完整授权请求头。设置里的日志等级在保存后仅控制新日志的最低写入阈值，运行日志页的搜索和等级筛选只用于查看或复制历史记录，不会改变已保存日志。

### 敏感数据加密与密钥保管

- **加密范围与算法**：项目配置（`config.json`）、账号 Cookie/会话、脚本设置/API Key、代理凭据、含密钥任务以及下载缓存中的恢复链接均采用 **AES-256-GCM** 认证加密持久化保存，不以明文落盘。
- **历史数据首次迁移**：启动加载旧版本遗留的配置、任务数据或缓存恢复链接时，程序会自动检测并在首次加载时升级迁移为加密持久化格式。
- **平台密钥保管**：
  - **Android**：使用 **Android Keystore** 保管密钥。
  - **Windows**：使用 **Windows 当前用户 DPAPI** 保护密钥。
  - **Linux**：优先使用 **Linux Secret Service**（系统密钥环）；当环境中没有可用密钥环时，可在首次使用时设置至少 **10 个字符**的**主密码**（通过 **Argon2id** 派生密钥）。
- **已有密钥不可用时的保护**：若本地已存在加密数据但原有密钥当前不可用（如系统密钥环未解锁、服务异常或未输入正确主密码），程序**不会**自动重置密钥或覆盖现有加密数据；需先**解锁原密钥环**或**输入原主密码**后才能恢复访问。主密码或原解锁密钥一旦丢失，已加密数据无法复原或找回，请妥善保管。
- **CLI 共用与配置迁移**：桌面端应用与 **CLI 共用同一套解锁凭据**与配置数据。复制或迁移加密后的配置与任务数据时，必须保留对应的**原解锁凭据**（对应平台的原密钥保管凭据、原系统密钥环或原主密码），否则无法解密其中的加密数据。
- **网页登录数据边界**：应用内的临时网页登录窗口退出后会清理临时数据；若改用外部系统浏览器登录，外部浏览器自身的数据由浏览器保管。
- **普通输出文件不受影响**：加密仅覆盖上述项目配置、含密钥任务与缓存恢复链接；已下载的**普通图片**以及生成的 **PDF / CBZ** 文件不会被加密，仍可正常打开。

## 项目结构

```text
eh2pdf/
├── app/                        Flutter 客户端与平台集成
├── packages/eh2pdf_core/       不依赖 Flutter 的解析、下载、任务、PDF/CBZ 核心
├── packages/eh2pdf_cli/        复用 core 的命令行入口
├── scripts/build_appimage.sh   Linux AppImage 构建脚本
├── scripts/generate_icons.py   应用图标生成脚本
├── AGENTS.md                   AI 代理与开发协作说明
└── README.md                   项目概览与使用说明
```

运行时主链路：

```text
Flutter UI → CoordinatorHost → Coordinator isolate
                              ├─ async 网络下载
                              ├─ 归档解包 isolate
                              └─ PDF/CBZ 封装 isolate 池 → 输出文件
```

Go 提供普通 HTTP/HTTPS 网络传输与连接池，各站点账号、队列和路由由 Dart 维护，特定 TLS 和系统内置网页登录继续按平台实现。Rust 用于加速 PDF 正文图片处理、写入以及 AES 加密，封面排版和按序进度仍由 Dart 负责。

核心库是业务规则的唯一实现，App 与 CLI 不应各自复制下载、回退或 PDF 逻辑。具体行为以源码与对应测试为准。

- 任务状态机见 [packages/eh2pdf_core/lib/tasks/coordinator.dart](packages/eh2pdf_core/lib/tasks/coordinator.dart)
- 下载模式与回退见 [packages/eh2pdf_core/lib/download/manager.dart](packages/eh2pdf_core/lib/download/manager.dart)
- UI 与 worker 边界见 [app/lib/state.dart](app/lib/state.dart) 和 [app/lib/workers/coordinator_host.dart](app/lib/workers/coordinator_host.dart)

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

## 参考与许可

项目借鉴了 [JHenTai](https://github.com/jiangtian616/JHenTai) 的 E-Hentai 工作流，以及 [Seal](https://github.com/JunkFood02/Seal) 的部分视觉和下载配置交互；归档服务来自 [Archive at Home](https://archive-at-home.org/)，标签翻译数据来自 [EhTagTranslation](https://github.com/EhTagTranslation/Database)。完整第三方组件许可可在应用“设置 → 关于 → 开源软件 / 软件许可”中查看。

本项目授权许可请参阅仓库根目录下的 LICENSE 文件，相关第三方依赖与资源的授权说明请参阅项目内对应的第三方许可声明。

# EH To PDF × JHenTai 历史功能审计

> 文档性质：历史决策记录，不是当前实现规范。
>
> 整理日期：2026-09-05；对应 EH To PDF `1.7.5+13`。

## 1. 为什么保留这份文件

本文件最初用于逐项比较 [JHenTai](https://github.com/jiangtian616/JHenTai) 与 EH To PDF，并为早期重写确定优先级。它记录了若干设计的来源，因此仍有助于理解项目演进。

旧版审计包含临时克隆目录、个人工作区绝对路径、易漂移的源码行号，以及已经实施完成的“待办”。这些内容会让维护者或 LLM 把历史判断误当成当前事实，所以现已改写为稳定的功能级决策记录。

当前信息可信度顺序：

1. 可执行源码与测试；
2. [DESIGN.md](DESIGN.md)；
3. [README.md](README.md)；
4. [PLAN.md](PLAN.md)；
5. 本历史审计。

若本文件与当前实现不一致，不应直接“按 JHenTai 对齐”；应先从当前源码确认行为，再决定是否提出新的设计变更。

## 2. 借鉴边界

JHenTai 是功能完整的 E-Hentai 客户端，EH To PDF 是以“下载图廊并生成 PDF/CBZ”为中心的转换工具。两者目标不同，因此这里的“借鉴”指复用经过验证的协议理解、异常语义或交互原则，不代表复制其整体架构。

EH To PDF 保持以下独立选择：

- 业务核心使用不依赖 Flutter 的纯 Dart 包，同时服务 App 和 CLI。
- 配置与任务使用 JSON 文件，不引入 JHenTai 的完整数据库模型。
- 队列使用面向转换流程的 `TaskState`，不复制阅读器/图库管理状态。
- 多任务按 FIFO 和账号租约调度，不复制优先级与分组系统。
- 仅支持 Archive at Home 和官方归档，不集成已经不需要的其他 bot 服务。
- UI 借鉴交互层级，但采用 EH To PDF 自己的 Material 3 自适应设计。

## 3. 功能对照与最终决策

| 功能域 | JHenTai 提供的参考 | EH To PDF 的最终决策 | 当前入口 |
|---|---|---|---|
| Cookie | 三字段解析、无效哨兵值、剪贴板兼容格式 | 采用三字段与完整 Cookie；保留更简单的模型 | `models.dart`、`accounts_page.dart` |
| 账号校验 | 登录态、论坛资料、ExHentai 权限检查 | 采用登录与 EX 权限探测；错误对话框必须可关闭 | `client/account.dart`、`accounts_page.dart` |
| HTTP 会话 | Cookie、代理、错误页识别和请求重试 | 使用共享 Dio 会话、显式 UA、代理和类型化错误 | `client/session.dart`、`client/retry.dart` |
| 域名前置 | IP 轮询、Host 头和失败拉黑 | 曾实现，后从设置移除；读取旧配置时强制关闭 | `models.dart`、`client/fronting.dart` |
| 限速 | 并发执行器与速率限制 | 使用账号级最小间隔、随机抖动和账号租约 | `client/limiter.dart`、`coordinator.dart` |
| URL | 画廊 URL 识别 | 扩展支持 EH/EX 画廊和 `/s/` 图片页，经 gtoken 回查 | `parser.dart`、`client/eh.dart` |
| 元数据 | gdata 与详情页解析 | gdata 优先、HTML 兜底；保留日语标题和标签样式 | `client/eh.dart`、`models.dart` |
| 直下 | 图页解析、原图/重采样、509/HTML 错误语义 | 采用尺寸选择、错误分类、重解析、哈希和缓存复用 | `download/direct.dart`、`error_page.dart` |
| 重试 | 排除取消、按阶段区分重试 | 采用共享瞬态错误判定；控制信号不参与失败回退 | `client/retry.dart`、`download/manager.dart` |
| 官方归档 | archiver 表单、准备页与真实下载链接 | 采用原图/重采样归档、轮询、`.part` 续传 | `download/official_archive.dart` |
| AAH | parse、余额、Bearer、密钥轮换 | 采用 AAH 密钥池、冷却、任务专属链接状态与续传 | `download/aah.dart`、`keypool.dart` |
| 归档页序 | 归档解包与页面落盘 | 不依赖 ZIP 条目顺序，按文件名页码排序并统一编号 | `download/unpack.dart` |
| 图片缓存 | 已完成页面复用 | 增加 SHA-1 清单、尺寸模式隔离和 `.part` 断点 | `download/manifest.dart`、`direct.dart` |
| 任务队列 | 暂停、继续、取消与删除语义 | 采用持久化状态机、预览确认、批量操作和两段式调度 | `tasks/coordinator.dart` |
| 删除语义 | 删除任务 / 同时删除图片 | 采用二选一确认；默认不删除缓存和产物 | `confirm_dialog.dart`、`coordinator.dart` |
| 站点导入 | 收藏、搜索、缩略图和标签 | 收藏与搜索分离、无限滚动、日语搜索标题和批量入队 | `browse_sheet.dart`、`client/eh.dart` |
| 标签 | EhTagTranslation、联想和 My Tags 高亮 | 使用内存 JSON 数据库、中文联想、颜色与投票状态 | `tags/`、`client/mytags.dart` |
| 标题 | 日语原题偏好 | 默认优先日语标题；搜索结果也优先 `title_jpn` | `models.dart`、`coordinator.dart` |
| 封面 | 详情封面和元数据展示 | 生成 PDF 文本封面，尺寸严格跟随第一张图 | `pdf/cover.dart`、`pdf/build.dart` |
| 平台任务 | Android 前台下载、桌面通知 | 采用 Android dataSync 前台任务、三端通知和桌面托盘 | `platform/services.dart`、`main.dart` |
| 设置交互 | 文件选择、确认框、持久化 | 采用系统目录选择器和 JSON 配置；未保存离开时询问 | `settings_page.dart`、`config.dart` |

表中路径相对于 `packages/eh2pdf_core/lib/` 或 `app/lib/`。精确文件导航请使用 [DESIGN.md](DESIGN.md) 的“按需求定位文件”。

## 4. 影响当前实现的关键借鉴

### 4.1 Cookie 与账号

采用 `ipb_member_id`、`ipb_pass_hash`、`igneous` 三字段，并接受 `k=v` 与 `k: v` 文本。`0`、`null`、`mystery`、`deleted` 等无效值不能被误判为有效凭据。完整 Cookie 仍可作为兼容输入。

借鉴的是凭据语义，而不是账号存储架构。EH To PDF 将配置写入受限权限的 JSON 文件，且不应在日志中记录凭据。

### 4.2 下载错误不是同一种错误

站点可能返回 509 配额图、HTML 错误页、失效 token、死 H@H 节点、TLS 中断或普通超时。早期实现将这些错误都视为“下载失败”，会导致无效重试或错误回退。参考 JHenTai 后，当前实现区分：

- 可在同一请求层重试的瞬态网络错误；
- 需要重新解析图页的 URL/token 错误；
- 应暂停单任务或全部任务的站点限制；
- 可交给下载模式继续回退的来源失败；
- 必须立即终止回退链的暂停/取消控制信号。

这一分类是当前下载可靠性的基础，不能用一个宽泛的 Dio 重试拦截器替代。

### 4.3 原图与重采样必须进入缓存身份

JHenTai 默认下载重采样图，并允许选择原图。EH To PDF 进一步要求缓存清单记录尺寸模式：如果用户从 `resample` 切到 `original`，旧文件不能因“文件已经存在”而被错误复用。原图受站点限制时可以降级，但必须在来源和日志中可解释。

### 4.4 暂停不是重新创建任务

暂停运行中任务时，应中断在途请求、保存已完成页与 `.part`，并保留已确认的预览。继续时从同一任务恢复，不重新弹出确认，也不无条件重新申请归档。

AAH 恢复尤其要求保留任务专属 URL 和分片；旧链接失败后才重新 parse 一次。暂停和取消不能惩罚密钥，也不能跳到可能消耗 GP 的官方归档。

### 4.5 删除记录与删除文件是不同动作

删除队列记录是轻量整理；删除缓存和 PDF/CBZ 是破坏性操作。交互必须明确区分，并由用户选择。运行中删除先安全取消，在阶段边界完成清理。

### 4.6 标题、标签与封面形成统一元数据链

`title_jpn` 偏好、EhTagTranslation 和 My Tags 样式不只用于列表展示，还影响转前预览、文件名、PDF 元数据、封面和 CBZ。新增元数据字段时应检查整条链路，避免每个页面独立解析。

## 5. 明确未采用或已撤回的方案

以下内容曾在旧审计中被列为建议，但不是当前待办：

- 完整复制 JHenTai 的 GetX、Drift/SQLite、下载数据库或图库阅读器架构。
- 为任务增加 JHenTai 式数值优先级、下载分组和全局突发令牌桶。
- 集成 EhArBot 或 AAH check-in 等非核心服务。
- 使用固定尺寸对话框作为跨端默认方案；当前应优先使用响应式约束。
- 重新开放域名前置设置；该开关已经从产品界面移除。
- 把首页“自动”解释为 AAH 优先。当前自动模式是直下 → AAH → 官方归档。
- 把归档下载保存在单个内存状态且每次恢复重新申请。当前有磁盘分片和来源状态。

如果未来确实需要这些能力，应写入 [PLAN.md](PLAN.md) 并补充当前约束下的新设计，不能把本历史审计当作授权。

## 6. 与 Seal 的关系

Seal 不是本文件最初的代码审计对象。后续版本仅借鉴了 Seal 的首页信息层级、下载选项 bottom sheet、主题预览与 HCT 预设按钮。相关当前规范统一写在 [DESIGN.md](DESIGN.md) 的 UI 章节，不在这里重复维护。

## 7. 维护规则

- 本文件只在“参考来源或历史决策发生变化”时更新，不记录日常版本进度。
- 不写易漂移的外部源码行号、临时克隆路径或开发者机器绝对路径。
- 不维护当前测试数量、版本构建结果或待办清单；这些属于 [PLAN.md](PLAN.md)。
- 不复制下载回退表、任务状态机或 UI 尺寸规范；这些属于 [DESIGN.md](DESIGN.md)。
- 引用 JHenTai 时应说明是参考、采用、调整还是拒绝，避免“对齐”一词掩盖产品差异。

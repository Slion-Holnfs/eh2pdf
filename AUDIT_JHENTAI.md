# eh2pdf × JHenTai 代码审计报告

目标:为"按 JHenTai 实现方案重写 eh2pdf"提供逐功能域比对与重写优先级。
A = `/tmp/jhentai-app`(Flutter + GetX);B = `/home/rumia/Code/Code/Python/eh2pdf`(纯 Dart core + Flutter app)。
结论标注:`重写` / `已对齐` / `保留`。

---

## 1. Cookie 解析与校验

**JHenTai 关键实现**(`lib/src/utils/cookie_util.dart`)
- `parse2Cookies` L9-26:按 `;` 切分,按 `=` 切分,`Cookie(name,value)`;空串返回 `[]`。
- `parse2String` L28-30:`'${name}=${value}'.join('; ')`。
- `validateCookiesString` L32-40:正则 `r'ipb_member_id=(\w+).*ipb_pass_hash=(\w+)'`,两组非空且 `!= '0'` 才有效。
- `validateCookies` L42-46:按 name 取 `ipb_member_id`/`ipb_pass_hash`,同上判定。
- 剪贴板解析(`login_page_logic.dart` L74-87):`r'ipb_member_id[=:]\s?(\w+)'`、`r'ipb_pass_hash[=:]\s?(\w+)'`、`r'igneous[=:]\s?(\w+)'`(兼容 `k=v` 与 `k: v`)。
- igneous 哨兵值:`'null'/'mystery'/'deleted'` 视为缺失(L221/340/410/507)。

**我们现状一句话**:`models.dart` `EhCookie.parse`(L16-29)用同款 `k=v`/`k: v` 正则、id/hash `"0"` 判空、igneous 三哨兵置空,另有 `valid` getter 与 `toHeader`。

**建议**:`已对齐`。无需重写;保持 `rawCookie` 兜底 + `Account.cookieHeader` 优先 rawCookie 的设计(比 JHenTai 的 cookie jar 更简单,足够本工具用)。

---

## 2. 账号登录校验

**JHenTai 关键实现**
- Cookie 登录流程 `_handleCookieLoginNormal`(`login_page_logic.dart` L209-289):store `ipb_member_id`+`ipb_pass_hash` → 有 igneous 则 store + `useEXSite` → `requestHomePage()`(拿 `sk`)→ `requestForum(int.parse(memberId), profilePage2UserInfo)`;DioException 或 `userInfo==null` 时 `removeAllCookies()` + `invalidCookie`。
- `profilePage2UserInfo`(`eh_spider_parser.dart` L494-507):`document.querySelector('.pcen') != null` 返回 null(=未登录);否则取 `#profilename`(昵称)、`.home > b > a`(用户名)、`#profilename` 相邻 img(头像)。
- `requestHomePage`(`eh_request.dart` L310-313)= GET `EHome`;`requestForum`(L320-328)= GET `EForums?showuser={ipbMemberId}`。
- 密码登录 `_handlePasswordLogin` L138-207 → `loginPage2UserInfoOrErrorMsg`(`eh_spider_parser.dart` L50-65):以 `headers['set-cookie']` 长度 >2 判成功,从 set-cookie 抽 `ipb_member_id=(\d+);`、`ipb_pass_hash=(\w+);`。
- 免校验 `_handleCookieLoginWithoutVerification` L495-535(userName='EHUser');WebView 校验 L291-362(JS 查 `#userlinksguest` 判失败、`.home > b > a` 取用户名)。

**我们现状一句话**:`client/account.dart` `AccountChecker.check`(L27-93)GET `home.php` 后以字符串 `'uconfig.php'/'My Stats'/'Logged in as'` 判登录、`exhentai.org` 以 sadpanda 文案判权限,未解析论坛 profile 页取用户名/头像。

**建议**:`保留我们方案 + 小补强`。登录判定换成 JHenTai 更稳的 `showuser` + `.pcen` 判空作为第二信号,并把用户名提取从脆弱正则 `Logged in as...<a>` 换成 `#profilename`/`.home > b > a` 选择器(中优先级)。

---

## 3. HTTP 会话与请求头

**JHenTai 关键实现**(`lib/src/network/eh_request.dart` + `eh_consts.dart`)
- Dio `BaseOptions(connectTimeout: networkSetting.connectTimeout, receiveTimeout: ...)`(L56-59),默认 **6000ms/6000ms**(`network_setting.dart` L21-22)。
- `EHCookieManager`(拦截器,`eh_cookie_manager.dart`):默认 cookie `[Cookie('nw','1'), Cookie('datatags','1')]`(L14);`onRequest` 对 `networkSetting.allHostAndIPs` 主机塞 `Cookie` 头(L42-52);`onResponse` 吸收 set-cookie 并过滤 `__utmp`、`igneous=mystery`(L65-70, L78-88)。
- 域名前置(domain fronting,`eh_request.dart` L115-153):`extra['JHDF']={'host','ip'}`,把 path 的 host 换成 `RoundRobinIpProvider.nextIP`,并加 `host` 头;onError 把不可用 IP 拉黑 5 分钟(`eh_ip_provider.dart` L13-61)。
- 常量(`eh_consts.dart`):`EIndex/EHApi/EXApi/EHome/EArchive/ELogin/EForums/ELookup/E509ImageUrl/igneousCookieName` 等(L8-84);无显式 UA 常量(dio 默认 UA),代理走 `SocksProxy`(`proxy_util.dart`)。
- `_getWithErrorHandler/_postWithErrorHandler`(L958-1016)+ `_emitEHExceptionIfFailed`(L1040-1067,识别 sadpanda/ban/exceed-image-limit/server-error)。

**我们现状一句话**:`client/session.dart` `EhSession`(L14-32)自带 UA `eh2pdf/0.1 (personal use; throttled downloader)` + `headers()`;`client/eh.dart` `_opts`(L72-78)设 `followRedirects:false` + `validateStatus 200-399`,手动跟随 3xx 并逐步吸收 Set-Cookie(L174-193)。

**建议**:`保留我们方案`。手动跟随重定向 + 逐跳吸 cookie 比 JHenTai 的 dio 自动跟随更利于捕获中间 Set-Cookie,保留。域名前置/IP 轮询是 JHenTai 抗封锁特性,本工具(个人 PDF 化)非必需;如需对齐可加 RoundRobin IP 轮询(低优先级)。UA/Accept 头已显式化,优于 JHenTai。

---

## 4. 限速/节流

**JHenTai 关键实现**(`lib/src/utils/eh_executor.dart` + `download_setting.dart`)
- `EHExecutor`(改造 `executor` 包)支持 `concurrency` + `Rate`;令牌桶逻辑在 `_trigger()` L240-260:`gap = rate.period ~/ rate.maximum`,若 `gap > 自上次启动间隔` 则 `Timer(diff)` 推迟启动;`limitStart = now - period` 修剪已启动队列。
- 默认值(`download_setting.dart` L28-30):`downloadTaskConcurrency=6`(并发路数)、`maximum=2`、`period=Duration(seconds:1)`(即全局限速 2 次/秒)。`gallery_download_service.dart` L967/976 装配到 executor。

**我们现状一句话**:`client/limiter.dart` `RateLimiter`(L7-30)每账号最小间隔 `minInterval=3s` + 20% 抖动,`acquire()` 前置等待;`Account.throttleSeconds` 默认 3.0;`direct.dart` 另有 `pageDelayMs=800` 随机延迟。

**建议**:`保留我们方案`。每账号间隔+抖动更保守、实现简单,满足 PDF 化用途。若要与 JHenTai 一致的"突发友好"吞吐,可在 `Coordinator._pump` 层加一个 `Rate(max, period)` 令牌桶统一调度(中优先级)。

---

## 5. 重试机制

**JHenTai 关键实现**
- 统一使用 pub `retry` 包(`pubspec.yaml` `retry: 3.1.2`),签名 `retry(fn, {retryIf, onRetry, maxAttempts})`。
- 次数常量:`_maxRetryTimes=5`、`_maxRetryTimes4FetchImageHashes=3`(`gallery_download_task_runner.dart` L11-12);`_maxRetryTimes=3`(`gallery_download_service.dart` L114、`archive_download_service.dart` L55)。
- `retryIf` 统一排除取消:`e is DioException && e.type != DioExceptionType.cancel`;`onRetry` 记日志。
- 下载重试的特殊语义(L281-302):`retryIf` 额外排除 403(H@H 节点死亡,改走 re-parse)且要求 `speedComputer.getImageDownloadedBytes(serialNo) > 0`(未下到字节才重试)。
- 最终失败后的兜底:普通图重解析(`_reParseImageUrlAndDownload` L357-375,带 `reloadKey`)、原图直接重下(L349-354)、站点错误暂停(`_pauseOnSiteError`)。

**我们现状一句话**:`download/direct.dart` `_downloadOne`(L132-150)手写 `retries=3` + `2<<attempt`(2/4/8s)退避;`client/eh.dart` 的 metadata/gtoken/页面抓取无重试。

**建议**:`按 JHenTai 重写(轻量)`。落地要点:1) 引入共享 `retry()`(或直接依赖 `retry` 包)统一 `maxAttempts/retryIf/onRetry`;2) 给 gdata/gtoken/gallery-page/image-page 抓取分别加 `maxAttempts=3~5`、`retryIf` 排除 cancel;3) 下载重试按 JHenTai 语义:403 与 0 字节 → 停止重试转入 re-parse(非原图)或重下(原图)。见优先级清单(高)。

---

## 6. 图廊 URL 解析与规范化

**JHenTai 关键实现**(`lib/src/model/gallery_url.dart`)
- `tryParse/parse` L12-38:正则 `r'https://e([-x])hentai\.org/g/(\d+)/([a-z0-9]{10})'`;`isEH = group(1)=='-'`;构造器 `assert(token.length == 10)`;`url` getter 重建 `https://e(-x)hentai.org/g/$gid/$token/`。
- 只解析 `/g/` 画廊 URL;`/s/` 图页仅经 `imagePage2GalleryUrl`(`eh_spider_parser.dart` L561-567,取 `#i5 > .sb > a` href)间接获得,不做 gtoken 交换。

**我们现状一句话**:`parser.dart` `parseUrl`(L44-67)用 `_galleryRe`(`/g/{gid}/[0-9a-f]{10}`)+ `_pageRe`(`/s/{page_token}/{gid}-{n}`),返回 `ParsedUrl{sit,gid,token,pageNum,isImagePage}`,并在 `eh.dart` `_resolveToken`(L93-121)做 gtoken 交换。

**建议**:`已对齐`(我们为超集:额外支持 `/s/` + gtoken)。保留。差异:JHenTai token 用 `[a-z0-9]{10}`,我们用 `[0-9a-f]{10}`(大小写不敏感),EH token 为小写十六进制,两者等价,无需改。

---

## 7. 图廊元数据获取(gdata vs HTML)

**JHenTai 关键实现**
- gdata:`requestGalleryMetadata`(`eh_request.dart` L372-389)POST `EHApi`,JSON `{method:'gdata', gidlist:[[gid,token]], namespace:1}`。
- HTML 详情页:`detailPage2GalleryAndDetailAndApikey`(`eh_spider_parser.dart` L258-313)取画廊 URL(`#gd5 > p > a` href)、封面(`width:(\d+)px.*height:(\d+)px.*url\((.*)\)`)、`apikey`(`var apikey = "(\w+)"`)等;下载流程在 `gallery_download_service.dart` L512/926 用 `retry(...)` 拉 `(GalleryDetail, apikey)`。

**我们现状一句话**:`client/eh.dart` `metadata()`(L81-90)优先 gdata(`_metadataViaGdata` L124-153,`method:'gdata'/gidlist/namespace:1`),失败回退 `parseGalleryPage`(L281-309,解析 `<title>`、`/s/` 链接算 filecount、`/tag/` 取标签)。

**建议**:`已对齐`(gdata 一致;HTML 兜底更精简,未提 apikey/uploader/rating/posted)。若需更全元数据,可补 `#gd5 > p > a`、`var apikey` 两处选择器(低优先级)。gdata 已覆盖核心字段,保留。

---

## 8. 图页/原图 URL 提取与直下

**JHenTai 关键实现**
- 流水线(`gallery_download_task_runner.dart` L84-386):`parseImageHrefTask`(详情页 → 缩略图/页码范围)→ `parseImageUrlTask`(图页 → `GalleryImage`)→ `downloadImageTask`(下载 + 校验 + 置状态)。
- `imagePage2GalleryImage`(`eh_spider_parser.dart` L569-609):`#img` 的 `src`;509 检测 `url == EHConsts.EH509ImageUrl || EX509ImageUrl` → 抛 exceedLimit;从 style 取宽高;`f_shash=(\w+)` 取 imageHash;原图 href 从 `#i6 a[id]` 邻节点取 `originalImageUrl`;`reloadKey` 从 `return nl\('(.*)'\)` 取。
- 选 URL:`_downloadUrlFor`(L1540)`downloadOriginalImage ? (originalImageUrl ?? url) : url`。
- 逐图错误识别(`eh_image_exception_matcher.dart` L7-55):字节串包含 peak-hours 文案 / 超限 / `Invalid token`/`Invalid request`/`An error has occurred` → 映射 `pause`/`pauseAll`/`reParse`;空输入 → `blankImage`+reParse;无匹配 → `serverError`+pause。`downloadImageTask` L316-333:`contentType` 含 `text/html; charset=UTF-8` 时读文件字符串送 matcher。
- `DownloadStatus` 枚举(L1468-1475):`none/switching/paused/downloading/downloaded/downloadFailed`。

**我们现状一句话**:`download/direct.dart` `collectImagePages`(跨分页枚举 `/s/`)→ `extractImageUrl`(`img#img` 的 src)→ `_downloadOne`(.part + 3 次重试 + magic 探测扩展名),无 509 检测、HTML 错误页匹配、original-vs-resample 选择、reloadKey 重解析。

**建议**:`按 JHenTai 重写(最高价值)`。落地要点:1) `extractImageUrl` 识别 509 图(`https://ehgt.org/g/509.gif` / `https://exhentai.org/img/509.gif`)→ 抛"配额耗尽"暂停全部;2) 引入 `EHImageExceptionMatcher` 等价物:下载后若 `text/html` 则读字节做文案匹配 → `pause`/`pauseAll`/`reParse`;3) 支持 original/resample 双 URL 选择(`downloadOriginalImage` 开关);4) 403/死 H@H 节点 → 带 `reloadKey` 重解析图页再下。见清单(高)。

---

## 9. 归档下载

**JHenTai 关键实现**
- 状态机 `ArchiveStatus`(`archive_download_service.dart` L1293-1316):`needReUnlock(10)/paused(20)/unlocking(30)/unlocked(35)/parsingDownloadPageUrl(40)/parsedDownloadPageUrl(45)/parsingDownloadUrl(50)/parsedDownloadUrl(55)/waitingIsolate(58)/downloading(60)/downloaded(70)/unpacking(80)/completed(90)`;`ArchiveParseSource`(L1331)`official(0)/bot(1)`。
- 官方:`requestUnlockArchive`(`eh_request.dart` L843-859)POST `archiver.php` 表单 `dltype=org|res`、`dlcheck=Download Original Archive|Download Resample Archive`;`requestCancelArchive`(L861-869)POST `invalidate_sessions=1`;`downloadArchivePage2DownloadUrl` 解析下载页 URL,再 `putIfAbsent('start','1')`(L924-930);经 `j_downloader` 多 isolate 断点下载。
- Bot(`archive_bot_request.dart`):`EhArBotProtocol`(L123-179)`/balance` `/checkin` `/resolve`(POST apikey + `force_resolve`);`ArchiveAtHomeProtocol`(L185-248)`/api/v1/me/balance` `/api/v1/me/checkin` `/api/v1/parse`(Bearer + `X-Client: app/jhentai`)。常量(`archive_bot_consts.dart`):`defaultEhArBotServerAddress=https://ehbot-api.ntr.you`、`defaultArchiveAtHomeServerAddress=https://api.archive-at-home.org/jhentai`。
- 重试 3(`_maxRetryTimes=3`,L55)。

**我们现状一句话**:`download/official_archive.dart` `OfficialArchiver`(L36-79)同款 `dltype/dlcheck` 表单 + 3xx 跟随 + `PK` 魔数校验;`download/aah.dart` `AahClient`(L42-116)仅 AAH(`/api/v1/parse`、`/api/v1/me/balance`,Bearer + `X-Client: app/eh2pdf`),有 429/401/403 异常;无 EhArBot、无 checkin、无取消解锁。

**建议**:`保留我们方案 + 两处对齐`。1) 核对 AAH base URL:JHenTai 用 `https://api.archive-at-home.org/jhentai`(拼接后为 `.../jhentai/api/v1/parse`),我们用 `https://api.archive-at-home.org/api/v1/parse`(无 `/jhentai` 命名空间)——需按 AAH 文档确认正确前缀(中优先级);2) 可选补 EhArBot(`ehbot-api.ntr.you`)作为第二种 bot 源 + checkin(低);3) 官方归档补 `requestCancelArchive`(取消解锁,释放占用)可选。

---

## 10. 图片哈希/断点续传

**JHenTai 关键实现**
- imageHash:`imagePage2GalleryImage` 取 `f_shash=(\w+)`(L587),存 `GalleryImage.imageHash`;用于 JH2 服务器增量更新(`gallery_upgrade_migrator.dart`、`fetchImageHashesFromJHenTaiServer` L42-82,`maxAttempts=3`)。
- 增量:`processImage` L92 已 downloaded 即跳过;`tryLoadFromCacheInsteadDownload`(L377-385)命中缓存则 copy 免下。
- 续传:归档用 `j_downloader`(JDownloadTask `currentBytes` 续传);图片不续传(`downloadImageTask` 调 `ehRequest.download` 未传 `appendMode`,整图重下),仅靠"已完成跳过"。

**我们现状一句话**:`download/direct.dart` `_downloadOne`(L120-151)用 `.part` 占位 + 目标扩展名存在即跳过(断点=整图级),`magic.dart` 探测真实格式;无 imageHash、无 Range/append 续传。

**建议**:`保留我们方案`。imageHash 只服务于 JHenTai 自己的 JH2 服务器增量更新,本工具不需要。可选补真续传:图片用 dio `shouldAppendFile`+`Range` 头、归档由 `Uint8List` 全量内存改为流式落盘 + 续传(中优先级,大归档更稳)。

---

## 11. 路径管理与权限校验

**JHenTai 关键实现**
- `path_service.dart` L42-53 `getVisibleDir()`:Android→externalStorageDir、Windows/Linux→appSupportDir、否则 appDocDir;`tempDir` 等(L12-36)。
- `permission_util.dart` L7-30 `requestStoragePermission()`(`manageExternalStorage`+`storage`,macOS/Linux 跳过);L42-53 `checkPermissionForPath(path)`:写删探测 `JHenTaiTest` 文件判可写。
- `download_setting.dart` L99-108 `defaultDownloadPath = join(visibleDir,'download')`;`_ensureDownloadDirExists`。
- `download_path_resolver.dart` L17-40:标题清洗 `replaceAll(RegExp(r'[/|?,:*"<>\\.]'),' ')` + `maxFileNameBytes=200`;目录 `'{gid} - {title}'`;图片扩展名 `fullimg.php`→`jpg` 否则取 URL 后缀。

**我们现状一句话**:`config.dart` `configDirPath/dataDirPath`(L42-58,XDG + HOME 兜底 + `dirOverride` 移动端注入)、`downloadDir` 默认 cwd、`save()` 写 `chmod 600`(L92-105);无写权限探测、无存储权限申请、无标题清洗(输出文件名为 `{gid}.pdf`)。

**建议**:`保留我们方案`。XDG + `dirOverride` 优于 JHenTai 的 getVisibleDir 硬编码;`chmod 600` 保护 cookie 是加分项。移动端落地时按需补 `checkPermissionForPath`(写探测)+ Android 存储权限;标题清洗仅在"按标题建目录"时才有意义,可暂不引入(低优先级)。

---

## 12. 下载状态机/队列

**JHenTai 关键实现**
- `DownloadStatus`(L1468)`none/switching/paused/downloading/downloaded/downloadFailed`;`GalleryDownloadInfo implements Comparable`(L1543)。
- 优先级:`defaultDownloadGalleryPriority=4`(L115)、`_priorityBase=1000000000000000`(L126);`_computeGalleryTaskPriority`(L1037-1054)= `priority*_priorityBase` + `insertTimePriority*2000`(可选);`_computeImageTaskPriority`(L1056)= 前者 + `serialNo`。`EHExecutor.scheduleTask(priority, task)` 用 PriorityQueue 排序 + Rate 令牌桶。
- 分组:`group`(字符串)+ `renameGroup/updateGroupOrder`(archive 侧 L288-338)。
- 暂停/恢复:每步开头 `_taskHasBeenPausedOrRemoved`(L1069-1071)判 `DownloadStatus.paused`;每图库一个 `CancelToken`。

**我们现状一句话**:`tasks/coordinator.dart` `TaskState`(L38)`queued/running/awaitingConfirm/paused/done/failed/cancelled` + `stage` 字符串 + `pageDone/pageTotal`;`pause/resume/cancel/remove/clearAll/pauseAll/resumeAll`(L324-474);账号租约 `_leaseAccount`(L763-785,`_busyAccounts` 轮询);`jobs.json` 持久化 + 恢复(L869-913);isolate worker JSON 命令/事件协议(L940-1012)。无优先级/分组、无队列内令牌桶,FIFO。

**建议**:`保留我们方案`。coordinator 是面向"URL→PDF"定制的状态机,`awaitingConfirm`(转前预览)+ 页面粒度暂停 + 断点续传 + 账号租约都很贴合本工具。仅在需要"多图库并发调度 + 用户优先级 + 分组"时,才补 JHenTai 的 `_priorityBase` 数值方案 + `Rate` 令牌桶(低~中优先级)。

---

## 13. UI 确认框/选择器/设置持久化

**JHenTai 关键实现**
- 确认框 `EHDialog`(`widget/eh_alert_dialog.dart` L4-22):`AlertDialog(title, content, showCancelButton)`,`OK` 经 `backRoute(result: true)` 返回。
- 选择器:设置页用 `file_picker` 包选目录(如 `setting_download_page.dart` L344/360)。
- 持久化:`LocalConfigService`(Drift/SQLite,`configKey/subConfigKey/value/utime` 表);各 setting 类继承 `JHLifeCircleBeanWithConfigStorage`,以 `applyBeanConfig/toConfigString`(JSON)读写。

**我们现状一句话**:`app/lib/ui/confirm_dialog.dart` `showEhConfirm`(title/content/okText/danger 返回 bool,镜像 EHDialog)+ `showEhDeleteConfirm`(删除可选「同时删除已下载文件」复选框,镜像 JHenTai 长按菜单 deleteTask/deleteTaskAndImages 两项);`settings_page.dart` 用 `file_picker.getDirectoryPath`;`config.dart` JSON 文件 `~/.config/eh2pdf/config.json` + `Config.load/save`;另有 `browse_sheet`(收藏/搜索勾选入队,带封面缩略图)、`login_sheet`、`accounts_page`、`keys_page`、`browser_import_sheet`(浏览器 cookie 导入)。

**建议**:`已对齐`。确认框 + file_picker + JSON 配置三处等价。JHenTai 用 SQLite(更强、可事务/按 key 更新),我们用单 JSON 文件(更简单,够用)。保留我们的 JSON;若后续配置项激增或需原子按 key 更新,再考虑引入 drift(不必要,暂不)。

---

## 14. 暂停/恢复与删除语义(2025 修复轮)

**JHenTai 关键实现**
- 暂停/恢复:下载页暂停按钮直接调用 `downloadService.pauseDownloadGallery`,**不弹确认**(非破坏性操作);恢复同样直接 `startDownloadGallery`。进度保留由每图状态持久化(DB)承担,恢复后从既有图片续下。
- 删除:长按任务弹出 `EHContextMenuAction` 两项——`deleteTask`(仅删任务记录,`handleRemoveItem(gallery, false)`)与 `deleteTaskAndImages`(任务+已下载图片,`handleRemoveItem(gallery, true)` → `confirmDestructiveAction` → `downloadService.deleteGallery(deleteImages:)`)。多选删除 `handleMultiDelete` 同款确认。

**我们实现(已对齐)**
- `coordinator.dart` `ConvertTask.confirmed`:首轮转前确认后置 true 并持久化;`_run` 中 `requireConfirm && !confirmed` 才进入 `awaitingConfirm` → **暂停/恢复、应用重启不再要求二次确认**。
- 进度保留:`direct.dart` `downloadAll` 起始 `done = manifest.pages.length`(暂停/重启后从既有完成页数继续),复用缓存页不重复计数;`t.pageDone/pageTotal` 不因 resume 归零。
- UI 暂停/恢复(卡片按钮、全部暂停、批量暂停)不再弹确认框,与 JHenTai 一致。
- 删除:卡片/批量删除走 `showEhDeleteConfirm`(复选框「同时删除已下载文件」);`Coordinator.removeTask(deleteFiles:)` 删除 `cache/{gid}` 目录与 PDF/CBZ 产物(镜像 `deleteTaskAndImages`);运行中任务在阶段边界删除后一并清文件。

---

## 15. 标题语言偏好(移植 JHenTai SiteSetting.preferJapaneseTitle)

**JHenTai 关键实现**
- `site_setting.dart` `preferJapaneseTitle = true.obs`(默认 **true**);`convert_util.dart` L79:`preferJapaneseTitle.isTrue ? (japaneseTitle ?? rawTitle) : rawTitle`;解析层 `eh_spider_parser` `#gn`(罗马音/翻译标题)+ `#gj`(日语原版标题)。

**我们实现(已对齐)**
- `models.dart` `AppSettings.preferJapaneseTitle`(默认 true,json `gallery.prefer_japanese_title`);设置页开关「标题优先日语原版」。
- `GalleryMeta.withDisplayTitle(preferJapanese)`:preferJapanese 且 `titleJpn` 非空时以日语原版作为显示标题——任务卡/封面页/PDF 元数据/CBZ ComicInfo 统一生效(镜像 convert_util 语义);`parseGalleryPage` 补 `#gj` 提取(此前仅 `<title>`)。

---

## 16. 封面展示(确认窗口 + 收藏夹/搜索导入)

**JHenTai 关键实现**
- 封面 URL:`eh_spider_parser.dart` `detailPage2GalleryAndDetailAndApikey` L264-270:`#gd1 > div` style 正则 `width:(\d+)px.*height:(\d+)px.*url\((.*)\)`。
- 缩略图加载:收藏夹/列表页经 `eh_cache_manager`(flutter_cache_manager + Cookie 头)展示 `Gallery.cover`。

**我们实现(已对齐)**
- `eh.dart` `EhClient.extractCoverUrl`:优先 `#gd1 img[data-src/src]`,回退 JHenTai 同款 style 正则;coordinator 在元数据阶段顺带拉画廊页取封面,注入 preview 事件(`cover_url`)。
- `client/cover.dart` `CoverFetcher`:复用 `EhClient.buildDio`(同款代理/域名前置/TLS 豁免/Cookie/UA 栈)+ 进程内 LRU 缓存;`app/lib/ui/cover_image.dart` `EhCoverImage` 组件:确认窗口(PreviewSheet)展示画廊封面、BrowseSheet 列表项展示缩略图,失败显示占位图标。

---

## 17. EhTagTranslation 更新与版本(移植 JHenTai tag_translation_service)

**JHenTai 关键实现**
- `tag_translation_service.dart`:`downloadUrl`(jsdelivr 镜像)→ `ehRequest.download`(重试 5 次,onReceiveProgress 显示 MB)→ 解析 `head.committer.when` 作 timeStamp,与本地比对,相同则跳过并删临时文件;写入 SQLite。
- 设置页 `setting_preference_page.dart` `_buildTagTranslate`:刷新按钮(idle 态 `fetchDataFromGithub`)、成功态显示 `version: {timeStamp}`、失败态 `downloadFailed`、下载中显示进度;开关开启且未成功时自动拉取。

**我们实现(已对齐,按需裁剪)**
- `tags/db.dart` `TagDb`:下载官方 release 资产 `db.text.json.gz`(github releases/latest)→ gzip 解压 → 解析 `version`;缓存 JSON 附加 `updated_at`(更新时间)。
- 设置页「标签汉化 (EhTagTranslation)」区块:显示当前版本与更新时间、手动更新按钮(进度/成功/失败 SnackBar)、自动更新间隔下拉(从不/每天/每 3 天/每周/每两周/每月 → `tags.auto_update_hours`,默认 24)。
- `app/lib/services/tagdb_updater.dart`:启动后按间隔静默检查更新(镜像 JHenTai `doAfterBeanReady` 的启动拉取),失败不打扰用户。
- 说明:JHenTai 用 jsdelivr 镜像 + SQLite 全量 TagData(含 intro/links 供搜索),我们只需 ns:tag→中文名映射,故用 github release 官方资产 + JSON 缓存即可(数据同源 EhTagTranslation/Database)。

---

## 18. 并发与默认下载方式

**JHenTai 关键实现**
- `download_setting.dart`:`downloadTaskConcurrency = 6.obs`(默认 6),设置页滑杆可调;`downloadOriginalImageByDefault = false.obs`(默认下重采样图)。

**我们实现(按用户要求调整,非照搬默认值)**
- 并发:全局任务并发与直下图片并发默认 **4**、滑杆上限 **16**(`coordinator` clamp 同步放宽到 16;旧 clamp 为 8)。
- 默认下载方式:`ConvertOptions.mode` 默认 **direct**(直下图廊);主页模式下拉默认「直下」;CLI `--mode` 默认 `direct`。原「自动(AAH 归档优先)」仍可通过下拉/参数选择。

---

## 19. 搜索 tag 联想 / 列表标签 / My Tags 高亮(2025 第二轮)

**JHenTai 关键实现**
- 联想:`search_page_logic_mixin.waitAndSearchTags`(300ms 防抖)+ `tag_translation_service.searchTags`
  (token 化正则 `[-~]?(\S+?):"([^"]+)"?|[-~]?"([^"]+)"?|...`,按命名空间/键/汉化名打分,limit 100);
  点选插入 `ns:"key$" `(EH 精确匹配语法);中文命名空间经 `EHNamespace.findNameSpaceFromDescOrAbbr`
  反查(`chineseDesc`:作者/角色/原作/团队/…)。
- 列表标签:`_parseCompactGalleryTags`(`.gt` div,`title=ns:key`)与 `_parseExtendedGalleryTags`
  (`.gl2e > …` 深链选择器),从内联 style 提取 `color:#...` 与 `background:radial-gradient(#…,#…)`。
- 画廊页标签:`_detailPageDocument2Tags`(`#taglist` 的 `td_` div:namespace/key、
  class gt/gtl/gtw 置信度、锚点 class tup/tdn 投票状态)。
- 固定尺寸对话框:`eh_app_password_setting_dialog` 等用 UIConfig 固定 SizedBox 尺寸。

**我们实现(已对齐)**
- `tags/db.dart` `TagDb.searchTags`:末 token 解析(操作符/引号/`ns:key`/`$` 后缀),
  命名空间缩写直通 + 官方 rows 中文反查 + JHenTai `chineseDesc` 别名表(作者/画师/艺术家→artist…),
  键/汉化名前缀、包含四级打分,limit 50;`TagAutocomplete.insert` = `ns:"key$" `。
- `browse_sheet.dart`:搜索框 300ms 防抖联想面板(命名空间中文名·键 + 汉化名),点选按 token 区间
  替换插入;列表项显示封面 + 前 6 个标签 chip(汉化 + My Tags 颜色/▲▼投票),超出显示 +N。
- `eh.dart`:`parseGalleryEntries` 从条目容器提取 `.gt`(title=ns:key)标签与内联样式
  (JHenTai 同款正则),深链选择器兜底;`extractTagStyles` 解析画廊页 `#taglist` 的 `td_` div
  (颜色/背景/投票)→ preview 事件注入 → PreviewSheet chip 高亮。
- 添加账号/添加密钥对话框内容固定宽 400(JHenTai UIConfig 固定尺寸风格),
  输入文本长短不再影响对话框大小。
- 说明:JHenTai 联想走 SQLite LIKE + 搜索词频排序(tag_count 表);我们用内存 Map 四级打分
  (前缀优先),39k 标签实测 <1ms/次,足够本工具使用,不引入 SQLite 查询依赖。

---

## 20. 收藏夹封面 / My Tags 配置 / 版本号与转前预览开关(2025 第三轮)

**JHenTai 关键实现**
- 收藏夹列表项:封面缩略图位于标题左侧(gl2c 缩略图单元格);列表页 `.gt`
  div 携带 My Tags 内联颜色。
- My Tags 配置:`my_tags_setting` 拉取 mytags.php(`requestMyTagsPage`,
  EMyTags = `https://e-hentai.org/mytags`,`?tagset=N`)→
  `myTagsPage2TagSetNamesAndTagSetsAndApikey`(`#tagset_enable[checked]`、
  `#tagcolor`、`#usertags_outer > div` 的 `#tagpreview_/tagwatch_/taghide_/
  tagcolor_/tagweight_`);详情页 `_addColor2WatchedTags`:关注标签背景 =
  标签色 ?? 标签集色 ?? `ehWatchedTagDefaultBackGroundColor`(0xFF3377FF),
  文字色按 `estimateBrightnessForColor` 暗底亮字/亮底暗字。
- 版本显示:`setting_about_page` 用 `package_info_plus` 的
  `PackageInfo.fromPlatform()`(version + buildNumber)。
- 对话框固定尺寸:UIConfig 常量 SizedBox。

**我们实现(已对齐)**
- `client/mytags.dart`:`MyTags/WatchedTag` + `MyTags.parse`(JHenTai 同款
  选择器)+ `watchedForegroundFor`(亮度分支,默认 0xFF3377FF)。
  `EhClient.fetchMyTags()` 复用会话 cookie/限速器;coordinator 按账号
  缓存一次拉取,preview 标签优先内联样式、缺失时按关注配置补色
  (对应 `_addColor2WatchedTags`),注入 PreviewSheet 高亮。
- 收藏夹封面修复:`_listItemContainer` 增加 `<tr>` 回退(收藏夹行无 gtr
  类、gl2c/gl3c 为单元格类,原 gl 回退误取标题单元格导致 thumb=null);
  缩略图 URL 协议相对(`//`)归一化;BrowseSheet 列表项改为自定义行布局,
  封面在标题与标签左端,整行可点选。
- **CoverFetcher 自等待死锁修复**:`whenComplete(() => _inflight.remove(url))`
  箭头体返回被移除的 Future(=自身),`whenComplete` 会等待回调返回值 →
  永久挂起;改为块体丢弃返回值。实测修复后 ehgt 缩略图 31KB 秒取。
- 版本号:设置页「关于」区显示 `EH To PDF x.y.z+构建号`
  (package_info_plus 10.x,win32 ^6 与现有依赖兼容;9.x 仍依赖 win32 ^5
  会与 share_plus/file_picker 冲突)。
- 转前预览开关:`AppSettings.enablePreview`(默认 true,json `preview.enable`);
  coordinator 在 `requireConfirm && !confirmed && enablePreview` 才进入
  awaitingConfirm,关闭后「确认后开始」不再生效;设置页「图廊」区开关。

---

## 总体重写优先级清单

### 高(建议本轮落地)
1. **域 8 直下图页/原图错误识别与恢复**:509 图检测、HTML 错误页字节匹配(`EHImageExceptionMatcher` 文案→pause/pauseAll/reParse)、original/resample 双 URL 选择、reloadKey 重解析。正确性收益最大。
2. **域 5 重试机制统一**:引入共享 `retry(maxAttempts/retryIf/onRetry)`,给 gdata/gtoken/画廊页/图页/下载分别套次数(3~5)+ `retryIf` 排除 cancel;下载按"403/0 字节→重解析"语义。
3. **域 9 AAH base URL 对齐**:确认 `api.archive-at-home.org` 是否需 `/jhentai` 命名空间前缀,与 JHenTai/AAH 文档一致。

### 中
4. **域 2 账号校验补论坛 profile 解析**:`showuser`+`.pcen` 判空 + `#profilename`/`.home > b > a` 取用户名(更稳)。
5. **域 4/12 限速模型对齐**:coordinator 层加 `Rate(max,period)` 令牌桶(默认 2 次/秒 + 并发 6),替代/叠加每账号 3s 间隔。
6. **域 10 归档/大文件流式断点**:归档 zip 由内存 `Uint8List` 改磁盘流 + 续传;图片可选 `Range` 续传。

### 低(按需)
7. **域 3 域名前置/IP 轮询**:仅在用户反馈连接/封锁问题时引入 RoundRobin IP + host 头。
8. **域 11 路径写权限探测 + 标题清洗**:Android 存储权限 + `checkPermissionForPath` 写探测;若未来按标题建目录再加 `maxFileNameBytes` 清洗。
9. **域 12 优先级/分组**:仅当需要多图库并发调度优先级时才引入 `_priorityBase` 方案与 group。
10. **域 9 EhArBot 支持**:补 `ehbot-api.ntr.you` resolve/balance/checkin 作为第二 bot 源。

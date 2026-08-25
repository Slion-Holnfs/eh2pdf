# EH To PDF(eh2pdf)

E-Hentai / ExHentai 图廊转 PDF 的多端工具(Dart/Flutter)。
包名 `org.slion.eh2pdf`,图标取自仓库根目录 `icon.png`。

## 目标

- Windows / Linux / Android 三端客户端(Flutter)
- Dart CLI(命令行转换)
- 可选 headless 服务器(Web UI,NAS/远程场景)
- PDF 每页方向跟随图片(混合横竖页)
- 官方归档 + Archive at Home 第三方归档(多密钥自动切换)
- 封面页:标题 / 链接 / EhTagTranslation 汉化标签

## 当前状态:M2(进行中)

- [x] Dart workspace 骨架
- [x] URL 解析(E-H/EX、/s/ 图页链接,gtoken 换 token)
- [x] gdata 元数据 + 画廊页解析兜底
- [x] 账号校验(`accounts test`:登录态 + exhentai 权限)
- [x] 直下图廊(.part 断点续传、限速、多路并发)
- [x] Content Warning 插页自动跳过(nw cookie 会话管理)
- [x] PDF 组装(混合方向、JPEG 无损直嵌、元数据)
- [x] 端到端实测:画廊 URL 与 /s/ 图页链接均转换成功
- [x] 归档下载:官方 archiver + AAH 密钥池(余额快照/冷却/轮询切换)
- [x] 下载编排:auto 回退链(AAH → 直下)、zip 解包校验
- [x] WebP→JPEG isolate 池并行转码(实测 PDF 20.8MB → 5.2MB)
- [x] 封面页:标题/链接/元信息/汉化标签(双字体:拉丁走 Helvetica、中文走 CJK 字体,无缺字乱码)
- [x] EhTagTranslation 汉化库 + CBZ 导出(含 ComicInfo.xml 标准元数据)
- [x] 任务编排 coordinator:队列/状态机/账号租约/转前预览/取消/重启恢复
- [x] 收藏夹/搜索页解析(列表导入勾选入队)
- [x] Flutter 三端 UI:任务队列(批量 URL)/账号/密钥/设置/转前预览(M2)
- [x] Android 前台服务(dataSync)+ 三端系统通知 + 桌面托盘(M2)
- [x] 队列管理:暂停/继续(排队立即生效,运行中页面粒度生效,参考 JHenTai 逐图检查)、
      单任务删除、清空终态/全部、多选批量操作(暂停/继续/取消/删除)、全部暂停/继续;
      暂停/取消/删除均先弹确认框(镜像 JHenTai EHDialog),确认后立即执行
- [x] Linux AppImage 封装(appimage-builder,镜像 JHenTai CI 方案)
- [x] 账号页:cookie 三字段(ipb_member_id/ipb_pass_hash/igneous)、剪切板一键导入、
      浏览器登录(Android 应用内 WebView,参考 JHenTai;桌面端读取 Chrome/Edge/
      Brave/Firefox 等浏览器 Cookie 库,Chromium v10 AES 解密 + Firefox 明文)、
      空白名称自动「账号 N」
- [x] 输出/缓存目录系统路径选择器(file_picker,与 JHenTai 同款;未设置时显示当前默认路径)
- [x] 修复:worker isolate 配置目录不一致导致「已配置账号仍报无可用账号」(Android)
- [x] 图片哈希校验 + 增量复用(纯本地,不依赖 JHenTai 私有 HMAC 服务器):
      实证 EH 图片服务为 SHA-1 内容寻址——f_shash = 原图文件 SHA-1,
      /r/ token = 重采样图 SHA-1;下载后逐页校验字节,不符即报损坏;
      {gid}/manifest.json 记录每页 sha1,再次转换时命中即复用缓存
      (零请求增量更新,实测二次转换 29s 且文件零变动)
- [x] 按 JHenTai 审计重写(详见 AUDIT_JHENTAI.md):图页解析(原图链接/哈希/
      509 配额检测/reloadKey)、下载字节错误页分类(EHImageExceptionMatcher:
      peak-hours GP/配额/token 失效 → pause/pauseAll/reParse)、类型化异常
      (EHSite/EHParse/EHImageException,配额错误自动暂停其余任务)、retry 工具
      (gdata/gtoken 3 次、图页 5 次,仅瞬态错误)、域名前置(直连 IP + Host 头,
      IP 池与失败拉黑同 JHenTai)、代理 findProxy(http/socks5/direct,此前
      代理字段为死代码)、论坛 profile 账号校验(.pcen/#profilename)、
      超时接线、GP 不足自动回退重采样图
- [x] 直下可选图片尺寸(JHenTai 语义:默认 1280x 重采样 = 图页 #img 显示图;
      原图(original)优先 fullimg 链接,GP/高峰自动降级重采样;清单按尺寸
      标记,切换尺寸时自动按新尺寸重下)
- [x] 下载/PDF 封装阶段解耦:一个画廊下载完成立即腾出下载槽,下一个画廊
      立刻开始下载,PDF 组装 + CBZ 在独立槽位并行推进(参考 JHenTai 下载与
      归档分层)
- [x] 移动端输出/缓存路径自定义(系统选择器,同 JHenTai file_picker):
      默认 /storage/emulated/0/Android/data/<包名>/ 下 Download 与 cache
- [x] 品牌:EH To PDF、包名 org.slion.eh2pdf、根目录 icon.png 生成三端图标
- [x] 三端安装包:Linux ✓(构建+渲染冒烟)/ Android ✓ / Windows 工程已生成(需 Windows 主机构建)
- [ ] 断点续传/重启恢复强化、优先级调度、可选 server + Web UI(M3)

完整规划见 [PLAN.md](PLAN.md);与参考实现 JHenTai 的逐功能审计见
[AUDIT_JHENTAI.md](AUDIT_JHENTAI.md)(13 个功能域,已按优先级重写)。

## 使用(App)

```bash
# 运行桌面端(需 Flutter SDK)
cd app && flutter run -d linux    # 或 -d windows
# 打包
flutter build linux --release     # 产物: build/linux/x64/release/bundle/
flutter build apk --release       # Android: build/app/outputs/flutter-apk/
# AppImage 单文件打包(镜像 JHenTai CI 方案,自动下载 appimage-builder):
../scripts/build_appimage.sh      # 产物: app/build/linux/EH-To-PDF-<版本>-Linux-x86_64.AppImage
```

Android 构建前置:JDK 17 + Android SDK(含 `ndk;28.2.13676358`)+
`build.gradle.kts` 已启用 core library desugaring(flutter_local_notifications 要求)。
release 构建需签名配置:复制 `app/android/key.properties.example` 为
`app/android/key.properties` 并填写 keystore 路径与口令(文件不入库)。
keystore 请放在仓库之外独立目录(如 `~/eh2pdf-signing/`)并整体备份;
丢失 keystore/口令将无法对已发布版本做升级签名(只能卸载重装)。

App 功能:批量 URL 队列(每行一个)、归档/直下模式(默认直下图廊)、
直下图片尺寸(重采样 1280x 默认/原图)、封面/CBZ 开关、
转前预览(画廊封面/标题/标签[含 My Tags 关注色高亮]/体积,确认后开始;
可在设置中整体关闭)、
收藏夹与搜索导入(封面在标题/标签左端,标签 chip 含 My Tags 高亮;
搜索支持 tag 联想,中文/命名空间均可输入,点选插入 `ns:"key$"` 精确匹配)、
多账号管理(Cookie 三字段 + 剪切板导入 + 浏览器登录[Android 全屏 WebView
路由,不再与状态栏重叠] + 登录校验/EX 探测)、
AAH 密钥池(余额/冷却)、全局设置(输出/缓存目录系统路径选择器,未设置时
显示当前默认路径;全局代理 http/socks5/direct;域名前置开关;标题默认日语原版
可切换;EhTagTranslation 手动更新 + 自动更新间隔 + 版本显示;并发 1-16 默认 4;
PDF/CBZ 封装并发 1-16 默认 4(封装在独立 isolate 池中并行,不阻塞队列);
软件版本号显示)、
队列管理(暂停/继续不弹确认,恢复后进度保留;删除可选是否连带删除已下载文件
[缓存图片/PDF/CBZ];多选批量暂停/取消/删除、清空终态/全部,破坏性操作先确认后执行),
完成后系统通知;桌面端关闭=最小化到托盘,
Android 端有 dataSync 前台服务常驻进度通知。

浏览器登录说明:Android 走应用内 WebView(论坛登录页 → 取 Cookie);
桌面端无统一 WebView,改为「打开系统浏览器登录页 + 读取本机浏览器 Cookie 库」:
Firefox/旧版 Chromium 可直接读取;新版 Chrome/Edge 若启用应用绑定加密
(v11/v20)无法读取,请改用剪切板导入。

### 本机构建注意(VMware 共享目录)

`/home/rumia/Code` 是 vmhgfs 共享目录,**不支持符号链接**,Flutter 构建
(插件 .plugin_symlinks)必须在原生文件系统上执行。本机方案:

```bash
source ~/eh2pdf-env.sh                       # PATH/ANDROID_HOME/LD_LIBRARY_PATH 等
rsync -a --delete --exclude .git --exclude .dart_tool \
  --exclude build --exclude e2e --exclude test_cookie.txt \
  /home/rumia/Code/Code/Python/eh2pdf/ ~/eh2pdf-build/
cd ~/eh2pdf-build/app && flutter build linux --release
```

源码仓库保留在共享目录(Windows 侧可编辑),构建镜像目录可随时删除重建。
本地 pub 缓存有两处插件补丁(缓存重建后需重打):
1. tray_manager 0.5.3 Linux 插件在新版 libayatana-appindicator 下触发
   `-Werror` 废弃告警 → 源码加 `#pragma GCC diagnostic ignored` 局部抑制;
2. webview_cookie_manager 2.0.6(2021 年停更)→ `android/build.gradle`
   补 `namespace` 并升级 compileSdk,Java 侧移除已废弃的 v1 embedding
   `registerWith`(现代 Flutter 已移除 `PluginRegistry.Registrar`)。

## 使用(CLI)

```bash
dart pub get                     # 在仓库根目录解析 workspace
cd packages/eh2pdf_cli
dart run :eh2pdf accounts          # 查看账号
dart run :eh2pdf accounts test     # 校验账号(登录态 + exhentai 权限)
dart run :eh2pdf tags update       # 下载 EhTagTranslation 汉化库
dart run :eh2pdf keys add --label 名称 --key sk-...   # 添加 AAH 密钥
dart run :eh2pdf keys refresh      # 查询密钥余额
dart run :eh2pdf convert 'https://e-hentai.org/g/<gid>/<token>/' [--cbz] [--no-cover]
# 归档模式:--mode archive --source auto|aah|official --dltype org|res
# (official 会消耗账号 GP,auto 默认 AAH 密钥池 → 直下图廊)
# 或从仓库根目录:dart run packages/eh2pdf_cli/bin/eh2pdf.dart convert <url>
```

账号配置写在 `~/.config/eh2pdf/config.json`(Android 为应用私有目录):

```json
{
  "accounts": [{
    "id": "1", "name": "主号",
    "ipb_member_id": "...", "ipb_pass_hash": "...", "igneous": "...",
    "throttle_seconds": 3.0, "enabled": true
  }],
  "aah_keys": [],
  "settings": {}
}
```

> 请仅用于个人已授权内容,遵守站点条款并保持低并发限速。
> 标签汉化数据来自 EhTagTranslation(CC BY-NC-SA 3.0)。

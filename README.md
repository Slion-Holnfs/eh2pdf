# eh2pdf

E-Hentai / ExHentai 图廊转 PDF 的多端工具(Dart/Flutter)。

## 目标

- Windows / Linux / Android 三端客户端(Flutter)
- Dart CLI(命令行转换)
- 可选 headless 服务器(Web UI,NAS/远程场景)
- PDF 每页方向跟随图片(混合横竖页)
- 官方归档 + Archive at Home 第三方归档(多密钥自动切换)
- 封面页:标题 / 链接 / EhTagTranslation 汉化标签

## 当前状态:M0(进行中)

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
- [x] 封面页:标题/链接/元信息/汉化标签(实测 31 标签全部汉化;双字体:拉丁走 Helvetica、中文走 CJK 字体,无缺字乱码)
- [x] EhTagTranslation 汉化库(43939 标签)+ CBZ 导出(含 ComicInfo.xml 标准元数据)
- [ ] Flutter 三端 UI / Android 前台服务(M2)

完整规划见 [PLAN.md](PLAN.md)。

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

账号配置写在 `~/.config/eh2pdf/config.json`:

```json
{
  "accounts": [{
    "id": "1", "name": "主号",
    "ipb_member_id": "...", "ipb_pass_hash": "...",
    "throttle_seconds": 3.0, "enabled": true
  }],
  "aah_keys": [],
  "settings": {}
}
```

> 请仅用于个人已授权内容,遵守站点条款并保持低并发限速。
> 标签汉化数据来自 EhTagTranslation(CC BY-NC-SA 3.0)。

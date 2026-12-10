/// 共享数据模型。
library;

import 'dart:math' as math;

import 'comic_info.dart';
import 'direct_dns_provider.dart';
import 'venera_repository.dart';
export 'direct_dns_provider.dart';

const automaticProxySetting = '@system-auto';

/// 登录 Cookie 三要素(ipb_member_id / ipb_pass_hash / igneous)。
///
/// 解析与校验规则参考 JHenTai:支持 `k=v` 与 `k: v` 两种文本格式,
/// id/hash 为 "0" 视为无效,igneous 的 "null"/"mystery"/"deleted" 视为缺失。
class EhCookie {
  const EhCookie({required this.ipbMemberId, this.ipbPassHash, this.igneous});

  final String ipbMemberId;
  final String? ipbPassHash;
  final String? igneous;

  /// 从任意文本(完整 Cookie 头 / 键值对 / 导出串)提取三要素;提取不到 id 时返回 null。
  static EhCookie? parse(String text) {
    final id = RegExp(r'ipb_member_id[=:]\s?(\w+)').firstMatch(text)?.group(1);
    final hash =
        RegExp(r'ipb_pass_hash[=:]\s?(\w+)').firstMatch(text)?.group(1);
    final ign = RegExp(r'igneous[=:]\s?(\w+)').firstMatch(text)?.group(1);
    if (id == null || id == '0') return null;
    var hashV = hash;
    if (hashV == '0') hashV = null;
    var ignV = ign;
    if (ignV != null && const {'null', 'mystery', 'deleted'}.contains(ignV)) {
      ignV = null;
    }
    return EhCookie(ipbMemberId: id, ipbPassHash: hashV, igneous: ignV);
  }

  /// id 与 hash 均有效(登录态最低要求;igneous 缺省时仅限 e-hentai)。
  bool get valid =>
      ipbMemberId.isNotEmpty && ipbPassHash != null && ipbPassHash!.isNotEmpty;

  /// 组装 Cookie 请求头。
  String toHeader() => [
        'ipb_member_id=$ipbMemberId',
        if (ipbPassHash != null && ipbPassHash!.isNotEmpty)
          'ipb_pass_hash=$ipbPassHash',
        if (igneous != null && igneous!.isNotEmpty) 'igneous=$igneous',
      ].join('; ');
}

/// 站点类型:E-Hentai 或 ExHentai。
enum EhSite { ehentai, exhentai }

extension EhSiteExt on EhSite {
  String get host => this == EhSite.ehentai ? 'e-hentai.org' : 'exhentai.org';

  String get apiUrl => this == EhSite.ehentai
      ? 'https://api.e-hentai.org/api.php'
      : 'https://exhentai.org/api.php';
}

/// 图廊元数据(gdata API 或画廊页解析结果)。
class GalleryMeta {
  const GalleryMeta({
    required this.gid,
    required this.token,
    required this.site,
    required this.title,
    this.sourceUrl,
    this.sourceName,
    this.authors = const [],
    this.titleJpn,
    this.thumbUrl,
    this.category,
    this.uploader,
    this.posted,
    this.filecount,
    this.filesize,
    this.rating,
    this.tags = const [],
    this.tagNames = const {},
    this.comicInfo,
  });

  final int gid;
  final String token;
  final EhSite site;
  final String title;
  final String? sourceUrl;
  final String? sourceName;
  final List<String> authors;
  final String? titleJpn;
  final String? thumbUrl;
  final String? category;
  final String? uploader;
  final int? posted;
  final int? filecount;
  final int? filesize;
  final double? rating;
  final List<String> tags;
  final Map<String, String> tagNames;
  final ComicInfo? comicInfo;

  String get galleryUrl =>
      sourceUrl ??
      (gid > 0 && token.isNotEmpty
          ? 'https://${site.host}/g/$gid/$token/'
          : '');

  /// 从 gdata 响应条目构造。
  factory GalleryMeta.fromGdata(Map<String, dynamic> json, EhSite site) {
    final rating = json['rating'];
    int? positiveInt(Object? v) {
      final n = v is num ? v.toInt() : int.tryParse(v?.toString().trim() ?? '');
      return n != null && n > 0 ? n : null;
    }

    return GalleryMeta(
      gid: json['gid'] as int,
      token: json['token'] as String,
      site: site,
      title: json['title'] as String? ?? '',
      titleJpn: json['title_jpn'] as String?,
      thumbUrl: json['thumb'] as String?,
      category: json['category'] as String?,
      uploader: json['uploader'] as String?,
      posted: positiveInt(json['posted']),
      filecount: positiveInt(json['filecount']),
      filesize: positiveInt(json['filesize']),
      rating: rating is num ? rating.toDouble() : double.tryParse('$rating'),
      tags: (json['tags'] as List? ?? const [])
          .map((e) => e.toString())
          .toList(growable: false),
    );
  }

  /// 按标题语言偏好选择显示标题(移植自 JHenTai convert_util:
  /// `SiteSetting.preferJapaneseTitle.isTrue ? (japaneseTitle ?? rawTitle) : rawTitle`)。
  GalleryMeta withDisplayTitle(bool preferJapanese) {
    final jpn = titleJpn;
    if (!preferJapanese || jpn == null || jpn.isEmpty) return this;
    return GalleryMeta(
      gid: gid,
      token: token,
      site: site,
      title: jpn,
      sourceUrl: sourceUrl,
      sourceName: sourceName,
      authors: authors,
      titleJpn: titleJpn,
      thumbUrl: thumbUrl,
      category: category,
      uploader: uploader,
      posted: posted,
      filecount: filecount,
      filesize: filesize,
      rating: rating,
      tags: tags,
      tagNames: tagNames,
      comicInfo: comicInfo,
    );
  }

  @override
  String toString() =>
      'GalleryMeta(gid: $gid, title: $title, filecount: $filecount, tags: ${tags.length})';
}

/// 输出文件名基名:优先日文原版画廊标题,净化跨平台非法字符并截断;
/// 标题为空/无法净化时回退 '{gid}'。
///
/// 文件名同时用于 PDF({base}.pdf)与 CBZ({base}.cbz)。
String galleryOutputBaseName(GalleryMeta meta) {
  final raw = (meta.titleJpn != null && meta.titleJpn!.isNotEmpty)
      ? meta.titleJpn!
      : meta.title;
  var name = raw
      .trim()
      // Windows 保留字符 + 控制字符(C0/DEL)统一替换为下划线
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F\x7F]'), '_')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  // 全符号/全下划线标题(如 "<>:" 全被替换)无意义,回退 gid
  if (name.replaceAll('_', '').trim().isEmpty) return '${meta.gid}';
  if (name.length <= 1 && meta.sourceUrl == null) return '${meta.gid}';
  if (name.length > 80) name = name.substring(0, 80).trim();
  return name;
}

/// 解析人类可读文件大小字符串(如 `83.55 MiB` / `12.4 MB` / `512 KiB` / `900 B`)为字节数。
/// 无法识别或 `<= 0` 时返回 null。
int? parseHumanFileSize(String? raw) {
  if (raw == null) return null;
  final m = RegExp(
    r'([\d,]+(?:\.\d+)?)\s*(Ti?B|Gi?B|Mi?B|Ki?B|B)\b',
    caseSensitive: false,
  ).firstMatch(raw);
  if (m == null) return null;
  final value = double.tryParse(m.group(1)!.replaceAll(',', ''));
  if (value == null || !value.isFinite || value <= 0) return null;
  final unit = m.group(2)!.toLowerCase();
  final double multiplier = switch (unit) {
    'b' => 1,
    'kb' || 'kib' => 1024,
    'mb' || 'mib' => 1024 * 1024,
    'gb' || 'gib' => 1024 * 1024 * 1024,
    'tb' || 'tib' => 1024 * 1024 * 1024 * 1024,
    _ => 0,
  };
  if (multiplier <= 0) return null;
  final bytes = value * multiplier;
  if (!bytes.isFinite || bytes <= 0 || bytes > (1 << 53)) return null;
  return bytes.round();
}

/// 按直下图片尺寸估算的下载体积(预览用;归档原图不受影响)。
///
/// - `original` 返回原始画廊字节数;
/// - `resample`(1280px JPEG)在已知页数时按单页原图大小做对数饱和估算,
///   避免小图集被过度低估、超大 PNG 原图集被过度高估;未知页数时沿用 0.25 系数;
/// - 返回 null 表示原图大小未知或无效(`<= 0`)。
int? estimateDownloadedSize(
  int? filesize,
  String imageSize, {
  int? filecount,
}) {
  if (filesize == null || filesize <= 0) return null;
  if (imageSize == 'original') return filesize;
  if (filecount == null || filecount <= 0) {
    return (filesize * 0.25).round().clamp(1, filesize);
  }
  final avgOriginal = filesize / filecount;
  const smallThreshold = 200 * 1024.0;
  final double perPage;
  if (avgOriginal <= smallThreshold) {
    perPage = avgOriginal * 0.85;
  } else {
    final saturated = 170 * 1024.0 +
        55 * 1024.0 * math.log(avgOriginal / smallThreshold);
    final upper = math.min(avgOriginal * 0.9, 450 * 1024.0);
    final lower = math.min(avgOriginal * 0.02, upper);
    perPage = saturated.clamp(lower, upper).toDouble();
  }
  return (perPage * filecount).round().clamp(1, filesize);
}

/// E-Hentai 账号(登录 cookie)。
class Account {
  const Account({
    required this.id,
    required this.name,
    this.ipbMemberId,
    this.ipbPassHash,
    this.igneous,
    this.rawCookie,
    this.proxy,
    this.throttleSeconds = 3.0,
    this.enabled = true,
    this.exhentaiOk,
  });

  final String id;
  final String name;
  final String? ipbMemberId;
  final String? ipbPassHash;

  /// exhentai 访问关键 cookie(IPFS 网关标识)。
  final String? igneous;

  /// 完整 Cookie 串(优先于 ipb 两个字段使用)。
  final String? rawCookie;

  /// 每账号独立代理(http/socks)。
  final String? proxy;

  /// 每账号请求最小间隔(秒),EH 风控防线。
  final double throttleSeconds;
  final bool enabled;

  /// 缓存:最近一次 exhentai 权限探测结果(null=未知)。
  final bool? exhentaiOk;

  /// 组装 Cookie 请求头。
  String? get cookieHeader {
    if (rawCookie != null && rawCookie!.isNotEmpty) return rawCookie;
    if (ipbMemberId != null && ipbPassHash != null) {
      final parts = [
        'ipb_member_id=$ipbMemberId',
        'ipb_pass_hash=$ipbPassHash',
        if (igneous != null && igneous!.isNotEmpty) 'igneous=$igneous',
      ];
      return parts.join('; ');
    }
    return null;
  }

  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        'ipb_member_id': ipbMemberId,
        'ipb_pass_hash': ipbPassHash,
        'igneous': igneous,
        'raw_cookie': rawCookie,
        'proxy': proxy,
        'throttle_seconds': throttleSeconds,
        'enabled': enabled,
        'exhentai_ok': exhentaiOk,
      };

  factory Account.fromJson(Map<String, dynamic> json) => Account(
        id: json['id'] as String,
        name: json['name'] as String,
        ipbMemberId: json['ipb_member_id'] as String?,
        ipbPassHash: json['ipb_pass_hash'] as String?,
        igneous: json['igneous'] as String?,
        rawCookie: json['raw_cookie'] as String?,
        proxy: json['proxy'] as String?,
        throttleSeconds: ((json['throttle_seconds'] as num?)?.toDouble() ?? 3.0)
            .clamp(0, 3600)
            .toDouble(),
        enabled: json['enabled'] as bool? ?? true,
        exhentaiOk: json['exhentai_ok'] as bool?,
      );
}

/// 标签的站点样式(移植自 JHenTai GalleryTag 的 color/backgroundColor/voteStatus):
/// E-Hentai 对「我的标签」(My Tags)在列表/画廊页注入内联样式,
/// 据此实现高亮。
class GalleryTagStyle {
  const GalleryTagStyle({this.color, this.background, this.vote});

  /// 文本色 '#rrggbb'(style `color:#...`)。
  final String? color;

  /// 背景色 '#rrggbb'(style `background:radial-gradient(#...,#...)` 中心色)。
  final String? background;

  /// 投票状态:up(点赞)/down(踩),来自锚点 class tup/tdn。
  final String? vote;

  Map<String, Object?> toJson() => {
        if (color != null) 'color': color,
        if (background != null) 'background': background,
        if (vote != null) 'vote': vote,
      };

  factory GalleryTagStyle.fromJson(Map<String, dynamic> json) =>
      GalleryTagStyle(
        color: json['color'] as String?,
        background: json['background'] as String?,
        vote: json['vote'] as String?,
      );
}

/// 列表页条目(收藏夹/搜索结果):轻量图廊引用。
class GalleryEntry {
  const GalleryEntry({
    required this.gid,
    required this.token,
    required this.site,
    required this.title,
    this.category,
    this.pages,
    this.thumbUrl,
    this.tags = const [],
    this.tagStyles = const {},
  });

  final int gid;
  final String token;
  final EhSite site;
  final String title;
  final String? category;
  final int? pages;
  final String? thumbUrl;

  /// 列表页展示的标签(原始 'ns:key',与 JHenTai 列表解析一致)。
  final List<String> tags;

  /// 'ns:key' → 站点样式(My Tags 高亮颜色/投票)。
  final Map<String, GalleryTagStyle> tagStyles;

  String get galleryUrl => 'https://${site.host}/g/$gid/$token/';

  Map<String, Object?> toJson() => {
        'gid': gid,
        'token': token,
        'site': site.name,
        'title': title,
        'category': category,
        'pages': pages,
        'thumb_url': thumbUrl,
        'tags': tags,
        'tag_styles': {
          for (final e in tagStyles.entries) e.key: e.value.toJson(),
        },
      };

  factory GalleryEntry.fromJson(Map<String, dynamic> json) => GalleryEntry(
        gid: json['gid'] as int,
        token: json['token'] as String,
        site: EhSite.values.firstWhere((s) => s.name == json['site'],
            orElse: () => EhSite.ehentai),
        title: json['title'] as String? ?? '',
        category: json['category'] as String?,
        pages: (json['pages'] as num?)?.toInt(),
        thumbUrl: json['thumb_url'] as String?,
        tags: (json['tags'] as List? ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        tagStyles: {
          for (final e
              in (json['tag_styles'] as Map?)?.entries ?? const <MapEntry>[])
            e.key as String: GalleryTagStyle.fromJson(
                (e.value as Map).cast<String, dynamic>()),
        },
      );
}

/// 站点列表的一页结果。E-Hentai 当前使用 `next=<gid>` 游标翻页，
/// [nextCursor] 为空表示没有下一页；[entries] 始终只包含当前响应页。
class GalleryBrowsePage {
  const GalleryBrowsePage({required this.entries, this.nextCursor});

  final List<GalleryEntry> entries;
  final String? nextCursor;
}

/// Archive at Home 第三方归档密钥(M1 起使用)。
class AahKey {
  const AahKey({
    required this.id,
    required this.label,
    required this.key,
    this.balance,
    this.cooldownUntil,
    this.enabled = true,
  });

  final String id;
  final String label;
  final String key;
  final int? balance;
  final DateTime? cooldownUntil;
  final bool enabled;

  Map<String, Object?> toJson() => {
        'id': id,
        'label': label,
        'key': key,
        'balance': balance,
        'cooldown_until': cooldownUntil?.toIso8601String(),
        'enabled': enabled,
      };

  factory AahKey.fromJson(Map<String, dynamic> json) => AahKey(
        id: json['id'] as String,
        label: json['label'] as String,
        key: json['key'] as String,
        balance: json['balance'] as int?,
        cooldownUntil: json['cooldown_until'] != null
            ? DateTime.tryParse(json['cooldown_until'] as String)
            : null,
        enabled: json['enabled'] as bool? ?? true,
      );
}

/// 全局设置。
class AppSettings {
  static const defaultImageCompressionQuality = 80;

  static int? readImageQuality(Object? value) =>
      value is num && value.isFinite ? value.clamp(1, 100).toInt() : null;

  const AppSettings({
    this.processing = 'local',
    this.downloadDir,
    this.cacheDir,
    this.maxConcurrency = 4,
    this.packConcurrency = 4,
    this.retry = 3,
    this.timeoutSeconds = 30,
    this.archiveSource = 'aah',
    this.archiveDltype = 'org',
    this.archiveConcurrency = 4,
    this.directConcurrency = 4,
    this.delayJitter = const [1.0, 4.0],
    this.pdfCover = true,
    this.pdfEncryption = false,
    this.compressImages = false,
    this.imageCompressionQuality = defaultImageCompressionQuality,
    this.jpegQuality = 95,
    this.normalizeImageSize = true,
    this.cjkFont,
    this.userAgent,
    this.globalProxy,
    this.autoRoute = false,
    this.ehViewerDirect = false,
    this.sourceDirectEnabled = false,
    this.directSourceUrls = const [],
    this.directDns = DirectDnsProvider.alidns,
    this.savedCustomDns,
    this.domainFronting = false,
    this.preferJapaneseTitle = true,
    this.tagDbAutoUpdateHours = 24,
    this.enablePreview = true,
    this.themeMode = 'system',
    this.dynamicColor = false,
    this.themeSeedColor = 0xFF566843,
    this.logLevel = 'info',
    this.clearCacheOnExit = false,
  });

  final String processing;
  final String? downloadDir;
  final String? cacheDir;
  final int maxConcurrency;

  /// PDF/CBZ 封装段并发上限(与下载槽独立)。
  final int packConcurrency;
  final int retry;
  final int timeoutSeconds;
  final String archiveSource;
  final String archiveDltype;

  /// 单个归档文件的并发 Range 下载路数。
  final int archiveConcurrency;
  final int directConcurrency;
  final List<double> delayJitter;

  /// 是否生成封面页。
  final bool pdfCover;
  final bool pdfEncryption;
  final bool compressImages;
  final int imageCompressionQuality;

  /// 非 JPEG 图片转 JPEG 的质量(1-100)。
  final int jpegQuality;

  /// 以画廊众数尺寸为基准，等比例规范化 PDF 图片与封面页。
  final bool normalizeImageSize;

  /// 用户指定的 CJK 字体文件路径。
  final String? cjkFont;
  final String? userAgent;
  final String? globalProxy;
  final bool sourceDirectEnabled;
  final List<String> directSourceUrls;
  final DirectDnsProvider directDns;
  final bool autoRoute;
  final bool ehViewerDirect;
  String? get effectiveGlobalProxy =>
      autoRoute && (globalProxy?.trim().isEmpty ?? true)
          ? automaticProxySetting
          : globalProxy;
  final DirectDnsProvider? savedCustomDns;

  ({String? proxy, DirectDnsProvider? directDns, bool ehViewerDirect}) sourceNetwork(
      String scriptUrl, String? accountProxy) {
    final override = accountProxy?.trim();
    if (override != null && override.isNotEmpty && override != 'direct') {
      return (proxy: override, directDns: null, ehViewerDirect: false);
    }
    final identity = veneraStorageUrl(scriptUrl);
    final viewer = ehViewerDirect && identity == veneraStorageUrl(officialGalleryScript);
    final global = globalProxy?.trim();
    if (viewer && override != 'direct' && global != null && global.isNotEmpty &&
        global != 'direct' && global != automaticProxySetting) {
      return (proxy: global, directDns: null, ehViewerDirect: false);
    }
    final selected = sourceDirectEnabled &&
        directSourceUrls.any((url) => veneraStorageUrl(url) == identity);
    if (autoRoute && (override == null || override.isEmpty)) {
      final setting = effectiveGlobalProxy;
      return (
        proxy: setting,
        ehViewerDirect: viewer,
        directDns: selected && setting == automaticProxySetting ? directDns : null,
      );
    }
    if (selected) {
      return (proxy: 'direct', directDns: directDns, ehViewerDirect: viewer);
    }
    return (
      proxy: override == 'direct' ? override : globalProxy,
      directDns: null,
      ehViewerDirect: viewer,
    );
  }

  /// 域名前置(移植自 JHenTai network_setting.enableDomainFronting,
  /// 默认 false):直连站点 IP + Host 头,绕过 DNS 污染/SNI 封锁。
  final bool domainFronting;

  /// 图廊标题优先日语原版(移植自 JHenTai SiteSetting.preferJapaneseTitle,
  /// 默认 true);关闭后显示罗马音/翻译标题。
  final bool preferJapaneseTitle;

  /// EhTagTranslation 自动更新间隔(小时);0 = 从不自动更新。
  final int tagDbAutoUpdateHours;

  /// 转前预览开关(默认 true):关闭后 requireConfirm 的任务也直接开始
  /// 下载,不再进入 awaitingConfirm。
  final bool enablePreview;

  /// 界面主题：system / light / dark。
  final String themeMode;

  /// 使用系统动态色（Android 12+ 为壁纸“莫奈”色板）。
  final bool dynamicColor;

  /// 关闭动态色时用于生成 Material 3 色板的 ARGB 种子色。
  final int themeSeedColor;

  /// 最低日志等级：debug / info / warning / error。
  final String logLevel;

  /// 每项成功转换后清理对应缓存；保留旧字段名以兼容已有配置。
  final bool clearCacheOnExit;

  /// 将用户配置的重试次数限制在可控范围内。
  int get retryAttempts => retry.clamp(1, 10);

  /// 将延迟配置规范化为 [最小秒数, 最大秒数]。
  List<double> get normalizedDelayJitter => normalizeDelayJitter(delayJitter);

  ({int min, int max}) get pageDelayMilliseconds {
    final bounds = normalizedDelayJitter;
    // The downloader waits at most one hour. Bound seconds before multiplying
    // so a large finite value from an existing configuration cannot overflow.
    int milliseconds(double seconds) =>
        (seconds.clamp(0, Duration.secondsPerHour) *
                Duration.millisecondsPerSecond)
            .round();
    return (min: milliseconds(bounds.first), max: milliseconds(bounds.last));
  }

  static List<double> normalizeDelayJitter(Iterable<double> values) {
    final valid = values
        .where((v) => v.isFinite && v >= 0)
        .take(8)
        .toList(growable: true)
      ..sort();
    if (valid.isEmpty) return const [1.0, 4.0];
    if (valid.length == 1) return [valid.single, valid.single];
    return [valid.first, valid.last];
  }

  Map<String, Object?> toJson() => {
        'processing': processing,
        'download_dir': downloadDir,
        'cache_dir': cacheDir,
        'max_concurrency': maxConcurrency,
        'pack_concurrency': packConcurrency,
        'retry': retry,
        'timeout_seconds': timeoutSeconds,
        'archive': {
          'source': archiveSource,
          'dltype': archiveDltype,
          'concurrency': archiveConcurrency,
        },
        'direct': {
          'image_concurrency': directConcurrency,
          'delay_jitter_s': delayJitter,
        },
        'pdf': {
          'cover': pdfCover,
          'encryption': pdfEncryption,
          'jpeg_quality': jpegQuality,
          'compress_images': compressImages,
          'image_compression_quality': imageCompressionQuality,
          'cjk_font': cjkFont,
          'normalize_image_size': normalizeImageSize,
        },
        'http': {
          'user_agent': userAgent,
          'proxy': globalProxy,
          'auto_route': autoRoute,
          'ehviewer_direct': ehViewerDirect,
          'source_direct_enabled': sourceDirectEnabled,
          'direct_sources':
              directSourceUrls.map(veneraStorageUrl).toSet().toList(),
          'direct_dns': directDns.name,
          if (directDns.isCustom || savedCustomDns?.isCustom == true)
            'custom_doh': (directDns.isCustom ? directDns : savedCustomDns!).toJson(),
        },
        'gallery': {'prefer_japanese_title': preferJapaneseTitle},
        'tags': {'auto_update_hours': tagDbAutoUpdateHours},
        'preview': {'enable': enablePreview},
        'appearance': {
          'theme_mode': themeMode,
          'dynamic_color': dynamicColor,
          'seed_color': themeSeedColor,
        },
        'log': {'level': logLevel},
        'maintenance': {'clear_cache_on_exit': clearCacheOnExit},
      };

  factory AppSettings.fromJson(Map<String, dynamic> json) {
    final archive = json['archive'] as Map<String, dynamic>? ?? const {};
    final direct = json['direct'] as Map<String, dynamic>? ?? const {};
    final pdf = json['pdf'] as Map<String, dynamic>? ?? const {};
    final http = json['http'] as Map<String, dynamic>? ?? const {};
    final customDns = DirectDnsProvider.readCustom(http['custom_doh']);
    final useCustom = http['direct_dns'] == 'custom';
    final gallery = json['gallery'] as Map<String, dynamic>? ?? const {};
    final tags = json['tags'] as Map<String, dynamic>? ?? const {};
    final preview = json['preview'] as Map<String, dynamic>? ?? const {};
    final appearance = json['appearance'] as Map<String, dynamic>? ?? const {};
    final log = json['log'] as Map<String, dynamic>? ?? const {};
    final maintenance =
        json['maintenance'] as Map<String, dynamic>? ?? const {};
    final rawThemeMode = appearance['theme_mode'] as String? ?? 'system';
    final rawLogLevel = log['level'] as String? ?? 'info';
    final rawSeedColor = appearance['seed_color'];
    final parsedSeedColor = rawSeedColor is num
        ? rawSeedColor.toInt()
        : int.tryParse('$rawSeedColor');
    return AppSettings(
      processing: json['processing'] as String? ?? 'local',
      downloadDir: json['download_dir'] as String?,
      cacheDir: json['cache_dir'] as String?,
      maxConcurrency:
          ((json['max_concurrency'] as num?)?.toInt() ?? 4).clamp(1, 16),
      packConcurrency:
          ((json['pack_concurrency'] as num?)?.toInt() ?? 4).clamp(1, 16),
      retry: ((json['retry'] as num?)?.toInt() ?? 3).clamp(1, 10),
      timeoutSeconds:
          ((json['timeout_seconds'] as num?)?.toInt() ?? 30).clamp(1, 600),
      archiveSource: archive['source'] == 'official' ? 'official' : 'aah',
      archiveDltype: archive['dltype'] as String? ?? 'org',
      archiveConcurrency:
          ((archive['concurrency'] as num?)?.toInt() ?? 4).clamp(1, 16),
      directConcurrency:
          ((direct['image_concurrency'] as num?)?.toInt() ?? 4).clamp(1, 16),
      delayJitter: normalizeDelayJitter(
          (direct['delay_jitter_s'] as List? ?? const [1.0, 4.0])
              .whereType<num>()
              .map((e) => e.toDouble())),
      pdfCover: pdf['cover'] as bool? ?? true,
      pdfEncryption: pdf['encryption'] == true,
      compressImages: pdf['compress_images'] == true,
      imageCompressionQuality: readImageQuality(pdf['image_compression_quality']) ??
          defaultImageCompressionQuality,
      jpegQuality: readImageQuality(pdf['jpeg_quality']) ?? 95,
      normalizeImageSize: pdf['normalize_image_size'] as bool? ?? true,
      cjkFont: pdf['cjk_font'] as String?,
      userAgent: http['user_agent'] as String?,
      globalProxy: http['proxy'] as String?,
      autoRoute: http['auto_route'] == true,
      ehViewerDirect: http['ehviewer_direct'] == true,
      sourceDirectEnabled: http['source_direct_enabled'] == true &&
          (!useCustom || customDns != null),
      directSourceUrls: http['direct_sources'] is List
          ? (http['direct_sources'] as List)
              .whereType<String>()
              .where((s) => s.isNotEmpty)
              .map(veneraStorageUrl)
              .toSet()
              .toList()
          : const [],
      savedCustomDns: customDns,
      directDns: (useCustom
              ? customDns
              : DirectDnsProvider.values
                  .where((v) => v.name == http['direct_dns'])
                  .firstOrNull) ??
          DirectDnsProvider.alidns,
      // 域名前置已从用户设置移除。忽略旧配置中的残留值，避免升级后
      // 一个不可见的历史开关继续改变网络行为。
      domainFronting: false,
      preferJapaneseTitle: gallery['prefer_japanese_title'] as bool? ?? true,
      tagDbAutoUpdateHours:
          ((tags['auto_update_hours'] as num?)?.toInt() ?? 24).clamp(0, 8760),
      enablePreview: preview['enable'] as bool? ?? true,
      themeMode: const {'system', 'light', 'dark'}.contains(rawThemeMode)
          ? rawThemeMode
          : 'system',
      dynamicColor: appearance['dynamic_color'] as bool? ?? false,
      themeSeedColor: parsedSeedColor == null ||
              parsedSeedColor < 0 ||
              parsedSeedColor > 0xFFFFFFFF
          ? 0xFF566843
          : 0xFF000000 | (parsedSeedColor & 0x00FFFFFF),
      logLevel:
          const {'debug', 'info', 'warning', 'error'}.contains(rawLogLevel)
              ? rawLogLevel
              : 'info',
      clearCacheOnExit: maintenance['clear_cache_on_exit'] as bool? ?? false,
    );
  }
}

/// 进度事件(阶段/当前/总数/消息)。
class ProgressEvent {
  const ProgressEvent(this.phase, this.done, this.total, this.message);

  final String phase;
  final int done;
  final int total;
  final String message;

  @override
  String toString() => '[$phase] $done/$total $message';
}

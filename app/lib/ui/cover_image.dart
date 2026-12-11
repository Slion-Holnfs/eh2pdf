/// 画廊封面/缩略图组件:通过 CoverFetcher(与下载同栈的代理/直连 DNS/前置/Cookie)
/// 拉取 EH 图片并内存缓存;失败显示占位图标,不影响主流程。
///
/// 镜像 JHenTai 收藏夹/下载页的缩略图加载(eh_cache_manager + 登录 Cookie)。
library;

import 'dart:typed_data';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';

import '../services/venera_library.dart';

/// 根据账号名/全局设置组装封面抓取参数(Cookie/代理/直连 DNS/UA/前置)。
({
  String? cookie,
  String? proxy,
  String? userAgent,
  bool fronting,
  DirectDnsProvider? directDns,
  bool ehViewerDirect,
})
ehCoverParams(
  String? accountName, {
  String? galleryProfileId,
  EhSite site = EhSite.ehentai,
}) {
  final cfg = Config.load();
  final profileId = galleryProfileId?.trim();
  if (profileId != null && profileId.isNotEmpty) {
    final resolved = () {
      try {
        return VeneraLibrary.instance.resolveGalleryProfile(profileId, site);
      } catch (_) {
        return null;
      }
    }();
    final active = (resolved != null && resolved.enabled) ? resolved : null;
    final rawCookie = (active?.cookieHeader)?.trim();
    final cookie = (rawCookie == null || rawCookie.isEmpty) ? null : rawCookie;
    final rawProxy = (active?.proxy)?.trim();
    final accountProxy = (rawProxy == null || rawProxy.isEmpty)
        ? null
        : rawProxy;
    final network = cfg.settings.sourceNetwork(
      officialGalleryScript,
      accountProxy,
    );
    return (
      cookie: cookie,
      proxy: network.proxy,
      userAgent: cfg.settings.userAgent ?? EhSession.defaultUserAgent,
      fronting: cfg.settings.domainFronting,
      directDns: network.directDns,
      ehViewerDirect: network.ehViewerDirect,
    );
  }
  Account? acc;
  if (accountName != null) acc = cfg.findAccount(accountName);
  if (acc == null) {
    for (final a in cfg.accounts) {
      if (a.enabled) {
        acc = a;
        break;
      }
    }
  }
  final rawAccProxy = acc?.proxy?.trim();
  final accountProxy = (rawAccProxy == null || rawAccProxy.isEmpty)
      ? null
      : rawAccProxy;
  final network = cfg.settings.sourceNetwork(
    officialGalleryScript,
    accountProxy,
  );
  return (
    cookie: acc?.cookieHeader,
    proxy: network.proxy,
    userAgent: cfg.settings.userAgent ?? EhSession.defaultUserAgent,
    fronting: cfg.settings.domainFronting,
    directDns: network.directDns,
    ehViewerDirect: network.ehViewerDirect,
  );
}

class EhCoverImage extends StatefulWidget {
  const EhCoverImage({
    super.key,
    required this.url,
    this.cookie,
    this.proxy,
    this.userAgent,
    this.domainFronting = false,
    this.directDns,
    this.ehViewerDirect = false,
    this.width,
    this.height,
    this.fit = BoxFit.cover,
  });

  final String url;
  final String? cookie;
  final String? proxy;
  final String? userAgent;
  final bool domainFronting;
  final DirectDnsProvider? directDns;
  final bool ehViewerDirect;
  final double? width;
  final double? height;
  final BoxFit fit;

  @override
  State<EhCoverImage> createState() => _EhCoverImageState();
}

class _EhCoverImageState extends State<EhCoverImage> {
  Uint8List? _bytes;
  bool _failed = false;
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(EhCoverImage old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url ||
        old.cookie != widget.cookie ||
        old.proxy != widget.proxy ||
        old.userAgent != widget.userAgent ||
        old.domainFronting != widget.domainFronting ||
        old.directDns != widget.directDns ||
        old.ehViewerDirect != widget.ehViewerDirect) {
      _bytes = null;
      _failed = false;
      _load();
    }
  }

  Future<void> _load() async {
    final seq = ++_loadSeq;
    try {
      final fetcher = CoverFetcher(
        cookie: widget.cookie,
        proxy: widget.proxy,
        userAgent: widget.userAgent,
        domainFronting: widget.domainFronting,
        directDns: widget.directDns,
        ehViewerDirect: widget.ehViewerDirect,
      );
      final bytes = await fetcher.fetch(widget.url);
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _bytes = bytes;
        _failed = bytes == null;
      });
    } catch (_) {
      if (!mounted || seq != _loadSeq) return;
      setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final w = widget.width;
    final h = widget.height;
    final bytes = _bytes;
    if (bytes != null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: Image.memory(
          bytes,
          width: w,
          height: h,
          fit: widget.fit,
          gaplessPlayback: true,
        ),
      );
    }
    return Container(
      width: w,
      height: h,
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Icon(
        _failed ? Icons.broken_image_outlined : Icons.image_outlined,
        size: w != null && h != null ? (w < h ? w : h) * 0.4 : 24,
        color: Theme.of(context).colorScheme.outline,
      ),
    );
  }
}

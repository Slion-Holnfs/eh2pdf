/// Android 应用内 WebView「浏览器登录」(参考 JHenTai 移动端实现:
/// 整页 WebView + Cookie 回调):在 WebView 中打开 EH 论坛登录页,
/// 用户完成登录后从 WebView 的 CookieStore 取回
/// ipb_member_id / ipb_pass_hash / igneous。
///
/// 以全屏路由(Navigator.push)呈现,由 Scaffold/AppBar 承接系统状态栏
/// inset——不要用全高 bottom sheet 承载(弹层拿不到状态栏 padding,
/// 顶部会与安卓状态栏重叠)。
library;

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:webview_cookie_manager/webview_cookie_manager.dart';
import 'package:webview_flutter/webview_flutter.dart';

class LoginSheet extends StatefulWidget {
  const LoginSheet({super.key});

  @override
  State<LoginSheet> createState() => _LoginSheetState();
}

class _LoginSheetState extends State<LoginSheet> {
  static const _forumsLoginUrl =
      'https://forums.e-hentai.org/index.php?act=Login&CODE=01';

  late final WebViewController _controller;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      // 导航白名单:仅允许 EH/EX 论坛与站点本体,拦截外部链接
      // (避免登录页被诱导跳转到第三方钓鱼/恶意站点,也防凭据外泄)
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            final uri = Uri.tryParse(request.url);
            final host = uri?.host.toLowerCase() ?? '';
            final allowed = RegExp(r'(^|\.)(e-hentai\.org|exhentai\.org)$')
                .hasMatch(host);
            if (allowed) return NavigationDecision.navigate;
            return NavigationDecision.prevent;
          },
        ),
      )
      ..loadRequest(Uri.parse(_forumsLoginUrl));
  }

  /// 从 WebView CookieStore 提取登录三要素并返回给调用方。
  Future<void> _grab() async {
    setState(() => _busy = true);
    try {
      final mgr = WebviewCookieManager();
      String? memberId, passHash, igneous;
      for (final host in [
        'https://forums.e-hentai.org/',
        'https://e-hentai.org/',
      ]) {
        for (final c in await mgr.getCookies(host)) {
          if (c.name == 'ipb_member_id') memberId ??= c.value;
          if (c.name == 'ipb_pass_hash') passHash ??= c.value;
        }
      }
      for (final c in await mgr.getCookies('https://exhentai.org/')) {
        if (c.name == 'igneous') igneous ??= c.value;
      }
      final cookie = EhCookie(
        ipbMemberId: memberId ?? '',
        ipbPassHash: passHash,
        igneous: igneous,
      );
      if (!cookie.valid) {
        throw StateError('未检测到登录态:请在页面中完成登录后再试');
      }
      if (mounted) Navigator.of(context).pop(cookie);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('浏览器登录'),
        actions: [
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
            onPressed: _busy ? null : () => _controller.reload(),
          ),
          IconButton(
            tooltip: '完成并获取 Cookie',
            icon: const Icon(Icons.check),
            onPressed: _busy ? null : _grab,
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(child: WebViewWidget(controller: _controller)),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextButton.icon(
                    icon: const Icon(Icons.visibility_outlined),
                    label: const Text('访问 exhentai.org(获取 igneous/EX 权限)'),
                    onPressed: _busy
                        ? null
                        : () => _controller.loadRequest(
                            Uri.parse('https://exhentai.org/'),
                          ),
                  ),
                  Text(
                    '登录后点击右上角 ✓ 获取 Cookie;igneous 需要访问过 exhentai.org 才会下发,'
                    '也可稍后在账号表单中手动填写。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

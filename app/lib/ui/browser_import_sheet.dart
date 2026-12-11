/// 桌面端「浏览器登录」:打开系统浏览器登录页,或直接扫描已安装浏览器
/// (Chrome/Chromium/Edge/Brave/Firefox 等)的 Cookie 库导入登录态。
library;

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../platform/browser_cookies.dart';

class BrowserImportSheet extends StatefulWidget {
  const BrowserImportSheet({super.key});

  @override
  State<BrowserImportSheet> createState() => _BrowserImportSheetState();
}

class _BrowserImportSheetState extends State<BrowserImportSheet> {
  static const _loginUrl =
      'https://forums.e-hentai.org/index.php?act=Login&CODE=01';

  bool _scanning = true;
  List<BrowserCookieSource>? _sources;

  @override
  void initState() {
    super.initState();
    _scan();
  }

  Future<void> _scan() async {
    setState(() {
      _scanning = true;
      _sources = null;
    });
    final result = await scanBrowserCookies();
    if (!mounted) return;
    setState(() {
      _scanning = false;
      _sources = result;
    });
  }

  Future<void> _openBrowser() async {
    try {
      await launchUrl(
        Uri.parse(_loginUrl),
        mode: LaunchMode.externalApplication,
      );
    } catch (e, stackTrace) {
      Diagnostics.handled(
        'browser_import',
        '打开外部登录浏览器',
        e,
        stackTrace,
        sensitive: true,
      );
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('无法打开浏览器:$e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '浏览器登录',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                IconButton(
                  tooltip: '重新扫描',
                  icon: const Icon(Icons.refresh),
                  onPressed: _scanning ? null : _scan,
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '登录 E-Hentai 后，从浏览器导入 Cookie。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              icon: const Icon(Icons.open_in_browser),
              label: const Text('打开系统浏览器登录页'),
              onPressed: _openBrowser,
            ),
            const SizedBox(height: 12),
            if (_scanning)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_sources == null || _sources!.isEmpty)
              Text(
                '未找到 Cookie。请登录后重试；若 Chrome 或 Edge 无法读取，请使用剪切板导入。',
                style: Theme.of(context).textTheme.bodySmall,
              )
            else ...[
              Text(
                '找到 ${_sources!.length} 个 Cookie',
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: 8),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: _sources!.length,
                  itemBuilder: (_, i) {
                    final s = _sources![i];
                    return ListTile(
                      dense: true,
                      minVerticalPadding: 6,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                        s.site == EhSite.exhentai
                            ? Icons.verified_outlined
                            : Icons.person_outline,
                      ),
                      title: Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Text(s.display),
                      ),
                      subtitle: Text(
                        s.site == EhSite.exhentai
                            ? '可用于 ExHentai'
                            : 'E-Hentai 登录状态',
                      ),
                      onTap: () => Navigator.of(context).pop(s.ehCookie),
                    );
                  },
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

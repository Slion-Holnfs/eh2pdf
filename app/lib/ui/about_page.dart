import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

class AboutPage extends StatefulWidget {
  const AboutPage({super.key});

  @override
  State<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends State<AboutPage> {
  String _version = '';

  @override
  void initState() {
    super.initState();
    PackageInfo.fromPlatform()
        .then((info) {
          if (mounted) {
            setState(() => _version = '${info.version}+${info.buildNumber}');
          }
        })
        .catchError((_) {});
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('关于')),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
          children: [
            const Icon(Icons.picture_as_pdf_rounded, size: 64),
            const SizedBox(height: 12),
            Text(
              'EH To PDF',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            Text(
              _version.isEmpty ? '正在读取版本…' : '版本 $_version',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 24),
            Card(
              child: Column(
                children: [
                  ListTile(
                    leading: const Icon(Icons.code_rounded),
                    title: const Text('开源软件'),
                    subtitle: const Text('查看使用的组件与参考项目'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const OpenSourcePage(),
                      ),
                    ),
                  ),
                  const Divider(height: 1),
                  ListTile(
                    leading: const Icon(Icons.description_outlined),
                    title: const Text('软件许可'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => showLicensePage(
                      context: context,
                      applicationName: 'EH To PDF',
                      applicationVersion: _version,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class OpenSourcePage extends StatelessWidget {
  const OpenSourcePage({super.key});

  static const _projects = [
    ('Flutter', '跨平台客户端框架', 'https://github.com/flutter/flutter'),
    ('JHenTai', '下载、解析与交互流程参考', 'https://github.com/jiangtian616/JHenTai'),
    ('Seal', '首页与下载配置交互参考', 'https://github.com/JunkFood02/Seal'),
    (
      'EhTagTranslation',
      '标签翻译数据',
      'https://github.com/EhTagTranslation/Database',
    ),
    (
      'Archive at Home',
      '第三方归档服务 · archive-at-home.org',
      'https://archive-at-home.org/',
    ),
    ('Dio', 'HTTP 客户端', 'https://github.com/cfug/dio'),
    ('dart_pdf', 'PDF 生成', 'https://github.com/DavBfr/dart_pdf'),
  ];

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('开源软件')),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: ListView.separated(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
          itemCount: _projects.length,
          separatorBuilder: (_, _) => const SizedBox(height: 8),
          itemBuilder: (_, index) {
            final project = _projects[index];
            return Card(
              margin: EdgeInsets.zero,
              child: ListTile(
                title: Text(project.$1),
                subtitle: Text(project.$2),
                trailing: const Icon(Icons.open_in_new_rounded),
                onTap: () => launchUrl(
                  Uri.parse(project.$3),
                  mode: LaunchMode.externalApplication,
                ),
              ),
            );
          },
        ),
      ),
    ),
  );
}

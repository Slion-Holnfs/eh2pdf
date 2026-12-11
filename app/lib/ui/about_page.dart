import 'package:material_ui/material_ui.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'workspace_page.dart';

class AboutPage extends StatefulWidget {
  const AboutPage({super.key});

  @override
  State<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends State<AboutPage> {
  static const _features = [
    _AboutFeature(
      icon: Icons.extension_outlined,
      title: 'Venera 图源与默认目录',
      description: '支持 Venera 图源与 jsDelivr 默认目录，搜索、收藏及转换前预览展示站点提供的作者、评分与高亮标签。',
    ),
    _AboutFeature(
      icon: Icons.dns_outlined,
      title: '自定义仓库',
      description: '支持添加与管理自定义图源仓库地址，按需同步个人或社区维护的图源列表。',
    ),
    _AboutFeature(
      icon: Icons.photo_library_outlined,
      title: '本地图片与格式导出',
      description: '支持本地图片整理、排序与预览，可导出为 PDF（可选密码保护）或 CBZ 归档文件。',
    ),
    _AboutFeature(
      icon: Icons.lock_outline_rounded,
      title: '凭据设备加密',
      description: '图源访问凭据在当前设备本地加密保存，仅用于你主动启用的图源请求。',
    ),
  ];

  String? _version;
  bool _versionLoaded = false;

  @override
  void initState() {
    super.initState();
    _loadPackageInfo();
  }

  Future<void> _loadPackageInfo() async {
    try {
      final info = await PackageInfo.fromPlatform();
      final version = info.version.trim();
      final buildNumber = info.buildNumber.trim();
      final resolved = switch ((version.isEmpty, buildNumber.isEmpty)) {
        (true, true) => null,
        (false, true) => version,
        (true, false) => buildNumber,
        (false, false) => '$version+$buildNumber',
      };
      if (!mounted) {
        return;
      }
      setState(() {
        _version = resolved;
        _versionLoaded = true;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _version = null;
        _versionLoaded = true;
      });
    }
  }

  String get _versionLabel {
    if (!_versionLoaded) {
      return '正在读取版本…';
    }
    final version = _version;
    if (version == null || version.isEmpty) {
      return '未能读取版本';
    }
    return '版本 $version';
  }

  void _openOpenSourcePage() {
    Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => const OpenSourcePage()));
  }

  void _openLicenses() {
    showLicensePage(
      context: context,
      applicationName: 'EH To PDF',
      applicationVersion: _version,
      applicationIcon: const Padding(
        padding: EdgeInsets.only(top: 8),
        child: Icon(Icons.picture_as_pdf_rounded, size: 48),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return WorkspacePage(
      title: '关于',
      body: ListView(
        padding: WorkspacePage.pagePadding(context),
        children: [
          _AboutHeroCard(versionLabel: _versionLabel),
          WorkspaceSection(
            title: '功能概览',
            children: [
              for (final feature in _features) _FeatureRow(feature: feature),
            ],
          ),
          WorkspaceSection(
            title: '开源与许可',
            itemSpacing: 4,
            children: [
              _ActionRow(
                leadingIcon: Icons.code_rounded,
                title: '开源软件',
                subtitle: '组件与参考项目',
                trailingIcon: Icons.chevron_right,
                onTap: _openOpenSourcePage,
              ),
              _ActionRow(
                leadingIcon: Icons.description_outlined,
                title: '软件许可',
                subtitle: '查看第三方组件开源许可证',
                trailingIcon: Icons.chevron_right,
                onTap: _openLicenses,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AboutHeroCard extends StatelessWidget {
  const _AboutHeroCard({required this.versionLabel});

  final String versionLabel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final width = MediaQuery.sizeOf(context).width;
    final compact = width < 420;
    final textScale = MediaQuery.textScalerOf(context).scale(16) / 16;
    final stacked = width < 360 || textScale >= 1.35;

    final appIcon = SvgPicture.asset(
      'assets/icons/app.svg',
      width: 56,
      height: 56,
      excludeFromSemantics: true,
    );

    final titleBlock = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'EH To PDF',
          style: theme.textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 6),
        DecoratedBox(
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Text(
              versionLabel,
              style: theme.textTheme.labelMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: Card(
        margin: EdgeInsets.zero,
        elevation: 0,
        color: colorScheme.surfaceContainerLow,
        surfaceTintColor: Colors.transparent,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(
            color: colorScheme.outlineVariant.withAlpha(isDark ? 72 : 112),
          ),
        ),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 14 : 16,
            vertical: compact ? 16 : 18,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (stacked) ...[
                Align(alignment: Alignment.centerLeft, child: appIcon),
                const SizedBox(height: 12),
                titleBlock,
              ] else
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    appIcon,
                    const SizedBox(width: 14),
                    Expanded(child: titleBlock),
                  ],
                ),
              const SizedBox(height: 12),
              Text(
                '集图源扩展、本地图片整理与归档导出于一体的轻量工作台。',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AboutFeature {
  const _AboutFeature({
    required this.icon,
    required this.title,
    required this.description,
  });

  final IconData icon;
  final String title;
  final String description;
}

class _FeatureRow extends StatelessWidget {
  const _FeatureRow({required this.feature});

  final _AboutFeature feature;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final width = MediaQuery.sizeOf(context).width;
    final textScale = MediaQuery.textScalerOf(context).scale(16) / 16;
    final stacked = textScale >= 1.6 || (width < 360 && textScale >= 1.35);

    final iconBadge = DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.secondaryContainer.withAlpha(isDark ? 96 : 150),
        borderRadius: BorderRadius.circular(10),
      ),
      child: SizedBox(
        width: 36,
        height: 36,
        child: Icon(
          feature.icon,
          size: 19,
          color: colorScheme.onSecondaryContainer,
        ),
      ),
    );

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          feature.title,
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 3),
        Text(
          feature.description,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: colorScheme.onSurfaceVariant,
            height: 1.4,
          ),
        ),
      ],
    );

    if (stacked) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [iconBadge, const SizedBox(height: 8), content],
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(padding: const EdgeInsets.only(top: 1), child: iconBadge),
        const SizedBox(width: 12),
        Expanded(child: content),
      ],
    );
  }
}

class _ActionRow extends StatelessWidget {
  const _ActionRow({
    this.leadingIcon,
    required this.title,
    required this.subtitle,
    required this.trailingIcon,
    required this.onTap,
  });

  final IconData? leadingIcon;
  final String title;
  final String subtitle;
  final IconData trailingIcon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final width = MediaQuery.sizeOf(context).width;
    final textScale = MediaQuery.textScalerOf(context).scale(16) / 16;
    final stackLeading =
        leadingIcon != null &&
        (textScale >= 1.7 || (width < 360 && textScale >= 1.4));

    final leadingBadge = leadingIcon == null
        ? null
        : DecoratedBox(
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(10),
            ),
            child: SizedBox(
              width: 36,
              height: 36,
              child: Icon(
                leadingIcon,
                size: 20,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          );

    final textColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (leadingBadge != null && stackLeading) ...[
          leadingBadge,
          const SizedBox(height: 8),
        ],
        Text(
          title,
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          subtitle,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: colorScheme.onSurfaceVariant,
            height: 1.35,
          ),
        ),
      ],
    );

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (leadingBadge != null && !stackLeading) ...[
                  leadingBadge,
                  const SizedBox(width: 12),
                ],
                Expanded(child: textColumn),
                const SizedBox(width: 8),
                Icon(
                  trailingIcon,
                  size: 20,
                  color: colorScheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class OpenSourcePage extends StatelessWidget {
  const OpenSourcePage({super.key});

  static const _projects = [
    _OpenSourceProject(
      name: 'Flutter',
      summary: '跨平台客户端框架',
      url: 'https://github.com/flutter/flutter',
    ),
    _OpenSourceProject(
      name: 'JHenTai',
      summary: '下载、解析与交互流程参考',
      url: 'https://github.com/jiangtian616/JHenTai',
    ),
    _OpenSourceProject(
      name: 'Seal',
      summary: '首页与下载配置交互参考',
      url: 'https://github.com/JunkFood02/Seal',
    ),
    _OpenSourceProject(
      name: 'CFluxDo',
      summary: '加密 DNS 与 ECH 直连参考',
      url: 'https://github.com/1molchuan/CFluxDo',
    ),
    _OpenSourceProject(
      name: 'ech_http',
      summary: '原生加密 DNS 与 ECH 网络组件',
      url: 'https://github.com/ech-research/ech_http',
    ),
    _OpenSourceProject(
      name: 'EhTagTranslation',
      summary: '标签翻译数据',
      url: 'https://github.com/EhTagTranslation/Database',
    ),
    _OpenSourceProject(
      name: 'Archive at Home',
      summary: '第三方归档服务 · archive-at-home.org',
      url: 'https://archive-at-home.org/',
    ),
    _OpenSourceProject(
      name: 'Dio',
      summary: 'HTTP 客户端',
      url: 'https://github.com/cfug/dio',
    ),
    _OpenSourceProject(
      name: 'dart_pdf',
      summary: 'PDF 生成',
      url: 'https://github.com/DavBfr/dart_pdf',
    ),
  ];

  Future<void> _openProjectUrl(BuildContext context, String url) async {
    var launched = false;
    try {
      launched = await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {
      launched = false;
    }
    if (!launched && context.mounted) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(const SnackBar(content: Text('无法打开外部链接')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return WorkspacePage(
      title: '开源软件',
      body: ListView(
        padding: WorkspacePage.pagePadding(context),
        children: [
          WorkspaceSection(
            title: '组件与参考项目',
            itemSpacing: 4,
            children: [
              for (final project in _projects)
                _ActionRow(
                  title: project.name,
                  subtitle: project.summary,
                  trailingIcon: Icons.open_in_new_rounded,
                  onTap: () => _openProjectUrl(context, project.url),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _OpenSourceProject {
  const _OpenSourceProject({
    required this.name,
    required this.summary,
    required this.url,
  });

  final String name;
  final String summary;
  final String url;
}

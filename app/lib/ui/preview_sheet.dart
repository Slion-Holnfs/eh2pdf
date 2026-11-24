/// 转前预览:元数据解析完成后、下载开始前的确认面板(含画廊封面)。
library;

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';

import '../state.dart';
import 'cover_image.dart';

class PreviewSheet extends StatelessWidget {
  const PreviewSheet({super.key, required this.task});

  final ConvertTask task;

  String _fmtDate(int? posted) {
    if (posted == null || posted <= 0) return '未知';
    final dt = DateTime.fromMillisecondsSinceEpoch(posted * 1000);
    return '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final preview = AppState.instance.previewOf(task.id) ?? const {};
    final isSourcePreview = task.sourceRequest != null;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: isSourcePreview ? 0.5 : 0.75,
      minChildSize: 0.4,
      maxChildSize: 0.95,
      builder: (_, controller) => Column(
        children: [
          const Padding(
            padding: EdgeInsets.all(8),
            child: Text(
              '转前预览',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
            ),
          ),
          Expanded(
            child: isSourcePreview
                ? _buildSourcePreviewList(context, controller, preview)
                : _buildEhPreviewList(context, controller, preview),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () {
                      AppState.instance.cancel(task.id);
                      Navigator.of(context).pop();
                    },
                    child: const Text('取消'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    onPressed: () {
                      AppState.instance.confirm(task.id);
                      Navigator.of(context).pop();
                    },
                    child: const Text('开始转换'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _chip(String label, Object? value) {
    if (value == null) return const SizedBox.shrink();
    final v = '$value';
    if (v.isEmpty || v == 'null') return const SizedBox.shrink();
    return _block('$label：$v');
  }

  /// 标签 chip:应用 My Tags 高亮(颜色/背景/投票标记,
  /// 数据来自画廊页内联样式,与 JHenTai GalleryTag 语义一致)。
  Widget _tagChip(Map t) {
    final bg = _hex(t['background'] as String?);
    final fg = _hex(t['color'] as String?);
    final vote = t['vote'] as String?;
    final prefix = vote == 'up' ? '▲' : (vote == 'down' ? '▼' : '');
    return _block(
      '$prefix${t['display'] as String? ?? ''}',
      background: bg,
      foreground: fg,
    );
  }

  Widget _block(String text, {Color? background, Color? foreground}) {
    return Builder(
      builder: (context) {
        final colors = Theme.of(context).colorScheme;
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: background ?? colors.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: colors.outlineVariant),
          ),
          child: Text(
            text,
            style: Theme.of(context).textTheme.labelMedium
                ?.copyWith(color: foreground),
          ),
        );
      },
    );
  }

  Color? _hex(String? hex) {
    if (hex == null) return null;
    final h = hex.replaceFirst('#', '');
    final v = int.tryParse(h, radix: 16);
    if (v == null) return null;
    return Color(h.length == 6 ? 0xFF000000 | v : v);
  }

  Widget _buildSourcePreviewList(
    BuildContext context,
    ScrollController controller,
    Map<dynamic, dynamic> preview,
  ) {
    final request = task.sourceRequest!;
    final colors = Theme.of(context).colorScheme;
    final sourceName = _nonEmpty(request.sourceName);
    final title = _nonEmpty(request.title);
    final comicId = _nonEmpty(request.comicId);
    final chapterId = _nonEmpty(request.chapterId);
    final archiveId = _nonEmpty(request.archiveId);
    final qualityValue = _nonEmpty(request.qualityValue);

    final heading =
        title ??
        _nonEmpty(preview['title']) ??
        _nonEmpty(task.meta?.title) ??
        comicId ??
        archiveId ??
        sourceName ??
        _nonEmpty(task.url) ??
        '下载任务';

    final items = <(String, String)>[
      if (sourceName != null) ('图源', sourceName),
      if (title != null && title != heading) ('标题', title),
      if (comicId != null) ('作品 ID', comicId),
      if (chapterId != null) ('章节 ID', chapterId),
      if (archiveId != null) ('归档 ID', archiveId),
      if (qualityValue != null) ('画质', qualityValue),
    ];

    return ListView(
      controller: controller,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      children: [
        Text(
          heading,
          style: const TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w600,
            height: 1.35,
          ),
        ),
        if (items.isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: colors.surfaceContainerLow,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: colors.outlineVariant),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < items.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 12,
                      thickness: 0.5,
                      color: colors.outlineVariant,
                    ),
                  _infoRow(context, items[i].$1, items[i].$2),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildEhPreviewList(
    BuildContext context,
    ScrollController controller,
    Map<dynamic, dynamic> preview,
  ) {
    final tags = (preview['tags'] as List? ?? const []).cast<Map>();
    const maxTags = 80;
    final coverUrl = preview['cover_url'] as String?;
    final cover = ehCoverParams(
      task.options.accountName,
      galleryProfileId: task.options.galleryProfileId,
      site: task.parsed?.site ?? EhSite.ehentai,
    );

    return ListView(
      controller: controller,
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      children: [
        if (coverUrl != null && coverUrl.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Center(
              child: EhCoverImage(
                url: coverUrl,
                cookie: cover.cookie,
                proxy: cover.proxy,
                userAgent: cover.userAgent,
                domainFronting: cover.fronting,
                width: 180,
                height: 250,
                fit: BoxFit.contain,
              ),
            ),
          ),
        Text(
          preview['title'] as String? ?? task.meta?.title ?? task.url,
          style: const TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w600,
            height: 1.35,
          ),
        ),
        if (preview['title_jpn'] is String &&
            (preview['title_jpn'] as String).isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              preview['title_jpn'] as String,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ),
        const SizedBox(height: 8),
        SelectableText(
          preview['url'] as String? ?? task.url,
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _chip('分类', preview['category']),
            _chip('上传者', preview['uploader']),
            _chip('页数', preview['filecount']?.toString()),
            _chip(
              '体积',
              preview['size_human'] == null
                  ? null
                  : preview['size_estimated'] == true
                  ? '约 ${preview['size_human']}'
                  : preview['size_human'] as String?,
            ),
            _chip('评分', preview['rating']?.toString()),
            _chip('发布', _fmtDate(preview['posted'] as int?)),
          ],
        ),
        const SizedBox(height: 16),
        Text(
          '标签（${tags.length}${tags.length > maxTags ? '，显示前 $maxTags' : ''}）',
          style: const TextStyle(fontWeight: FontWeight.w600, height: 1.35),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final t in tags.take(maxTags)) _tagChip(t),
            if (tags.length > maxTags) _block('+${tags.length - maxTags}'),
          ],
        ),
      ],
    );
  }

  Widget _infoRow(BuildContext context, String label, String value) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 68,
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: SelectableText(
              value,
              style: theme.textTheme.bodyMedium?.copyWith(height: 1.4),
            ),
          ),
        ],
      ),
    );
  }

  String? _nonEmpty(Object? value) {
    if (value == null) return null;
    final text = '$value'.trim();
    if (text.isEmpty || text == 'null') return null;
    return text;
  }
}

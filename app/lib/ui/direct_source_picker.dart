/// 图源直连多选组件：按需弹出底部面板（移动端）或对话框（宽屏），
/// 支持搜索、实时接收目录图源并保留离线或已移除的已选脚本 URL。
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// 图源直连选择器中的目录图源条目。
@immutable
class DirectSourceOption {
  const DirectSourceOption({
    required this.identityUrl,
    required this.name,
    required this.key,
  });

  final String identityUrl;
  final String name;
  final String key;

  @override
  bool operator ==(Object other) =>
      other is DirectSourceOption &&
      other.identityUrl == identityUrl &&
      other.name == name &&
      other.key == key;

  @override
  int get hashCode => Object.hash(identityUrl, name, key);
}

/// 目录图源流的当前状态快照。
@immutable
class DirectSourceCatalogState {
  const DirectSourceCatalogState({
    this.sources = const [],
    this.loading = false,
    this.error,
  });

  final List<DirectSourceOption> sources;
  final bool loading;
  final Object? error;
}

/// 规范化直连图源脚本 URL 列表：去首尾空白、过滤空项、按原顺序去重。
List<String> normalizeDirectSourceUrls(Iterable<String> urls) {
  final result = <String>[];
  final seen = <String>{};
  for (final raw in urls) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || !seen.add(trimmed)) continue;
    result.add(trimmed);
  }
  return result;
}

const String _invalidDirectSourceLabel = '无效图源地址';

Uri? _parseSafeDirectSourceUri(String url) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  if (uri.hasAuthority) {
    final host = uri.host;
    if (host.contains('@') || host.toLowerCase().contains('%40')) {
      return null;
    }
    if (host.isEmpty && uri.scheme != 'file') return null;
    if (host.isEmpty && uri.pathSegments.every((s) => s.trim().isEmpty)) {
      return null;
    }
    return uri;
  }
  if (uri.scheme.isNotEmpty) return null;
  final path = uri.path;
  if (path.contains('@') ||
      path.contains(':') ||
      path.toLowerCase().contains('%40')) {
    return null;
  }
  return uri;
}

/// 生成用于副标题与搜索展示的脚本 URL，移除 userInfo、query 与 fragment。
///
/// 无效地址或存在凭据风险的回退返回空字符串，避免展示敏感信息。
String sanitizeDirectSourceUrl(String url) {
  final uri = _parseSafeDirectSourceUri(url);
  if (uri == null) return '';
  final stripped = uri.hasAuthority
      ? uri.replace(userInfo: '').removeFragment()
      : uri.removeFragment();
  final text = stripped.toString();
  if (!stripped.hasQuery) return text;
  final queryIndex = text.indexOf('?');
  return queryIndex >= 0 ? text.substring(0, queryIndex) : text;
}

/// 当图源不在当前目录中时，从脚本稳定 URL 提取可读展示名。
String fallbackDirectSourceLabel(String url) {
  final uri = _parseSafeDirectSourceUri(url);
  if (uri != null) {
    final segments = uri.pathSegments
        .map((segment) => segment.trim())
        .where((segment) => segment.isNotEmpty)
        .toList();
    if (segments.isNotEmpty) return segments.last;
    if (uri.host.isNotEmpty) return uri.host;
  }
  return _invalidDirectSourceLabel;
}

/// 按需弹出图源直连多选底部面板（移动端）或对话框（宽屏）。
///
/// 返回用户确认后的脚本 URL 列表；取消或直接关闭时返回 `null`。
Future<List<String>?> showDirectSourcePicker(
  BuildContext context, {
  required List<String> initialSelectedUrls,
  required ValueListenable<DirectSourceCatalogState> catalogListenable,
  VoidCallback? onRetry,
}) {
  final isCompact = MediaQuery.sizeOf(context).width < 600;
  if (isCompact) {
    return showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheetContext) {
        final media = MediaQuery.of(sheetContext);
        final availableHeight = math.max(
          0.0,
          media.size.height - media.viewInsets.bottom,
        );
        final sheetHeight = math.min(availableHeight * 0.78, 600.0);
        return Padding(
          padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
          child: SizedBox(
            height: sheetHeight,
            child: DirectSourcePickerView(
              initialSelectedUrls: initialSelectedUrls,
              catalogListenable: catalogListenable,
              onRetry: onRetry,
            ),
          ),
        );
      },
    );
  }
  return showDialog<List<String>>(
    context: context,
    builder: (dialogContext) {
      final media = MediaQuery.of(dialogContext);
      final availableHeight = math.max(
        0.0,
        media.size.height - media.viewInsets.bottom,
      );
      final maxHeight = math.min(availableHeight * 0.8, 620.0);
      return Dialog(
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 520, maxHeight: maxHeight),
          child: DirectSourcePickerView(
            initialSelectedUrls: initialSelectedUrls,
            catalogListenable: catalogListenable,
            onRetry: onRetry,
          ),
        ),
      );
    },
  );
}

class DirectSourcePickerView extends StatefulWidget {
  const DirectSourcePickerView({
    super.key,
    required this.initialSelectedUrls,
    required this.catalogListenable,
    this.onRetry,
  });

  final List<String> initialSelectedUrls;
  final ValueListenable<DirectSourceCatalogState> catalogListenable;
  final VoidCallback? onRetry;

  @override
  State<DirectSourcePickerView> createState() => _DirectSourcePickerViewState();
}

class _DirectSourcePickerViewState extends State<DirectSourcePickerView> {
  late final List<String> _initialUrls;
  late final Set<String> _selected;
  late final TextEditingController _searchController;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _initialUrls = normalizeDirectSourceUrls(widget.initialSelectedUrls);
    _selected = Set<String>.of(_initialUrls);
    _searchController = TextEditingController();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _toggleUrl(String url, bool checked) {
    setState(() {
      if (checked) {
        _selected.add(url);
      } else {
        _selected.remove(url);
      }
    });
  }

  List<String> _orderedSelectedUrls(List<DirectSourceOption> sources) {
    final result = <String>[];
    final seen = <String>{};
    for (final url in _initialUrls) {
      if (_selected.contains(url) && seen.add(url)) {
        result.add(url);
      }
    }
    for (final source in sources) {
      if (_selected.contains(source.identityUrl) &&
          seen.add(source.identityUrl)) {
        result.add(source.identityUrl);
      }
    }
    for (final url in _selected) {
      if (seen.add(url)) {
        result.add(url);
      }
    }
    return result;
  }

  String? _missingSubtitle(DirectSourceCatalogState catalog, String url) {
    final displayUrl = sanitizeDirectSourceUrl(url);
    if (catalog.loading && catalog.sources.isEmpty) {
      return displayUrl.isEmpty ? null : displayUrl;
    }
    return displayUrl.isEmpty
        ? '离线或已从目录移除'
        : '离线或已从目录移除 · $displayUrl';
  }

  String? _onlineSubtitle(DirectSourceOption source) {
    final displayUrl = sanitizeDirectSourceUrl(source.identityUrl);
    final showKey = source.key.isNotEmpty && source.key != source.name;
    if (showKey && displayUrl.isNotEmpty) {
      return '${source.key} · $displayUrl';
    }
    if (showKey) return source.key;
    return displayUrl.isEmpty ? null : displayUrl;
  }

  Widget? _buildSubtitle(ThemeData theme, String? text) {
    if (text == null || text.isEmpty) return null;
    return Text(
      text,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return ValueListenableBuilder<DirectSourceCatalogState>(
      valueListenable: widget.catalogListenable,
      builder: (context, catalog, _) {
        final onlineByUrl = <String, DirectSourceOption>{
          for (final source in catalog.sources) source.identityUrl: source,
        };
        final missingUrls = <String>[];
        final seenMissing = <String>{};
        for (final url in [..._initialUrls, ..._selected]) {
          if (!onlineByUrl.containsKey(url) && seenMissing.add(url)) {
            missingUrls.add(url);
          }
        }
        final normalizedQuery = _query.trim().toLowerCase();
        final filteredMissing = normalizedQuery.isEmpty
            ? missingUrls
            : missingUrls.where((url) {
                final label = fallbackDirectSourceLabel(url).toLowerCase();
                final displayUrl = sanitizeDirectSourceUrl(url).toLowerCase();
                return label.contains(normalizedQuery) ||
                    (displayUrl.isNotEmpty &&
                        displayUrl.contains(normalizedQuery));
              }).toList();
        final filteredOnline = normalizedQuery.isEmpty
            ? catalog.sources
            : catalog.sources.where((source) {
                final displayUrl = sanitizeDirectSourceUrl(
                  source.identityUrl,
                ).toLowerCase();
                return source.name.toLowerCase().contains(normalizedQuery) ||
                    source.key.toLowerCase().contains(normalizedQuery) ||
                    (displayUrl.isNotEmpty &&
                        displayUrl.contains(normalizedQuery));
              }).toList();

        final listChildren = <Widget>[
          if (filteredMissing.isNotEmpty) ...[
            _SectionLabel(
              text: catalog.loading && catalog.sources.isEmpty
                  ? '已选图源'
                  : '未在当前目录（保留已选）',
            ),
            for (final url in filteredMissing)
              CheckboxListTile(
                key: ValueKey('directSourceItem:$url'),
                value: _selected.contains(url),
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(
                  fallbackDirectSourceLabel(url),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: _buildSubtitle(
                  theme,
                  _missingSubtitle(catalog, url),
                ),
                onChanged: (checked) => _toggleUrl(url, checked ?? false),
              ),
          ],
          if (filteredOnline.isNotEmpty) ...[
            if (filteredMissing.isNotEmpty)
              const _SectionLabel(text: '当前目录图源'),
            for (final source in filteredOnline)
              CheckboxListTile(
                key: ValueKey('directSourceItem:${source.identityUrl}'),
                value: _selected.contains(source.identityUrl),
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(
                  source.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: _buildSubtitle(theme, _onlineSubtitle(source)),
                onChanged: (checked) =>
                    _toggleUrl(source.identityUrl, checked ?? false),
              ),
          ],
        ];

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('选择直连图源', style: theme.textTheme.titleMedium),
                        const SizedBox(height: 2),
                        Text(
                          '已选 ${_selected.length} 个 · 仅对勾选的图源启用直连',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_selected.isNotEmpty)
                    TextButton(
                      onPressed: () => setState(_selected.clear),
                      child: const Text('清空'),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: TextField(
                key: const ValueKey('directSourceSearch'),
                controller: _searchController,
                autocorrect: false,
                enableSuggestions: false,
                textInputAction: TextInputAction.search,
                onChanged: (value) => setState(() => _query = value),
                decoration: InputDecoration(
                  hintText: '搜索图源名称、标识或脚本地址',
                  prefixIcon: const Icon(Icons.search, size: 20),
                  suffixIcon: _query.isNotEmpty
                      ? IconButton(
                          tooltip: '清除搜索',
                          icon: const Icon(Icons.close, size: 18),
                          onPressed: () {
                            _searchController.clear();
                            setState(() => _query = '');
                          },
                        )
                      : null,
                  isDense: true,
                ),
              ),
            ),
            if (catalog.loading) const LinearProgressIndicator(minHeight: 2),
            if (catalog.error != null)
              Material(
                color: colorScheme.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.cloud_off_outlined,
                        size: 18,
                        color: colorScheme.onErrorContainer,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '图源目录加载失败，已保留已选图源',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colorScheme.onErrorContainer,
                          ),
                        ),
                      ),
                      if (widget.onRetry != null)
                        TextButton(
                          onPressed: widget.onRetry,
                          child: const Text('重试'),
                        ),
                    ],
                  ),
                ),
              ),
            if (!catalog.loading &&
                catalog.error == null &&
                catalog.sources.isEmpty &&
                normalizedQuery.isEmpty &&
                listChildren.isNotEmpty)
              Material(
                color: colorScheme.surfaceContainerHighest,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.source_outlined,
                        size: 18,
                        color: colorScheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '当前图源目录为空，已保留已选图源',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      if (widget.onRetry != null)
                        TextButton(
                          onPressed: widget.onRetry,
                          child: const Text('重试'),
                        ),
                    ],
                  ),
                ),
              ),
            const Divider(height: 1),
            Expanded(
              child: listChildren.isEmpty
                  ? _buildEmptyState(context, catalog, normalizedQuery)
                  : ListView(
                      key: const ValueKey('directSourceList'),
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      children: listChildren,
                    ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () => Navigator.of(
                      context,
                    ).pop(_orderedSelectedUrls(catalog.sources)),
                    child: const Text('确定'),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildEmptyState(
    BuildContext context,
    DirectSourceCatalogState catalog,
    String normalizedQuery,
  ) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final String message;
    final IconData icon;
    var showRetry = false;
    if (normalizedQuery.isNotEmpty) {
      icon = Icons.search_off_outlined;
      message = '没有匹配的图源';
    } else if (catalog.loading) {
      icon = Icons.sync_outlined;
      message = '正在加载图源目录...';
    } else if (catalog.error != null) {
      icon = Icons.cloud_off_outlined;
      message = '当前离线或目录不可用，暂无可选图源';
    } else {
      icon = Icons.source_outlined;
      message = '当前图源目录为空，请先同步图源仓库';
      showRetry = widget.onRetry != null;
    }
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 32, color: colorScheme.outline),
            const SizedBox(height: 8),
            Text(
              message,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            if (showRetry) ...[
              const SizedBox(height: 12),
              OutlinedButton(
                onPressed: widget.onRetry,
                child: const Text('重试'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: Text(
        text,
        style: theme.textTheme.labelMedium?.copyWith(
          color: theme.colorScheme.primary,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

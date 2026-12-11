import 'package:eh2pdf_core/eh2pdf_core.dart' show Diagnostics;
import 'package:material_ui/material_ui.dart';

import '../services/venera_library.dart';
import '../state.dart';

/// Compares a stored reference by object identity so refreshing source
/// capabilities or account snapshots invalidates loaded archive choices even
/// when value equality matches.
class ArchiveIdentityToken {
  const ArchiveIdentityToken(this.value);

  final Object? value;

  @override
  bool operator ==(Object other) =>
      other is ArchiveIdentityToken && identical(value, other.value);

  @override
  int get hashCode => identityHashCode(value);
}

class SourceArchiveChoices extends StatefulWidget {
  const SourceArchiveChoices({
    super.key,
    required this.source,
    required this.comicId,
    required this.comicTitle,
    this.metadata,
    this.scopeToken,
  });

  final VeneraSource source;
  final String comicId;
  final String comicTitle;
  final VeneraBook? metadata;
  final Object? scopeToken;

  static Object buildScopeKey({
    required VeneraSource source,
    required String comicId,
    Object? scopeToken,
  }) => (source, comicId, scopeToken);

  @override
  State<SourceArchiveChoices> createState() => _SourceArchiveChoicesState();
}

class _SourceArchiveChoicesState extends State<SourceArchiveChoices> {
  int _scopeSeq = 0;
  bool _loadInFlight = false;
  bool _loaded = false;
  String? _loadError;
  List<VeneraArchive> _archives = const [];

  bool _confirming = false;
  bool _submitting = false;
  int? _submittingIndex;
  String? _submitError;
  String? _submittedTitle;

  bool get _busy => _loadInFlight || _confirming || _submitting;

  Object get _currentScopeKey => SourceArchiveChoices.buildScopeKey(
    source: widget.source,
    comicId: widget.comicId,
    scopeToken: widget.scopeToken,
  );

  @override
  void didUpdateWidget(covariant SourceArchiveChoices oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldKey = SourceArchiveChoices.buildScopeKey(
      source: oldWidget.source,
      comicId: oldWidget.comicId,
      scopeToken: oldWidget.scopeToken,
    );
    if (oldKey != _currentScopeKey) {
      _resetForScopeChange();
    }
  }

  @override
  void dispose() {
    _scopeSeq++;
    super.dispose();
  }

  void _resetForScopeChange() {
    _scopeSeq++;
    _loadInFlight = false;
    _loaded = false;
    _loadError = null;
    _archives = const [];
    _confirming = false;
    _submitting = false;
    _submittingIndex = null;
    _submitError = null;
    _submittedTitle = null;
  }

  String _archiveTitle(VeneraArchive archive) {
    final title = archive.title.trim();
    if (title.isNotEmpty) return title;
    final id = archive.id.trim();
    return id.isNotEmpty ? id : '未命名归档';
  }

  String _formatError(Object error) {
    final text = error.toString().trim();
    if (text.isEmpty) return '操作失败，请稍后重试。';
    const prefixes = ['Exception: ', 'StateError: ', 'Bad state: '];
    for (final prefix in prefixes) {
      if (text.startsWith(prefix)) {
        final rest = text.substring(prefix.length).trim();
        if (rest.isNotEmpty) return rest;
      }
    }
    return text;
  }

  Future<void> _loadArchives() async {
    if (_busy) return;
    final seq = _scopeSeq;
    final source = widget.source;
    final comicId = widget.comicId;
    setState(() {
      _loadInFlight = true;
      _loaded = false;
      _loadError = null;
      _archives = const [];
      _submitError = null;
      _submittedTitle = null;
    });
    try {
      final list = await VeneraLibrary.instance.archives(source, comicId);
      if (!mounted || seq != _scopeSeq) return;
      setState(() {
        _loadInFlight = false;
        _loaded = true;
        _loadError = null;
        _archives = List<VeneraArchive>.unmodifiable(list);
      });
    } catch (e) {
      if (!mounted || seq != _scopeSeq) return;
      setState(() {
        _loadInFlight = false;
        _loaded = false;
        _loadError = _formatError(e);
      });
    }
  }

  Future<void> _onSelectArchive(int index, VeneraArchive selected) async {
    if (_busy) return;
    final seq = _scopeSeq;
    final source = widget.source;
    final comicId = widget.comicId;
    final comicTitle = widget.comicTitle;
    final archiveTitle = _archiveTitle(selected);
    final archiveDesc = selected.description.trim();

    setState(() {
      _confirming = true;
      _submitError = null;
    });

    bool? confirmed;
    try {
      confirmed = await _showConfirmDialog(
        comicLabel: comicTitle.trim().isEmpty ? comicId : comicTitle.trim(),
        archiveTitle: archiveTitle,
        archiveDescription: archiveDesc,
      );
    } finally {
      if (mounted && seq == _scopeSeq) {
        setState(() => _confirming = false);
      }
    }

    if (!mounted || seq != _scopeSeq || confirmed != true) {
      return;
    }

    setState(() {
      _submitting = true;
      _submittingIndex = index;
      _submitError = null;
      _submittedTitle = null;
    });

    try {
      await AppState.instance.submitSource(
        source,
        comicId,
        null,
        comicTitle,
        AppState.instance.homeSettings.toOptions(),
        archiveId: selected.id,
        metadata: widget.metadata,
      );
      if (!mounted || seq != _scopeSeq) return;
      setState(() {
        _submitting = false;
        _submittingIndex = null;
        _submittedTitle = archiveTitle;
      });
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger?.hideCurrentSnackBar();
      messenger?.showSnackBar(
        SnackBar(content: Text('已提交归档下载任务：$archiveTitle')),
      );
    } catch (e, stackTrace) {
      Diagnostics.handled('source_archive', '提交归档下载任务', e, stackTrace);
      if (!mounted || seq != _scopeSeq) return;
      setState(() {
        _submitting = false;
        _submittingIndex = null;
        _submitError = _formatError(e);
      });
    }
  }

  Future<bool?> _showConfirmDialog({
    required String comicLabel,
    required String archiveTitle,
    required String archiveDescription,
  }) {
    return showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final theme = Theme.of(dialogContext);
        final cs = theme.colorScheme;
        return AlertDialog(
          title: const Text('确认使用归档下载'),
          actionsOverflowButtonSpacing: 8,
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    comicLabel,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: cs.outlineVariant),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          archiveTitle,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          archiveDescription.isEmpty
                              ? '图源脚本未提供附加说明。'
                              : archiveDescription,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: cs.errorContainer.withAlpha(115),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: cs.error.withAlpha(80)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.warning_amber_rounded,
                          size: 18,
                          color: cs.onErrorContainer,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '确认后可能产生费用、消耗额度，或向远端发送 H@H 归档任务。请仔细核对上方说明后再继续。',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: cs.onErrorContainer,
                              height: 1.4,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  ValueListenableBuilder<HomeSettings>(
                    valueListenable: AppState.instance.homeSettingsListenable,
                    builder: (_, settings, _) => Text(
                      '将按首页导出设置入队：${settings.exportLabel}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('确认提交'),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 4,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.archive_outlined,
                  size: 16,
                  color: cs.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Text('归档下载', style: theme.textTheme.titleSmall),
              ],
            ),
            if (_loaded)
              TextButton(
                onPressed: _busy ? null : _loadArchives,
                child: const Text('重新加载'),
              )
            else if (!_loadInFlight && _loadError == null)
              OutlinedButton.icon(
                onPressed: _busy ? null : _loadArchives,
                icon: const Icon(Icons.download_for_offline_outlined),
                label: const Text('加载归档列表'),
              ),
          ],
        ),
        const SizedBox(height: 6),
        if (!_loaded && !_loadInFlight && _loadError == null)
          Text(
            '独立于普通章节下载。为避免预取收费链接，归档选项仅在手动加载后展示。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          )
        else if (_loadInFlight)
          Semantics(
            liveRegion: true,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      '正在向图源获取归档选项...',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          )
        else if (_loadError != null)
          _buildErrorBox(
            theme,
            _loadError!,
            onRetry: _busy ? null : _loadArchives,
          )
        else if (_archives.isEmpty)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: cs.surface,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: cs.outlineVariant),
            ),
            child: Text(
              '当前作品暂未提供可用归档选项。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          )
        else ...[
          Text(
            '点选归档将先展示完整说明并要求确认，不会自动选用收费项。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 240),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: cs.surface,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: cs.outlineVariant),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: _archives.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (_, idx) =>
                      _buildArchiveTile(theme, idx, _archives[idx]),
                ),
              ),
            ),
          ),
        ],
        if (_submitError != null) ...[
          const SizedBox(height: 8),
          _buildErrorBox(theme, _submitError!),
        ],
        if (_submittedTitle != null) ...[
          const SizedBox(height: 8),
          Semantics(
            liveRegion: true,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: cs.primaryContainer.withAlpha(90),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.check_circle_outline,
                    size: 16,
                    color: cs.onPrimaryContainer,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '已提交归档任务：$_submittedTitle',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onPrimaryContainer,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildArchiveTile(ThemeData theme, int index, VeneraArchive archive) {
    final cs = theme.colorScheme;
    final title = _archiveTitle(archive);
    final desc = archive.description.trim();
    final isSubmittingThis = _submitting && _submittingIndex == index;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: _busy ? null : () => _onSelectArchive(index, archive),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w500,
                          height: 1.35,
                        ),
                      ),
                      if (desc.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          desc,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                            height: 1.35,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (isSubmittingThis)
                  Semantics(
                    label: '正在提交归档任务',
                    child: const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                else
                  ExcludeSemantics(
                    child: Icon(
                      Icons.chevron_right,
                      size: 18,
                      color: _busy
                          ? cs.onSurfaceVariant.withAlpha(110)
                          : cs.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildErrorBox(
    ThemeData theme,
    String message, {
    VoidCallback? onRetry,
  }) {
    final cs = theme.colorScheme;
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: cs.errorContainer.withAlpha(140),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                message,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onErrorContainer,
                ),
              ),
            ),
            if (onRetry != null) ...[
              const SizedBox(width: 8),
              TextButton(
                onPressed: onRetry,
                style: TextButton.styleFrom(
                  foregroundColor: cs.onErrorContainer,
                ),
                child: const Text('重试'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

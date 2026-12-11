/// 官方 Venera EH 图源专用下载控件：批量画廊解析入队、直下/归档配置、并发线程与密钥入口。
library;

import 'dart:async';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../services/venera_library.dart';
import '../state.dart';
import 'choice_field.dart';
import 'field_body_hit_boundary.dart';
import 'keys_page.dart';

class GalleryDownloadControls extends StatefulWidget {
  const GalleryDownloadControls({super.key, required this.source});

  final VeneraSource source;

  @override
  State<GalleryDownloadControls> createState() =>
      _GalleryDownloadControlsState();
}

class _GalleryDownloadControlsState extends State<GalleryDownloadControls> {
  final _urlController = TextEditingController();
  final _urlFocus = FocusNode();

  String? _inputError;
  bool _submitting = false;
  late HomeSettings _home;
  int _archiveConcurrency = 4;
  int? _archiveConcurrencyDraft;
  bool _savingArchiveConcurrency = false;
  bool _archiveAdvancedExpanded = false;
  bool _tickersEnabled = true;
  bool _homeDirtyWhileHidden = false;
  bool _concurrencyDirtyWhileHidden = false;

  @override
  void initState() {
    super.initState();
    _home = AppState.instance.homeSettings;
    _archiveConcurrency = _readArchiveConcurrency();
    AppState.instance.homeSettingsListenable.addListener(
      _onHomeSettingsChanged,
    );
    AppState.instance.archiveConcurrencyVersion.addListener(
      _onArchiveConcurrencyChanged,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    final resumed = enabled && !_tickersEnabled;
    _tickersEnabled = enabled;
    if (resumed) {
      if (_homeDirtyWhileHidden) {
        _homeDirtyWhileHidden = false;
        _home = AppState.instance.homeSettings;
      }
      if (_concurrencyDirtyWhileHidden) {
        _concurrencyDirtyWhileHidden = false;
        if (!_savingArchiveConcurrency && _archiveConcurrencyDraft == null) {
          _archiveConcurrency = _readArchiveConcurrency(
            fallback: _archiveConcurrency,
          );
        }
      }
    }
  }

  @override
  void didUpdateWidget(covariant GalleryDownloadControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source.key != widget.source.key ||
        oldWidget.source.name != widget.source.name ||
        oldWidget.source.scriptUrl != widget.source.scriptUrl) {
      _inputError = null;
    }
  }

  @override
  void dispose() {
    AppState.instance.homeSettingsListenable.removeListener(
      _onHomeSettingsChanged,
    );
    AppState.instance.archiveConcurrencyVersion.removeListener(
      _onArchiveConcurrencyChanged,
    );
    _urlFocus.dispose();
    _urlController.dispose();
    super.dispose();
  }

  void _onHomeSettingsChanged() {
    if (!mounted) return;
    final next = AppState.instance.homeSettings;
    if (next == _home) return;
    if (!_tickersEnabled) {
      _homeDirtyWhileHidden = true;
      return;
    }
    setState(() => _home = next);
  }

  void _onArchiveConcurrencyChanged() {
    if (!mounted) return;
    if (_savingArchiveConcurrency || _archiveConcurrencyDraft != null) return;
    if (!_tickersEnabled) {
      _concurrencyDirtyWhileHidden = true;
      return;
    }
    final next = _readArchiveConcurrency(fallback: _archiveConcurrency);
    if (next == _archiveConcurrency) return;
    setState(() => _archiveConcurrency = next);
  }

  void _snack(String msg) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  int _clampConcurrency(int value) => value < 1 ? 1 : (value > 16 ? 16 : value);

  int _readArchiveConcurrency({int fallback = 4}) {
    try {
      return _clampConcurrency(Config.load().settings.archiveConcurrency);
    } catch (_) {
      return fallback;
    }
  }

  Future<void> _updateArchiveConcurrency(int value) async {
    final target = _clampConcurrency(value);
    final previous = _archiveConcurrency;
    if (target == previous) {
      if (_archiveConcurrencyDraft != null) {
        setState(() => _archiveConcurrencyDraft = null);
      }
      return;
    }
    setState(() {
      _archiveConcurrency = target;
      _archiveConcurrencyDraft = null;
      _savingArchiveConcurrency = true;
    });
    try {
      await AppState.instance.setArchiveConcurrency(target);
      if (!mounted) return;
      final saved = _readArchiveConcurrency(fallback: target);
      setState(() {
        _archiveConcurrency = saved;
        _savingArchiveConcurrency = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _archiveConcurrency = previous;
        _archiveConcurrencyDraft = null;
        _savingArchiveConcurrency = false;
      });
      _snack('更新归档并发线程失败：$e');
    }
  }

  Future<void> _pasteClipboard() async {
    String text;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      text = data?.text?.trim() ?? '';
    } catch (e) {
      if (!mounted) return;
      _snack('读取剪贴板失败：$e');
      return;
    }
    if (!mounted) return;
    if (text.isEmpty) {
      _snack('剪贴板暂无可粘贴的文本');
      return;
    }
    final existing = _urlController.text;
    final next = existing.trim().isEmpty
        ? text
        : '${existing.endsWith('\n') ? existing : '$existing\n'}$text';
    _urlController.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    if (_inputError != null) {
      setState(() => _inputError = null);
    }
  }

  void _openKeysPage() {
    unawaited(
      Navigator.of(context)
          .push(MaterialPageRoute<void>(builder: (_) => const KeysPage())),
    );
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final parsed = VeneraLibrary.instance.parseGalleryInputs(
      widget.source,
      _urlController.text,
    );
    if (parsed.errors.isNotEmpty) {
      final details = parsed.errors
          .take(3)
          .map((e) => '第 ${e.line} 行：${e.reason}')
          .join('\n');
      final msg = parsed.errors.length > 3
          ? '$details\n…另有 ${parsed.errors.length - 3} 行格式无法识别'
          : details;
      setState(() => _inputError = msg);
      _snack(
        parsed.errors.length == 1
            ? msg
            : '发现 ${parsed.errors.length} 行格式有误，请按提示检查',
      );
      return;
    }
    if (parsed.urls.isEmpty) {
      const msg = '请输入至少一条画廊链接、/s/ 图页或 gid/token';
      setState(() => _inputError = msg);
      _snack(msg);
      return;
    }

    setState(() {
      _submitting = true;
      _inputError = null;
    });
    try {
      await AppState.instance.submitGalleryBatch(
        widget.source,
        parsed.urls,
        AppState.instance.homeSettings.toOptions(),
      );
      if (!mounted) return;
      _urlController.clear();
      _snack('已将 ${parsed.urls.length} 个画廊加入下载队列');
    } catch (e, stackTrace) {
      Diagnostics.handled('download', '提交画廊下载任务', e, stackTrace);
      if (!mounted) return;
      _snack('提交下载任务失败：$e');
    } finally {
      if (mounted) {
        setState(() => _submitting = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final options = _home;
    final mode = options.mode == 'archive' ? 'archive' : 'direct';
    final imageSize = options.imageSize == 'original' ? 'original' : 'resample';
    final archiveSource = options.archiveSource == 'official'
        ? 'official'
        : 'aah';
    final dltype = options.dltype == 'res' ? 'res' : 'org';
    final update = AppState.instance.updateHomeSettings;

    final modeRouteHint = switch (mode) {
      'archive' => archiveSource == 'official' ? '官方归档（可能消耗 GP）' : 'AAH 节点归档',
      _ => imageSize == 'original' ? '原图直连下载' : '1280px 重采样直连',
    };

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.enter, control: true): () =>
            unawaited(_submit()),
        const SingleActivator(LogicalKeyboardKey.enter, meta: true): () =>
            unawaited(_submit()),
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 460;
          final keysButton = OutlinedButton.icon(
            key: const ValueKey('ehKeysButton'),
            style: compact
                ? OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                  )
                : null,
            onPressed: _openKeysPage,
            icon: Icon(Icons.key_outlined, size: compact ? 16 : 17),
            label: const Text(
              '密钥管理',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          );
          final submitButton = ValueListenableBuilder<TextEditingValue>(
            valueListenable: _urlController,
            builder: (_, value, _) {
              final canSubmit = !_submitting && value.text.trim().isNotEmpty;
              return FilledButton.icon(
                key: const ValueKey('submitDownloadButton'),
                onPressed: canSubmit ? () => unawaited(_submit()) : null,
                icon: _submitting
                    ? SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: colors.onSurface.withValues(alpha: 0.38),
                        ),
                      )
                    : const Icon(Icons.play_arrow_rounded),
                label: Text(
                  _submitting ? '正在入队…' : '加入下载队列',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              );
            },
          );

          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: ValueListenableBuilder<TextEditingValue>(
                      valueListenable: _urlController,
                      builder: (_, value, _) {
                        final parsed = value.text.trim().isEmpty
                            ? null
                            : VeneraLibrary.instance.parseGalleryInputs(
                                widget.source,
                                value.text,
                              );
                        final urlCount = parsed?.urls.length ?? 0;
                        final errCount = parsed?.errors.length ?? 0;
                        final hasErr = errCount > 0;
                        final hasAny = urlCount > 0 || hasErr;
                        return Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              '画廊地址或标识',
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (hasAny)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: hasErr
                                      ? colors.errorContainer
                                      : colors.primaryContainer,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  hasErr
                                      ? '$urlCount 条有效 · $errCount 条有误'
                                      : '$urlCount 条',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: hasErr
                                        ? colors.onErrorContainer
                                        : colors.onPrimaryContainer,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _urlController,
                    builder: (_, value, _) => value.text.isEmpty
                        ? const SizedBox.shrink()
                        : IconButton(
                            tooltip: '清空输入',
                            icon: const Icon(Icons.clear_rounded, size: 18),
                            onPressed: () {
                              _urlController.clear();
                              if (_inputError != null) {
                                setState(() => _inputError = null);
                              }
                            },
                          ),
                  ),
                  TextButton.icon(
                    onPressed: () => unawaited(_pasteClipboard()),
                    icon: const Icon(Icons.content_paste_rounded, size: 16),
                    label: const Text('粘贴'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              FieldBodyHitBoundary(
                child: TextField(
                  key: const ValueKey('galleryUrlInput'),
                  controller: _urlController,
                  focusNode: _urlFocus,
                  minLines: compact ? 2 : 3,
                  maxLines: compact ? 5 : 6,
                  keyboardType: TextInputType.multiline,
                  textInputAction: TextInputAction.newline,
                  style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
                  onChanged: (_) {
                    if (_inputError != null) {
                      setState(() => _inputError = null);
                    }
                  },
                  decoration: InputDecoration(
                    hintText: compact
                        ? '输入 /g/、/s/ 链接或 gid/token，每行一条'
                        : '输入 /g/ 画廊链接、/s/ 图页链接或 gid/token（如 123456/0123456789），每行一条',
                    hintMaxLines: compact ? 2 : 3,
                    helperText: compact
                        ? null
                        : '支持单条或批量提交，按 Ctrl/Cmd + Enter 快捷入队',
                    helperMaxLines: 2,
                    errorText: _inputError,
                    errorMaxLines: 4,
                  ),
                ),
              ),
              SizedBox(height: compact ? 10 : 12),
              Container(
                padding: EdgeInsets.all(compact ? 10 : 12),
                decoration: BoxDecoration(
                  color: colors.surfaceContainer.withValues(alpha: 0.6),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildChoiceSection(
                      context,
                      title: '下载方式',
                      labels: const {'direct': '直下', 'archive': '归档'},
                      value: mode,
                      onChanged: (v) => update(options.copyWith(mode: v)),
                      trailingText: modeRouteHint,
                      compact: compact,
                    ),
                    ChoiceSectionTransition(
                      child: Column(
                        key: ValueKey(mode),
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (mode == 'direct') ...[
                            SizedBox(height: compact ? 8 : 12),
                            _buildChoiceSection(
                              context,
                              title: '直下画质',
                              labels: const {
                                'resample': '重采样 1280px',
                                'original': '原图',
                              },
                              value: imageSize,
                              onChanged: (v) =>
                                  update(options.copyWith(imageSize: v)),
                              compact: compact,
                            ),
                          ],
                          if (mode == 'archive') ...[
                            SizedBox(height: compact ? 8 : 12),
                            _buildChoiceSection(
                              context,
                              title: '归档来源',
                              labels: const {'aah': 'AAH 节点', 'official': '官方'},
                              value: archiveSource,
                              onChanged: (v) =>
                                  update(options.copyWith(archiveSource: v)),
                              compact: compact,
                            ),
                            SizedBox(height: compact ? 10 : 12),
                            ChoiceField<String>(
                              key: ValueKey(('eh_dltype', dltype, archiveSource)),
                              isExpanded: true,
                              initialValue: dltype,
                              decoration: InputDecoration(
                                labelText: '归档画质',
                                helperText: archiveSource == 'aah'
                                    ? '重采样模式需 AAH 节点返回对应画质链接，否则会失败'
                                    : null,
                                helperMaxLines: 2,
                              ),
                              items: const [
                                DropdownMenuItem(
                                  value: 'org',
                                  child: Text('原图归档'),
                                ),
                                DropdownMenuItem(
                                  value: 'res',
                                  child: Text('重采样归档'),
                                ),
                              ],
                              onChanged: (v) {
                                if (v != null) {
                                  update(options.copyWith(dltype: v));
                                }
                              },
                            ),
                            SizedBox(height: compact ? 8 : 10),
                            _buildArchiveConcurrencySection(context),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              SizedBox(height: compact ? 10 : 14),
              if (constraints.maxWidth >= 280)
                Row(
                  children: [
                    keysButton,
                    const SizedBox(width: 8),
                    Expanded(child: submitButton),
                  ],
                )
              else
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    submitButton,
                    const SizedBox(height: 8),
                    keysButton,
                  ],
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildArchiveConcurrencySection(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final animationDuration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 200);
    const animationCurve = Curves.easeOutCubic;
    final current = _clampConcurrency(
      _archiveConcurrencyDraft ?? _archiveConcurrency,
    );
    return Material(
      color: colors.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: colors.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            key: const ValueKey('archiveConcurrencyToggle'),
            onTap: () => setState(
              () => _archiveAdvancedExpanded = !_archiveAdvancedExpanded,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.tune_rounded,
                      size: 16,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '归档并发线程',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelLarge?.copyWith(
                          height: 1.3,
                        ),
                      ),
                    ),
                    if (_savingArchiveConcurrency) ...[
                      const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      const SizedBox(width: 8),
                    ],
                    Text(
                      '$current 线程',
                      key: const ValueKey('archiveConcurrencyValue'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.primary,
                        fontWeight: FontWeight.w600,
                        height: 1.3,
                      ),
                    ),
                    const SizedBox(width: 4),
                    AnimatedRotation(
                      turns: _archiveAdvancedExpanded ? 0.5 : 0.0,
                      duration: animationDuration,
                      curve: animationCurve,
                      child: Icon(
                        Icons.expand_more_rounded,
                        size: 18,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          ChoiceSectionTransition(
            duration: animationDuration,
            alignment: Alignment.topCenter,
            child: _archiveAdvancedExpanded
                ? Padding(
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        LayoutBuilder(
                          builder: (_, constraints) {
                            final decrementButton = IconButton(
                              key: const ValueKey(
                                'archiveConcurrencyDecrement',
                              ),
                              tooltip: '减少线程',
                              constraints: const BoxConstraints(
                                minWidth: 48,
                                minHeight: 48,
                              ),
                              icon: const Icon(Icons.remove_rounded, size: 18),
                              onPressed:
                                  _savingArchiveConcurrency || current <= 1
                                  ? null
                                  : () => unawaited(
                                      _updateArchiveConcurrency(current - 1),
                                    ),
                            );
                            final incrementButton = IconButton(
                              key: const ValueKey(
                                'archiveConcurrencyIncrement',
                              ),
                              tooltip: '增加线程',
                              constraints: const BoxConstraints(
                                minWidth: 48,
                                minHeight: 48,
                              ),
                              icon: const Icon(Icons.add_rounded, size: 18),
                              onPressed:
                                  _savingArchiveConcurrency || current >= 16
                                  ? null
                                  : () => unawaited(
                                      _updateArchiveConcurrency(current + 1),
                                    ),
                            );
                            final slider = Slider(
                              key: const ValueKey('archiveConcurrencySlider'),
                              value: current.toDouble(),
                              min: 1,
                              max: 16,
                              divisions: 15,
                              label: '$current',
                              onChanged: _savingArchiveConcurrency
                                  ? null
                                  : (v) => setState(
                                      () => _archiveConcurrencyDraft =
                                          _clampConcurrency(v.round()),
                                    ),
                              onChangeEnd: _savingArchiveConcurrency
                                  ? null
                                  : (v) => unawaited(
                                      _updateArchiveConcurrency(v.round()),
                                    ),
                            );
                            if (constraints.maxWidth < 260) {
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  slider,
                                  Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceBetween,
                                    children: [
                                      decrementButton,
                                      incrementButton,
                                    ],
                                  ),
                                ],
                              );
                            }
                            return Row(
                              children: [
                                decrementButton,
                                Expanded(child: slider),
                                incrementButton,
                              ],
                            );
                          },
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          child: Text(
                            '仅作用于归档分片下载（1–16 路），数值过高容易触发限速',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                              height: 1.4,
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }

  Widget _buildChoiceSection(
    BuildContext context, {
    required String title,
    required Map<String, String> labels,
    required String value,
    required ValueChanged<String> onChanged,
    String? trailingText,
    bool compact = false,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              title,
              style: theme.textTheme.labelLarge?.copyWith(height: 1.35),
            ),
            if (trailingText != null) ...[
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  trailingText,
                  textAlign: TextAlign.end,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colors.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ],
        ),
        SizedBox(height: compact ? 6 : 8),
        SegmentedButton<String>(
          segments: [
            for (final entry in labels.entries)
              ButtonSegment(
                value: entry.key,
                label: Text(
                  entry.value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
              ),
          ],
          selected: {value},
          showSelectedIcon: false,
          onSelectionChanged: (values) {
            if (values.isNotEmpty) {
              onChanged(values.first);
            }
          },
        ),
      ],
    );
  }
}

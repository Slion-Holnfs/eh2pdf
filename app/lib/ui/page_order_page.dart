import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../state.dart';
import 'page_preview_image.dart';

class PageOrderPage extends StatefulWidget {
  const PageOrderPage({super.key, required this.task});

  final ConvertTask task;

  @override
  State<PageOrderPage> createState() => _PageOrderPageState();
}

class _PageOrderPageState extends State<PageOrderPage>
    with SingleTickerProviderStateMixin {
  static const Duration _swapDuration = Duration(milliseconds: 220);

  List<int>? _order;
  int _misplacedCount = 0;
  late int _lastPageCount;
  late final AnimationController _swapController;
  late final CurvedAnimation _swapCurve;
  final Map<int, BuildContext> _mountedItems = <int, BuildContext>{};
  final Map<int, double> _swapOffsets = <int, double>{};
  bool _submitting = false;

  List<String> get _pages => widget.task.reviewPages;

  int get _pageCount => _pages.length;

  int _originalIndexAt(int index) => _order?[index] ?? index;

  bool get _modified => _misplacedCount > 0;

  List<int> _ensureOrder() =>
      _order ??= List<int>.generate(_pageCount, (i) => i, growable: false);

  List<int> _buildSubmittedOrder() {
    final order = _order;
    if (order == null) {
      return List<int>.generate(_pageCount, (i) => i);
    }
    return List<int>.of(order);
  }

  void _moveOrderItem(int oldIdx, int newIdx) {
    if (oldIdx == newIdx) return;
    final order = _ensureOrder();
    void writeIndex(int index, int value) {
      final prev = order[index];
      if (prev == value) return;
      if (prev == index) {
        _misplacedCount++;
      } else if (value == index) {
        _misplacedCount--;
      }
      order[index] = value;
    }

    final moved = order[oldIdx];
    final step = oldIdx < newIdx ? 1 : -1;
    for (var i = oldIdx; i != newIdx; i += step) {
      writeIndex(i, order[i + step]);
    }
    writeIndex(newIdx, moved);
    if (_misplacedCount == 0) {
      _order = null;
    }
  }

  @override
  void initState() {
    super.initState();
    _lastPageCount = _pageCount;
    _swapController = AnimationController(
      vsync: this,
      duration: _swapDuration,
      value: 1.0,
    )..addStatusListener(_onSwapStatus);
    _swapCurve = CurvedAnimation(
      parent: _swapController,
      curve: Curves.easeOutCubic,
    );
  }

  @override
  void didUpdateWidget(covariant PageOrderPage old) {
    super.didUpdateWidget(old);
    if (widget.task.id != old.task.id || _pageCount != _lastPageCount) {
      _clearSwapAnimation(notify: false);
      _order = null;
      _misplacedCount = 0;
      _lastPageCount = _pageCount;
    }
  }

  @override
  void dispose() {
    _swapController.removeStatusListener(_onSwapStatus);
    _swapCurve.dispose();
    _swapController.dispose();
    _mountedItems.clear();
    super.dispose();
  }

  void _onSwapStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed &&
        _swapOffsets.isNotEmpty &&
        mounted) {
      setState(_swapOffsets.clear);
    }
  }

  void _onItemAttach(int orig, BuildContext ctx) {
    _mountedItems[orig] = ctx;
  }

  void _onItemDetach(int orig, BuildContext ctx) {
    if (_mountedItems[orig] == ctx) {
      _mountedItems.remove(orig);
    }
  }

  double? _measureItemHeight(int orig) {
    final ctx = _mountedItems[orig];
    if (ctx == null || !ctx.mounted) return null;
    final ro = ctx.findRenderObject();
    if (ro is! RenderBox || !ro.attached || !ro.hasSize) return null;
    final height = ro.size.height;
    return height.isFinite && height > 0 ? height : null;
  }

  void _clearSwapAnimation({bool notify = true}) {
    final hadOffsets = _swapOffsets.isNotEmpty;
    _swapOffsets.clear();
    if (_swapController.isAnimating) {
      _swapController.stop();
    }
    if (_swapController.value != 1.0) {
      _swapController.value = 1.0;
    }
    if (notify && hadOffsets && mounted) {
      setState(() {});
    }
  }

  void _onReorderStart(int _) {
    _clearSwapAnimation();
  }

  void _onReorder(int oldIdx, int newIdx) {
    if (_submitting ||
        oldIdx < 0 ||
        oldIdx >= _pageCount ||
        newIdx < 0 ||
        newIdx >= _pageCount) {
      return;
    }
    if (oldIdx == newIdx) {
      _clearSwapAnimation();
      return;
    }
    _clearSwapAnimation(notify: false);
    setState(() => _moveOrderItem(oldIdx, newIdx));
  }

  void _move(int i, int delta) {
    final dst = i + delta;
    if (_submitting ||
        delta == 0 ||
        i < 0 ||
        i >= _pageCount ||
        dst < 0 ||
        dst >= _pageCount) {
      return;
    }
    if (delta.abs() != 1 || MediaQuery.disableAnimationsOf(context)) {
      _clearSwapAnimation(notify: false);
      setState(() => _moveOrderItem(i, dst));
      return;
    }
    final upperIdx = i < dst ? i : dst;
    final lowerIdx = i < dst ? dst : i;
    final upperOrig = _originalIndexAt(upperIdx);
    final lowerOrig = _originalIndexAt(lowerIdx);
    final rawUpperH = _measureItemHeight(upperOrig);
    final rawLowerH = _measureItemHeight(lowerOrig);
    final upperH = rawUpperH ?? rawLowerH;
    final lowerH = rawLowerH ?? rawUpperH;
    if (upperH == null || lowerH == null) {
      _clearSwapAnimation(notify: false);
      setState(() => _moveOrderItem(upperIdx, lowerIdx));
      return;
    }

    final remaining = _swapController.isAnimating
        ? 1.0 - _swapCurve.value
        : 0.0;
    if (remaining > 0.0 && _swapOffsets.isNotEmpty) {
      _swapOffsets.updateAll((_, dy) => dy * remaining);
      _swapOffsets.removeWhere((_, dy) => dy.abs() < 0.5);
    } else {
      _swapOffsets.clear();
    }
    _swapOffsets[lowerOrig] = (_swapOffsets[lowerOrig] ?? 0.0) + upperH;
    _swapOffsets[upperOrig] = (_swapOffsets[upperOrig] ?? 0.0) - lowerH;
    _swapOffsets.removeWhere((_, dy) => dy.abs() < 0.5);

    setState(() => _moveOrderItem(upperIdx, lowerIdx));
    if (_swapOffsets.isEmpty) {
      if (_swapController.isAnimating) {
        _swapController.stop();
      }
      _swapController.value = 1.0;
    } else {
      _swapController.forward(from: 0.0);
    }
  }

  void _reset() {
    if (_submitting || !_modified) return;
    _clearSwapAnimation(notify: false);
    setState(() {
      _order = null;
      _misplacedCount = 0;
    });
  }

  Future<void> _confirm() async {
    if (_submitting || _pageCount == 0) return;
    final order = _buildSubmittedOrder();
    _clearSwapAnimation(notify: false);
    setState(() => _submitting = true);
    try {
      await Future<void>.sync(
        () => AppState.instance.confirmPageOrder(widget.task.id, order),
      );
      if (mounted) Navigator.of(context).pop();
    } catch (e, stackTrace) {
      Diagnostics.handled('page_order', '提交校序结果', e, stackTrace);
      if (!mounted) return;
      setState(() => _submitting = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('提交失败：$e')));
    }
  }

  Widget _iconBtn(String tip, IconData icon, VoidCallback? onTap) => IconButton(
    tooltip: tip,
    constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
    onPressed: onTap,
    icon: Icon(icon),
  );

  Future<void> _openPreview(int initial) {
    var idx = initial;
    return showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) =>
            _buildPreview(ctx, idx, (n) => setDlg(() => idx = n)),
      ),
    );
  }

  Widget _buildPreview(BuildContext ctx, int idx, ValueChanged<int> onPage) {
    final cs = Theme.of(ctx).colorScheme;
    final size = MediaQuery.sizeOf(ctx);
    final path = _pages[_originalIndexAt(idx)];
    final viewer = InteractiveViewer(
      key: ValueKey<int>(idx),
      minScale: 1,
      maxScale: 5,
      child: pageImage(
        File(path),
        width: double.infinity,
        height: double.infinity,
        fit: BoxFit.contain,
        errorBuilder: (c, e, s) => Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.broken_image_outlined,
                size: 48,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(height: 8),
              const Text('无法加载图片'),
            ],
          ),
        ),
      ),
    );
    return Dialog(
      insetPadding: const EdgeInsets.all(16),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: (size.width - 32).clamp(0.0, 960.0).toDouble(),
        height: size.height * 0.85,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 4, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      p.basename(path),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(ctx).textTheme.titleSmall,
                    ),
                  ),
                  const SizedBox(width: 4),
                  _iconBtn('关闭', Icons.close, () => Navigator.of(ctx).pop()),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(child: viewer),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: LayoutBuilder(
                builder: (ctx, barConstraints) {
                  final prevBtn = _iconBtn(
                    '上一页',
                    Icons.chevron_left,
                    idx > 0 ? () => onPage(idx - 1) : null,
                  );
                  final nextBtn = _iconBtn(
                    '下一页',
                    Icons.chevron_right,
                    idx < _pageCount - 1 ? () => onPage(idx + 1) : null,
                  );
                  final pageLabel = Text(
                    '第 ${idx + 1} / $_pageCount 页',
                    textAlign: TextAlign.center,
                  );
                  final stacked =
                      barConstraints.maxWidth < 220 ||
                      (barConstraints.maxWidth < 300 &&
                          MediaQuery.textScalerOf(ctx).scale(14) > 22);
                  if (stacked) {
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        pageLabel,
                        const SizedBox(height: 4),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [prevBtn, nextBtn],
                        ),
                      ],
                    );
                  }
                  return Row(
                    children: [
                      prevBtn,
                      Expanded(child: pageLabel),
                      nextBtn,
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildItem(ThemeData theme, int i, int cacheW, bool compact) {
    final cs = theme.colorScheme;
    final tt = theme.textTheme;
    final orig = _originalIndexAt(i);
    final path = _pages[orig];
    final actions = <Widget>[
      _iconBtn('查看大图', Icons.zoom_in, () => _openPreview(i)),
      _iconBtn(
        '上移',
        Icons.arrow_upward,
        i > 0 && !_submitting ? () => _move(i, -1) : null,
      ),
      _iconBtn(
        '下移',
        Icons.arrow_downward,
        i < _pageCount - 1 && !_submitting ? () => _move(i, 1) : null,
      ),
    ];
    final thumb = ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: Container(
        width: 56,
        height: 76,
        color: cs.secondaryContainer,
        child: pageImage(
          File(path),
          fit: BoxFit.cover,
          cacheWidth: cacheW,
          gaplessPlayback: true,
          filterQuality: FilterQuality.low,
          errorBuilder: (c, e, s) => Center(
            child: Icon(
              Icons.broken_image_outlined,
              color: cs.onSecondaryContainer,
            ),
          ),
        ),
      ),
    );
    final dragHandle = ReorderableDragStartListener(
      index: i,
      enabled: !_submitting,
      child: Tooltip(
        message: '拖动重排',
        child: MouseRegion(
          cursor: SystemMouseCursors.grab,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            child: const Center(child: Icon(Icons.drag_handle)),
          ),
        ),
      ),
    );
    final info = Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            orig == i ? '第 ${i + 1} 页' : '第 ${i + 1} 页 · 原第 ${orig + 1} 页',
            style: tt.titleSmall,
          ),
          const SizedBox(height: 2),
          Text(
            p.basename(path),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
    final card = Card(
      margin: const EdgeInsets.only(bottom: 8),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _openPreview(i),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: compact
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        thumb,
                        const SizedBox(width: 12),
                        info,
                        const SizedBox(width: 4),
                        dragHandle,
                      ],
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 4,
                      runSpacing: 4,
                      alignment: WrapAlignment.end,
                      children: actions,
                    ),
                  ],
                )
              : Row(
                  children: [
                    thumb,
                    const SizedBox(width: 12),
                    info,
                    const SizedBox(width: 8),
                    ...actions,
                    const SizedBox(width: 4),
                    dragHandle,
                  ],
                ),
        ),
      ),
    );
    return _SwapItem(
      key: ValueKey<int>(orig),
      orig: orig,
      startOffset: _swapOffsets[orig] ?? 0.0,
      animation: _swapCurve,
      onAttach: _onItemAttach,
      onDetach: _onItemDetach,
      child: card,
    );
  }

  Widget _proxyDecorator(Widget child, int index, Animation<double> animation) {
    return _DragProxyMarker(
      child: AnimatedBuilder(
        animation: animation,
        builder: (ctx, child) {
          final t = Curves.easeInOut.transform(animation.value);
          final theme = Theme.of(ctx);
          final reduceMotion = MediaQuery.disableAnimationsOf(ctx);
          final baseElevation = theme.cardTheme.elevation ?? 1.0;
          final elevation = baseElevation + 6.0 * t;
          final scale = reduceMotion ? 1.0 : 1.0 + 0.015 * t;
          return Transform.scale(
            scale: scale,
            child: Material(
              type: MaterialType.transparency,
              child: Theme(
                data: theme.copyWith(
                  cardTheme: theme.cardTheme.copyWith(elevation: elevation),
                ),
                child: child!,
              ),
            ),
          );
        },
        child: child,
      ),
    );
  }

  Widget _buildBody(
    BuildContext ctx,
    ThemeData theme,
    int cacheW,
    double maxW,
  ) {
    final cs = theme.colorScheme;
    final tt = theme.textTheme;
    final title = widget.task.displayTitle.trim();
    final hPad = maxW > 880 ? (maxW - 880) / 2 + 16 : 12.0;
    final compact = maxW < 560 || MediaQuery.textScalerOf(ctx).scale(14) > 22;
    final list = _pageCount == 0
        ? const Center(child: Text('暂无可校序图片'))
        : ReorderableListView.builder(
            padding: EdgeInsets.fromLTRB(hPad, 12, hPad, 24),
            buildDefaultDragHandles: false,
            proxyDecorator: _proxyDecorator,
            onReorderStart: _onReorderStart,
            header: Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (title.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: tt.titleMedium,
                      ),
                    ),
                  Text(
                    '共 $_pageCount 页${_modified ? '（已调整）' : ''} · 拖动或点箭头调整，关闭返回保留待校序任务',
                    style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            itemCount: _pageCount,
            onReorderItem: _onReorder,
            itemBuilder: (ctx, i) => _buildItem(theme, i, cacheW, compact),
          );
    return Column(
      children: [
        Expanded(child: list),
        const Divider(height: 1),
        SafeArea(
          top: false,
          child: Container(
            width: double.infinity,
            padding: EdgeInsets.symmetric(horizontal: hPad, vertical: 12),
            child: Builder(
              builder: (ctx) {
                final narrowActions =
                    maxW < 400 || MediaQuery.textScalerOf(ctx).scale(14) > 20;
                final resetBtn = OutlinedButton.icon(
                  onPressed: _modified && !_submitting ? _reset : null,
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 48),
                  ),
                  icon: const Icon(Icons.restore),
                  label: const Text('恢复初始顺序'),
                );
                final confirmBtn = FilledButton.icon(
                  onPressed: _submitting || _pageCount == 0 ? null : _confirm,
                  style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
                  icon: _submitting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.check),
                  label: Text(_submitting ? '提交中…' : '确认并合成'),
                );
                if (narrowActions) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [confirmBtn, const SizedBox(height: 8), resetBtn],
                  );
                }
                return Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  alignment: WrapAlignment.end,
                  children: [resetBtn, confirmBtn],
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cacheW = (80 * MediaQuery.devicePixelRatioOf(context))
        .round()
        .clamp(80, 320)
        .toInt();
    return PopScope(
      canPop: !_submitting,
      child: Scaffold(
        appBar: AppBar(title: const Text('合成前校序')),
        body: LayoutBuilder(
          builder: (ctx, c) => _buildBody(ctx, theme, cacheW, c.maxWidth),
        ),
      ),
    );
  }
}

class _DragProxyMarker extends InheritedWidget {
  const _DragProxyMarker({required super.child});

  @override
  bool updateShouldNotify(_DragProxyMarker oldWidget) => false;
}

class _SwapItem extends StatefulWidget {
  const _SwapItem({
    super.key,
    required this.orig,
    required this.startOffset,
    required this.animation,
    required this.onAttach,
    required this.onDetach,
    required this.child,
  });

  final int orig;
  final double startOffset;
  final Animation<double> animation;
  final void Function(int orig, BuildContext context) onAttach;
  final void Function(int orig, BuildContext context) onDetach;
  final Widget child;

  @override
  State<_SwapItem> createState() => _SwapItemState();
}

class _SwapItemState extends State<_SwapItem> {
  bool _initialized = false;
  bool _isProxy = false;
  bool _listening = false;

  void _onTick() {
    if (mounted) {
      setState(() {});
    }
  }

  void _syncListener() {
    final shouldListen = !_isProxy && widget.startOffset != 0.0;
    if (shouldListen && !_listening) {
      widget.animation.addListener(_onTick);
      _listening = true;
    } else if (!shouldListen && _listening) {
      widget.animation.removeListener(_onTick);
      _listening = false;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialized) {
      _initialized = true;
      _isProxy =
          context.getInheritedWidgetOfExactType<_DragProxyMarker>() != null;
      if (!_isProxy) {
        widget.onAttach(widget.orig, context);
      }
      _syncListener();
    }
  }

  @override
  void didUpdateWidget(covariant _SwapItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_initialized && !_isProxy && oldWidget.orig != widget.orig) {
      oldWidget.onDetach(oldWidget.orig, context);
      widget.onAttach(widget.orig, context);
    }
    if (oldWidget.animation != widget.animation && _listening) {
      oldWidget.animation.removeListener(_onTick);
      _listening = false;
    }
    if (_initialized) {
      _syncListener();
    }
  }

  @override
  void dispose() {
    if (_listening) {
      widget.animation.removeListener(_onTick);
      _listening = false;
    }
    if (_initialized && !_isProxy) {
      widget.onDetach(widget.orig, context);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dy = _isProxy || widget.startOffset == 0.0
        ? 0.0
        : widget.startOffset * (1.0 - widget.animation.value);
    return Transform.translate(offset: Offset(0, dy), child: widget.child);
  }
}

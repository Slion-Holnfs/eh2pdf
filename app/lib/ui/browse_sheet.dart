/// 收藏夹/搜索导入:解析列表页,勾选图廊批量入队。
///
/// - 列表项显示封面缩略图与标签(汉化 + My Tags 高亮颜色/投票标记);
/// - 搜索支持 tag 联想:300ms 防抖,中文/命名空间缩写均可输入,
///   点选后按 JHenTai 同款格式插入 `ns:"key$" `(EH 精确匹配语法)。
library;

import 'dart:async';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';

import '../state.dart';
import 'cover_image.dart';

class BrowseSheet extends StatefulWidget {
  const BrowseSheet({super.key});

  @override
  State<BrowseSheet> createState() => _BrowseSheetState();
}

class _BrowseSheetState extends State<BrowseSheet> {
  String _kind = 'favorites';
  int _page = 0;
  String? _account;
  final _termController = TextEditingController();
  final _selected = <int>{};

  // tag 联想(镜像 JHenTai search_page_logic_mixin:300ms 防抖 + searchTags)
  TagDb? _tagDb;
  List<TagAutocomplete> _suggestions = const [];
  Timer? _debounce;
  final FocusNode _searchFocus = FocusNode();

  List<Account> get _accounts =>
      Config.load().accounts.where((a) => a.enabled).toList();

  @override
  void initState() {
    super.initState();
    AppState.instance.addListener(_onState);
    _account = _accounts.isEmpty ? null : _accounts.first.name;
    _fetch();
    _loadTagDb();
  }

  @override
  void dispose() {
    AppState.instance.removeListener(_onState);
    _termController.dispose();
    _debounce?.cancel();
    _searchFocus.dispose();
    super.dispose();
  }

  void _onState() {
    if (mounted) setState(() {});
  }

  /// 载入 EhTagTranslation 汉化库(标签翻译 + 联想);缺失时后台下载。
  Future<void> _loadTagDb() async {
    try {
      final s = Config.load().settings;
      var db = await TagDb.loadOrNull(Config.dataDirPath);
      db ??= await TagDb.fetch(
        Config.dataDirPath,
        proxy: s.globalProxy,
        userAgent: s.userAgent,
      );
      if (mounted) setState(() => _tagDb = db);
    } catch (_) {
      // 无网络时仅无汉化/联想,列表仍可用
    }
  }

  void _fetch() {
    if (_kind == 'search') {
      final term = _termController.text.trim();
      if (term.isEmpty) return;
      AppState.instance.browseSearch(term, page: _page, accountName: _account);
    } else {
      AppState.instance.browseFavorites(page: _page, accountName: _account);
    }
  }

  // ------------------------------------------------------------ tag 联想

  void _onSearchChanged(String text) {
    _debounce?.cancel();
    if (text.trim().isEmpty) {
      setState(() => _suggestions = const []);
      return;
    }
    // 仅搜索未在防抖窗口内的输入(与 JHenTai waitAndSearchTags 一致)
    _debounce = Timer(const Duration(milliseconds: 300), () {
      final db = _tagDb;
      if (db == null || !mounted) return;
      setState(() => _suggestions = db.searchTags(text, limit: 50));
    });
  }

  void _applySuggestion(TagAutocomplete s) {
    final text = _termController.text;
    _termController.text = text.substring(0, s.matchStart) + s.insert;
    _termController.selection = TextSelection.collapsed(
      offset: _termController.text.length,
    );
    _searchFocus.requestFocus();
    setState(() => _suggestions = const []);
  }

  // ------------------------------------------------------------ 列表项

  Widget _tagChip(String raw, GalleryTagStyle? st) {
    final info = _tagDb == null ? null : translateTag(raw, _tagDb!);
    final text = info?.display ?? raw;
    final vote = st?.vote;
    final prefix = vote == 'up' ? '▲' : (vote == 'down' ? '▼' : '');
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color:
            _hexColor(st?.background) ??
            theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        '$prefix$text',
        style: TextStyle(
          fontSize: 11,
          color: _hexColor(st?.color) ?? theme.textTheme.bodySmall?.color,
        ),
      ),
    );
  }

  Color? _hexColor(String? hex) {
    if (hex == null) return null;
    final h = hex.replaceFirst('#', '');
    final v = int.tryParse(h, radix: 16);
    if (v == null) return null;
    return Color(h.length == 6 ? 0xFF000000 | v : v);
  }

  Widget _entryTile(GalleryEntry e) {
    final cover = ehCoverParams(_account);
    final meta = '${e.category ?? ''} ${e.pages != null ? '${e.pages} 页' : ''}'
        .trim();
    final selected = _selected.contains(e.gid);
    void toggle() => setState(() {
      if (selected) {
        _selected.remove(e.gid);
      } else {
        _selected.add(e.gid);
      }
    });
    // 封面放在标题与标签的左端(自定义行布局;整行可点选)
    return InkWell(
      onTap: toggle,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Checkbox(
              value: selected,
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onChanged: (_) => toggle(),
            ),
            if (e.thumbUrl != null) ...[
              EhCoverImage(
                url: e.thumbUrl!,
                cookie: cover.cookie,
                proxy: cover.proxy,
                userAgent: cover.userAgent,
                domainFronting: cover.fronting,
                width: 56,
                height: 76,
              ),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    e.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w500),
                  ),
                  if (meta.isNotEmpty)
                    Text(meta, style: Theme.of(context).textTheme.bodySmall),
                  if (e.tags.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Wrap(
                        spacing: 4,
                        runSpacing: 2,
                        children: [
                          for (final t in e.tags.take(6))
                            _tagChip(t, e.tagStyles[t]),
                          if (e.tags.length > 6)
                            Text(
                              '+${e.tags.length - 6}',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _enqueueSelected() {
    final state = AppState.instance;
    final urls = [
      for (final e in state.browseEntries)
        if (_selected.contains(e.gid)) e.galleryUrl,
    ];
    if (urls.isEmpty) return;
    // 遵循首页设置的规则(模式/尺寸/封面/CBZ/确认),而非写死默认值
    state.submitBatch(urls, AppState.instance.homeSettings.toOptions());
    Navigator.of(context).pop();
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('已加入 ${urls.length} 个任务')));
  }

  @override
  Widget build(BuildContext context) {
    final state = AppState.instance;
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.85,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Row(
                children: [
                  const Text(
                    '从站点导入',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
                  ),
                  const Spacer(),
                  if (_accounts.isNotEmpty)
                    DropdownButton<String>(
                      value: _account,
                      items: [
                        for (final a in _accounts)
                          DropdownMenuItem(value: a.name, child: Text(a.name)),
                      ],
                      onChanged: (v) {
                        setState(() => _account = v);
                        _fetch();
                      },
                    ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final compact = constraints.maxWidth < 620;
                  final mode = SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'favorites', label: Text('收藏夹')),
                      ButtonSegment(value: 'search', label: Text('搜索')),
                    ],
                    selected: {_kind},
                    onSelectionChanged: (s) {
                      setState(() {
                        _kind = s.first;
                        _page = 0;
                        _selected.clear();
                        _suggestions = const [];
                      });
                      _fetch();
                    },
                  );
                  final search = TextField(
                    controller: _termController,
                    focusNode: _searchFocus,
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: '搜索关键词(支持 tag 联想,可输入中文)',
                      suffixIcon: IconButton(
                        tooltip: '搜索',
                        icon: const Icon(Icons.search_rounded),
                        onPressed: () {
                          _page = 0;
                          _fetch();
                        },
                      ),
                    ),
                    onChanged: _onSearchChanged,
                    onSubmitted: (_) {
                      _page = 0;
                      _fetch();
                    },
                  );
                  if (_kind != 'search') {
                    return Align(alignment: Alignment.centerLeft, child: mode);
                  }
                  if (compact) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Align(alignment: Alignment.centerLeft, child: mode),
                        const SizedBox(height: 10),
                        search,
                      ],
                    );
                  }
                  return Row(
                    children: [
                      mode,
                      const SizedBox(width: 12),
                      Expanded(child: search),
                    ],
                  );
                },
              ),
            ),
            if (_suggestions.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                child: Container(
                  constraints: const BoxConstraints(maxHeight: 220),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: Theme.of(context).colorScheme.outlineVariant,
                    ),
                  ),
                  child: ListView.builder(
                    shrinkWrap: true,
                    padding: EdgeInsets.zero,
                    itemCount: _suggestions.length,
                    itemBuilder: (_, i) {
                      final s = _suggestions[i];
                      final nsText = s.nsZh == s.namespace
                          ? s.namespace
                          : s.nsZh;
                      return ListTile(
                        dense: true,
                        visualDensity: const VisualDensity(vertical: -2),
                        leading: const Icon(Icons.sell_outlined, size: 18),
                        title: Text(
                          '$nsText · ${s.key}',
                          style: const TextStyle(fontSize: 13),
                        ),
                        subtitle: s.zh == s.key
                            ? null
                            : Text(s.zh, style: const TextStyle(fontSize: 12)),
                        onTap: () => _applySuggestion(s),
                      );
                    },
                  ),
                ),
              ),
            if (_accounts.isEmpty)
              const Padding(
                padding: EdgeInsets.all(12),
                child: Text(
                  '没有启用的账号:收藏夹/搜索需要登录态。请先在「账号」页添加。',
                  style: TextStyle(color: Colors.orange),
                ),
              ),
            Expanded(
              child: state.browseLoading
                  ? const Center(child: CircularProgressIndicator())
                  : state.browseError != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(
                          state.browseError!,
                          style: const TextStyle(color: Colors.red),
                        ),
                      ),
                    )
                  : state.browseEntries.isEmpty
                  ? const Center(child: Text('(无结果)'))
                  : ListView.builder(
                      itemCount: state.browseEntries.length,
                      itemBuilder: (_, i) => _entryTile(state.browseEntries[i]),
                    ),
            ),
            Padding(
              padding: const EdgeInsets.all(12),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final compact = constraints.maxWidth < 560;
                  final pager = Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton.filledTonal(
                        tooltip: '上一页',
                        icon: const Icon(Icons.chevron_left),
                        onPressed: _page == 0
                            ? null
                            : () {
                                _page--;
                                _fetch();
                              },
                      ),
                      Text('第 ${_page + 1} 页'),
                      IconButton.filledTonal(
                        tooltip: '下一页',
                        icon: const Icon(Icons.chevron_right),
                        onPressed: () {
                          _page++;
                          _fetch();
                        },
                      ),
                    ],
                  );
                  final add = FilledButton.icon(
                    onPressed: _selected.isEmpty ? null : _enqueueSelected,
                    icon: const Icon(Icons.playlist_add),
                    label: Text('加入所选(${_selected.length})'),
                  );
                  if (compact) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(children: [pager, const Spacer(), add]),
                        const SizedBox(height: 6),
                        Text(
                          '按首页设置入队(${AppState.instance.homeSettings.label})',
                          style: Theme.of(context).textTheme.bodySmall,
                          textAlign: TextAlign.center,
                        ),
                      ],
                    );
                  }
                  return Row(
                    children: [
                      pager,
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          '按首页设置入队(${AppState.instance.homeSettings.label})',
                          style: Theme.of(context).textTheme.bodySmall,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      add,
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
}

/// 收藏夹/搜索导入:解析列表页,勾选图廊批量入队(列表项带封面缩略图)。
library;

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

  List<Account> get _accounts => Config.load().accounts.where((a) => a.enabled).toList();

  @override
  void initState() {
    super.initState();
    AppState.instance.addListener(_onState);
    _account = _accounts.isEmpty ? null : _accounts.first.name;
    _fetch();
  }

  @override
  void dispose() {
    AppState.instance.removeListener(_onState);
    _termController.dispose();
    super.dispose();
  }

  void _onState() {
    if (mounted) setState(() {});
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

  void _enqueueSelected() {
    final state = AppState.instance;
    final urls = [
      for (final e in state.browseEntries)
        if (_selected.contains(e.gid)) e.galleryUrl,
    ];
    if (urls.isEmpty) return;
    state.submitBatch(
      urls,
      const ConvertOptions(requireConfirm: true),
    );
    Navigator.of(context).pop();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已加入 ${urls.length} 个任务')),
    );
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
                  const Text('从站点导入',
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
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
              child: Row(
                children: [
                  SegmentedButton<String>(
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
                      });
                      _fetch();
                    },
                  ),
                  const SizedBox(width: 12),
                  if (_kind == 'search')
                    Expanded(
                      child: TextField(
                        controller: _termController,
                        decoration: const InputDecoration(
                          isDense: true,
                          hintText: '搜索关键词',
                          border: OutlineInputBorder(),
                        ),
                        onSubmitted: (_) {
                          _page = 0;
                          _fetch();
                        },
                      ),
                    ),
                  if (_kind == 'search') ...[
                    const SizedBox(width: 8),
                    IconButton(
                      icon: const Icon(Icons.search),
                      onPressed: () {
                        _page = 0;
                        _fetch();
                      },
                    ),
                  ],
                ],
              ),
            ),
            if (_accounts.isEmpty)
              const Padding(
                padding: EdgeInsets.all(12),
                child: Text('没有启用的账号:收藏夹/搜索需要登录态。请先在「账号」页添加。',
                    style: TextStyle(color: Colors.orange)),
              ),
            Expanded(
              child: state.browseLoading
                  ? const Center(child: CircularProgressIndicator())
                  : state.browseError != null
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Text(state.browseError!,
                                style: const TextStyle(color: Colors.red)),
                          ),
                        )
                      : state.browseEntries.isEmpty
                          ? const Center(child: Text('(无结果)'))
                          : ListView.builder(
                              itemCount: state.browseEntries.length,
                              itemBuilder: (_, i) {
                                final e = state.browseEntries[i];
                                final thumb = e.thumbUrl;
                                final cover = ehCoverParams(_account);
                                return CheckboxListTile(
                                  dense: true,
                                  value: _selected.contains(e.gid),
                                  secondary: thumb == null
                                      ? null
                                      : EhCoverImage(
                                          url: thumb,
                                          cookie: cover.cookie,
                                          proxy: cover.proxy,
                                          userAgent: cover.userAgent,
                                          domainFronting: cover.fronting,
                                          width: 48,
                                          height: 48,
                                        ),
                                  title: Text(e.title,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis),
                                  subtitle: Text(
                                      '${e.category ?? ''} ${e.pages != null ? '${e.pages} 页' : ''}'
                                          .trim()),
                                  onChanged: (v) => setState(() {
                                    if (v == true) {
                                      _selected.add(e.gid);
                                    } else {
                                      _selected.remove(e.gid);
                                    }
                                  }),
                                );
                              },
                            ),
            ),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.chevron_left),
                    onPressed: _page == 0
                        ? null
                        : () {
                            _page--;
                            _fetch();
                          },
                  ),
                  Text('第 ${_page + 1} 页'),
                  IconButton(
                    icon: const Icon(Icons.chevron_right),
                    onPressed: () {
                      _page++;
                      _fetch();
                    },
                  ),
                  const Spacer(),
                  FilledButton.icon(
                    onPressed: _selected.isEmpty ? null : _enqueueSelected,
                    icon: const Icon(Icons.playlist_add),
                    label: Text('加入所选(${_selected.length})'),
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

import 'dart:io';

import 'package:eh2pdf_app/services/search_history.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('搜索历史去重、最近优先并最多保存 10 条', () async {
    final dir = await Directory.systemTemp.createTemp('search_history_test');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = SearchHistoryStore(dataDir: dir.path);
    for (var i = 0; i < 12; i++) {
      await store.add('query-$i');
    }
    await store.add('query-5');
    final history = await store.load();
    expect(history, hasLength(10));
    expect(history.first, 'query-5');
    expect(history.where((e) => e == 'query-5'), hasLength(1));

    await store.clear();
    expect(await store.load(), isEmpty);
  });
}

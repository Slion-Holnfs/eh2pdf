import 'dart:isolate';

import 'package:eh2pdf_core/eh2pdf_core.dart';

class SearchTags {
  static final _loading = <String, Future<TagDb>>{};

  /// A first search and a second source page may request the same database.
  /// Read the current on-disk version again after a manual database update.
  static Future<TagDb> load() {
    final directory = Config.dataDirPath;
    return _loading.putIfAbsent(directory, () {
      final settings = Config.load().settings;
      final proxy = settings.globalProxy;
      final agent = settings.userAgent;
      return Isolate.run(
        () => TagDb.loadOrFetch(directory, proxy: proxy, userAgent: agent),
      ).whenComplete(() {
        _loading.remove(directory);
      });
    });
  }
}

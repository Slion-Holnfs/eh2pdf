import 'dart:io';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

/// Source identity is scoped to the script origin, including across repositories
/// that reuse the same Venera key.
class SourceRequest {
  const SourceRequest(
      {required this.scriptUrl,
      required this.key,
      required this.version,
      required this.comicId,
      this.chapterId,
      required this.title});
  final String scriptUrl, key, version, comicId, title;
  final String? chapterId;
  Map<String, dynamic> toJson() => {
        'script': scriptUrl,
        'key': key,
        'version': version,
        'comic': comicId,
        'chapter': chapterId,
        'title': title
      };
  factory SourceRequest.fromJson(Map json) => SourceRequest(
      scriptUrl: json['script'] as String,
      key: json['key'] as String,
      version: json['version'] as String,
      comicId: json['comic'] as String,
      chapterId: json['chapter'] as String?,
      title: json['title'] as String);
}

typedef SourceDownload = Future<List<String>> Function(
    SourceRequest request,
    Directory destination,
    CancelToken cancel,
    void Function(int, int) progress);

final _numbers = RegExp(r'[0-9]+|[^0-9]+');
int comparePageNames(String a, String b) {
  final left = _numbers.allMatches(a.toLowerCase()).iterator;
  final right = _numbers.allMatches(b.toLowerCase()).iterator;
  while (left.moveNext()) {
    if (!right.moveNext()) return 1;
    final x = left.current[0]!, y = right.current[0]!;
    int compare;
    if (x.codeUnitAt(0) >= 48 &&
        x.codeUnitAt(0) <= 57 &&
        y.codeUnitAt(0) >= 48 &&
        y.codeUnitAt(0) <= 57) {
      final nx = x.replaceFirst(RegExp('^0+'), ''),
          ny = y.replaceFirst(RegExp('^0+'), '');
      compare = nx.length.compareTo(ny.length);
      if (compare == 0) compare = nx.compareTo(ny);
    } else {
      compare = x.compareTo(y);
    }
    if (compare != 0) return compare;
  }
  return right.moveNext() ? -1 : a.compareTo(b);
}

Future<List<String>> folderImages(String directory) async {
  const extensions = {
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
    '.gif',
    '.bmp',
    '.tif',
    '.tiff'
  };
  final pages = <String>[];
  await for (final file in Directory(directory).list(followLinks: false)) {
    if (file is File &&
        extensions.contains(p.extension(file.path).toLowerCase())) {
      pages.add(file.absolute.path);
    }
  }
  pages.sort((a, b) => comparePageNames(p.basename(a), p.basename(b)));
  if (pages.isEmpty) throw StateError('文件夹内没有支持的图片');
  return pages;
}

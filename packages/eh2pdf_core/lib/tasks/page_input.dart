import 'dart:io';
import 'dart:convert';

import '../comic_info.dart';
import '../diagnostics.dart';
import '../models.dart';
import '../venera_repository.dart';
import 'book_metadata.dart';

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
      this.chapterIds = const [],
      this.profileId = 'default',
      this.archiveId,
      this.sourceName,
      this.metadata,
      this.qualityKey,
      this.qualityValue,
      required this.title});
  final String scriptUrl, key, version, comicId, title, profileId;
  final String? chapterId, qualityKey, archiveId, sourceName;
  final List<String> chapterIds;
  bool get hasChapterSelection => chapterId != null || chapterIds.isNotEmpty;
  final BookMetadata? metadata;
  Uri get taskUri {
    final params = {
      if (profileId != 'default') 'profile': profileId,
      if (qualityKey != null) 'quality': jsonEncode([qualityKey, qualityValue]),
      if (archiveId != null) 'archive': archiveId!,
      if (chapterIds.isNotEmpty) 'chapters': jsonEncode(chapterIds),
    };
    return Uri(
        scheme: 'venera',
        pathSegments: [
          '',
          veneraStorageUrl(scriptUrl),
          comicId,
          chapterId ?? ''
        ],
        queryParameters: params.isEmpty ? null : params);
  }

  final Object? qualityValue;
  Map<String, dynamic> toJson() => {
        'script': scriptUrl,
        if (archiveId != null) 'archive': archiveId,
        if (sourceName != null) 'source_name': sourceName,
        if (metadata != null) 'metadata': metadata!.toJson(),
        'key': key,
        'version': version,
        'comic': comicId,
        'profile': profileId,
        if (qualityKey != null) 'quality_key': qualityKey,
        if (qualityKey != null) 'quality_value': qualityValue,
        'chapter': chapterId,
        if (chapterIds.isNotEmpty) 'chapters': chapterIds,
        'title': title
      };
  factory SourceRequest.fromJson(Map json) => SourceRequest(
      scriptUrl: json['script'] as String,
      archiveId: json['archive'] as String?,
      sourceName: json['source_name'] as String?,
      metadata: json['metadata'] is Map
          ? BookMetadata.fromJson(json['metadata'])
          : null,
      key: json['key'] as String,
      version: json['version'] as String,
      comicId: json['comic'] as String,
      profileId: json['profile'] as String? ?? 'default',
      qualityKey: json['quality_key'] as String?,
      qualityValue: json['quality_value'],
      chapterId: json['chapter'] as String?,
      chapterIds: List<String>.unmodifiable(
          json['chapters'] as List? ?? const []),
      title: json['title'] as String);
}

typedef SourceDownload = Future<List<String>> Function(
    SourceRequest request,
    Directory destination,
    CancelToken cancel,
    void Function(int, int) progress);

/// Cumulative network bytes for this attempt, excluding reused files and range offsets.
typedef MeteredSourceDownload = Future<List<String>> Function(
    SourceRequest request,
    Directory destination,
    CancelToken cancel,
    void Function(int, int) progress,
    {void Function(int received)? onBytes});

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

const _imageExtensions = {
  '.jpg',
  '.jpeg',
  '.png',
  '.webp',
  '.gif',
  '.bmp',
  '.tif',
  '.tiff',
};

bool _isLocalImage(FileSystemEntity entry) =>
    entry is File &&
    _imageExtensions.contains(p.extension(entry.path).toLowerCase());

Stream<File> localImageFiles(String directory) {
  return Directory(directory)
      .list(followLinks: false)
      .where(_isLocalImage)
      .cast<File>();
}

Future<({List<String> pages, File? sidecar})> _scanLocalFolder(
  String directory,
) async {
  final pages = <String>[];
  File? sidecar;
  await for (final entry in Directory(directory).list(followLinks: false)) {
    if (_isLocalImage(entry)) {
      pages.add(entry.absolute.path);
    } else if (entry is File &&
        p.basename(entry.path).toLowerCase() == 'comicinfo.xml') {
      // On case-sensitive filesystems prefer the conventional spelling, then
      // use a stable order if the folder contains multiple case variants.
      if (sidecar == null ||
          p.basename(entry.path) == 'ComicInfo.xml' ||
          (p.basename(sidecar.path) != 'ComicInfo.xml' &&
              entry.path.compareTo(sidecar.path) < 0)) {
        sidecar = entry;
      }
    }
  }
  pages.sort((a, b) => comparePageNames(p.basename(a), p.basename(b)));
  if (pages.isEmpty) throw StateError('文件夹内没有支持的图片');
  return (pages: pages, sidecar: sidecar);
}

Future<List<String>> folderImages(String directory) async =>
    (await _scanLocalFolder(directory)).pages;

Future<({List<String> pages, GalleryMeta meta})> readLocalGallery(
  String directory, {
  int? approvedPageCount,
}) async {
  final (:pages, :sidecar) = await _scanLocalFolder(directory);
  var info = const ComicInfo.empty();
  if (sidecar != null) {
    try {
      info = await ComicInfo.read(sidecar);
    } on Exception catch (error) {
      // Parser errors may quote the document. Only log the failure type.
      Diagnostics.log(
        'warning',
        'local_folder',
        '读取 ComicInfo.xml 失败，已使用文件夹名称',
        error: error.runtimeType,
      );
    }
  }
  final rating = double.tryParse(info['CommunityRating'] ?? '');
  return (
    pages: pages,
    meta: GalleryMeta(
      gid: 0,
      token: '',
      site: EhSite.ehentai,
      sourceUrl: info.web ?? '',
      title: info['Title'] ?? p.basename(p.normalize(p.absolute(directory))),
      authors: info.authors,
      category: info['Genre'],
      tags: info.list('Tags'),
      rating: rating != null && rating.isFinite && rating >= 0 && rating <= 5
          ? rating
          : null,
      filecount: approvedPageCount ?? pages.length,
      comicInfo: info,
    ),
  );
}

const sourceCacheMarker = '.eh2pdf-venera-pages';
final _sourcePageFile = RegExp(
  r'^\d{6,}-[0-9a-f]{16}\.(?:(?:jpg|png|gif|bmp|webp|avif|tiff|json)(?:\.[a-f0-9-]{36}\.tmp)?|[a-f0-9-]{36}\.tmp)$',
);

final _archiveFile = RegExp(
    r'^(?:archive-\d{6,}\.(?:jpg|png|gif|bmp|webp|avif|tiff)|\.venera-archive\.(?:json|zip|part))$');

Future<int?> clearSourcePages(Directory directory) async {
  if (p.basename(directory.parent.path) != 'venera' ||
      !RegExp(r'^\d+-\d+$').hasMatch(p.basename(directory.path)) ||
      await FileSystemEntity.type(directory.path, followLinks: false) !=
          FileSystemEntityType.directory) return null;
  final marker = File(p.join(directory.path, sourceCacheMarker));
  if (await FileSystemEntity.type(marker.path, followLinks: false) !=
          FileSystemEntityType.file ||
      await marker.length() != 1 ||
      (await marker.readAsBytes()).single != 1) return null;
  var bytes = 0;
  await for (final file in directory.list(followLinks: false)) {
    if (file is File &&
        (_sourcePageFile.hasMatch(p.basename(file.path)) ||
            _archiveFile.hasMatch(p.basename(file.path)))) {
      bytes += await file.length();
      await file.delete();
    }
  }
  await marker.delete();
  if (await directory.list(followLinks: false).isEmpty)
    await directory.delete();
  return bytes;
}

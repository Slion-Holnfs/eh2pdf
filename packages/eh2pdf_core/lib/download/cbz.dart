/// CBZ 导出:把已下载的图片页打包成 CBZ(store 压缩,顺序保持),
/// 并写入 ComicRack 标准的 ComicInfo.xml 元数据。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart' as ar;
import 'package:path/path.dart' as p;

import '../models.dart';
import '../tags/db.dart';
import '../tags/translate.dart';
import 'archive_crc.dart';

/// XML 文本转义。
String escapeXml(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

/// 常用 EH 语言标签 → ISO 639-1。
String? _languageIso(Iterable<String> tags) {
  const map = {
    'chinese': 'zh',
    'english': 'en',
    'japanese': 'ja',
    'korean': 'ko',
    'french': 'fr',
    'german': 'de',
    'spanish': 'es',
    'italian': 'it',
    'russian': 'ru',
    'portuguese': 'pt',
    'polish': 'pl',
    'dutch': 'nl',
    'danish': 'da',
    'finnish': 'fi',
    'norwegian': 'no',
    'swedish': 'sv',
    'turkish': 'tr',
    'indonesian': 'id',
    'arabic': 'ar',
    'czech': 'cs',
    'greek': 'el',
    'hebrew': 'he',
    'romanian': 'ro',
    'ukrainian': 'uk',
    'thai': 'th',
    'vietnamese': 'vi',
    'hungarian': 'hu',
    'malay': 'ms',
    'hindi': 'hi',
    'bengali': 'bn',
    'urdu': 'ur',
    'persian': 'fa',
  };
  for (final t in tags) {
    if (t.startsWith('language:')) {
      final iso = map[t.substring(9).trim()];
      if (iso != null) return iso;
    }
  }
  return null;
}

/// 生成 ComicInfo.xml 内容(ComicRack 标准)。
/// [tagDb] 提供时,「Tags」字段输出为汉化显示名(EhTagTranslation,
/// 保留命名空间前缀,如「语言: 汉语」),阅读器插件内可直接展示中文。
String buildComicInfoXml({
  required GalleryMeta meta,
  required int pageCount,
  TagDb? tagDb,
}) {
  const header = '<?xml version="1.0" encoding="utf-8"?>\n'
      '<ComicInfo xmlns:xsd="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">';
  final local = meta.comicInfo;
  if (local != null) {
    final xml = StringBuffer()..writeln(header);
    final fields = {'Title': meta.title, ...local.fields, 'PageCount': '$pageCount'};
    for (final field in fields.entries) {
      xml.writeln('  <${field.key}>${escapeXml(field.value)}</${field.key}>');
    }
    return (xml..writeln('</ComicInfo>')).toString();
  }
  final artist = <String>[];
  final group = <String>[];
  for (final t in meta.tags) {
    if (t.startsWith('artist:')) artist.add(t.substring(7).trim());
    if (t.startsWith('group:')) group.add(t.substring(6).trim());
  }
  final tagsText = tagDb == null
      ? meta.tags.join(', ')
      : translateTags(meta.tags, tagDb).map((e) => e.display).join(', ');
  final category = meta.category ?? '';
  final isWestern =
      category.toLowerCase().contains('western') || category == 'Non-H';
  final manga = isWestern ? 'No' : 'YesAndRightToLeft';

  final posted = meta.posted;
  final dt = (posted == null || posted <= 0)
      ? null
      : DateTime.fromMillisecondsSinceEpoch(posted * 1000, isUtc: true)
          .toLocal();
  final iso = _languageIso(meta.tags);

  final b = StringBuffer()
    ..writeln(header)
    ..writeln('  <Title>${escapeXml(meta.title)}</Title>')
    ..writeln('  <Series>${escapeXml(meta.title)}</Series>');
  if (artist.isNotEmpty) {
    b.writeln('  <Writer>${escapeXml(artist.join(', '))}</Writer>');
  }
  if (group.isNotEmpty) {
    b.writeln('  <Publisher>${escapeXml(group.join(', '))}</Publisher>');
  }
  if (meta.uploader != null && meta.uploader!.isNotEmpty) {
    b.writeln('  <Editor>${escapeXml(meta.uploader!)}</Editor>');
  }
  if (category.isNotEmpty) {
    b.writeln('  <Genre>${escapeXml(category)}</Genre>');
  }
  if (dt != null) {
    b.writeln('  <Year>${dt.year}</Year>');
    b.writeln('  <Month>${dt.month}</Month>');
    b.writeln('  <Day>${dt.day}</Day>');
  }
  if (meta.rating != null) {
    b.writeln('  <CommunityRating>${meta.rating}</CommunityRating>');
  }
  if (iso != null) b.writeln('  <LanguageISO>$iso</LanguageISO>');
  b
    ..writeln('  <Manga>$manga</Manga>')
    ..writeln('  <PageCount>$pageCount</PageCount>');
  if (meta.galleryUrl.isNotEmpty)
    b.writeln('  <Web>${escapeXml(meta.galleryUrl)}</Web>');
  b
    ..writeln('  <Tags>${escapeXml(tagsText)}</Tags>')
    ..writeln('</ComicInfo>');
  return b.toString();
}

// A stored ZIP entry needs its CRC before the local header. Keep ordinary
// pages in the transfer buffer. For larger pages, verify the second read
// as it is written. Both passes use the same open file descriptor.
class _StoredPage extends ar.InputFileStream {
  _StoredPage(this.input, this.buffer) : super.withFileHandle(input);

  final ar.FileHandle input;
  final Uint8List buffer;
  late final int crc = _transfer();

  int _transfer([ar.OutputStream? output]) {
    input.position = 0;
    var crc = 0;
    var remaining = length;
    while (remaining > 0) {
      final count = math.min(remaining, buffer.length);
      var filled = 0;
      while (filled < count) {
        final target =
            filled == 0 ? buffer : Uint8List.sublistView(buffer, filled);
        final n = input.readInto(target, count - filled);
        if (n == 0) throw _changed();
        filled += n;
      }
      final chunk = count == buffer.length
          ? buffer
          : Uint8List.sublistView(buffer, 0, count);
      crc = archiveCrc32(chunk, crc);
      output?.writeBytes(chunk);
      remaining -= count;
    }
    if (input.readInto(buffer, 1) != 0) throw _changed();
    return crc;
  }

  FileSystemException _changed() =>
      FileSystemException('CBZ input changed while reading', input.path);

  void writeTo(ar.OutputStream output) {
    if (length <= buffer.length) {
      output.writeBytes(buffer, length: length);
    } else if (_transfer(output) != crc) {
      throw _changed();
    }
    skip(length);
  }
}

class _CbzOutput extends ar.OutputFileStream {
  _CbzOutput(String path)
      : super.withFileHandle(
          ar.FileHandle(path, mode: ar.FileAccess.write),
          bufferSize: 64 * 1024,
        );

  @override
  void writeStream(ar.InputStream stream) {
    if (stream is _StoredPage) {
      stream.writeTo(this);
    } else {
      super.writeStream(stream);
    }
  }
}

class _CbzEncoder extends ar.ZipEncoder {
  late final _buffer = Uint8List(1024 * 1024);

  Future<void> addPage(String path, String name) async {
    final input = ar.FileHandle(path);
    try {
      final page = _StoredPage(input, _buffer);
      final entry = ar.ArchiveFile.stream(name, page)
        ..compression = ar.CompressionType.none
        ..crc32 = page.crc;
      add(entry, autoClose: false);
    } finally {
      await input.close();
    }
  }

  @override
  int getFileCrc32(ar.ArchiveFile file) =>
      file.crc32 ?? archiveCrc32(file.content);
}

class CbzExporter {
  const CbzExporter._();

  static final _invalidNameChars = RegExp(r'[<>:"|?*\x00-\x1f\x7f]');

  /// [imagePaths] 按页序;输出 {outPath}(.cbz)。
  /// [entryNames] carries the archive names when the bytes come from staging.
  ///
  /// [meta] 提供时,在包内写入 ComicInfo.xml(ComicRack 标准元数据);
  /// [tagDb] 提供时 ComicInfo 的 Tags 字段输出汉化标签。
  static Future<File> export({
    required List<String> imagePaths,
    required String outPath,
    List<String>? entryNames,
    GalleryMeta? meta,
    TagDb? tagDb,
    bool numberPages = false,
  }) async {
    if (entryNames != null && entryNames.length != imagePaths.length) {
      throw ArgumentError('Each CBZ page must have one entry name');
    }
    final out = File(outPath);
    await out.parent.create(recursive: true);
    final staging = await out.parent.createTemp('.eh2pdf-cbz-');
    try {
      final temp = File(p.join(staging.path, 'output.cbz'));
      final output = _CbzOutput(temp.path);
      try {
        final encoder = _CbzEncoder()..startEncode(output);
        if (meta != null) {
          final xml = utf8.encode(buildComicInfoXml(
              meta: meta, pageCount: imagePaths.length, tagDb: tagDb));
          encoder
              .add(ar.ArchiveFile.noCompress('ComicInfo.xml', xml.length, xml));
        }
        final names = entryNames == null
            ? imagePaths.map(p.basename).toList()
            : entryNames
                .map((path) => p.windows.basename(p.posix.basename(path))
                    .replaceAll(_invalidNameChars, '_'))
                .toList();
        final unique = {if (meta != null) 'comicinfo.xml'};
        final needsNumbers = numberPages ||
            names.any((name) =>
                name.isEmpty ||
                name == '.' ||
                name == '..' ||
                !unique.add(name.toLowerCase()));
        for (var i = 0; i < imagePaths.length; i++) {
          final name = needsNumbers
              ? '${(i + 1).toString().padLeft(imagePaths.length.toString().length, '0')}${p.extension(names[i])}'
              : names[i];
          await encoder.addPage(imagePaths[i], name);
        }
        encoder.endEncode();
      } finally {
        await output.close();
      }
      return await temp.rename(out.path);
    } finally {
      await staging.delete(recursive: true);
    }
  }
}

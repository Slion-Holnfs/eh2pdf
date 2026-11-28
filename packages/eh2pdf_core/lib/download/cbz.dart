/// CBZ 导出:把已下载的图片页打包成 CBZ(store 压缩,顺序保持),
/// 并写入 ComicRack 标准的 ComicInfo.xml 元数据。
library;

import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../models.dart';
import '../pdf/native_pdf.dart' show writeNativeCbz;
import '../tags/db.dart';
import '../tags/translate.dart';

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

class CbzExporter {
  const CbzExporter._();

  static final _invalidNameChars = RegExp(r'[<>:"|?*\x00-\x1f\x7f]');

  static String _entryName(String path) {
    // A page only needs its final component. Parsing every directory on both
    // platforms would allocate two lists of components and separators per path.
    final leaf = path.endsWith('/')
        ? p.posix.basename(path)
        : path.substring(path.lastIndexOf('/') + 1);
    final name = leaf.contains(r'\') ? p.windows.basename(leaf) : leaf;
    return name.replaceAll(_invalidNameChars, '_');
  }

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
    final xml = meta == null
        ? null
        : buildComicInfoXml(
            meta: meta,
            pageCount: imagePaths.length,
            tagDb: tagDb,
          );
    final path = await Isolate.run(
      () => writeCbzInWorker(
        imagePaths: imagePaths,
        outPath: outPath,
        entryNames: entryNames,
        comicInfo: xml,
        numberPages: numberPages,
      ),
      debugName: 'eh2pdf-cbz',
    );
    return File(path);
  }
}

// The PDF pipeline already has a bounded pool. Standalone callers enter here
// through Isolate.run so a large archive cannot stall their event loop.
String writeCbzInWorker({
  required List<String> imagePaths,
  required String outPath,
  required bool numberPages,
  String? comicInfo,
  List<String>? entryNames,
  String? cancelMarker,
}) {
  if (entryNames != null && entryNames.length != imagePaths.length) {
    throw ArgumentError('Each CBZ page must have one entry name');
  }
  final names = (entryNames ?? imagePaths)
      .map(CbzExporter._entryName)
      .toList(growable: false);
  final unique = {if (comicInfo != null) 'comicinfo.xml'};
  if (numberPages ||
      names.any(
        (name) =>
            name.isEmpty ||
            name == '.' ||
            name == '..' ||
            !unique.add(name.toLowerCase()),
      )) {
    final digits = names.length.toString().length;
    for (var i = 0; i < names.length; i++) {
      names[i] =
          '${(i + 1).toString().padLeft(digits, '0')}${p.extension(names[i])}';
    }
  }
  final out = File(outPath);
  out.parent.createSync(recursive: true);
  final staging = out.parent.createTempSync('.eh2pdf-cbz-');
  try {
    final temp = File('${staging.path}${Platform.pathSeparator}output.cbz');
    writeNativeCbz(temp.path, imagePaths, names, comicInfo, cancelMarker);
    return temp.renameSync(out.path).path;
  } finally {
    staging.deleteSync(recursive: true);
  }
}

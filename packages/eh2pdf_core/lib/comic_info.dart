import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xml/xml.dart';
import 'package:xml/xml_events.dart';

/// Scalar ComicRack fields used for a local book. A Pages table describes
/// the old image order and is deliberately not copied into a reordered book.
class ComicInfo {
  const ComicInfo.empty() : fields = const {};
  ComicInfo._(Map<String, String> values) : fields = Map.unmodifiable(values);

  final Map<String, String> fields;
  static const _keys = {
    'Title',
    'Series',
    'Number',
    'Count',
    'Volume',
    'Summary',
    'AlternateSeries',
    'AlternateNumber',
    'AlternateCount',
    'Writer',
    'Penciller',
    'Inker',
    'Colorist',
    'Letterer',
    'CoverArtist',
    'Editor',
    'Translator',
    'Publisher',
    'Imprint',
    'Genre',
    'Tags',
    'Characters',
    'Teams',
    'Locations',
    'StoryArc',
    'StoryArcNumber',
    'SeriesGroup',
    'LanguageISO',
    'Year',
    'Month',
    'Day',
    'Web',
    'CommunityRating',
    'AgeRating',
    'Manga',
    'BlackAndWhite',
    'Format',
  };
  static final _names = {for (final key in _keys) key.toLowerCase(): key};
  static final _separator = RegExp(r'[,，;；、]');

  factory ComicInfo.fromJson(Map values) => ComicInfo._({
    for (final key in _keys)
      if (values[key] case final String value when value.trim().isNotEmpty)
        key: value.trim(),
  });

  String? operator [](String key) => fields[key];
  List<String> list(String key) => {
    for (final part in fields[key]?.split(_separator) ?? const <String>[])
      if (part.trim().isNotEmpty) part.trim(),
  }.toList();

  List<String> get authors {
    final primary = {...list('Writer'), ...list('Penciller')};
    if (primary.isNotEmpty) return primary.toList();
    return {
      for (final role in ['Inker', 'Colorist', 'CoverArtist', 'Letterer'])
        ...list(role),
    }.toList();
  }

  String? get publicationDate {
    int number(String key) => int.tryParse(fields[key] ?? '') ?? 0;
    final year = number('Year'), month = number('Month'), day = number('Day');
    if (year < 1 || year > 9999) return null;
    final y = year.toString().padLeft(4, '0');
    if (month < 1 || month > 12) return y;
    final ym = '$y-${month.toString().padLeft(2, '0')}';
    if (day < 1 || day > DateTime.utc(year, month + 1, 0).day) return ym;
    return '$ym-${day.toString().padLeft(2, '0')}';
  }

  String? get web {
    for (final url in (fields['Web'] ?? '').split(RegExp(r'\s+'))) {
      final uri = Uri.tryParse(url);
      if (uri != null &&
          (uri.scheme == 'https' || uri.scheme == 'http') &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty)
        return url;
    }
    return null;
  }

  /// Select immediate children only. Large per-page indexes are streamed
  /// past without building their DOM or mistaking page fields for book data.
  static Future<ComicInfo> read(File file) async {
    final nodes = _xmlText(file)
        .toXmlEvents(
          validateDocument: true,
          validateNesting: true,
          withParent: true,
        )
        .selectSubtreeEvents((event) {
          final name = event.name.split(':').last.toLowerCase();
          if (event.parent == null && name != 'comicinfo') {
            throw const FormatException('Expected ComicInfo root');
          }
          return event.parent != null &&
              event.parent!.parent == null &&
              _names.containsKey(name);
        })
        .toXmlNodes();
    final fields = <String, String>{};
    await for (final batch in nodes) {
      for (final element in batch.whereType<XmlElement>()) {
        final key = _names[element.name.local.toLowerCase()]!;
        final value = element.innerText.trim();
        if (value.isNotEmpty) fields.putIfAbsent(key, () => value);
      }
    }
    return ComicInfo._(fields);
  }
}

// XML defaults to UTF-8 and can also be written as UTF-16 by ComicRack tools.
Stream<String> _xmlText(File file) async* {
  final handle = await file.open();
  try {
    final head = await handle.read(4);
    bool starts(int a, int b) =>
        head.length >= 2 && head[0] == a && head[1] == b;
    final bomLE = starts(0xff, 0xfe), bomBE = starts(0xfe, 0xff);
    final little = bomLE || starts(0x3c, 0);
    final big = bomBE || starts(0, 0x3c);
    await handle.setPosition(bomLE || bomBE ? 2 : 0);
    Stream<Uint8List> chunks() async* {
      while (true) {
        final bytes = await handle.read(64 * 1024);
        if (bytes.isEmpty) break;
        yield bytes;
      }
    }

    if (!little && !big) {
      yield* utf8.decoder.bind(chunks());
      return;
    }
    final endian = little ? Endian.little : Endian.big;
    await for (final bytes in chunks()) {
      final data = ByteData.sublistView(bytes);
      final units = [
        for (var i = 0; i + 1 < bytes.length; i += 2) data.getUint16(i, endian),
      ];
      if (bytes.length.isOdd) {
        final next = await handle.readByte();
        if (next < 0)
          throw const FormatException('Incomplete UTF-16 code unit');
        units.add(little ? bytes.last | next << 8 : bytes.last << 8 | next);
      }
      yield String.fromCharCodes(units);
    }
  } finally {
    await handle.close();
  }
}

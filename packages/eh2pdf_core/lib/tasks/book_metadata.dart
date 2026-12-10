import '../models.dart';

/// Display data returned by a source. It is independent of a task's identity.
class BookMetadata {
  const BookMetadata({
    this.cover,
    this.subtitle,
    this.japaneseTitle,
    this.pageCount,
    this.fileSize,
    this.authors = const [],
    this.uploader,
    this.rating,
    this.tags = const [],
    this.tagNames = const {},
    this.tagStyles = const {},
    this.thumbnailHook = false,
  });

  final String? cover, subtitle, uploader, japaneseTitle;
  final int? pageCount, fileSize;
  final double? rating;
  final List<String> authors, tags;
  final Map<String, String> tagNames;
  final Map<String, GalleryTagStyle> tagStyles;
  final bool thumbnailHook;

  GalleryMeta mergeIntoGallery(GalleryMeta gallery) => GalleryMeta(
        gid: gallery.gid,
        token: gallery.token,
        site: gallery.site,
        sourceUrl: gallery.sourceUrl,
        sourceName: gallery.sourceName,
        title: gallery.title,
        titleJpn: (gallery.titleJpn ?? '').isEmpty ? japaneseTitle : gallery.titleJpn,
        thumbUrl: gallery.thumbUrl ?? cover,
        category: gallery.category,
        uploader: gallery.uploader ?? uploader,
        posted: gallery.posted,
        filecount: gallery.filecount ?? pageCount,
        filesize: (gallery.filesize != null && gallery.filesize! > 0)
            ? gallery.filesize
            : fileSize,
        rating: gallery.rating ?? rating,
        authors: {...gallery.authors, ...authors}.toList(),
        tags: {...gallery.tags, ...tags}.toList(),
        tagNames: {...tagNames, ...gallery.tagNames},
        comicInfo: gallery.comicInfo,
      );

  BookMetadata withPageCount(int count) => BookMetadata(
        pageCount: count,
        fileSize: fileSize,
        japaneseTitle: japaneseTitle,
        cover: cover,
        subtitle: subtitle,
        authors: authors,
        uploader: uploader,
        rating: rating,
        tags: tags,
        tagNames: tagNames,
        tagStyles: tagStyles,
        thumbnailHook: thumbnailHook,
      );

  factory BookMetadata.fromJson(Map value) {
    String? text(Object? v) =>
        v is String && v.trim().isNotEmpty ? v.trim() : null;
    List<String> strings(Object? v) => v is List
        ? v
            .whereType<String>()
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toSet()
            .toList()
        : const [];
    final tags = strings(value['tags']);
    final names = value['tagNames'];
    final styles = value['tagStyles'];
    final rating = value['rating'];
    final count = int.tryParse(value['pageCount']?.toString() ?? '');
    final rawSize = value['fileSize'];
    final parsedSize = rawSize is num
        ? rawSize.toInt()
        : rawSize is String
            ? int.tryParse(rawSize.trim()) ?? parseHumanFileSize(rawSize)
            : null;
    return BookMetadata(
      cover: text(value['cover']),
      subtitle: text(value['subtitle']),
      japaneseTitle: text(value['japaneseTitle']),
      pageCount: count != null && count > 0 ? count : null,
      fileSize: parsedSize != null && parsedSize > 0 ? parsedSize : null,
      uploader: text(value['uploader']),
      authors:
          {...strings(value['authors']), ...authorsFromTags(tags)}.toList(),
      rating: rating is num && rating.isFinite && rating >= 0 && rating <= 5
          ? rating.toDouble()
          : null,
      tags: tags,
      tagNames: {
        if (names is Map)
          for (final tag in tags)
            if (text(names[tag]) case final name?) tag: name,
      },
      tagStyles: {
        if (styles is Map)
          for (final t in tags)
            if (styles[t] is Map)
              t: GalleryTagStyle.fromJson(
                  Map<String, dynamic>.from(styles[t] as Map))
      },
      thumbnailHook: value['thumbnailHook'] == true,
    );
  }

  static Iterable<String> authorsFromTags(Iterable<String> tags) sync* {
    const groups = {
      'artist',
      'artists',
      'author',
      'authors',
      'writer',
      'writers',
      '作者',
      '作家',
      '画师',
      '畫師',
      '作画',
      '作畫',
      '原作',
      '작가'
    };
    for (final tag in tags) {
      final split = tag.indexOf(':');
      if (split > 0 &&
          groups.contains(tag.substring(0, split).trim().toLowerCase())) {
        final author = tag.substring(split + 1).trim();
        if (author.isNotEmpty) yield author;
      }
    }
  }

  Map<String, dynamic> toJson() => {
        if (cover != null) 'cover': cover,
        if (subtitle != null) 'subtitle': subtitle,
        if (japaneseTitle != null) 'japaneseTitle': japaneseTitle,
        if (pageCount != null) 'pageCount': pageCount,
        if (fileSize != null) 'fileSize': fileSize,
        if (authors.isNotEmpty) 'authors': authors,
        if (uploader != null) 'uploader': uploader,
        if (rating != null) 'rating': rating,
        if (tags.isNotEmpty) 'tags': tags,
        if (tagNames.isNotEmpty) 'tagNames': tagNames,
        if (tagStyles.isNotEmpty)
          'tagStyles': {
            for (final e in tagStyles.entries) e.key: e.value.toJson()
          },
        if (thumbnailHook) 'thumbnailHook': true,
      };
}

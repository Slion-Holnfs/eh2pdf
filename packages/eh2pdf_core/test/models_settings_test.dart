/// AppSettings 新设置项(标题语言/EhTagTranslation 间隔/并发默认)与
/// GalleryMeta.withDisplayTitle(移植自 JHenTai preferJapaneseTitle)。
library;

import 'dart:convert';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  group('AppSettings', () {
    test('export recompression has independent, bounded quality settings', () {
      final legacy = AppSettings.fromJson(const {
        'pdf': {'jpeg_quality': 95},
      });
      expect(legacy.compressImages, isFalse);
      expect(legacy.imageCompressionQuality, 80);
      for (final enabled in [false, true]) {
        final settings = AppSettings(
          compressImages: enabled,
          imageCompressionQuality: 37,
        );
        final saved = jsonDecode(jsonEncode(settings.toJson()));
        final restored = AppSettings.fromJson(saved as Map<String, dynamic>);
        expect(restored.compressImages, enabled);
        expect(restored.imageCompressionQuality, 37);
      }
      for (final (value, expected) in [(-5, 1), (150, 100), ('?', 80)]) {
        final settings = AppSettings.fromJson({
          'pdf': {'image_compression_quality': value},
        });
        expect(settings.imageCompressionQuality, expected);
      }
    });

    test('默认值:并发 4/4、优先日语标题、标签库每天自动更新、转前预览开', () {
      const s = AppSettings();
      expect(s.maxConcurrency, 4);
      expect(s.directConcurrency, 4);
      expect(s.archiveConcurrency, 4);
      expect(s.normalizeImageSize, isTrue);
      expect(s.preferJapaneseTitle, isTrue);
      expect(s.tagDbAutoUpdateHours, 24);
      expect(s.enablePreview, isTrue);
      expect(s.themeMode, 'system');
      expect(s.dynamicColor, isFalse);
      expect(s.themeSeedColor, 0xFF566843);
      expect(s.logLevel, 'info');
      expect(s.clearCacheOnExit, isFalse);
    });

    test('新字段 JSON round-trip', () {
      const s = AppSettings(
        preferJapaneseTitle: false,
        tagDbAutoUpdateHours: 168,
        maxConcurrency: 16,
        directConcurrency: 8,
        archiveConcurrency: 12,
        normalizeImageSize: false,
        enablePreview: false,
        themeMode: 'dark',
        dynamicColor: true,
        themeSeedColor: 0xFF123456,
        logLevel: 'warning',
        clearCacheOnExit: true,
      );
      final j = jsonDecode(jsonEncode(s.toJson())) as Map<String, dynamic>;
      expect((j['gallery'] as Map)['prefer_japanese_title'], isFalse);
      expect((j['tags'] as Map)['auto_update_hours'], 168);
      expect((j['preview'] as Map)['enable'], isFalse);
      expect((j['archive'] as Map)['concurrency'], 12);
      expect((j['pdf'] as Map)['normalize_image_size'], isFalse);
      expect((j['appearance'] as Map)['theme_mode'], 'dark');
      expect((j['appearance'] as Map)['dynamic_color'], isTrue);
      expect((j['appearance'] as Map)['seed_color'], 0xFF123456);
      expect((j['log'] as Map)['level'], 'warning');
      expect((j['maintenance'] as Map)['clear_cache_on_exit'], isTrue);
      final r = AppSettings.fromJson(j);
      expect(r.preferJapaneseTitle, isFalse);
      expect(r.tagDbAutoUpdateHours, 168);
      expect(r.maxConcurrency, 16);
      expect(r.directConcurrency, 8);
      expect(r.archiveConcurrency, 12);
      expect(r.normalizeImageSize, isFalse);
      expect(r.enablePreview, isFalse);
      expect(r.themeMode, 'dark');
      expect(r.dynamicColor, isTrue);
      expect(r.themeSeedColor, 0xFF123456);
      expect(r.logLevel, 'warning');
      expect(r.clearCacheOnExit, isTrue);
    });

    test('旧配置缺字段 → 新默认值(向后兼容)', () {
      final r = AppSettings.fromJson(const {
        'max_concurrency': 2,
        'direct': {'image_concurrency': 2},
      });
      expect(r.maxConcurrency, 2); // 显式旧值保留
      expect(r.preferJapaneseTitle, isTrue);
      expect(r.archiveConcurrency, 4);
      expect(r.normalizeImageSize, isTrue);
      expect(r.tagDbAutoUpdateHours, 24);
      expect(r.enablePreview, isTrue);
      expect(r.themeMode, 'system');
      expect(r.dynamicColor, isFalse);
      expect(r.themeSeedColor, 0xFF566843);
      expect(r.logLevel, 'info');
    });

    test('非法外观与日志配置回退默认值', () {
      final r = AppSettings.fromJson(const {
        'appearance': {'theme_mode': 'amoled', 'dynamic_color': true},
        'log': {'level': 'verbose'},
      });
      expect(r.themeMode, 'system');
      expect(r.dynamicColor, isTrue);
      expect(r.themeSeedColor, 0xFF566843);
      expect(r.logLevel, 'info');
    });

    test('主题色兼容 RGB 值并拒绝越界值', () {
      final rgb = AppSettings.fromJson(const {
        'appearance': {'seed_color': 0x123456},
      });
      expect(rgb.themeSeedColor, 0xFF123456);

      final invalid = AppSettings.fromJson(const {
        'appearance': {'seed_color': 0x1FFFFFFFF},
      });
      expect(invalid.themeSeedColor, 0xFF566843);
    });

    test('升级时忽略已移除的域名前置历史配置', () {
      final r = AppSettings.fromJson(const {
        'http': {'domain_fronting': true},
        'archive': {'source': 'auto'},
      });
      expect(r.domainFronting, isFalse);
      expect(r.archiveSource, 'aah');
      expect(
          (r.toJson()['http'] as Map).containsKey('domain_fronting'), isFalse);
    });

    test('重试次数、超时和延迟配置会被限制/规范化', () {
      final r = AppSettings.fromJson(const {
        'retry': 99,
        'timeout_seconds': 9999,
        'direct': {
          'delay_jitter_s': [-1, 4, 2],
        },
      });
      expect(r.retryAttempts, 10);
      expect(r.timeoutSeconds, 600);
      expect(r.normalizedDelayJitter, [2, 4]);
    });

    test(
        'page delays retain decimal precision and handle very large saved bounds',
        () {
      const settings = AppSettings(delayJitter: [double.maxFinite, 0.125]);
      expect(settings.pageDelayMilliseconds,
          (min: 125, max: Duration.millisecondsPerHour));
      expect(settings.normalizedDelayJitter.last, double.maxFinite);
      expect(const AppSettings(delayJitter: [0]).pageDelayMilliseconds,
          (min: 0, max: 0));
    });
  });

  group('GalleryMeta.withDisplayTitle', () {
    const meta = GalleryMeta(
      gid: 1,
      token: 'aaaaaaaaaa',
      site: EhSite.ehentai,
      title: 'Romanized Title',
      titleJpn: '日本語タイトル',
      sourceName: 'Archive',
      authors: ['Aki'],
    );

    test('优先日语 → title 替换为日语原版', () {
      final m = meta.withDisplayTitle(true);
      expect(m.title, '日本語タイトル');
      expect(m.titleJpn, '日本語タイトル');
      expect(m.sourceName, 'Archive');
      expect(m.authors, ['Aki']);
    });

    test('关闭 → 保持罗马音标题', () {
      final m = meta.withDisplayTitle(false);
      expect(m.title, 'Romanized Title');
    });

    test('无日语标题 → 原样返回', () {
      const noJpn = GalleryMeta(
        gid: 1,
        token: 'aaaaaaaaaa',
        site: EhSite.ehentai,
        title: 'Only Title',
      );
      expect(identical(noJpn.withDisplayTitle(true), noJpn), isTrue);
    });
  });

  group('galleryOutputBaseName / estimateDownloadedSize', () {
    GalleryMeta meta(String? jpn, String title) => GalleryMeta(
        gid: 42,
        token: 'aaaaaaaaaa',
        site: EhSite.ehentai,
        title: title,
        titleJpn: jpn,
        filesize: 100000000);

    test('输出文件名优先日文标题并净化非法字符', () {
      expect(galleryOutputBaseName(meta('日文タイトル', 'Romaji Title')), '日文タイトル');
      expect(galleryOutputBaseName(meta(null, 'Romaji Title')), 'Romaji Title');
      expect(galleryOutputBaseName(meta('a/b:c?d*', 'x')), 'a_b_c_d_');
      expect(galleryOutputBaseName(meta('  spaced  out  ', 'x')), 'spaced out');
    });

    test('标题缺失/仅符号时回退 gid;超长截断', () {
      expect(galleryOutputBaseName(meta('', '')), '42');
      expect(galleryOutputBaseName(meta('<>:"|?*', '')), '42');
      final long = galleryOutputBaseName(meta('日' * 200, 'x'));
      expect(long.length, lessThanOrEqualTo(80));
    });

    test('预览体积按尺寸与页数合理估算', () {
      expect(estimateDownloadedSize(100000000, 'original'), 100000000);
      expect(estimateDownloadedSize(100000000, 'resample'), 100000000 * 0.25);
      expect(estimateDownloadedSize(null, 'resample'), isNull);
      expect(estimateDownloadedSize(0, 'original'), isNull);
      expect(estimateDownloadedSize(-10, 'resample'), isNull);

      // 小图集(平均 150 KiB/页):1280px 重采样不会按 0.25x 过度低估。
      final smallTotal = 20 * 150 * 1024;
      final smallRes = estimateDownloadedSize(
        smallTotal,
        'resample',
        filecount: 20,
      )!;
      expect(smallRes, greaterThan((smallTotal * 0.7).round()));
      expect(smallRes, lessThanOrEqualTo(smallTotal));

      // 超大 PNG 原图集(35 页 80 MiB ≈ 2.3 MiB/页):1280px 重采样不会按 0.25x 过度高估。
      final bigPngTotal = 83578967;
      final bigPngRes = estimateDownloadedSize(
        bigPngTotal,
        'resample',
        filecount: 35,
      )!;
      expect(bigPngRes, inInclusiveRange(8 * 1024 * 1024, 15 * 1024 * 1024));
      expect(
        estimateDownloadedSize(bigPngTotal, 'original', filecount: 35),
        bigPngTotal,
      );
    });

    test('parseHumanFileSize 解析常见字节与二进制单位', () {
      expect(parseHumanFileSize('83.55 MiB'), (83.55 * 1024 * 1024).round());
      expect(parseHumanFileSize('1,024.5 KiB'), (1024.5 * 1024).round());
      expect(parseHumanFileSize('1.5 GB'), (1.5 * 1024 * 1024 * 1024).round());
      expect(parseHumanFileSize('512 B'), 512);
      expect(parseHumanFileSize('0 MiB'), isNull);
      expect(parseHumanFileSize('unknown'), isNull);
    });
  });
}

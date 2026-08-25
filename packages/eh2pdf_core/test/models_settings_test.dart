/// AppSettings 新设置项(标题语言/EhTagTranslation 间隔/并发默认)与
/// GalleryMeta.withDisplayTitle(移植自 JHenTai preferJapaneseTitle)。
library;

import 'dart:convert';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  group('AppSettings', () {
    test('默认值:并发 4/4、优先日语标题、标签库每天自动更新、转前预览开', () {
      const s = AppSettings();
      expect(s.maxConcurrency, 4);
      expect(s.directConcurrency, 4);
      expect(s.preferJapaneseTitle, isTrue);
      expect(s.tagDbAutoUpdateHours, 24);
      expect(s.enablePreview, isTrue);
    });

    test('新字段 JSON round-trip', () {
      const s = AppSettings(
        preferJapaneseTitle: false,
        tagDbAutoUpdateHours: 168,
        maxConcurrency: 16,
        directConcurrency: 8,
        enablePreview: false,
      );
      final j = jsonDecode(jsonEncode(s.toJson())) as Map<String, dynamic>;
      expect((j['gallery'] as Map)['prefer_japanese_title'], isFalse);
      expect((j['tags'] as Map)['auto_update_hours'], 168);
      expect((j['preview'] as Map)['enable'], isFalse);
      final r = AppSettings.fromJson(j);
      expect(r.preferJapaneseTitle, isFalse);
      expect(r.tagDbAutoUpdateHours, 168);
      expect(r.maxConcurrency, 16);
      expect(r.directConcurrency, 8);
      expect(r.enablePreview, isFalse);
    });

    test('旧配置缺字段 → 新默认值(向后兼容)', () {
      final r = AppSettings.fromJson(const {
        'max_concurrency': 2,
        'direct': {'image_concurrency': 2},
      });
      expect(r.maxConcurrency, 2); // 显式旧值保留
      expect(r.preferJapaneseTitle, isTrue);
      expect(r.tagDbAutoUpdateHours, 24);
      expect(r.enablePreview, isTrue);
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
  });

  group('GalleryMeta.withDisplayTitle', () {
    const meta = GalleryMeta(
      gid: 1,
      token: 'aaaaaaaaaa',
      site: EhSite.ehentai,
      title: 'Romanized Title',
      titleJpn: '日本語タイトル',
    );

    test('优先日语 → title 替换为日语原版', () {
      final m = meta.withDisplayTitle(true);
      expect(m.title, '日本語タイトル');
      expect(m.titleJpn, '日本語タイトル');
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
}

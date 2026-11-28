import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:test/test.dart';

void main() {
  test('emoji 组合生成单个位图，ASCII 数字不变成图标', () async {
    final emoji = await FontResolver().resolveEmoji();
    if (emoji == null) {
      markTestSkipped('需要 NotoColorEmoji 字体');
      return;
    }
    const style = pw.TextStyle(fontSize: 12);
    for (final text in [
      '😀',
      '❤️',
      '👩‍💻',
      '👍🏽',
      '🇨🇳',
      '1️⃣',
      '👨‍👩‍👧‍👦'
    ]) {
      final spans = emoji.spans(text, style);
      expect(spans, hasLength(1), reason: text);
      expect(spans.single, isA<pw.WidgetSpan>(), reason: text);
    }
    final text = emoji.spans('中文 ABC 123!?', style);
    expect(text, hasLength(1));
    expect((text.single as pw.TextSpan).text, '中文 ABC 123!?');
    final symbols = emoji.spans(
      '☆︎ ♡ ♥︎ ❤ ↔',
      style,
      canRenderText: (_) => true,
    );
    expect((symbols.single as pw.TextSpan).text, '☆ ♡ ♥ ❤ ↔');
    expect(emoji.spans('♥️', style).single, isA<pw.WidgetSpan>());
  });

  test('worker 封面嵌入彩色 emoji，原文与汉化标签均不替换成问号', () async {
    final resolver = FontResolver();
    final font = await resolver.resolve();
    final emoji = await resolver.resolveEmoji();
    if (font == null || emoji == null) {
      markTestSkipped('需要系统 CJK 和 NotoColorEmoji 字体');
      return;
    }
    final dir = await Directory.systemTemp.createTemp('pdf_emoji_test');
    addTearDown(() => dir.delete(recursive: true));
    final pool = IsolatePool(size: 1);
    addTearDown(pool.dispose);
    for (final translated in [false, true]) {
      final out = '${dir.path}/$translated.pdf';
      await PdfBuilder.buildInWorker(
          packPool: pool,
          options: PdfBuildOptions(
            imagePaths: const [],
            outPath: out,
            coverEnabled: true,
            meta: const GalleryMeta(
              gid: 1,
              token: 'aaaaaaaaaa',
              site: EhSite.ehentai,
              title: '封面测试 Emoji 😀',
              uploader: '作者 Author 🎨',
              tags: ['misc:测试 🍎 🔥 🎉 💕 ⭐ ❤️ 👩‍💻 👍🏽'],
            ),
            tagNamespaces: translated ? const {'misc': '其他 📚'} : const {},
            tagTags: translated
                ? const {
                    'misc:测试 🍎 🔥 🎉 💕 ⭐ ❤️ 👩‍💻 👍🏽':
                        '汉化 🍎 🔥 🎉 💕 ⭐ ❤️ 👩‍💻 👍🏽'
                  }
                : const {},
          ));
      final raw = String.fromCharCodes(await File(out).readAsBytes());
      expect(RegExp(r'/Subtype\s*/Image').allMatches(raw).length,
          greaterThanOrEqualTo(7),
          reason: '无画廊图片时图片对象应来自彩色 emoji');
      // 可选保留样例供 Poppler 视觉回归，不影响正常测试清理。
      final sample = Platform.environment['EH2PDF_EMOJI_SAMPLE'];
      if (translated && sample != null) await File(out).copy(sample);
    }
  });
}

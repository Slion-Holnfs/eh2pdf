/// My Tags 解析(移植自 JHenTai myTagsPage2TagSetNamesAndTagSetsAndApikey)
/// 与关注标签高亮配色。
library;

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

const _mytagsFixture = '''
<html><body>
<div id="tagset_outer">
  <div><select><option value="1">Set 1</option><option value="2">Set 2</option></select></div>
</div>
<input id="tagset_enable" type="checkbox" checked>
<input id="tagcolor" value="#DA85FF">
<div id="usertags_outer">
  <div id="usertag_0"></div>
  <div id="usertag_7">
    <span id="tagpreview_7" title="female:lolicon">f:lolicon</span>
    <input id="tagwatch_7" type="checkbox" checked>
    <input id="taghide_7" type="checkbox">
    <input id="tagcolor_7" value="#FF9900">
    <input id="tagweight_7" value="15">
  </div>
  <div id="usertag_8">
    <span id="tagpreview_8" title="artist:someone">someone</span>
    <input id="tagwatch_8" type="checkbox">
    <input id="taghide_8" type="checkbox" checked>
    <input id="tagweight_8" value="0">
  </div>
</div>
</body></html>
''';

void main() {
  test('parse:标签集开关/默认色/标签属性(JHenTai 选择器语义)', () {
    final mt = MyTags.parse(_mytagsFixture);
    expect(mt.enabled, isTrue);
    expect(mt.defaultColor, '#DA85FF');
    expect(mt.tags.length, 2);
    final loli = mt.byTag['female:lolicon']!;
    expect(loli.watched, isTrue);
    expect(loli.hidden, isFalse);
    expect(loli.color, '#FF9900');
    expect(loli.weight, 15);
    final someone = mt.byTag['artist:someone']!;
    expect(someone.watched, isFalse);
    expect(someone.hidden, isTrue);
    expect(someone.color, isNull);
    expect(mt.isWatched('female', 'lolicon'), isTrue);
    expect(mt.isWatched('artist', 'someone'), isFalse);
    expect(mt.isWatched('female', 'other'), isFalse);
  });

  test('空/非法 HTML 不抛出', () {
    final mt = MyTags.parse('<html></html>');
    expect(mt.enabled, isFalse);
    expect(mt.tags, isEmpty);
    expect(
        MyTags.parse(
                '<div id="usertags_outer"><div id="usertag_1"><span id="tagpreview_1" title=""></span></div></div>')
            .tags,
        isEmpty);
  });

  test('watchedForegroundFor:暗底亮字/亮底暗字(JHenTai 亮度分支)', () {
    expect(watchedForegroundFor('#3377FF'), '#F1F1F1');
    expect(watchedForegroundFor('#DA85FF'), '#090909');
    expect(watchedForegroundFor('#FFFFFF'), '#090909');
    expect(watchedForegroundFor('#000000'), '#F1F1F1');
    expect(watchedForegroundFor(null), '#F1F1F1'); // 默认 0xFF3377FF
  });
}

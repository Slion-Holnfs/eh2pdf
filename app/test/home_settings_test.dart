/// HomeSettings.toOptions:首页设置生成任务选项(站点导入同源)。
library;

import 'dart:io';
import 'dart:convert';

import 'package:eh2pdf_app/state.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('保存全部下载配置，重建配置后仍与上次选择一致', () {
    const selected = HomeSettings(
      mode: 'archive',
      imageSize: 'original',
      dltype: 'res',
      cover: false,
      cbz: true,
      confirm: false,
    );
    AppState.instance.updateHomeSettings(selected);
    final file = File('${Config.dataDirPath}/download_options.json');
    final restored = HomeSettings.fromJson(
      jsonDecode(file.readAsStringSync()) as Map<String, dynamic>,
    );
    expect(restored.toJson(), selected.toJson());
  });
  late Directory tmp;

  setUpAll(() {
    tmp = Directory.systemTemp.createTempSync('eh2pdf_hs_test_');
    Config.dirOverride = tmp.path;
  });

  tearDownAll(() {
    Config.dirOverride = null;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('直下模式 → mode=direct, source=auto, 尺寸/封面透传', () {
    const h = HomeSettings(mode: 'direct', imageSize: 'original');
    final o = h.toOptions();
    expect(o.mode, 'direct');
    expect(o.source, 'auto');
    expect(o.imageSize, 'original');
    expect(o.requireConfirm, isTrue);
  });

  test('归档模式 → source 取设置页「归档来源」(official)', () async {
    await Config(settings: AppSettings(archiveSource: 'official')).save();
    const h = HomeSettings(mode: 'archive', dltype: 'res');
    final o = h.toOptions();
    expect(o.mode, 'archive');
    expect(o.source, 'official');
    expect(o.dltype, 'res');
  });

  test('自动模式 → source=auto(自动链由 core 决定)', () {
    const h = HomeSettings(mode: 'auto', imageSize: 'original', cbz: true);
    final o = h.toOptions();
    expect(o.mode, 'auto');
    expect(o.source, 'auto');
    expect(o.imageSize, 'resample');
    expect(o.cbz, isTrue);
  });
}

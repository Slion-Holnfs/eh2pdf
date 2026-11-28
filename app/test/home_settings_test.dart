/// HomeSettings.toOptions:首页设置生成任务选项(站点导入同源)。
library;

import 'dart:io';
import 'dart:convert';

import 'package:eh2pdf_app/state.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final suiteDirectory = Config.dirOverride;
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
    Config.dirOverride = suiteDirectory;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('new tasks keep the selected explicit route and account', () {
    const h = HomeSettings(mode: 'direct', imageSize: 'original');
    expect(h.toOptions().mode, 'direct');
    expect(h.toOptions().imageSize, 'original');
    final selected = h.copyWith(
      mode: 'archive',
      archiveSource: 'official',
      dltype: 'res',
    );
    final opts = selected.toOptions(accountName: 'B');
    expect(
      [opts.mode, opts.source, opts.dltype, opts.accountName],
      ['archive', 'official', 'res', 'B'],
    );
    expect(
      HomeSettings.fromJson(selected.toJson()).toOptions().source,
      'official',
    );
  });

  test('migrates global archive preferences once and preserves explicit home choices', () async {
    final file = File('${Config.dataDirPath}/download_options.json');
    if (file.existsSync()) file.deleteSync();
    await const Config(
      settings: AppSettings(archiveSource: 'official', archiveDltype: 'res'),
    ).save();
    final home = HomeSettings.load();
    expect(home.archiveSource, 'official');
    expect(home.dltype, 'res');
    expect(file.existsSync(), isTrue);
    await const Config(
      settings: AppSettings(archiveSource: 'aah', archiveDltype: 'org'),
    ).save();
    expect(HomeSettings.load().archiveSource, 'official');
    expect(HomeSettings.load().dltype, 'res');
    file.writeAsStringSync(
      jsonEncode({
        'mode': 'auto',
        'archiveSource': 'auto',
        'imageSize': 'original',
        'cbz': true,
      }),
    );
    final migrated = HomeSettings.load();
    expect(
      [migrated.mode, migrated.archiveSource, migrated.imageSize, migrated.cbz],
      ['direct', 'aah', 'resample', true],
    );
    expect(jsonDecode(file.readAsStringSync()), migrated.toJson());
    final strict = HomeSettings.fromJson({
      'mode': 'archive',
      'archiveSource': 'auto',
      'dltype': 'res',
    }).toOptions();
    expect(
      [strict.mode, strict.source, strict.dltype],
      ['archive', 'aah', 'res'],
    );
  });

  test(
    'rapid archive thread changes persist the latest choice and other settings',
    () async {
      await const Config(
        settings: AppSettings(packConcurrency: 7, jpegQuality: 89),
      ).save();
      await Future.wait([
        AppState.instance.setArchiveConcurrency(2),
        AppState.instance.setArchiveConcurrency(9),
      ]);
      final s = Config.load().settings;
      expect(
        [s.archiveConcurrency, s.packConcurrency, s.jpegQuality],
        [9, 7, 89],
      );
    },
  );

  test(
    'toOptions snapshots compression and encryption without cross-pollution',
    () async {
      final previousDir = Config.dirOverride;
      final isolatedDir = Directory.systemTemp.createTempSync(
        'eh2pdf_hs_compress_',
      );
      Config.dirOverride = isolatedDir.path;
      try {
        const home = HomeSettings(mode: 'direct', imageSize: 'original');

        final legacy = home.toOptions();
        expect(ConvertOptions.defaultQuality, 95);
        expect(
          [legacy.compressImages, legacy.quality, legacy.encryptPdf],
          [false, ConvertOptions.defaultQuality, false],
        );

        await const Config(
          settings: AppSettings(
            compressImages: true,
            imageCompressionQuality: 68,
            pdfEncryption: true,
          ),
        ).save();
        final first = home.toOptions();
        expect(
          [first.compressImages, first.quality, first.encryptPdf],
          [true, 68, true],
        );

        await const Config(
          settings: AppSettings(
            compressImages: false,
            imageCompressionQuality: 42,
            pdfEncryption: false,
          ),
        ).save();
        final second = home.toOptions();
        expect(
          [second.compressImages, second.quality, second.encryptPdf],
          [false, ConvertOptions.defaultQuality, false],
        );

        expect(
          [legacy.compressImages, legacy.quality, legacy.encryptPdf],
          [false, ConvertOptions.defaultQuality, false],
        );
        expect(
          [first.compressImages, first.quality, first.encryptPdf],
          [true, 68, true],
        );
      } finally {
        Config.dirOverride = previousDir;
        if (isolatedDir.existsSync()) isolatedDir.deleteSync(recursive: true);
      }
    },
  );

  test('exportLabel only reflects export flags and omits EH download modes', () {
    const aahArchive = HomeSettings(
      mode: 'archive',
      archiveSource: 'aah',
      dltype: 'org',
      cover: true,
      cbz: true,
      confirm: false,
      reviewPages: true,
    );
    expect(aahArchive.label, '归档·AAH');
    expect(aahArchive.exportLabel, 'PDF + CBZ · 含首页信息 · 合成前校序');
    expect(aahArchive.exportLabel, isNot(contains('AAH')));
    expect(aahArchive.exportLabel, isNot(contains('归档')));
    expect(aahArchive.exportLabel, isNot(contains('直下')));

    const directOrig = HomeSettings(
      mode: 'direct',
      imageSize: 'original',
      cover: false,
      cbz: false,
      confirm: true,
      reviewPages: false,
    );
    expect(directOrig.label, '直下·原图');
    expect(directOrig.exportLabel, '仅 PDF · 转换前确认');
  });
}

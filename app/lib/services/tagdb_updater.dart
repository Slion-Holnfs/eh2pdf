/// EhTagTranslation 自动更新:按设置间隔(小时)后台静默检查更新。
///
/// 镜像 JHenTai tagTranslationService 的启动检查逻辑:应用启动后,
/// 若本地缓存缺失或距上次更新超过间隔 → 拉取最新 release 资产。
/// 0 小时 = 从不自动更新。失败静默(手动更新入口在设置页)。
library;

import 'package:eh2pdf_core/eh2pdf_core.dart';

import 'search_tags.dart';

class TagDbAutoUpdater {
  TagDbAutoUpdater._();

  static bool _running = false;

  static Future<void> updateIfDue() async {
    if (_running) return;
    _running = true;
    try {
      final s = Config.load().settings;
      if (s.tagDbAutoUpdateHours <= 0) return;
      final local = await SearchTags.load();
      final last = local.updatedAt;
      if (last != null &&
          DateTime.now().difference(last) <
              Duration(hours: s.tagDbAutoUpdateHours)) {
        return; // 未到间隔
      }
      await SearchTags.refresh();
    } catch (e, st) {
      Diagnostics.handled('tags', '后台检查标签库更新失败', e, st, level: 'warning');
    } finally {
      _running = false;
    }
  }
}

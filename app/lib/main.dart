import 'dart:async';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:path_provider/path_provider.dart';

import 'platform/services.dart';
import 'services/tagdb_updater.dart';
import 'services/app_log.dart';
import 'services/app_appearance.dart';
import 'services/cache_service.dart';
import 'state.dart';
import 'ui/home_page.dart';
import 'ui/app_theme.dart';
import 'workers/coordinator_host.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid) {
    // 前台服务 TaskHandler 与 UI 通信端口(必须在 runApp 前初始化)
    FlutterForegroundTask.initCommunicationPort();
  }
  if (Platform.isAndroid) {
    // Android 无 XDG/HOME 语义:配置/数据挂到 app 私有目录
    try {
      Config.dirOverride = (await getApplicationSupportDirectory()).path;
    } catch (_) {}
    // 输出/缓存默认值挂到 /storage/emulated/0/Android/data/<包名>
    // (外部应用目录,可经系统选择器改到任意目录)
    try {
      Config.androidExternalDir = (await getExternalStorageDirectory())?.path;
    } catch (_) {}
  }
  await AppLog.instance.init();
  AppLog.instance.info('EH To PDF 正在启动');
  await PlatformServices.init();
  await CoordinatorHost.instance.start();
  await AppState.instance.init();
  PlatformServices.beforeShutdown = _clearCacheOnExit;
  // 按设置间隔后台检查 EhTagTranslation 更新(失败静默)
  unawaited(TagDbAutoUpdater.updateIfDue());
  runApp(const Eh2pdfApp());
}

Future<void> _clearCacheOnExit() async {
  final config = Config.load();
  if (config.settings.clearCacheOnExit) {
    await CacheService.clearDownloadCache(rootPath: config.cacheRootDir);
  }
}

class Eh2pdfApp extends StatefulWidget {
  const Eh2pdfApp({super.key});

  @override
  State<Eh2pdfApp> createState() => _Eh2pdfAppState();
}

class _Eh2pdfAppState extends State<Eh2pdfApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Android 没有可靠的“退出”回调；detached 是进程仍有机会执行清理的
    // 最后阶段。paused/inactive 不清理，避免切后台破坏暂停任务的断点。
    if (state == AppLifecycleState.detached) unawaited(_clearCacheOnExit());
  }

  @override
  Widget build(BuildContext context) {
    return DynamicColorBuilder(
      builder: (lightDynamic, darkDynamic) => AnimatedBuilder(
        animation: AppAppearance.instance,
        builder: (context, _) {
          final appearance = AppAppearance.instance;
          return MaterialApp(
            title: 'EH To PDF',
            theme: AppTheme.light(
              colorScheme: appearance.dynamicColor ? lightDynamic : null,
              seedColor: appearance.themeSeedColor,
            ),
            darkTheme: AppTheme.dark(
              colorScheme: appearance.dynamicColor ? darkDynamic : null,
              seedColor: appearance.themeSeedColor,
            ),
            themeMode: appearance.themeMode,
            home: const HomePage(),
            debugShowCheckedModeBanner: false,
          );
        },
      ),
    );
  }
}

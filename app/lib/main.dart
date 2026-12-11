import 'dart:async';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:path_provider/path_provider.dart';

import 'l10n/zh_localizations.dart';

import 'platform/services.dart';
import 'platform/network_route.dart';
import 'platform/login_browser.dart';
import 'services/tagdb_updater.dart';
import 'services/app_log.dart';
import 'services/app_appearance.dart';
import 'state.dart';
import 'ui/home_page.dart';
import 'ui/confirm_dialog.dart';
import 'ui/app_theme.dart';
import 'ui/vault_gate.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  startNetworkRouteService();
  final log = AppLog.instance;
  installAppErrorHandlers(log, WidgetsBinding.instance.platformDispatcher);
  if (Platform.isAndroid) {
    // 前台服务 TaskHandler 与 UI 通信端口(必须在 runApp 前初始化)
    FlutterForegroundTask.initCommunicationPort();
    try {
      final memory = await const MethodChannel('org.slion.eh2pdf/device')
          .invokeMapMethod<String, Object?>('memory');
      PdfConcurrency.current = PdfConcurrency.forDevice(
        android: true,
        processors: Platform.numberOfProcessors,
        memoryMiB: memory?['totalMiB'] as int?,
        lowRam: memory?['lowRam'] == true,
      );
    } on PlatformException catch (e, st) {
      Diagnostics.log(
        'warning',
        'android',
        '读取设备内存失败，使用默认并发',
        error: e,
        stackTrace: st,
      );
      // Use the default mobile limits if the platform cannot report its memory.
    } on MissingPluginException {
      // A host without this channel uses the same conservative fallback.
    }
    // Android 无 XDG/HOME 语义:配置/数据挂到 app 私有目录
    try {
      Config.dirOverride = (await getApplicationSupportDirectory()).path;
    } catch (e, st) {
      Diagnostics.log(
        'warning',
        'android',
        '读取应用存储目录失败',
        error: e,
        stackTrace: st,
      );
    }
    // 输出/缓存默认值挂到 /storage/emulated/0/Android/data/<包名>
    // (外部应用目录,可经系统选择器改到任意目录)
    try {
      Config.androidExternalDir = (await getExternalStorageDirectory())?.path;
    } catch (e, st) {
      Diagnostics.log(
        'warning',
        'android',
        '读取外部存储目录失败',
        error: e,
        stackTrace: st,
      );
    }
  }
  runApp(
    VaultGate(
      unlock: (password) async {
        try {
          await CredentialVault.unlock(
            Directory(Config.configDirPath),
            dataDirectory: Directory(Config.dataDirPath),
            passphrase: password,
            androidKey: (op, data) async =>
                (await const MethodChannel('org.slion.eh2pdf/vault')
                    .invokeMethod<Uint8List>(op, data))!,
          );
        } on VaultPasswordRequired {
          rethrow;
        } catch (e, st) {
          Diagnostics.log(
            'error',
            'vault',
            '解锁凭据库失败',
            error: e is VaultException ? e : e.runtimeType,
            stackTrace: st,
          );
          rethrow;
        }
      },
      start: () async {
        await log.init();
        try {
          await migrateCredentials();
          await LoginBrowser.cleanupInterrupted();
          log.info('EH To PDF 正在启动');
          await PlatformServices.init();
          await AppState.instance.init();
          unawaited(TagDbAutoUpdater.updateIfDue());
        } catch (e, st) {
          Diagnostics.log(
            'error',
            'startup',
            '应用启动失败',
            error: e,
            stackTrace: st,
          );
          await log.flush();
          rethrow;
        }
      },
      child: const Eh2pdfApp(),
    ),
  );
}

class Eh2pdfApp extends StatefulWidget {
  const Eh2pdfApp({super.key});

  @override
  State<Eh2pdfApp> createState() => _Eh2pdfAppState();
}

class _Eh2pdfAppState extends State<Eh2pdfApp> with WidgetsBindingObserver {
  final _navigator = GlobalKey<NavigatorState>();

  Future<bool> _confirmExit() async {
    final context = _navigator.currentState?.overlay?.context;
    if (context == null) return false;
    return showEhConfirm(
      context,
      title: '退出应用',
      content: '确定要退出应用吗？',
      okText: '退出',
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    PlatformServices.confirmExit = _confirmExit;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (PlatformServices.confirmExit == _confirmExit) {
      PlatformServices.confirmExit = null;
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.hidden) {
      unawaited(AppLog.instance.flush());
    }
  }

  @override
  Widget build(BuildContext context) {
    return DynamicColorBuilder(
      builder: (lightDynamic, darkDynamic) => AnimatedBuilder(
        animation: AppAppearance.instance,
        builder: (context, _) {
          final appearance = AppAppearance.instance;
          return MaterialApp(
            navigatorKey: _navigator,
            title: 'EH To PDF',
            locale: const Locale('zh', 'CN'),
            supportedLocales: const <Locale>[Locale('zh', 'CN')],
            localizationsDelegates: ZhLocalizations.delegates,
            theme: AppTheme.light(
              colorScheme: appearance.dynamicColor ? lightDynamic : null,
              seedColor: appearance.themeSeedColor,
            ),
            darkTheme: AppTheme.dark(
              colorScheme: appearance.dynamicColor ? darkDynamic : null,
              seedColor: appearance.themeSeedColor,
            ),
            themeMode: appearance.themeMode,
            home: Platform.isAndroid
                ? PopScope<Object?>(
                    canPop: false,
                    onPopInvokedWithResult: (didPop, _) {
                      if (!didPop) unawaited(PlatformServices.requestExit());
                    },
                    child: const HomePage(),
                  )
                : const HomePage(),
            debugShowCheckedModeBanner: false,
          );
        },
      ),
    );
  }
}

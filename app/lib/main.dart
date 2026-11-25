import 'dart:async';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:path_provider/path_provider.dart';

import 'platform/services.dart';
import 'platform/login_browser.dart';
import 'services/tagdb_updater.dart';
import 'services/app_log.dart';
import 'services/app_appearance.dart';
import 'state.dart';
import 'ui/home_page.dart';
import 'ui/app_theme.dart';
import 'ui/vault_gate.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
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
    } on PlatformException {
      // Use the default mobile limits if the platform cannot report its memory.
    } on MissingPluginException {
      // A host without this channel uses the same conservative fallback.
    }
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
  runApp(
    VaultGate(
      unlock: (password) => CredentialVault.unlock(
        Directory(Config.configDirPath),
        dataDirectory: Directory(Config.dataDirPath),
        passphrase: password,
        androidKey: (op, data) async =>
            (await const MethodChannel('org.slion.eh2pdf/vault')
                .invokeMethod<Uint8List>(op, data))!,
      ),
      start: () async {
        await migrateCredentials();
        await LoginBrowser.cleanupInterrupted();
        await AppLog.instance.init();
        AppLog.instance.info('EH To PDF 正在启动');
        await PlatformServices.init();
        await AppState.instance.init();
        unawaited(TagDbAutoUpdater.updateIfDue());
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
  Widget build(BuildContext context) {
    return DynamicColorBuilder(
      builder: (lightDynamic, darkDynamic) => AnimatedBuilder(
        animation: AppAppearance.instance,
        builder: (context, _) {
          final appearance = AppAppearance.instance;
          return MaterialApp(
            title: 'EH To PDF',
            locale: const Locale('zh', 'CN'),
            supportedLocales: const <Locale>[Locale('zh', 'CN')],
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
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

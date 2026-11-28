/// 平台服务:通知(三端)+ 前台服务(Android)+ 托盘/最小化(桌面)。
library;

import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart' show Diagnostics;

import '../services/app_log.dart';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

class PlatformServices {
  PlatformServices._();

  static final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();
  static int _noteSeq = 0;
  static (String, String)? _desiredForeground;
  static (String, String)? _appliedForeground;
  static Future<void>? _foregroundOperation;

  /// 桌面托盘是否成功初始化;为 false 时关闭窗口 = 正常退出,
  /// 避免「窗口已隐藏但无托盘可恢复」的僵尸态。
  static bool _trayAvailable = false;

  /// 前台服务通知「取消全部任务」按钮回调(由 AppState 注入)。
  static Future<void> Function()? onCancelAll;

  /// 正常退出前的维护任务（例如按设置清理下载缓存）。
  static Future<void> Function()? beforeShutdown;
  static Future<bool> Function()? confirmExit;
  static bool _exitPending = false;

  static const String _channelId = 'eh2pdf_task';
  static const String _channelName = '转换任务通知';
  static const _foregroundIcon = NotificationIcon(
    metaDataName: 'org.slion.eh2pdf.NOTIFICATION_ICON',
  );

  static Future<void> copyPassword(String password) {
    if (defaultTargetPlatform == TargetPlatform.android) {
      return const MethodChannel('org.slion.eh2pdf/device')
          .invokeMethod<void>('copyPassword', password);
    }
    return Clipboard.setData(ClipboardData(text: password));
  }

  static Future<void> init() async {
    await _initNotifications();
    if (Platform.isAndroid) await _initForegroundTask();
    if (Platform.isLinux || Platform.isWindows) await _initDesktop();
  }

  // ------------------------------------------------------------ 通知

  static Future<void> _initNotifications() async {
    final settings = InitializationSettings(
      android: const AndroidInitializationSettings('ic_notification'),
      linux: LinuxInitializationSettings(
        defaultActionName: '打开',
        defaultIcon: AssetsLinuxIcon('assets/icons/app.svg'),
      ),
      windows: const WindowsInitializationSettings(
        appName: 'EH To PDF',
        appUserModelId: 'org.slion.eh2pdf',
        guid: '6f6e8b9a-4f3e-4c2f-9f6a-2c5f3b7d8a91',
      ),
    );
    await _notifications.initialize(settings: settings);
    if (Platform.isAndroid) {
      await _notifications
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.requestNotificationsPermission();
    }
  }

  static Future<void> notify(String title, String body) async {
    try {
      await _notifications.show(
        id: _noteSeq++,
        title: title,
        body: body,
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            _channelId,
            _channelName,
            importance: Importance.high,
            priority: Priority.high,
          ),
          linux: const LinuxNotificationDetails(),
          windows: const WindowsNotificationDetails(),
        ),
      );
    } catch (e, st) {
      Diagnostics.handled('platform', '系统通知发送失败', e, st, level: 'warning');
      // 通知失败不影响主流程
    }
  }

  // ------------------------------------------------------------ Android 前台服务

  static Future<void> _initForegroundTask() async {
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: _channelId,
        channelName: _channelName,
        channelDescription: '图廊下载/转换进行中的常驻进度通知',
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
    FlutterForegroundTask.addTaskDataCallback(_onTaskData);
  }

  static void _onTaskData(Object data) {
    if (data == 'cancel_all') {
      onCancelAll?.call();
    }
  }

  static Future<void> startForeground(String title, String text) =>
      _setForeground((title, text));

  static Future<void> stopForeground() => _setForeground(null);

  static Future<void> _setForeground((String, String)? value) {
    if (!Platform.isAndroid) return Future.value();
    _desiredForeground = value;
    if (_foregroundOperation != null) return _foregroundOperation!;
    if (_appliedForeground == value) return Future.value();
    return _foregroundOperation = _syncForeground();
  }

  static Future<void> _syncForeground() async {
    try {
      while (_appliedForeground != _desiredForeground) {
        final next = _desiredForeground;
        final ServiceRequestResult result;
        if (next == null) {
          result = await FlutterForegroundTask.stopService();
        } else if (_appliedForeground == null &&
            !await FlutterForegroundTask.isRunningService) {
          result = await FlutterForegroundTask.startService(
            serviceTypes: [ForegroundServiceTypes.dataSync],
            notificationIcon: _foregroundIcon,
            notificationTitle: next.$1,
            notificationText: next.$2,
            notificationButtons: const [
              NotificationButton(id: 'cancel_all', text: '取消全部任务'),
            ],
            callback: _startCallback,
          );
        } else {
          result = await FlutterForegroundTask.updateService(
            notificationIcon: _foregroundIcon,
            notificationTitle: next.$1,
            notificationText: next.$2,
          );
        }
        if (result is ServiceRequestFailure) {
          if (next == _desiredForeground) break;
        } else {
          _appliedForeground = next;
        }
      }
    } catch (e, st) {
      Diagnostics.handled('platform', '同步安卓前台服务失败', e, st, level: 'warning');
      // 插件不可用时由下次状态更新重试。
    } finally {
      _foregroundOperation = null;
    }
  }

  // ------------------------------------------------------------ 桌面窗口/托盘

  static Future<void> _initDesktop() async {
    await windowManager.ensureInitialized();
    const options = WindowOptions(
      size: Size(1200, 760),
      minimumSize: Size(360, 420),
      center: true,
      title: 'EH To PDF',
    );
    windowManager.waitUntilReadyToShow(options, () async {
      await windowManager.show();
      await windowManager.focus();
    });
    await windowManager.setPreventClose(true);
    windowManager.addListener(_WindowListener());

    try {
      await trayManager.setIcon(
        Platform.isWindows
            ? 'windows/runner/resources/app_icon.ico'
            : 'assets/icons/small.svg',
      );
      final menu = Menu(
        items: [
          MenuItem(key: 'show', label: '显示主窗口'),
          MenuItem.separator(),
          MenuItem(key: 'exit', label: '退出'),
        ],
      );
      await trayManager.setContextMenu(menu);
      trayManager.addListener(_TrayListener());
      _trayAvailable = true;
    } catch (e, st) {
      Diagnostics.handled('platform', '系统托盘初始化失败', e, st, level: 'warning');
      // 托盘不可用(如无桌面环境)时窗口仍可正常使用;
      // _trayAvailable 保持 false → 关闭窗口直接退出而非隐藏
    }
  }

  static Future<void> requestExit() async {
    if (_exitPending) return;
    _exitPending = true;
    try {
      final confirm = confirmExit;
      if (confirm == null) {
        await _shutdown();
        return;
      }
      if (Platform.isLinux || Platform.isWindows) {
        if (await windowManager.isMinimized()) {
          await windowManager.restore();
        }
        await windowManager.show();
        await windowManager.focus();
      }
      if (await confirm()) await _shutdown();
    } finally {
      _exitPending = false;
    }
  }

  static Future<void> _shutdown() async {
    try {
      await beforeShutdown?.call();
    } catch (e, st) {
      Diagnostics.handled('storage', '退出前清理失败', e, st, level: 'warning');
    }
    await AppLog.instance.flush();
    if (Platform.isAndroid) {
      await SystemNavigator.pop();
      return;
    }
    try {
      await windowManager.destroy();
    } catch (_) {
      exit(0);
    }
  }
}

class _WindowListener extends WindowListener {
  @override
  void onWindowClose() async {
    if (PlatformServices._exitPending) return;
    // 关闭 = 最小化到托盘(托盘菜单里才有真正的退出);
    // 托盘不可用时不可隐藏(否则窗口无法恢复),直接退出
    if (PlatformServices._trayAvailable) {
      await windowManager.hide();
    } else {
      await PlatformServices.requestExit();
    }
  }
}

class _TrayListener extends TrayListener {
  @override
  void onTrayMenuItemClick(MenuItem menuItem) async {
    switch (menuItem.key) {
      case 'show':
        if (await windowManager.isMinimized()) {
          await windowManager.restore();
        }
        await windowManager.show();
        await windowManager.focus();
      case 'exit':
        await PlatformServices.requestExit();
    }
  }
}

@pragma('vm:entry-point')
void _startCallback() {
  FlutterForegroundTask.setTaskHandler(_FgTaskHandler());
}

class _FgTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    // 任务本体在 app 进程的 coordinator isolate 中执行,这里只负责保活
  }

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}

  @override
  void onNotificationButtonPressed(String id) {
    if (id == 'cancel_all') {
      FlutterForegroundTask.sendDataToMain('cancel_all');
    }
  }

  @override
  void onNotificationPressed() {}
}

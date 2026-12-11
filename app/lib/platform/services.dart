/// 平台服务:通知(三端)+ 前台服务(Android)+ 托盘/最小化(桌面)。
library;

import 'dart:async';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart' show Diagnostics;

import '../services/app_log.dart';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

@visibleForTesting
abstract interface class DesktopWindowController {
  bool get isMinimized;
  void restore();
  void show();
  void focus();
  void hide();
  bool close();
}

final class _NativeDesktopWindow implements DesktopWindowController {
  _NativeDesktopWindow(this._window);

  final Window _window;

  @override
  bool get isMinimized => _window.isMinimized;

  @override
  void restore() => _window.restore();

  @override
  void show() => _window.show();

  @override
  void focus() => _window.focus();

  @override
  void hide() => _window.hide();

  @override
  bool close() => _window.close();
}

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
  static DesktopWindowController? _desktopWindow;
  static Window? _nativeWindow;
  static ListenerId? _windowListenerId;
  static TrayIcon? _trayIcon;
  static Image? _trayImage;
  static Menu? _trayMenu;
  static List<MenuItem> _trayMenuItems = const [];
  static bool _allowWindowClose = false;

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

  @visibleForTesting
  static void debugConfigureDesktop({
    DesktopWindowController? window,
    bool trayAvailable = false,
  }) {
    _desktopWindow = window;
    _trayAvailable = trayAvailable;
    _allowWindowClose = false;
    _exitPending = false;
  }

  @visibleForTesting
  static void debugResetDesktop() {
    _desktopWindow = null;
    _trayAvailable = false;
    _allowWindowClose = false;
    _exitPending = false;
  }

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

  static DesktopWindowController? _resolveDesktopWindow() {
    final existing = _desktopWindow;
    if (existing != null) return existing;
    if (!Platform.isLinux && !Platform.isWindows) return null;
    try {
      final native =
          WindowManager.instance.getCurrent() ??
          WindowManager.instance.getAll().firstOrNull;
      if (native == null) return null;
      _nativeWindow = native;
      return _desktopWindow = _NativeDesktopWindow(native);
    } catch (_) {
      return null;
    }
  }

  static void _showDesktopWindow() {
    final window = _resolveDesktopWindow();
    if (window == null) return;
    if (window.isMinimized) {
      window.restore();
    }
    window.show();
    window.focus();
  }

  static void _disposeTray() {
    _trayAvailable = false;
    _trayIcon?.dispose();
    _trayIcon = null;
    _trayMenu?.dispose();
    _trayMenu = null;
    for (final item in _trayMenuItems) {
      item.dispose();
    }
    _trayMenuItems = const [];
    _trayImage?.dispose();
    _trayImage = null;
  }

  @visibleForTesting
  static void handleDesktopCloseRequest() {
    if (_exitPending) return;
    // 关闭 = 最小化到托盘(托盘菜单里才有真正的退出);
    // 托盘不可用时不可隐藏(否则窗口无法恢复),直接退出
    if (_trayAvailable) {
      _resolveDesktopWindow()?.hide();
    } else {
      unawaited(requestExit());
    }
  }

  static Future<void> _initDesktop() async {
    try {
      final window =
          WindowManager.instance.getCurrent() ??
          WindowManager.instance.getAll().firstOrNull;
      if (window != null) {
        if (_windowListenerId != null && _nativeWindow != null) {
          _nativeWindow!.removeListener(_windowListenerId!);
        }
        _nativeWindow = window;
        _desktopWindow = _NativeDesktopWindow(window);
        window.setSize(const Size(1200, 760).toNative(), false);
        window.minimumSize = const Size(360, 420).toNative();
        window.title = 'EH To PDF';
        window.center();
        window.show();
        window.focus();
        _windowListenerId = window.addListener((event) {
          if (event is WindowCloseRequestedEvent) {
            if (_allowWindowClose) return;
            event.request.cancel();
            handleDesktopCloseRequest();
          }
        });
      }
    } catch (e, st) {
      Diagnostics.handled('platform', '桌面窗口初始化失败', e, st, level: 'warning');
    }

    try {
      final iconPath = Platform.isWindows
          ? 'windows/runner/resources/app_icon.ico'
          : 'assets/icons/small.svg';
      final image = ImageAsset.fromAsset(iconPath);
      if (image == null) {
        throw StateError('无法加载托盘图标: $iconPath');
      }
      final trayIcon = TrayIcon.create();
      if (trayIcon == null) {
        image.dispose();
        throw StateError('无法创建系统托盘图标');
      }
      final menu = Menu.create();
      final showItem = MenuItem.createWithLabelAndType(
        '显示主窗口',
        MenuItemType.normal,
      );
      final exitItem = MenuItem.createWithLabelAndType(
        '退出',
        MenuItemType.normal,
      );
      if (menu == null || showItem == null || exitItem == null) {
        showItem?.dispose();
        exitItem?.dispose();
        menu?.dispose();
        trayIcon.dispose();
        image.dispose();
        throw StateError('无法创建系统托盘菜单');
      }
      showItem.addListener((event) {
        if (event is MenuItemClickedEvent) {
          _showDesktopWindow();
        }
      });
      exitItem.addListener((event) {
        if (event is MenuItemClickedEvent) {
          unawaited(requestExit());
        }
      });
      menu.addItem(showItem);
      menu.addSeparator();
      menu.addItem(exitItem);
      trayIcon.icon = image;
      trayIcon.setContextMenu(menu);
      trayIcon.setContextMenuTrigger(ContextMenuTrigger.rightClicked);
      trayIcon.setVisible(true);
      _disposeTray();
      // Keep strong references so Dart GC does not release the native handles.
      _trayIcon = trayIcon;
      _trayImage = image;
      _trayMenu = menu;
      _trayMenuItems = [showItem, exitItem];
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
        _showDesktopWindow();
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
    _disposeTray();
    _allowWindowClose = true;
    try {
      final window = _resolveDesktopWindow();
      if (window == null || !window.close()) {
        exit(0);
      }
    } catch (_) {
      exit(0);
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

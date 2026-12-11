import 'dart:async';
import 'dart:io';

import 'package:eh2pdf_app/ui/folder_picker_page.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

double _positiveOrZero(double value) => value > 0 ? value : 0.0;

MediaQueryData _buildMediaQuery({
  required Size size,
  EdgeInsets viewPadding = EdgeInsets.zero,
  EdgeInsets viewInsets = EdgeInsets.zero,
  bool disableAnimations = false,
}) {
  final padding = EdgeInsets.fromLTRB(
    _positiveOrZero(viewPadding.left - viewInsets.left),
    _positiveOrZero(viewPadding.top - viewInsets.top),
    _positiveOrZero(viewPadding.right - viewInsets.right),
    _positiveOrZero(viewPadding.bottom - viewInsets.bottom),
  );
  return MediaQueryData(
    size: size,
    devicePixelRatio: 1.0,
    padding: padding,
    viewPadding: viewPadding,
    viewInsets: viewInsets,
    disableAnimations: disableAnimations,
  );
}

void _setViewport(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Future<List<String>> _localDirectoryChildren(String directory) async {
  final dir = Directory(directory);
  if (!dir.existsSync()) {
    throw FileSystemException('Directory not found', directory);
  }
  return dir
      .listSync(followLinks: false)
      .whereType<Directory>()
      .map((entry) => entry.path)
      .toList();
}

void main() {
  testWidgets('shows the device volume name and preserves exact folder names', (
    tester,
  ) async {
    const device = MethodChannel('org.slion.eh2pdf/device');
    const root = '/storage/emulated/0';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      device,
      (_) async => [
        {'path': root, 'kind': 'shared', 'volumeName': '内部共享存储'},
      ],
    );
    addTearDown(() => messenger.setMockMethodCallHandler(device, null));
    await tester.pumpWidget(
      MaterialApp(
        home: FolderPickerPage(
          images: true,
          loadChildren: (dir) async => dir == root ? ['$root/图集 '] : [],
        ),
      ),
    );
    await tester.pumpAndSettle();
    final shortcuts = find.descendant(
      of: find.byType(ChoiceChip),
      matching: find.text('内部共享存储'),
    );
    expect(shortcuts, findsOneWidget);
    expect(find.text('图集 '), findsOneWidget);
  });

  testWidgets(
    'anchors confirm button at bottom in 360x800 portrait and landscape',
    (tester) async {
      const portraitSize = Size(360, 800);
      const landscapeSize = Size(800, 360);
      final media = ValueNotifier<MediaQueryData>(
        _buildMediaQuery(
          size: portraitSize,
          viewPadding: const EdgeInsets.only(top: 24, bottom: 48),
        ),
      );
      addTearDown(media.dispose);

      _setViewport(tester, portraitSize);
      await tester.pumpWidget(
        ValueListenableBuilder<MediaQueryData>(
          valueListenable: media,
          builder: (context, data, _) {
            return MaterialApp(
              builder: (context, child) =>
                  MediaQuery(data: data, child: child!),
              home: FolderPickerPage(
                checkAccess: _allowFolderAccess,
                images: true,
                loadRoots: () async => const ['/root', '/root/Download'],
                loadChildren: (dir) async {
                  if (dir == '/root') {
                    return const ['/root/Download', '/root/Pictures'];
                  }
                  return const [];
                },
              ),
            );
          },
        ),
      );
      await tester.pumpAndSettle();

      final confirmFinder = find.byKey(
        const Key('folder_picker_confirm_button'),
      );
      final portraitRect = tester.getRect(confirmFinder);
      expect(portraitRect.bottom, lessThanOrEqualTo(800 - 48));
      expect(portraitRect.bottom, greaterThanOrEqualTo(800 - 48 - 32));
      expect(tester.takeException(), isNull);

      _setViewport(tester, landscapeSize);
      media.value = _buildMediaQuery(
        size: landscapeSize,
        viewPadding: const EdgeInsets.only(left: 24, right: 48, bottom: 16),
      );
      await tester.pumpAndSettle();

      final landscapeRect = tester.getRect(confirmFinder);
      expect(landscapeRect.bottom, lessThanOrEqualTo(360 - 16));
      expect(landscapeRect.bottom, greaterThanOrEqualTo(360 - 16 - 32));
      expect(landscapeRect.left, greaterThanOrEqualTo(24));
      expect(landscapeRect.right, lessThanOrEqualTo(800 - 48));
      expect(tester.takeException(), isNull);

      const splitSize = Size(360, 400);
      _setViewport(tester, splitSize);
      media.value = _buildMediaQuery(
        size: splitSize,
        viewPadding: const EdgeInsets.only(top: 16, bottom: 24),
        viewInsets: const EdgeInsets.only(bottom: 300),
      );
      await tester.pumpAndSettle();
      expect(
        tester.getRect(confirmFinder).bottom,
        inInclusiveRange(352.0, 376.0),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'keeps confirm button at window bottom with stale or cleared keyboard inset',
    (tester) async {
      const portraitSize = Size(360, 800);
      final media = ValueNotifier<MediaQueryData>(
        _buildMediaQuery(
          size: portraitSize,
          viewPadding: const EdgeInsets.only(top: 24, bottom: 48),
          viewInsets: const EdgeInsets.only(bottom: 300),
        ),
      );
      addTearDown(media.dispose);

      _setViewport(tester, portraitSize);
      await tester.pumpWidget(
        ValueListenableBuilder<MediaQueryData>(
          valueListenable: media,
          builder: (context, data, _) {
            return MaterialApp(
              builder: (context, child) =>
                  MediaQuery(data: data, child: child!),
              home: FolderPickerPage(
                checkAccess: _allowFolderAccess,
                images: false,
                loadRoots: () async => const ['/root'],
                loadChildren: (_) async => const ['/root/Output'],
              ),
            );
          },
        ),
      );
      await tester.pumpAndSettle();

      final confirmFinder = find.byKey(
        const Key('folder_picker_confirm_button'),
      );
      final withKeyboardRect = tester.getRect(confirmFinder);
      expect(withKeyboardRect.bottom, lessThanOrEqualTo(800 - 48));
      expect(withKeyboardRect.bottom, greaterThanOrEqualTo(800 - 48 - 32));

      media.value = _buildMediaQuery(
        size: portraitSize,
        viewPadding: const EdgeInsets.only(top: 24, bottom: 48),
        viewInsets: EdgeInsets.zero,
      );
      await tester.pumpAndSettle();

      final withoutKeyboardRect = tester.getRect(confirmFinder);
      expect(withoutKeyboardRect.bottom, lessThanOrEqualTo(800 - 48));
      expect(withoutKeyboardRect.bottom, greaterThanOrEqualTo(800 - 48 - 32));
      expect(withoutKeyboardRect.top, closeTo(withKeyboardRect.top, 0.01));
      expect(
        withoutKeyboardRect.bottom,
        closeTo(withKeyboardRect.bottom, 0.01),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'navigates real temp directories and returns selected path or null on cancel',
    (tester) async {
      final tempRoot = Directory.systemTemp.createTempSync(
        'folder_picker_test_',
      );
      addTearDown(() {
        if (tempRoot.existsSync()) {
          tempRoot.deleteSync(recursive: true);
        }
      });
      final alphaDir = Directory(p.join(tempRoot.path, 'Alpha'))..createSync();
      final original = File(p.join(alphaDir.path, '01.jpg'))
        ..writeAsBytesSync([1, 2, 3]);
      Directory(p.join(tempRoot.path, 'Beta')).createSync();
      Directory(p.join(alphaDir.path, 'Chapter1')).createSync();

      String? pickedResult = '__unset__';
      _setViewport(tester, const Size(360, 800));
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              return Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      pickedResult = await Navigator.of(context).push<String>(
                        MaterialPageRoute<String>(
                          builder: (_) => FolderPickerPage(
                            images: true,
                            initialDirectory: alphaDir.path,
                            loadRoots: () async => [tempRoot.path],
                            loadChildren: _localDirectoryChildren,
                          ),
                        ),
                      );
                    },
                    child: const Text('open'),
                  ),
                ),
              );
            },
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('Chapter1'), findsOneWidget);
      await tester.tap(find.text('Chapter1'));
      await tester.pumpAndSettle();

      expect(find.text('此文件夹下没有子文件夹'), findsOneWidget);
      final confirmFinder = find.byKey(
        const Key('folder_picker_confirm_button'),
      );
      expect(tester.widget<FilledButton>(confirmFinder).onPressed, isNotNull);

      await tester.tap(find.byKey(const Key('folder_picker_up_button')));
      await tester.pumpAndSettle();
      expect(find.text('Chapter1'), findsOneWidget);

      await tester.tap(confirmFinder);
      for (var i = 0; i < 100 && pickedResult == '__unset__'; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 32));
      }
      await tester.pumpAndSettle();
      expect(pickedResult, equals(p.normalize(alphaDir.path)));
      expect(original.readAsBytesSync(), [1, 2, 3]);

      pickedResult = '__unset__';
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('folder_picker_close_button')));
      await tester.pumpAndSettle();
      expect(pickedResult, isNull);
    },
  );

  testWidgets(
    'falls back to first root on invalid initialDirectory and handles unreadable folder',
    (tester) async {
      var prepareCount = 0;
      var systemCallCount = 0;
      String? pickedResult = '__unset__';

      _setViewport(tester, const Size(360, 800));
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              return Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      pickedResult = await Navigator.of(context).push<String>(
                        MaterialPageRoute<String>(
                          builder: (_) => FolderPickerPage(
                            checkAccess: _allowFolderAccess,
                            images: true,
                            initialDirectory: '/nonexistent/folder',
                            loadRoots: () async => const [
                              '/primary',
                              '/secondary',
                            ],
                            loadChildren: (dir) async {
                              if (dir == '/primary') {
                                return const ['/primary/Restricted'];
                              }
                              if (dir == '/primary/Restricted') {
                                throw const FileSystemException(
                                  'Permission denied',
                                  '/primary/Restricted',
                                );
                              }
                              throw FileSystemException('Not found', dir);
                            },
                            preparePicker: (_) async {
                              prepareCount++;
                            },
                            pickSystem:
                                ({
                                  required bool images,
                                  String? initialDirectory,
                                }) async {
                                  systemCallCount++;
                                  if (systemCallCount == 1) return null;
                                  return '/saf/staged/folder';
                                },
                          ),
                        ),
                      );
                    },
                    child: const Text('open'),
                  ),
                ),
              );
            },
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('Restricted'), findsOneWidget);
      await tester.tap(find.text('Restricted'));
      await tester.pumpAndSettle();

      final confirmFinder = find.byKey(
        const Key('folder_picker_confirm_button'),
      );
      expect(tester.widget<FilledButton>(confirmFinder).onPressed, isNull);

      final systemFallback = find.byKey(
        const Key('folder_picker_error_system_button'),
      );
      expect(systemFallback, findsOneWidget);
      expect(
        find.byKey(const Key('folder_picker_system_button')),
        findsNothing,
      );

      await tester.tap(systemFallback);
      await tester.pumpAndSettle();
      expect(prepareCount, 1);
      expect(find.byType(FolderPickerPage), findsOneWidget);

      await tester.tap(systemFallback);
      await tester.pumpAndSettle();
      expect(prepareCount, 2);
      expect(pickedResult, '/saf/staged/folder');
    },
  );

  testWidgets(
    'chooseFolder routes desktop directly to system picker and respects reduced motion',
    (tester) async {
      var desktopPrepareCount = 0;
      bool? desktopImages;
      String? desktopInitial;
      String? desktopResult;

      _setViewport(tester, const Size(360, 800));
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: _buildMediaQuery(
              size: const Size(360, 800),
              disableAnimations: true,
            ),
            child: child!,
          ),
          home: Builder(
            builder: (context) {
              return Scaffold(
                body: Column(
                  children: [
                    ElevatedButton(
                      onPressed: () async {
                        desktopResult = await chooseFolder(
                          context,
                          checkAccess: _allowFolderAccess,
                          images: false,
                          initialDirectory: '/desktop/default',
                          isAndroidOverride: false,
                          preparePicker: (_) async {
                            desktopPrepareCount++;
                          },
                          pickSystem:
                              ({
                                required bool images,
                                String? initialDirectory,
                              }) async {
                                desktopImages = images;
                                desktopInitial = initialDirectory;
                                return '/desktop/selected';
                              },
                        );
                      },
                      child: const Text('desktop'),
                    ),
                    ElevatedButton(
                      onPressed: () async {
                        await chooseFolder(
                          context,
                          checkAccess: _allowFolderAccess,
                          images: true,
                          isAndroidOverride: true,
                          preparePicker: (_) async {},
                          loadRoots: () async => const ['/android/root'],
                          loadChildren: (_) async => const [],
                        );
                      },
                      child: const Text('android'),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      );

      await tester.tap(find.text('desktop'));
      await tester.pumpAndSettle();
      expect(desktopPrepareCount, 1);
      expect(desktopImages, isFalse);
      expect(desktopInitial, '/desktop/default');
      expect(desktopResult, '/desktop/selected');
      expect(find.byType(FolderPickerPage), findsNothing);

      await tester.tap(find.text('android'));
      await tester.pumpAndSettle();
      expect(find.byType(FolderPickerPage), findsOneWidget);
      final switcher = tester.widget<AnimatedSwitcher>(
        find.byWidgetPredicate(
          (w) =>
              w is AnimatedSwitcher &&
              w.child?.key == const ValueKey('empty:/android/root'),
        ),
      );
      expect(switcher.duration, Duration.zero);
    },
  );

  group('FolderPickerPage access validation', () {
    Future<String? Function()> openPicker(
      WidgetTester tester, {
      required bool images,
      required Future<List<String>> Function() loadRoots,
      required Future<List<String>> Function(String) loadChildren,
      required Future<bool> Function(String, {required bool images})
      checkAccess,
      Future<String?> Function({
        required bool images,
        String? initialDirectory,
      })?
      pickSystem,
    }) async {
      String? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  result = await Navigator.of(context).push<String>(
                    MaterialPageRoute<String>(
                      builder: (_) => FolderPickerPage(
                        images: images,
                        loadRoots: loadRoots,
                        loadChildren: loadChildren,
                        preparePicker: (_) async {},
                        pickSystem: pickSystem,
                        checkAccess: checkAccess,
                      ),
                    ),
                  );
                },
                child: const Text('open_picker_host'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open_picker_host'));
      await tester.pumpAndSettle();
      return () => result;
    }

    Finder confirmButton() => find.byWidgetPredicate(
      (w) => <Key>[const Key('folder_picker_confirm_button')].contains(w.key),
    );
    Finder systemButton() => find.byWidgetPredicate(
      (w) => <Key>[
        const Key('folder_picker_error_system_button'),
        const Key('folder_picker_system_button'),
      ].contains(w.key),
    );

    testWidgets('拒绝写入后留在当前页并可改选其他目录', (tester) async {
      final checked = <String>[];
      final getResult = await openPicker(
        tester,
        images: false,
        loadRoots: () async => ['/root'],
        loadChildren: (dir) async =>
            dir == '/root' ? ['/root/writable'] : const [],
        checkAccess: (dir, {required images}) async {
          expect(images, isFalse);
          checked.add(dir);
          if (dir == '/root') {
            throw const FileSystemException('Permission denied');
          }
          return true;
        },
      );

      expect(checked, isEmpty);

      await tester.tap(confirmButton().first);
      await tester.pumpAndSettle();
      expect(find.byType(FolderPickerPage), findsOneWidget);
      expect(find.textContaining('系统不允许写入此目录'), findsOneWidget);
      expect(getResult(), isNull);

      await tester.tap(find.text('writable'));
      await tester.pumpAndSettle();
      expect(checked, ['/root']);
      expect(find.textContaining('系统不允许写入此目录'), findsNothing);

      await tester.tap(confirmButton().first);
      await tester.pumpAndSettle();
      expect(find.byType(FolderPickerPage), findsNothing);
      expect(getResult(), '/root/writable');
      expect(checked, ['/root', '/root/writable']);
    });

    testWidgets('无可读图片时提示并可切换系统浏览导入且不二次校验', (tester) async {
      var checkCalls = 0;
      final getResult = await openPicker(
        tester,
        images: true,
        loadRoots: () async => ['/empty'],
        loadChildren: (_) async => const [],
        pickSystem: ({required images, initialDirectory}) async {
          expect(images, isTrue);
          return '/staged/imported';
        },
        checkAccess: (dir, {required images}) async {
          expect(images, isTrue);
          checkCalls++;
          return false;
        },
      );

      await tester.tap(confirmButton().first);
      await tester.pumpAndSettle();
      expect(find.byType(FolderPickerPage), findsOneWidget);
      expect(find.textContaining('没有可读取的图片'), findsOneWidget);
      expect(getResult(), isNull);
      expect(checkCalls, 1);

      await tester.tap(systemButton().first);
      await tester.pumpAndSettle();
      expect(find.byType(FolderPickerPage), findsNothing);
      expect(getResult(), '/staged/imported');
      expect(checkCalls, 1);
    });

    testWidgets('系统回退选择的输出目录也会校验可写性', (tester) async {
      var pickCount = 0;
      final getResult = await openPicker(
        tester,
        images: false,
        loadRoots: () async => ['/root'],
        loadChildren: (_) async => const [],
        pickSystem: ({required images, initialDirectory}) async {
          expect(images, isFalse);
          return (++pickCount == 1) ? '/readonly_sys' : '/writable_sys';
        },
        checkAccess: (dir, {required images}) async {
          expect(images, isFalse);
          if (dir == '/readonly_sys') {
            throw const FileSystemException('Read-only');
          }
          return true;
        },
      );

      await tester.tap(systemButton().first);
      await tester.pumpAndSettle();
      expect(find.byType(FolderPickerPage), findsOneWidget);
      expect(find.textContaining('系统不允许写入所选目录'), findsOneWidget);
      expect(getResult(), isNull);

      await tester.tap(systemButton().first);
      await tester.pumpAndSettle();
      expect(find.byType(FolderPickerPage), findsNothing);
      expect(getResult(), '/writable_sys');
    });

    testWidgets('防止并发点击以及异步返回时目录已变或路由非当前', (tester) async {
      final completers = <String, Completer<bool>>{};
      final calls = <String>[];
      final getResult = await openPicker(
        tester,
        images: false,
        loadRoots: () async => ['/root'],
        loadChildren: (dir) async => dir == '/root' ? ['/root/next'] : const [],
        checkAccess: (dir, {required images}) {
          calls.add(dir);
          return completers.putIfAbsent(dir, () => Completer<bool>()).future;
        },
      );

      await tester.tap(confirmButton().first);
      await tester.tap(confirmButton().first);
      await tester.pump();
      await tester.tap(confirmButton().first);
      await tester.pump();
      expect(calls, ['/root']);

      await tester.tap(find.text('next'));
      await tester.pumpAndSettle();
      completers['/root']!.complete(true);
      await tester.pumpAndSettle();
      expect(find.byType(FolderPickerPage), findsOneWidget);
      expect(getResult(), isNull);

      await tester.tap(confirmButton().first);
      await tester.pump();
      expect(calls, ['/root', '/root/next']);
      final nav = Navigator.of(tester.element(find.byType(FolderPickerPage)));
      unawaited(
        nav.push<void>(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('overlay_route')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('overlay_route'), findsOneWidget);

      completers['/root/next']!.complete(true);
      await tester.pumpAndSettle();
      expect(find.text('overlay_route'), findsOneWidget);
      expect(getResult(), isNull);

      nav.pop();
      await tester.pumpAndSettle();
      completers['/root/next'] = Completer<bool>()..complete(true);
      await tester.tap(confirmButton().first);
      await tester.pumpAndSettle();
      expect(find.byType(FolderPickerPage), findsNothing);
      expect(getResult(), '/root/next');
    });
  });
}

Future<bool> _allowFolderAccess(
  String directory, {
  required bool images,
}) async => true;

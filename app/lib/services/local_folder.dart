import 'dart:async';
import 'dart:io';
import 'dart:ui' show FlutterView;

import 'package:eh2pdf_core/eh2pdf_core.dart' show Diagnostics, localImageFiles;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

const _device = MethodChannel('org.slion.eh2pdf/device');
const _localImages = MethodChannel('org.slion.eh2pdf/local_images');

String? configuredFolderPath(String? value) {
  if (value == null) return null;
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed != value && Directory(value).existsSync()) return value;
  return trimmed;
}

class DeviceFolder {
  const DeviceFolder(this.path, this.kind, this.volumeName);
  final String path, kind;
  final String? volumeName;
}

Future<List<DeviceFolder>> androidFolderLocations() async {
  final rows = await _device.invokeListMethod<Object?>('storageRoots');
  return [
    for (final row in rows ?? const [])
      if (row case {
        'path': String path,
        'kind': String kind,
        'volumeName': String? name,
      })
        DeviceFolder(path, kind, name),
  ];
}

Future<List<String>> directoryChildren(String directory) async {
  try {
    return await Directory(directory)
        .list(followLinks: false)
        .where((entry) => entry is Directory)
        .map((entry) => entry.path)
        .toList();
  } on FileSystemException catch (e, st) {
    Diagnostics.handled('folder_picker', '读取子目录失败', e, st);
    rethrow;
  }
}

/// Test the same filesystem access the queue will use. A listed Android
/// directory can still be read-only, or hide media owned by another app.
Future<bool> checkFolderAccess(String directory, {required bool images}) async {
  if (images) {
    await for (final file in localImageFiles(directory)) {
      final handle = await file.open();
      await handle.close();
      return true;
    }
    return false;
  }
  final probe = File(p.join(directory, 'EH-To-PDF-${const Uuid().v4()}.pdf'));
  await probe.create(exclusive: true);
  await probe.delete();
  return true;
}

class _KeyboardInsets extends WidgetsBindingObserver {
  _KeyboardInsets(this.view);
  final FlutterView view;
  final hidden = Completer<void>();

  @override
  void didChangeMetrics() {
    if (!hidden.isCompleted && view.viewInsets.bottom == 0) hidden.complete();
  }
}

Future<void> prepareFolderPicker(BuildContext context) async {
  if (!Platform.isAndroid) return;
  final observer = _KeyboardInsets(View.of(context));
  WidgetsBinding.instance.addObserver(observer);
  try {
    FocusManager.instance.primaryFocus?.unfocus();
    await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
    observer.didChangeMetrics();
    // Some floating or hardware keyboards never produce a metrics callback.
    await observer.hidden.future.timeout(
      const Duration(milliseconds: 600),
      onTimeout: () {},
    );
  } finally {
    WidgetsBinding.instance.removeObserver(observer);
  }
}

String? directoryPathFromPickedUri(
  Uri uri, {
  bool? windows,
  String externalStorageRoot = '/storage/emulated/0',
}) {
  if (uri.isScheme('file')) {
    final isWin = windows ?? Platform.isWindows;
    final raw = uri.toFilePath(windows: isWin);
    final ctx = p.Context(style: isWin ? p.Style.windows : p.Style.posix);
    return ctx.normalize(raw);
  }
  if (!uri.isScheme('content')) return null;

  final segments = uri.pathSegments;
  if (uri.host == 'com.android.externalstorage.documents') {
    final treeIndex = segments.indexOf('tree');
    if (treeIndex < 0 || treeIndex + 1 >= segments.length) return null;
    final treeDocId = segments[treeIndex + 1];
    final colon = treeDocId.indexOf(':');
    if (colon <= 0) return null;
    final volumeId = treeDocId.substring(0, colon);
    final rel = treeDocId.substring(colon + 1);
    if (volumeId.contains('/') || volumeId.contains('..')) return null;
    final relParts = rel.split('/').where((part) => part.isNotEmpty).toList();
    if (relParts.any((part) => part == '..' || part.contains('\u0000'))) {
      return null;
    }
    final root = volumeId.toLowerCase() == 'primary'
        ? externalStorageRoot.replaceFirst(RegExp(r'/+$'), '')
        : '/storage/$volumeId';
    return relParts.isEmpty ? root : '$root/${relParts.join('/')}';
  }
  if (uri.host == 'com.android.providers.downloads.documents') {
    final idIndex = segments.indexWhere((s) => s == 'tree' || s == 'document');
    if (idIndex < 0 || idIndex + 1 >= segments.length) return null;
    final docId = segments[idIndex + 1];
    if (docId == 'downloads') {
      return '${externalStorageRoot.replaceFirst(RegExp(r'/+$'), '')}/Download';
    }
    if (docId.startsWith('raw:')) {
      final rawPath = docId.substring(4);
      final parts = rawPath.split('/');
      if (rawPath.startsWith('/') && !parts.contains('..')) {
        return p.posix.normalize(rawPath);
      }
    }
  }
  return null;
}

Future<String?> pickSystemFolder({
  required bool images,
  String? initialDirectory,
}) async {
  if (images && Platform.isAndroid) {
    return _localImages.invokeMethod<String>('pick', {
      'initialDirectory': initialDirectory,
    });
  }
  final picked = await FilePicker.pickDirectory(
    initialDirectory: initialDirectory,
  );
  if (picked == null) return null;
  return directoryPathFromPickedUri(picked);
}

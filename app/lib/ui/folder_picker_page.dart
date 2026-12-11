/// Android 应用内全屏目录选择页与统一目录选择入口。
library;

import 'dart:async';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart' show Diagnostics;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../services/local_folder.dart';

typedef FolderRootsLoader = Future<List<String>> Function();
typedef FolderChildrenLoader = Future<List<String>> Function(String directory);
typedef FolderPickerPreparer = Future<void> Function(BuildContext context);
typedef SystemFolderPicker = Future<String?> Function({
  required bool images,
  String? initialDirectory,
});
typedef FolderAccessChecker = Future<bool> Function(
  String directory, {
  required bool images,
});

/// 统一目录选择入口：
/// - 先调用 [prepareFolderPicker] 收起键盘并等待窗口恢复；
/// - Android 默认进入应用内全屏 [FolderPickerPage]；
/// - 桌面平台直接调用 [pickSystemFolder]。
Future<String?> chooseFolder(
  BuildContext context, {
  required bool images,
  String? initialDirectory,
  bool? isAndroidOverride,
  FolderPickerPreparer? preparePicker,
  FolderRootsLoader? loadRoots,
  FolderChildrenLoader? loadChildren,
  SystemFolderPicker? pickSystem,
  FolderAccessChecker? checkAccess,
}) async {
  final prepare = preparePicker ?? prepareFolderPicker;
  await prepare(context);
  if (!context.mounted) return null;

  final useAndroidPage = isAndroidOverride ?? Platform.isAndroid;
  if (!useAndroidPage) {
    final pick = pickSystem ?? pickSystemFolder;
    return pick(images: images, initialDirectory: initialDirectory);
  }

  return Navigator.of(context).push<String>(
    MaterialPageRoute<String>(
      builder: (_) => FolderPickerPage(
        images: images,
        initialDirectory: initialDirectory,
        loadRoots: loadRoots,
        loadChildren: loadChildren,
        preparePicker: prepare,
        pickSystem: pickSystem,
        checkAccess: checkAccess,
      ),
    ),
  );
}

/// 应用内全屏目录选择页，保留跳转系统文档提供方目录选择器的入口。
class FolderPickerPage extends StatefulWidget {
  const FolderPickerPage({
    super.key,
    required this.images,
    this.initialDirectory,
    this.loadRoots,
    this.loadChildren,
    this.preparePicker,
    this.pickSystem,
    this.checkAccess,
  });

  final bool images;
  final String? initialDirectory;
  final FolderRootsLoader? loadRoots;
  final FolderChildrenLoader? loadChildren;
  final FolderPickerPreparer? preparePicker;
  final SystemFolderPicker? pickSystem;
  final FolderAccessChecker? checkAccess;

  @override
  State<FolderPickerPage> createState() => _FolderPickerPageState();
}

class _FolderPickerPageState extends State<FolderPickerPage> {
  List<String> _roots = const [];
  String? _currentDirectory;
  List<String> _children = const [];
  bool _loadingRoots = true;
  bool _loadingChildren = false;
  bool _currentReadable = false;
  bool _openingSystemPicker = false;
  bool _checkingAccess = false;
  bool _popped = false;
  String? _errorMessage;
  String? _accessError;
  int _loadGeneration = 0;
  int _accessGeneration = 0;

  final Map<String, String> _locationLabels = {};
  FolderRootsLoader get _loadRoots => widget.loadRoots ?? _loadDeviceRoots;

  Future<List<String>> _loadDeviceRoots() async {
    final locations = await androidFolderLocations();
    _locationLabels.clear();
    for (final folder in locations) {
      if (folder.path.trim().isEmpty) continue;
      final volume = folder.volumeName?.trim() ?? '';
      final label = switch (folder.kind) {
        'shared' => volume.isNotEmpty ? volume : '共享存储',
        'externalApp' => volume.isNotEmpty ? '$volume · 应用目录' : '应用外置目录',
        'internalApp' => '应用私有目录',
        _ => null,
      };
      if (label == null) continue;
      _locationLabels.putIfAbsent(p.normalize(folder.path), () => label);
    }
    return [for (final folder in locations) folder.path];
  }

  FolderChildrenLoader get _loadChildren =>
      widget.loadChildren ?? directoryChildren;
  FolderPickerPreparer get _preparePicker =>
      widget.preparePicker ?? prepareFolderPicker;
  SystemFolderPicker get _pickSystem => widget.pickSystem ?? pickSystemFolder;
  FolderAccessChecker get _checkAccess =>
      widget.checkAccess ?? checkFolderAccess;

  String? get _parentDirectory {
    final current = _currentDirectory;
    if (current == null || current.isEmpty) return null;
    final normalized = p.normalize(current);
    final parent = p.dirname(normalized);
    if (parent.isEmpty || p.equals(parent, normalized)) return null;
    return parent;
  }

  bool get _canGoUp =>
      !_loadingRoots &&
      !_openingSystemPicker &&
      !_popped &&
      _parentDirectory != null;

  bool get _canConfirm =>
      !_loadingRoots &&
      !_loadingChildren &&
      !_openingSystemPicker &&
      !_checkingAccess &&
      !_popped &&
      _currentDirectory != null &&
      _currentDirectory!.isNotEmpty &&
      _currentReadable &&
      _errorMessage == null;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(_initialize());
  }

  @override
  void dispose() {
    _loadGeneration++;
    _accessGeneration++;
    super.dispose();
  }

  Future<void> _initialize() async {
    final generation = ++_loadGeneration;
    var roots = const <String>[];
    Object? rootsError;
    try {
      roots = _normalizeUniquePaths(await _loadRoots());
    } catch (e) {
      rootsError = e;
    }
    if (!mounted || generation != _loadGeneration) return;

    final rawInitial = widget.initialDirectory;
    final initial = (rawInitial != null && rawInitial.trim().isNotEmpty)
        ? p.normalize(rawInitial)
        : null;

    if (initial != null) {
      try {
        final children = _normalizeAndSortPaths(await _loadChildren(initial));
        if (!mounted || generation != _loadGeneration) return;
        setState(() {
          _roots = roots;
          _currentDirectory = initial;
          _children = children;
          _loadingRoots = false;
          _loadingChildren = false;
          _currentReadable = true;
          _errorMessage = null;
        });
        return;
      } catch (e) {
        if (!mounted || generation != _loadGeneration) return;
        if (roots.isEmpty) {
          setState(() {
            _roots = const [];
            _currentDirectory = initial;
            _children = const [];
            _loadingRoots = false;
            _loadingChildren = false;
            _currentReadable = false;
            _errorMessage = e is FileSystemException
                ? _formatFsError(e)
                : '无法访问目录：$e';
          });
          return;
        }
      }
    }

    if (roots.isEmpty) {
      setState(() {
        _roots = const [];
        _currentDirectory = null;
        _children = const [];
        _loadingRoots = false;
        _loadingChildren = false;
        _currentReadable = false;
        _errorMessage = rootsError != null
            ? '无法获取可用存储位置：$rootsError'
            : '未发现可直接浏览的存储位置，请使用系统目录选择器。';
      });
      return;
    }

    final firstRoot = roots.first;
    setState(() {
      _roots = roots;
      _currentDirectory = firstRoot;
      _loadingRoots = false;
      _loadingChildren = true;
      _currentReadable = false;
      _errorMessage = null;
    });

    try {
      final children = _normalizeAndSortPaths(await _loadChildren(firstRoot));
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _children = children;
        _loadingChildren = false;
        _currentReadable = true;
        _errorMessage = null;
      });
    } on FileSystemException catch (e) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _children = const [];
        _loadingChildren = false;
        _currentReadable = false;
        _errorMessage = _formatFsError(e);
      });
    } catch (e) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _children = const [];
        _loadingChildren = false;
        _currentReadable = false;
        _errorMessage = '无法访问该目录：$e';
      });
    }
  }

  Future<void> _loadDirectory(String directory) async {
    if (_openingSystemPicker || _popped) return;
    final normalized = p.normalize(directory);
    final generation = ++_loadGeneration;
    _accessGeneration++;
    setState(() {
      _currentDirectory = normalized;
      _loadingChildren = true;
      _currentReadable = false;
      _checkingAccess = false;
      _errorMessage = null;
      _accessError = null;
    });

    try {
      final rawChildren = await _loadChildren(normalized);
      if (!mounted || generation != _loadGeneration) return;
      final children = _normalizeAndSortPaths(rawChildren);
      setState(() {
        _children = children;
        _loadingChildren = false;
        _currentReadable = true;
        _errorMessage = null;
      });
    } on FileSystemException catch (e) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _children = const [];
        _loadingChildren = false;
        _currentReadable = false;
        _errorMessage = _formatFsError(e);
      });
    } catch (e) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _children = const [];
        _loadingChildren = false;
        _currentReadable = false;
        _errorMessage = '无法访问该目录：$e';
      });
    }
  }

  void _goUp() {
    final parent = _parentDirectory;
    if (parent == null || !_canGoUp) return;
    unawaited(_loadDirectory(parent));
  }

  void _popWithResult(String path) {
    if (!mounted || _popped) return;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;
    _popped = true;
    Navigator.of(context).pop(path);
  }

  void _confirmCurrent() {
    if (!_canConfirm) return;
    unawaited(_verifyAndConfirmCurrent());
  }

  Future<void> _verifyAndConfirmCurrent() async {
    final directory = _currentDirectory;
    if (!_canConfirm || directory == null || directory.isEmpty) return;
    final loadGen = _loadGeneration;
    final accessGen = ++_accessGeneration;
    setState(() {
      _checkingAccess = true;
      _accessError = null;
    });

    try {
      final ok = await _checkAccess(directory, images: widget.images);
      if (!mounted ||
          _popped ||
          loadGen != _loadGeneration ||
          accessGen != _accessGeneration ||
          _currentDirectory != directory) {
        return;
      }
      if (ok) {
        _popWithResult(directory);
        return;
      }
      setState(() {
        _accessError = _formatAccessError(images: widget.images);
      });
    } catch (e, stackTrace) {
      Diagnostics.handled('folder_picker', '校验目录访问权限', e, stackTrace);
      if (!mounted ||
          _popped ||
          loadGen != _loadGeneration ||
          accessGen != _accessGeneration ||
          _currentDirectory != directory) {
        return;
      }
      setState(() {
        _accessError = _formatAccessError(images: widget.images, error: e);
      });
    } finally {
      if (mounted && !_popped && accessGen == _accessGeneration) {
        setState(() => _checkingAccess = false);
      }
    }
  }

  Future<void> _openSystemPicker() async {
    if (_openingSystemPicker || _checkingAccess || _popped) return;
    final loadGen = _loadGeneration;
    final accessGen = ++_accessGeneration;
    setState(() {
      _openingSystemPicker = true;
      _accessError = null;
    });
    try {
      await _preparePicker(context);
      if (!mounted ||
          _popped ||
          loadGen != _loadGeneration ||
          accessGen != _accessGeneration) {
        return;
      }
      final picked = await _pickSystem(
        images: widget.images,
        initialDirectory: _currentDirectory ?? widget.initialDirectory,
      );
      if (!mounted ||
          _popped ||
          loadGen != _loadGeneration ||
          accessGen != _accessGeneration) {
        return;
      }
      if (picked != null && picked.trim().isNotEmpty) {
        if (widget.images) {
          _popWithResult(picked);
          return;
        }
        try {
          final ok = await _checkAccess(picked, images: false);
          if (!mounted ||
              _popped ||
              loadGen != _loadGeneration ||
              accessGen != _accessGeneration) {
            return;
          }
          if (ok) {
            _popWithResult(picked);
            return;
          }
          setState(() {
            _accessError = _formatAccessError(
              images: false,
              fromSystemPicker: true,
            );
          });
        } catch (e) {
          if (!mounted ||
              _popped ||
              loadGen != _loadGeneration ||
              accessGen != _accessGeneration) {
            return;
          }
          setState(() {
            _accessError = _formatAccessError(
              images: false,
              fromSystemPicker: true,
              error: e,
            );
          });
        }
        return;
      }
    } catch (e, stackTrace) {
      Diagnostics.handled(
        'folder_picker',
        '调用系统目录选择器',
        e,
        stackTrace,
        level: 'warning',
      );
      if (!mounted || _popped || accessGen != _accessGeneration) return;
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text('系统目录选择器不可用：$e')));
    } finally {
      if (mounted && !_popped && accessGen == _accessGeneration) {
        setState(() => _openingSystemPicker = false);
      }
    }
  }

  String _formatAccessError({
    required bool images,
    bool fromSystemPicker = false,
    Object? error,
  }) {
    if (images) {
      if (error == null) {
        return '当前目录没有可读取的图片，请选择其他目录，或切换系统浏览导入。';
      }
      return '无法读取此目录中的图片，请选择其他目录，或切换系统浏览导入。';
    }
    final target = fromSystemPicker ? '所选目录' : '此目录';
    if (error is FileSystemException) {
      return '系统不允许写入$target，请选择其他目录，或切换系统浏览。';
    }
    return '$target无法写入文件，请选择其他目录，或切换系统浏览。';
  }

  Widget _buildAccessErrorBanner(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Material(
      color: colors.errorContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          children: [
            Icon(Icons.error_outline, size: 20, color: colors.onErrorContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _accessError!,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colors.onErrorContainer,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _formatFsError(FileSystemException e) {
    final osMsg = e.osError?.message.trim();
    if (osMsg != null && osMsg.isNotEmpty) {
      return '系统不允许访问此目录（$osMsg）';
    }
    if (e.message.trim().isNotEmpty) {
      return '系统不允许访问此目录（${e.message.trim()}）';
    }
    return '系统不允许访问此目录';
  }

  String _folderDisplayName(String dir) {
    final normalized = p.normalize(dir);
    final name = p.basename(normalized);
    if (name.isEmpty) return normalized;
    return name;
  }

  List<String> _normalizeUniquePaths(Iterable<String> raw) {
    final seen = <String>{};
    final result = <String>[];
    for (final entry in raw) {
      if (entry.trim().isEmpty) continue;
      final normalized = p.normalize(entry);
      if (seen.add(normalized)) {
        result.add(normalized);
      }
    }
    return result;
  }

  List<String> _normalizeAndSortPaths(Iterable<String> raw) {
    final list = _normalizeUniquePaths(raw);
    list.sort((a, b) {
      final aName = _folderDisplayName(a).toLowerCase();
      final bName = _folderDisplayName(b).toLowerCase();
      final cmp = aName.compareTo(bName);
      return cmp != 0 ? cmp : a.compareTo(b);
    });
    return list;
  }

  String? _activeRootFor(String? current) {
    if (current == null || current.isEmpty) return null;
    final normalized = p.normalize(current);
    String? best;
    for (final root in _roots) {
      if (p.equals(normalized, root) || p.isWithin(root, normalized)) {
        if (best == null || root.length > best.length) {
          best = root;
        }
      }
    }
    return best;
  }

  List<String> _buildRootLabels(List<String> roots) {
    final baseNames = [
      for (final root in roots)
        _locationLabels[p.normalize(root)] ?? _folderDisplayName(root),
    ];
    final counts = <String, int>{};
    for (final name in baseNames) {
      counts[name] = (counts[name] ?? 0) + 1;
    }
    final candidates = List<String>.generate(roots.length, (i) {
      final base = baseNames[i];
      if ((counts[base] ?? 0) <= 1) return base;
      final parent = p.dirname(roots[i]);
      if (p.equals(parent, roots[i])) return base;
      final parentName = _folderDisplayName(parent);
      if (parentName.isEmpty || parentName == p.separator) return base;
      return '$parentName/$base';
    });
    final candidateCounts = <String, int>{};
    for (final c in candidates) {
      candidateCounts[c] = (candidateCounts[c] ?? 0) + 1;
    }
    return List<String>.generate(roots.length, (i) {
      if ((candidateCounts[candidates[i]] ?? 0) <= 1) return candidates[i];
      return roots[i];
    });
  }

  bool get _isDirectoryLoading => _loadingRoots || _loadingChildren;

  bool get _showDirectoryError =>
      !_isDirectoryLoading && (_errorMessage != null || !_currentReadable);

  Widget _buildRootsBar(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final labels = _buildRootLabels(_roots);
    final activeRoot = _activeRootFor(_currentDirectory);
    return SingleChildScrollView(
      primary: false,
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Row(
        children: [
          for (var i = 0; i < _roots.length; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            _buildRootChip(
              colorScheme: colorScheme,
              path: _roots[i],
              label: labels[i],
              selected: activeRoot != null && p.equals(activeRoot, _roots[i]),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildRootChip({
    required ColorScheme colorScheme,
    required String path,
    required String label,
    required bool selected,
  }) {
    return Tooltip(
      message: path,
      child: ChoiceChip(
        selected: selected,
        showCheckmark: false,
        avatar: Icon(
          Icons.storage_outlined,
          size: 16,
          color: selected
              ? colorScheme.onSecondaryContainer
              : colorScheme.onSurfaceVariant,
        ),
        label: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 160),
          child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        onSelected: _openingSystemPicker
            ? null
            : (_) => unawaited(_loadDirectory(path)),
      ),
    );
  }

  Widget _buildLocationBar(
    BuildContext context, {
    required bool compactHeight,
    required bool showUpAction,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final current = _currentDirectory;
    final title = current == null ? '未选择位置' : _folderDisplayName(current);

    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        compactHeight ? 4 : 8,
        showUpAction ? 8 : 16,
        compactHeight ? 4 : 8,
      ),
      child: Row(
        children: [
          Icon(Icons.folder_outlined, size: 20, color: colorScheme.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Tooltip(
              message: current ?? '',
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall,
                  ),
                  if (current != null)
                    Text(
                      current,
                      key: const Key('folder_picker_current_path'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (showUpAction) ...[
            const SizedBox(width: 4),
            TextButton.icon(
              key: const Key('folder_picker_up_button'),
              onPressed: _canGoUp ? _goUp : null,
              icon: const Icon(Icons.arrow_upward, size: 18),
              label: const Text('上一级'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildDirectoryContent(
    BuildContext context, {
    required bool compactHeight,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    if (_isDirectoryLoading) {
      return const Center(
        key: ValueKey<String>('loading'),
        child: CircularProgressIndicator(),
      );
    }

    if (_showDirectoryError) {
      return Center(
        key: ValueKey<String>('error:${_currentDirectory ?? ''}'),
        child: SingleChildScrollView(
          primary: false,
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.lock_outline, size: 40, color: colorScheme.error),
              const SizedBox(height: 12),
              Text(
                _errorMessage ?? '无法访问该目录',
                textAlign: TextAlign.center,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton.tonalIcon(
                    key: const Key('folder_picker_error_system_button'),
                    onPressed: _openingSystemPicker ? null : _openSystemPicker,
                    icon: const Icon(Icons.folder_open_outlined, size: 18),
                    label: const Text('使用系统目录选择器'),
                  ),
                  if (_currentDirectory != null)
                    OutlinedButton.icon(
                      onPressed: _openingSystemPicker
                          ? null
                          : () => unawaited(_loadDirectory(_currentDirectory!)),
                      icon: const Icon(Icons.refresh, size: 18),
                      label: const Text('重试'),
                    ),
                  if (_canGoUp)
                    OutlinedButton.icon(
                      onPressed: _openingSystemPicker ? null : _goUp,
                      icon: const Icon(Icons.arrow_upward, size: 18),
                      label: const Text('返回上一级'),
                    ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    if (_children.isEmpty) {
      return Center(
        key: ValueKey<String>('empty:${_currentDirectory ?? ''}'),
        child: SingleChildScrollView(
          primary: false,
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.folder_open_outlined,
                size: 40,
                color: colorScheme.onSurfaceVariant,
              ),
              const SizedBox(height: 12),
              Text(
                '此文件夹下没有子文件夹',
                textAlign: TextAlign.center,
                style: theme.textTheme.titleSmall,
              ),
              const SizedBox(height: 6),
              Text(
                widget.images
                    ? '可直接点击底部“使用此文件夹”导入当前目录'
                    : '可直接点击底部“使用此文件夹”选定当前目录',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return ListView.separated(
      key: ValueKey<String>('list:${_currentDirectory ?? ''}'),
      primary: false,
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: _children.length,
      separatorBuilder: (context, index) =>
          const Divider(height: 1, indent: 56),
      itemBuilder: (context, index) {
        final childPath = _children[index];
        final name = _folderDisplayName(childPath);
        return ListTile(
          dense: compactHeight,
          leading: Icon(Icons.folder_rounded, color: colorScheme.primary),
          title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: Icon(
            Icons.chevron_right,
            color: colorScheme.onSurfaceVariant,
          ),
          enabled: !_openingSystemPicker,
          onTap: _openingSystemPicker
              ? null
              : () => unawaited(_loadDirectory(childPath)),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final size = MediaQuery.sizeOf(context);
    final viewPadding = MediaQuery.viewPaddingOf(context);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final availableHeight = size.height - viewPadding.top - viewPadding.bottom;
    final compactHeight = availableHeight < 520;
    final showDirectoryError = _showDirectoryError;

    return Scaffold(
      resizeToAvoidBottomInset: false,
      appBar: AppBar(
        toolbarHeight: compactHeight ? 48 : null,
        leading: IconButton(
          key: const Key('folder_picker_close_button'),
          tooltip: '取消',
          icon: const Icon(Icons.close),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Text(
          widget.images ? '选择图片文件夹' : '选择文件夹',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          if (!showDirectoryError) ...[
            TextButton.icon(
              key: const Key('folder_picker_system_button'),
              onPressed: _openingSystemPicker ? null : _openSystemPicker,
              icon: const Icon(Icons.folder_open_outlined, size: 18),
              label: const Text('系统目录'),
            ),
            const SizedBox(width: 4),
          ],
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_accessError != null) _buildAccessErrorBanner(context),
          Expanded(
            child: SafeArea(
              top: false,
              bottom: false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_roots.isNotEmpty) _buildRootsBar(context),
                  _buildLocationBar(
                    context,
                    compactHeight: compactHeight,
                    showUpAction: !showDirectoryError,
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: AnimatedSwitcher(
                      duration: reduceMotion
                          ? Duration.zero
                          : const Duration(milliseconds: 180),
                      switchInCurve: Curves.easeOut,
                      switchOutCurve: Curves.easeIn,
                      layoutBuilder: (currentChild, previousChildren) {
                        return Stack(
                          fit: StackFit.expand,
                          children: [...previousChildren, ?currentChild],
                        );
                      },
                      child: _buildDirectoryContent(
                        context,
                        compactHeight: compactHeight,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
      bottomNavigationBar: Material(
        elevation: 3,
        surfaceTintColor: colorScheme.surfaceTint,
        color: colorScheme.surfaceContainerLow,
        child: SafeArea(
          top: false,
          maintainBottomViewPadding: true,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              16,
              compactHeight ? 8 : 12,
              16,
              compactHeight ? 8 : 12,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!compactHeight && _currentDirectory != null) ...[
                  Text(
                    _currentDirectory!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                FilledButton.icon(
                  key: const Key('folder_picker_confirm_button'),
                  onPressed: _canConfirm ? _confirmCurrent : null,
                  icon: const Icon(Icons.check),
                  label: const Text(
                    '使用此文件夹',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

import 'dart:convert';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';

import '../platform/services.dart';
import 'field_body_hit_boundary.dart';

/// Displays a modal sheet to enter, generate, or pick a PDF password.
/// Returns the confirmed password, or `null` when cancelled or dismissed.
Future<String?> showPdfPasswordSheet(BuildContext context) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (BuildContext _) => const _PdfPasswordSheet(),
  );
}

class _PdfPasswordSheet extends StatefulWidget {
  const _PdfPasswordSheet();

  @override
  State<_PdfPasswordSheet> createState() => _PdfPasswordSheetState();
}

class _PdfPasswordSheetState extends State<_PdfPasswordSheet> {
  static const int _maxBytes = 127;
  static const String _copyFailedStatus = '复制失败，请重试';
  static const PdfPasswordStore _store = PdfPasswordStore();

  final TextEditingController _pwdCtrl = TextEditingController();
  final TextEditingController _lenCtrl = TextEditingController(text: '20');
  final TextEditingController _extraCtrl = TextEditingController();
  final TextEditingController _favCtrl = TextEditingController();

  bool _obscure = true;
  bool _submittedEmpty = false;
  bool _upper = true;
  bool _lower = true;
  bool _digits = true;
  bool _symbols = false;
  bool _rememberLast = _store.rememberLast;
  String? _last = _store.rememberLast ? _store.last : null;
  Map<String, String> _favorites = Map<String, String>.from(_store.favorites);
  String? _genError;
  String? _favError;
  String? _status;
  int _copyRequestId = 0;

  @override
  void dispose() {
    _pwdCtrl.dispose();
    _lenCtrl.dispose();
    _extraCtrl.dispose();
    _favCtrl.dispose();
    super.dispose();
  }

  int _utf8Bytes(String s) => utf8.encode(s).length;

  int get _boolGroups =>
      (_upper ? 1 : 0) +
      (_lower ? 1 : 0) +
      (_digits ? 1 : 0) +
      (_symbols ? 1 : 0);

  bool _isValid(String s, int bytes) =>
      s.isNotEmpty && bytes <= _maxBytes && isValidPdfPassword(s);

  String? _passwordError(String s, int bytes) {
    if (s.isEmpty) {
      return _submittedEmpty ? '请输入口令' : null;
    }
    if (bytes > _maxBytes) {
      return 'UTF-8 超出 $_maxBytes 字节上限（$bytes / $_maxBytes 字节）';
    }
    return isValidPdfPassword(s) ? null : '口令格式无效';
  }

  String? _genValidationError() {
    final int groups = _boolGroups;
    if (groups == 0 && _extraCtrl.text.isEmpty) {
      return '请至少选择一组字符或填写自定义追加字符';
    }
    final int? length = int.tryParse(_lenCtrl.text.trim());
    if (length == null || length < 1 || length > _maxBytes) {
      return '长度须为 1–$_maxBytes 的整数';
    }
    final int minLen = groups > 0 ? groups : 1;
    return length < minLen ? '长度至少为 $minLen（已选 $minLen 组字符）' : null;
  }

  void _applyPassword(String password, String message) {
    setState(() {
      _copyRequestId++;
      _pwdCtrl.value = TextEditingValue(
        text: password,
        selection: TextSelection.collapsed(offset: password.length),
      );
      _submittedEmpty = false;
      _favError = null;
      _status = message;
    });
  }

  void _generate() {
    final String? err = _genValidationError();
    if (err != null) {
      setState(() => _genError = err);
      return;
    }
    try {
      final String pwd = generatePdfPassword(
        length: int.parse(_lenCtrl.text.trim()),
        upper: _upper,
        lower: _lower,
        digits: _digits,
        symbols: _symbols,
        extra: _extraCtrl.text,
      );
      final int bytes = _utf8Bytes(pwd);
      if (!_isValid(pwd, bytes)) {
        setState(() => _genError = '生成的口令超出 $_maxBytes 字节 UTF-8 上限或无效');
        return;
      }
      _genError = null;
      _applyPassword(pwd, '已生成口令（$bytes 字节），请确认使用');
    } on FormatException catch (e) {
      setState(
        () => _genError = e.message.isNotEmpty ? '生成失败：${e.message}' : '生成参数无效',
      );
    }
  }

  void _onRememberChanged(bool value) {
    _store.setRememberLast(value);
    setState(() {
      _copyRequestId++;
      _rememberLast = _store.rememberLast;
      _last = _rememberLast ? _store.last : null;
      _status = value ? null : '已关闭记住上次密码并清除记录';
    });
  }

  void _saveFavorite() {
    final String name = _favCtrl.text.trim();
    final String pwd = _pwdCtrl.text;
    if (name.isEmpty) {
      setState(() => _favError = '请输入收藏名称');
      return;
    }
    if (!_isValid(pwd, _utf8Bytes(pwd))) {
      setState(() => _favError = '请先输入有效口令再保存');
      return;
    }
    final bool existed = _favorites.containsKey(name);
    _store.saveFavorite(name, pwd);
    setState(() {
      _copyRequestId++;
      _favorites = Map<String, String>.from(_store.favorites);
      _favCtrl.clear();
      _favError = null;
      _status = existed ? '已更新收藏「$name」' : '已保存收藏「$name」';
    });
  }

  void _removeFavorite(String name) {
    _store.removeFavorite(name);
    setState(() {
      _copyRequestId++;
      _favorites = Map<String, String>.from(_store.favorites);
      _status = '已删除收藏「$name」';
    });
  }

  Future<void> _copyPassword() async {
    final String pwd = _pwdCtrl.text;
    if (pwd.isEmpty) {
      return;
    }
    final int requestId = ++_copyRequestId;
    bool copied = false;
    try {
      await PlatformServices.copyPassword(pwd);
      copied = true;
    } on Object {
      copied = false;
    }
    if (!mounted || requestId != _copyRequestId || _pwdCtrl.text != pwd) {
      return;
    }
    setState(() => _status = copied ? '已复制到剪贴板' : _copyFailedStatus);
  }

  void _confirm() {
    final String pwd = _pwdCtrl.text;
    if (pwd.isEmpty) {
      setState(() => _submittedEmpty = true);
      return;
    }
    if (_isValid(pwd, _utf8Bytes(pwd))) {
      Navigator.of(context).pop(pwd);
    }
  }

  Widget _card(
    ColorScheme scheme,
    EdgeInsetsGeometry? padding,
    List<Widget> children,
  ) {
    final Widget col = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: scheme.outlineVariant),
        borderRadius: BorderRadius.circular(12),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: padding == null ? col : Padding(padding: padding, child: col),
      ),
    );
  }

  Widget _chip(String label, bool selected, ValueChanged<bool> onChanged) =>
      FilterChip(
        label: Text(label),
        selected: selected,
        onSelected: (bool v) => setState(() {
          onChanged(v);
          _genError = null;
        }),
      );

  Widget _savedTile(
    String title,
    VoidCallback onUse, {
    VoidCallback? onDelete,
  }) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final String useLabel = onDelete == null ? '选用$title' : '选用收藏「$title」';
    final Widget useButton = Tooltip(
      message: useLabel,
      excludeFromSemantics: true,
      child: TextButton(
        onPressed: onUse,
        child: Text('选用', semanticsLabel: useLabel),
      ),
    );
    final Widget? deleteButton = onDelete == null
        ? null
        : IconButton(
            tooltip: '删除收藏',
            onPressed: onDelete,
            icon: const Icon(Icons.delete_outline),
          );
    final bool stackActions = MediaQuery.textScalerOf(context).scale(14) >= 24;

    return LayoutBuilder(
      builder: (BuildContext _, BoxConstraints constraints) {
        if (stackActions || constraints.maxWidth < 260) {
          return Padding(
            padding: onDelete == null
                ? const EdgeInsets.symmetric(horizontal: 16, vertical: 8)
                : const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(title, style: theme.textTheme.bodyLarge),
                const SizedBox(height: 2),
                Text(
                  '已隐藏明文',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 4),
                Wrap(
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 4,
                  runSpacing: 4,
                  children: <Widget>[useButton, ?deleteButton],
                ),
              ],
            ),
          );
        }
        return ListTile(
          contentPadding: onDelete == null
              ? const EdgeInsets.symmetric(horizontal: 16)
              : EdgeInsets.zero,
          title: Text(title),
          subtitle: const Text('已隐藏明文'),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[useButton, ?deleteButton],
          ),
        );
      },
    );
  }

  InputDecoration _denseInput(String label, {String? hint, String? error}) =>
      InputDecoration(
        labelText: label,
        hintText: hint,
        isDense: true,
        border: const OutlineInputBorder(),
        errorText: error,
        errorMaxLines: 2,
      );

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final String pwd = _pwdCtrl.text;
    final int bytes = _utf8Bytes(pwd);
    final String? pwdError = _passwordError(pwd, bytes);
    final String? genValidation = _genValidationError();
    final String? genError = genValidation ?? _genError;
    final bool hasLast = _rememberLast && _last != null && _last!.isNotEmpty;

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text('PDF 加密口令', style: theme.textTheme.titleLarge),
            const SizedBox(height: 12),
            FieldBodyHitBoundary(
              child: TextField(
                controller: _pwdCtrl,
                obscureText: _obscure,
                autocorrect: false,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
                textInputAction: TextInputAction.done,
                onChanged: (String _) => setState(() {
                  _copyRequestId++;
                  _submittedEmpty = false;
                  _favError = null;
                  _status = null;
                }),
                onSubmitted: (String _) => _confirm(),
                decoration: InputDecoration(
                  labelText: 'PDF 口令',
                  hintText: '输入或生成口令',
                  border: const OutlineInputBorder(),
                  errorText: pwdError,
                  errorMaxLines: 2,
                  helperText: pwdError == null
                      ? 'UTF-8：$bytes / $_maxBytes 字节'
                      : null,
                  suffixIcon: IconButton(
                    tooltip: _obscure ? '显示口令' : '隐藏口令',
                    onPressed: () => setState(() => _obscure = !_obscure),
                    icon: Icon(
                      _obscure
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: Tooltip(
                message: '复制密码',
                excludeFromSemantics: true,
                child: FilledButton.tonalIcon(
                  key: const ValueKey<String>('copyPdfPassword'),
                  onPressed: pwd.isNotEmpty ? _copyPassword : null,
                  icon: const Icon(Icons.content_copy_outlined),
                  label: const Text('复制密码'),
                ),
              ),
            ),
            if (_status != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _status!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: _status == _copyFailedStatus
                        ? scheme.error
                        : scheme.primary,
                  ),
                ),
              ),
            const SizedBox(height: 12),
            _card(scheme, const EdgeInsets.all(12), <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text('自动生成', style: theme.textTheme.titleSmall),
                  ),
                  FilledButton.tonal(
                    onPressed: genValidation == null ? _generate : null,
                    child: const Text('生成'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: <Widget>[
                  _chip('大写', _upper, (bool v) => _upper = v),
                  _chip('小写', _lower, (bool v) => _lower = v),
                  _chip('数字', _digits, (bool v) => _digits = v),
                  _chip('符号', _symbols, (bool v) => _symbols = v),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _lenCtrl,
                keyboardType: TextInputType.number,
                onChanged: (String _) => setState(() => _genError = null),
                decoration: _denseInput('长度 (1–$_maxBytes)'),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _extraCtrl,
                autocorrect: false,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
                onChanged: (String _) => setState(() => _genError = null),
                decoration: _denseInput('自定义追加字符（可选）'),
              ),
              if (genError != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    genError,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.error,
                    ),
                  ),
                ),
            ]),
            const SizedBox(height: 12),
            _card(scheme, null, <Widget>[
              SwitchListTile(
                dense: true,
                title: const Text('记住上次密码'),
                subtitle: Text(
                  _rememberLast ? '提交成功后自动记录本次口令' : '关闭时清除已保存的上次口令',
                ),
                value: _rememberLast,
                onChanged: _onRememberChanged,
              ),
              if (hasLast) ...<Widget>[
                const Divider(height: 1),
                _savedTile(
                  '上次使用的口令',
                  () => _applyPassword(_last!, '已填入上次口令，请确认使用'),
                ),
              ],
            ]),
            const SizedBox(height: 12),
            _card(scheme, const EdgeInsets.all(12), <Widget>[
              Text('密码收藏夹', style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: FieldBodyHitBoundary(
                      child: TextField(
                        controller: _favCtrl,
                        textInputAction: TextInputAction.done,
                        onChanged: (String _) => setState(() => _favError = null),
                        onSubmitted: (String _) => _saveFavorite(),
                        decoration: _denseInput(
                          '收藏名称',
                          hint: '输入自定义名称',
                          error: _favError,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: FilledButton.tonal(
                      onPressed: _saveFavorite,
                      child: const Text('保存'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (_favorites.isEmpty)
                Text(
                  '暂无收藏口令',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                )
              else
                for (final MapEntry<String, String> entry in _favorites.entries)
                  _savedTile(
                    entry.key,
                    () => _applyPassword(
                      entry.value,
                      '已选用收藏「${entry.key}」，请确认使用',
                    ),
                    onDelete: () => _removeFavorite(entry.key),
                  ),
            ]),
            const SizedBox(height: 16),
            OverflowBar(
              alignment: MainAxisAlignment.end,
              spacing: 8,
              overflowSpacing: 8,
              children: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: _isValid(pwd, bytes) ? _confirm : null,
                  child: const Text('确认使用'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

import 'dart:async';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

/// Gates application startup behind vault unlock.
///
/// Automatically attempts system secure storage unlock via `unlock(null)`.
/// Falls back to an accessible passphrase creation or entry flow when required,
/// executes [start] once after unlock succeeds, and then displays [child].
class VaultGate extends StatefulWidget {
  const VaultGate({
    super.key,
    required this.unlock,
    required this.start,
    required this.child,
  });

  final Future<void> Function(String? passphrase) unlock;
  final Future<void> Function() start;
  final Widget child;

  @override
  State<VaultGate> createState() => _VaultGateState();
}

enum _GateStage { loading, passphrase, systemError, startError, ready }

class _VaultGateState extends State<VaultGate> {
  static const int _minCreatePassphraseLength = 10;

  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  final List<ChangeNotifier> _pendingDisposals = <ChangeNotifier>[];

  TextEditingController? _passphraseController;
  TextEditingController? _confirmController;
  FocusNode? _passphraseFocusNode;
  FocusNode? _confirmFocusNode;

  _GateStage _stage = _GateStage.loading;
  bool _inPassphraseFlow = false;
  bool _creatingPassphrase = false;
  bool _busy = true;
  String _busyLabel = '正在解锁安全存储…';
  String? _errorMessage;
  bool _hasAttemptedSubmit = false;
  bool _obscurePassphrase = true;
  bool _obscureConfirm = true;
  bool _vaultUnlocked = false;
  bool _started = false;
  bool _startInFlight = false;

  @override
  void initState() {
    super.initState();
    unawaited(_attemptSystemUnlock(isInitial: true));
  }

  @override
  void dispose() {
    _passphraseController?.clear();
    _confirmController?.clear();
    _passphraseController?.dispose();
    _confirmController?.dispose();
    _passphraseFocusNode?.dispose();
    _confirmFocusNode?.dispose();
    _passphraseController = null;
    _confirmController = null;
    _passphraseFocusNode = null;
    _confirmFocusNode = null;
    _flushPendingDisposals();
    super.dispose();
  }

  void _ensureControllers() {
    _passphraseController ??= TextEditingController();
    _confirmController ??= TextEditingController();
    _passphraseFocusNode ??= FocusNode();
    _confirmFocusNode ??= FocusNode();
  }

  void _clearPassphraseInputs() {
    _passphraseController?.clear();
    _confirmController?.clear();
  }

  void _scheduleReleaseControllers() {
    final toDispose = <ChangeNotifier>[
      ?_passphraseController,
      ?_confirmController,
      ?_passphraseFocusNode,
      ?_confirmFocusNode,
    ];
    _passphraseController?.clear();
    _confirmController?.clear();
    _passphraseController = null;
    _confirmController = null;
    _passphraseFocusNode = null;
    _confirmFocusNode = null;
    if (toDispose.isEmpty) {
      return;
    }
    _pendingDisposals.addAll(toDispose);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _flushPendingDisposals();
    });
  }

  void _flushPendingDisposals() {
    if (_pendingDisposals.isEmpty) {
      return;
    }
    final items = List<ChangeNotifier>.of(_pendingDisposals);
    _pendingDisposals.clear();
    for (final item in items) {
      item.dispose();
    }
  }

  Future<void> _attemptSystemUnlock({
    bool isInitial = false,
    bool fromPassphraseFlow = false,
  }) async {
    if (_vaultUnlocked || (!isInitial && _busy)) {
      return;
    }
    if (!isInitial) {
      setState(() {
        _stage = _GateStage.loading;
        _busy = true;
        _busyLabel = '正在尝试系统安全存储…';
        _errorMessage = null;
      });
    }

    try {
      await widget.unlock(null);
      if (!mounted) {
        return;
      }
      await _completeUnlockAndStart();
    } on VaultPasswordRequired catch (e) {
      if (!mounted) {
        return;
      }
      _ensureControllers();
      _hasAttemptedSubmit = false;
      _clearPassphraseInputs();
      setState(() {
        _inPassphraseFlow = true;
        _creatingPassphrase = e.creating;
        _obscurePassphrase = true;
        _obscureConfirm = true;
        _stage = _GateStage.passphrase;
        _busy = false;
        _errorMessage = fromPassphraseFlow
            ? (e.creating ? '系统安全存储仍不可用，请创建主密码以继续。' : '系统安全存储仍不可用，请输入主密码以继续。')
            : null;
      });
    } on VaultException {
      if (!mounted) {
        return;
      }
      if (_inPassphraseFlow) {
        _ensureControllers();
        _hasAttemptedSubmit = false;
        setState(() {
          _stage = _GateStage.passphrase;
          _busy = false;
          _errorMessage = '系统安全存储当前不可用，请重试系统解锁，或继续使用主密码。';
        });
      } else {
        setState(() {
          _stage = _GateStage.systemError;
          _busy = false;
          _errorMessage = '系统安全存储当前不可用或访问未通过，请重试系统安全存储，或改用主密码解锁。';
        });
      }
    } on Object {
      if (!mounted) {
        return;
      }
      if (_inPassphraseFlow) {
        _ensureControllers();
        _hasAttemptedSubmit = false;
        setState(() {
          _stage = _GateStage.passphrase;
          _busy = false;
          _errorMessage = '无法通过系统安全存储解锁，请重试或继续使用主密码。';
        });
      } else {
        setState(() {
          _stage = _GateStage.systemError;
          _busy = false;
          _errorMessage = '自动解锁未能完成，请重试系统安全存储，或改用主密码解锁。';
        });
      }
    }
  }

  void _enterManualPassphraseFlow() {
    if (_busy || _vaultUnlocked) {
      return;
    }
    _ensureControllers();
    _hasAttemptedSubmit = false;
    _clearPassphraseInputs();
    setState(() {
      _inPassphraseFlow = true;
      _creatingPassphrase = false;
      _obscurePassphrase = true;
      _obscureConfirm = true;
      _stage = _GateStage.passphrase;
      _errorMessage = null;
    });
  }

  Future<void> _submitPassphrase() async {
    if (_busy || _vaultUnlocked) {
      return;
    }
    if (!_hasAttemptedSubmit) {
      setState(() {
        _hasAttemptedSubmit = true;
      });
    }
    final isValid = _formKey.currentState?.validate() ?? false;
    if (!isValid) {
      _focusFirstInvalidField();
      return;
    }

    final passphrase = _passphraseController?.text ?? '';
    if (passphrase.isEmpty) {
      _passphraseFocusNode?.requestFocus();
      return;
    }
    if (_creatingPassphrase) {
      final confirm = _confirmController?.text ?? '';
      if (passphrase.runes.length < _minCreatePassphraseLength) {
        _passphraseFocusNode?.requestFocus();
        return;
      }
      if (confirm != passphrase) {
        _confirmFocusNode?.requestFocus();
        return;
      }
    }

    setState(() {
      _busy = true;
      _busyLabel = _creatingPassphrase ? '正在创建主密码…' : '正在验证主密码…';
      _obscurePassphrase = true;
      _obscureConfirm = true;
      _errorMessage = null;
    });

    try {
      await widget.unlock(passphrase);
      if (!mounted) {
        return;
      }
      await _completeUnlockAndStart();
    } on VaultPasswordRequired catch (e) {
      if (!mounted) {
        return;
      }
      final modeChanged = _creatingPassphrase != e.creating;
      _hasAttemptedSubmit = false;
      if (modeChanged) {
        _clearPassphraseInputs();
      }
      setState(() {
        _inPassphraseFlow = true;
        _creatingPassphrase = e.creating;
        _obscurePassphrase = true;
        _obscureConfirm = true;
        _busy = false;
        _stage = _GateStage.passphrase;
        _errorMessage = modeChanged
            ? (e.creating
                  ? '尚未设置主密码，请创建至少 $_minCreatePassphraseLength 个字符的新主密码。'
                  : '检测到已有主密码，请直接输入原主密码。')
            : (e.creating
                  ? '请设置至少 $_minCreatePassphraseLength 个字符的新主密码并确认。'
                  : '请输入主密码以继续解锁。');
      });
    } on VaultException {
      if (!mounted) {
        return;
      }
      _hasAttemptedSubmit = false;
      if (!_creatingPassphrase) {
        _passphraseController?.clear();
      }
      setState(() {
        _obscurePassphrase = true;
        _obscureConfirm = true;
        _busy = false;
        _stage = _GateStage.passphrase;
        _errorMessage = _creatingPassphrase
            ? '创建主密码失败或安全存储暂不可用，请重试，或返回尝试系统安全存储。'
            : '主密码不正确或认证失败，请重新输入，或重试系统安全存储。';
      });
      if (!_creatingPassphrase) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              _stage == _GateStage.passphrase &&
              !_busy &&
              _passphraseFocusNode != null) {
            _passphraseFocusNode!.requestFocus();
          }
        });
      }
    } on Object {
      if (!mounted) {
        return;
      }
      _hasAttemptedSubmit = false;
      setState(() {
        _obscurePassphrase = true;
        _obscureConfirm = true;
        _busy = false;
        _stage = _GateStage.passphrase;
        _errorMessage = _creatingPassphrase
            ? '创建主密码时发生异常，请重试，或返回尝试系统安全存储。'
            : '验证主密码时发生异常，请重试，或重试系统安全存储。';
      });
    }
  }

  Future<void> _completeUnlockAndStart() async {
    _vaultUnlocked = true;
    if (_started || _startInFlight) {
      return;
    }
    _startInFlight = true;
    _scheduleReleaseControllers();
    if (mounted) {
      setState(() {
        _stage = _GateStage.loading;
        _busy = true;
        _busyLabel = '正在启动应用…';
        _errorMessage = null;
      });
    }

    try {
      await widget.start();
      _started = true;
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _stage = _GateStage.ready;
      });
    } on Object {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _stage = _GateStage.startError;
        _errorMessage = '凭据库已解锁，但应用启动未完成，请重试。';
      });
    } finally {
      _startInFlight = false;
    }
  }

  void _focusFirstInvalidField() {
    final passphrase = _passphraseController?.text ?? '';
    if (_validatePassphrase(passphrase) != null) {
      _passphraseFocusNode?.requestFocus();
      return;
    }
    if (_creatingPassphrase) {
      final confirm = _confirmController?.text ?? '';
      if (_validateConfirmPassphrase(confirm) != null) {
        _confirmFocusNode?.requestFocus();
      }
    }
  }

  String? _validatePassphrase(String? value) {
    final text = value ?? '';
    if (text.isEmpty) {
      return '请输入主密码。';
    }
    if (_creatingPassphrase && text.runes.length < _minCreatePassphraseLength) {
      return '主密码至少需要 $_minCreatePassphraseLength 个字符。';
    }
    return null;
  }

  String? _validateConfirmPassphrase(String? value) {
    if (!_creatingPassphrase) {
      return null;
    }
    final confirm = value ?? '';
    if (confirm.isEmpty) {
      return '请再次输入主密码进行确认。';
    }
    final passphrase = _passphraseController?.text ?? '';
    if (confirm != passphrase) {
      return '两次输入的主密码不一致，请重新确认。';
    }
    return null;
  }

  void _onInputChanged(String _) {
    if (_errorMessage != null) {
      setState(() {
        _errorMessage = null;
      });
    }
  }

  void _onCreateFirstFieldSubmitted(String _) {
    if (_busy) {
      return;
    }
    final confirmText = _confirmController?.text ?? '';
    if (confirmText.isNotEmpty) {
      unawaited(_submitPassphrase());
    } else {
      _confirmFocusNode?.requestFocus();
    }
  }

  ThemeData _buildGateTheme(Brightness brightness) {
    final colorScheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF2B5B7C),
      brightness: brightness,
    );
    const radius = BorderRadius.all(Radius.circular(14));
    return ThemeData(
      useMaterial3: true,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: colorScheme.surface,
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: colorScheme.surfaceContainerLowest,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 16,
        ),
        border: OutlineInputBorder(
          borderRadius: radius,
          borderSide: BorderSide(color: colorScheme.outlineVariant),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: radius,
          borderSide: BorderSide(color: colorScheme.outlineVariant),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: radius,
          borderSide: BorderSide(color: colorScheme.primary, width: 1.8),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: radius,
          borderSide: BorderSide(color: colorScheme.error),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: radius,
          borderSide: BorderSide(color: colorScheme.error, width: 1.8),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_stage == _GateStage.ready) {
      return widget.child;
    }

    final hasMaterialShell =
        Localizations.of<MaterialLocalizations>(
              context,
              MaterialLocalizations,
            ) !=
            null &&
        Overlay.maybeOf(context) != null;

    if (hasMaterialShell) {
      return _buildGateScaffold(context);
    }

    return MaterialApp(
      key: const ValueKey<String>('vault_gate_material_app'),
      debugShowCheckedModeBanner: false,
      title: 'eh2pdf',
      locale: const Locale('zh', 'CN'),
      supportedLocales: const <Locale>[Locale('zh', 'CN')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: _buildGateTheme(Brightness.light),
      darkTheme: _buildGateTheme(Brightness.dark),
      themeMode: ThemeMode.system,
      home: Builder(builder: _buildGateScaffold),
    );
  }

  Widget _buildGateScaffold(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: colorScheme.surface,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final isCompact =
                constraints.maxWidth < 360 || constraints.maxHeight < 520;
            return SingleChildScrollView(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: constraints.maxHeight),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 440),
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: isCompact ? 16 : 24,
                        vertical: isCompact ? 20 : 32,
                      ),
                      child: switch (_stage) {
                        _GateStage.loading => _buildLoadingView(context),
                        _GateStage.passphrase => _buildPassphraseView(
                          context,
                          isCompact: isCompact,
                        ),
                        _GateStage.systemError => _buildSystemErrorView(
                          context,
                          isCompact: isCompact,
                        ),
                        _GateStage.startError => _buildStartErrorView(
                          context,
                          isCompact: isCompact,
                        ),
                        _GateStage.ready => const SizedBox.shrink(),
                      },
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildLoadingView(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Semantics(
      key: const ValueKey<String>('vault_gate_loading'),
      liveRegion: true,
      label: _busyLabel,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SizedBox(
            width: 32,
            height: 32,
            child: CircularProgressIndicator(
              strokeWidth: 3,
              color: colorScheme.primary,
            ),
          ),
          const SizedBox(height: 20),
          Text(
            _busyLabel,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPassphraseView(BuildContext context, {required bool isCompact}) {
    _ensureControllers();
    final passphraseController = _passphraseController!;
    final confirmController = _confirmController!;
    final passphraseFocusNode = _passphraseFocusNode!;
    final confirmFocusNode = _confirmFocusNode!;

    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final title = _creatingPassphrase ? '创建主密码' : '输入主密码';
    final subtitle = _creatingPassphrase
        ? '系统安全存储当前不可用，请设置一个至少 $_minCreatePassphraseLength 个字符的主密码以保护本地凭据库。'
        : '请输入主密码以解锁本地安全凭据库。';
    final submitLabel = _creatingPassphrase ? '创建并解锁' : '解锁';
    final retrySystemLabel = _creatingPassphrase ? '返回重试系统安全存储' : '重试系统安全存储';

    return _GateCard(
      isCompact: isCompact,
      child: FocusTraversalGroup(
        child: Form(
          key: _formKey,
          autovalidateMode: _hasAttemptedSubmit
              ? AutovalidateMode.onUserInteraction
              : AutovalidateMode.disabled,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Align(
                alignment: Alignment.centerLeft,
                child: _GateBadge(
                  icon: _creatingPassphrase
                      ? Icons.key_rounded
                      : Icons.lock_outline_rounded,
                  backgroundColor: colorScheme.primaryContainer,
                  foregroundColor: colorScheme.onPrimaryContainer,
                ),
              ),
              SizedBox(height: isCompact ? 16 : 20),
              Semantics(
                header: true,
                child: Text(
                  title,
                  style: theme.textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: colorScheme.onSurface,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                subtitle,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
              if (_errorMessage != null) ...<Widget>[
                SizedBox(height: isCompact ? 16 : 20),
                _GateErrorBanner(message: _errorMessage!),
              ],
              SizedBox(height: isCompact ? 20 : 24),
              TextFormField(
                key: const ValueKey<String>('vault_gate_passphrase_field'),
                controller: passphraseController,
                focusNode: passphraseFocusNode,
                enabled: !_busy,
                obscureText: _obscurePassphrase,
                autocorrect: false,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
                keyboardType: TextInputType.visiblePassword,
                textInputAction: _creatingPassphrase
                    ? TextInputAction.next
                    : TextInputAction.done,
                onChanged: _onInputChanged,
                onFieldSubmitted: _creatingPassphrase
                    ? _onCreateFirstFieldSubmitted
                    : (_) => unawaited(_submitPassphrase()),
                validator: _validatePassphrase,
                decoration: InputDecoration(
                  labelText: '主密码',
                  hintText: _creatingPassphrase
                      ? '至少 $_minCreatePassphraseLength 个字符'
                      : '请输入主密码',
                  errorMaxLines: 3,
                  suffixIcon: IconButton(
                    tooltip: _obscurePassphrase ? '显示主密码' : '隐藏主密码',
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    onPressed: _busy
                        ? null
                        : () {
                            setState(() {
                              _obscurePassphrase = !_obscurePassphrase;
                            });
                          },
                    icon: Icon(
                      _obscurePassphrase
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                    ),
                  ),
                ),
              ),
              if (_creatingPassphrase) ...<Widget>[
                const SizedBox(height: 10),
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: passphraseController,
                  builder: (context, value, _) {
                    final count = value.text.runes.length;
                    final meetsMinimum = count >= _minCreatePassphraseLength;
                    final hintText = meetsMinimum
                        ? '已满足至少 $_minCreatePassphraseLength 个字符的长度要求'
                        : count == 0
                        ? '主密码至少需要 $_minCreatePassphraseLength 个字符'
                        : '主密码至少需要 $_minCreatePassphraseLength 个字符（还差 ${_minCreatePassphraseLength - count} 个）';
                    final tint = meetsMinimum
                        ? colorScheme.primary
                        : colorScheme.onSurfaceVariant;
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Padding(
                          padding: const EdgeInsets.only(top: 1),
                          child: Icon(
                            meetsMinimum
                                ? Icons.check_circle_outline_rounded
                                : Icons.info_outline_rounded,
                            size: 16,
                            color: tint,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            hintText,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: tint,
                              height: 1.4,
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 16),
                TextFormField(
                  key: const ValueKey<String>('vault_gate_confirm_field'),
                  controller: confirmController,
                  focusNode: confirmFocusNode,
                  enabled: !_busy,
                  obscureText: _obscureConfirm,
                  autocorrect: false,
                  enableSuggestions: false,
                  enableIMEPersonalizedLearning: false,
                  keyboardType: TextInputType.visiblePassword,
                  textInputAction: TextInputAction.done,
                  onChanged: _onInputChanged,
                  onFieldSubmitted: (_) => unawaited(_submitPassphrase()),
                  validator: _validateConfirmPassphrase,
                  decoration: InputDecoration(
                    labelText: '确认主密码',
                    hintText: '再次输入主密码',
                    errorMaxLines: 3,
                    suffixIcon: IconButton(
                      tooltip: _obscureConfirm ? '显示确认密码' : '隐藏确认密码',
                      constraints: const BoxConstraints(
                        minWidth: 48,
                        minHeight: 48,
                      ),
                      onPressed: _busy
                          ? null
                          : () {
                              setState(() {
                                _obscureConfirm = !_obscureConfirm;
                              });
                            },
                      icon: Icon(
                        _obscureConfirm
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                      ),
                    ),
                  ),
                ),
              ],
              SizedBox(height: isCompact ? 20 : 24),
              FilledButton(
                key: const ValueKey<String>('vault_gate_submit_button'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 14,
                  ),
                  shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.all(Radius.circular(14)),
                  ),
                ),
                onPressed: _busy ? null : _submitPassphrase,
                child: _busy
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: <Widget>[
                          SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2.2,
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Flexible(child: Text(_busyLabel)),
                        ],
                      )
                    : Text(submitLabel),
              ),
              const SizedBox(height: 12),
              TextButton(
                key: const ValueKey<String>('vault_gate_retry_system_button'),
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.all(Radius.circular(14)),
                  ),
                ),
                onPressed: _busy
                    ? null
                    : () => unawaited(
                        _attemptSystemUnlock(fromPassphraseFlow: true),
                      ),
                child: Text(retrySystemLabel, textAlign: TextAlign.center),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSystemErrorView(
    BuildContext context, {
    required bool isCompact,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return _GateCard(
      isCompact: isCompact,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Align(
            alignment: Alignment.centerLeft,
            child: _GateBadge(
              icon: Icons.shield_outlined,
              backgroundColor: colorScheme.errorContainer,
              foregroundColor: colorScheme.onErrorContainer,
            ),
          ),
          SizedBox(height: isCompact ? 16 : 20),
          Semantics(
            header: true,
            child: Text(
              '无法访问系统安全存储',
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.w600,
                color: colorScheme.onSurface,
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '自动解锁本地安全凭据库未成功。你可以重试系统安全存储，或改用主密码继续。',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
              height: 1.45,
            ),
          ),
          if (_errorMessage != null) ...<Widget>[
            SizedBox(height: isCompact ? 16 : 20),
            _GateErrorBanner(message: _errorMessage!),
          ],
          SizedBox(height: isCompact ? 20 : 24),
          FilledButton(
            key: const ValueKey<String>('vault_gate_retry_system_button'),
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 48),
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
              shape: const RoundedRectangleBorder(
                borderRadius: BorderRadius.all(Radius.circular(14)),
              ),
            ),
            onPressed: _busy ? null : () => unawaited(_attemptSystemUnlock()),
            child: const Text('重试系统安全存储'),
          ),
          const SizedBox(height: 12),
          FilledButton.tonal(
            key: const ValueKey<String>('vault_gate_use_passphrase_button'),
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 48),
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
              shape: const RoundedRectangleBorder(
                borderRadius: BorderRadius.all(Radius.circular(14)),
              ),
            ),
            onPressed: _busy ? null : _enterManualPassphraseFlow,
            child: const Text('使用主密码解锁'),
          ),
        ],
      ),
    );
  }

  Widget _buildStartErrorView(BuildContext context, {required bool isCompact}) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return _GateCard(
      isCompact: isCompact,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Align(
            alignment: Alignment.centerLeft,
            child: _GateBadge(
              icon: Icons.error_outline_rounded,
              backgroundColor: colorScheme.errorContainer,
              foregroundColor: colorScheme.onErrorContainer,
            ),
          ),
          SizedBox(height: isCompact ? 16 : 20),
          Semantics(
            header: true,
            child: Text(
              '应用启动未完成',
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.w600,
                color: colorScheme.onSurface,
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '安全凭据库已解锁，但初始化阶段遇到了问题。',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
              height: 1.45,
            ),
          ),
          if (_errorMessage != null) ...<Widget>[
            SizedBox(height: isCompact ? 16 : 20),
            _GateErrorBanner(message: _errorMessage!),
          ],
          SizedBox(height: isCompact ? 20 : 24),
          FilledButton(
            key: const ValueKey<String>('vault_gate_retry_start_button'),
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 48),
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
              shape: const RoundedRectangleBorder(
                borderRadius: BorderRadius.all(Radius.circular(14)),
              ),
            ),
            onPressed: _busy
                ? null
                : () => unawaited(_completeUnlockAndStart()),
            child: const Text('重试启动'),
          ),
        ],
      ),
    );
  }
}

class _GateCard extends StatelessWidget {
  const _GateCard({required this.isCompact, required this.child});

  final bool isCompact;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: const BorderRadius.all(Radius.circular(24)),
      ),
      child: Padding(
        padding: EdgeInsets.all(isCompact ? 20 : 28),
        child: child,
      ),
    );
  }
}

class _GateBadge extends StatelessWidget {
  const _GateBadge({
    required this.icon,
    required this.backgroundColor,
    required this.foregroundColor,
  });

  final IconData icon;
  final Color backgroundColor;
  final Color foregroundColor;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: const BorderRadius.all(Radius.circular(14)),
      ),
      child: SizedBox(
        width: 48,
        height: 48,
        child: Icon(icon, size: 24, color: foregroundColor),
      ),
    );
  }
}

class _GateErrorBanner extends StatelessWidget {
  const _GateErrorBanner({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Semantics(
      key: const ValueKey<String>('vault_gate_error_banner'),
      liveRegion: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colorScheme.errorContainer,
          borderRadius: const BorderRadius.all(Radius.circular(14)),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.error_outline_rounded,
                  size: 18,
                  color: colorScheme.onErrorContainer,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  message,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colorScheme.onErrorContainer,
                    height: 1.45,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

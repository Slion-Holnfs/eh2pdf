part of 'source_panel.dart';

class _SourceProbeButton extends StatefulWidget {
  const _SourceProbeButton({
    // ignore: unused_element_parameter
    super.key,
    required this.source,
    this.account = false,
    this.compact = false,
  });

  final VeneraSource source;
  final bool account;
  final bool compact;

  @override
  State<_SourceProbeButton> createState() => _SourceProbeButtonState();
}

class _ProbeBadgeData {
  const _ProbeBadgeData({
    required this.label,
    required this.tooltip,
    required this.icon,
    required this.background,
    required this.foreground,
  });

  final String label;
  final String tooltip;
  final IconData icon;
  final Color background;
  final Color foreground;
}

class _SourceProbeButtonState extends State<_SourceProbeButton> {
  int _probeGen = 0;
  bool _probing = false;
  VeneraProbeStatus? _status;
  String? _error;
  late List<Object?> _targetKey;

  List<Object?> _buildTargetKey(VeneraSource source, bool account) => <Object?>[
    account,
    source.key,
    source.name,
    source.version,
    source.scriptUrl,
    source.profileId,
    source.repository,
    source.identityUrl,
    VeneraLibrary.instance.thumbnailSessionKey(source),
  ];

  bool _sameTargetKey(List<Object?> a, List<Object?> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  void initState() {
    super.initState();
    _targetKey = _buildTargetKey(widget.source, widget.account);
  }

  @override
  void didUpdateWidget(covariant _SourceProbeButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextKey = _buildTargetKey(widget.source, widget.account);
    if (!_sameTargetKey(_targetKey, nextKey)) {
      _targetKey = nextKey;
      _probeGen++;
      _probing = false;
      _status = null;
      _error = null;
    }
  }

  Future<void> _runProbe() async {
    if (_probing) return;
    final source = widget.source;
    final account = widget.account;
    final gen = ++_probeGen;
    setState(() {
      _probing = true;
      _status = null;
      _error = null;
    });
    try {
      final status = account
          ? await VeneraLibrary.instance.testAccount(source)
          : await VeneraLibrary.instance.testSource(source);
      if (!mounted || gen != _probeGen) return;
      setState(() {
        _probing = false;
        _status = status;
        _error = null;
      });
    } catch (e, stackTrace) {
      Diagnostics.handled(
        'diagnostics',
        '检测图源连通性',
        e,
        stackTrace,
        level: 'warning',
      );
      if (!mounted || gen != _probeGen) return;
      setState(() {
        _probing = false;
        _status = null;
        _error = _errorText(e);
      });
    }
  }

  _ProbeBadgeData? _resolveBadge(ColorScheme cs) {
    final status = _status;
    if (status != null) {
      switch (status) {
        case VeneraProbeStatus.available:
          return _ProbeBadgeData(
            label: widget.account ? '账号可用' : '图源可用',
            tooltip: widget.account ? '账号验证通过' : '图源连通性正常',
            icon: Icons.check_circle_outline,
            background: cs.primaryContainer,
            foreground: cs.onPrimaryContainer,
          );
        case VeneraProbeStatus.unavailable:
          return _ProbeBadgeData(
            label: widget.account ? '账号不可用' : '图源不可用',
            tooltip: widget.account ? '账号验证未通过或已失效' : '图源当前不可用',
            icon: Icons.error_outline,
            background: cs.errorContainer,
            foreground: cs.onErrorContainer,
          );
        case VeneraProbeStatus.signedOut:
          return _ProbeBadgeData(
            label: '未登录',
            tooltip: widget.account ? '当前账号尚未登录' : '该图源当前未登录',
            icon: Icons.person_off_outlined,
            background: cs.tertiaryContainer,
            foreground: cs.onTertiaryContainer,
          );
        case VeneraProbeStatus.unsupported:
          return _ProbeBadgeData(
            label: '不支持验证',
            tooltip: widget.account ? '该图源不支持账号验证' : '该图源不支持可用性测试',
            icon: Icons.block,
            background: cs.surfaceContainerHigh,
            foreground: cs.onSurfaceVariant,
          );
        case VeneraProbeStatus.inconclusive:
          return _ProbeBadgeData(
            label: '无法判定',
            tooltip: '受网络或站点限制，暂时无法判定',
            icon: Icons.help_outline,
            background: cs.secondaryContainer,
            foreground: cs.onSecondaryContainer,
          );
      }
    }
    final error = _error;
    if (error != null) {
      final label = error == '操作失败' ? '测试失败' : '测试失败：$error';
      return _ProbeBadgeData(
        label: label,
        tooltip: error,
        icon: Icons.error_outline,
        background: cs.errorContainer,
        foreground: cs.onErrorContainer,
      );
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final buttonLabel = widget.account ? '测试账号' : '测试图源';
    final badge = _resolveBadge(cs);
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Tooltip(
          message: _probing ? '正在$buttonLabel' : buttonLabel,
          child: OutlinedButton.icon(
            style: widget.compact
                ? OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 10,
                    ),
                    side: BorderSide(
                      color: cs.outlineVariant.withValues(alpha: 0.75),
                    ),
                  )
                : null,
            onPressed: _probing ? null : _runProbe,
            icon: _probing
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Icon(
                    widget.account
                        ? Icons.verified_user_outlined
                        : Icons.network_check,
                    size: widget.compact ? 16 : null,
                  ),
            label: Text(
              buttonLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
        if (badge != null)
          Semantics(
            liveRegion: true,
            container: true,
            child: Tooltip(
              message: badge.tooltip,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 260),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: badge.background,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(badge.icon, size: 16, color: badge.foreground),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          badge.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: badge.foreground,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

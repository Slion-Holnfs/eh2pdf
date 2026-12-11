import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';

import '../services/search_tags.dart';
import '../services/venera_library.dart';

/// 支持本地标签联想的外部图源搜索栏。
///
/// 仅当 [enabled] 为 true（即图源声明 `tagSuggestions`）且本地存在标签库时展示候选；
/// 原生搜索或本地无标签库时退化为普通手输搜索框，不渲染空建议列表。
class SourceTagSearchField extends StatefulWidget {
  const SourceTagSearchField({
    super.key,
    required this.controller,
    required this.source,
    required this.enabled,
    this.fieldKey,
    this.onSubmitted,
    this.decoration,
    this.actions = const [],
    this.focusNode,
    this.dismissToken,
    this.tagDb,
    this.loadTagDb,
    this.debounceDuration = const Duration(milliseconds: 200),
    this.suggestionLimit = 50,
  });

  final TextEditingController controller;
  final VeneraSource source;
  final bool enabled;
  final Key? fieldKey;
  final ValueChanged<String>? onSubmitted;
  final InputDecoration? decoration;
  final List<Widget> actions;
  final FocusNode? focusNode;
  final Object? dismissToken;
  final TagDb? tagDb;
  final Future<TagDb?> Function()? loadTagDb;
  final Duration debounceDuration;
  final int suggestionLimit;

  @override
  State<SourceTagSearchField> createState() => _SourceTagSearchFieldState();
}

class _SourceTagSearchFieldState extends State<SourceTagSearchField> {
  static final RegExp _trailingWhitespaceRe = RegExp(r'\s$');
  static final RegExp _leadingHorizontalSpaceRe = RegExp(r'^[ \t]+');

  FocusNode? _ownedFocusNode;
  FocusNode get _focusNode => widget.focusNode ?? _ownedFocusNode!;

  Timer? _debounce;
  TagDb? _tagDb;
  bool _tagDbLoaded = false;
  bool _tagDbLoading = false;
  int _dbGen = 0;

  int _contextGen = 0;
  int _queryGen = 0;
  int _applyGen = 0;

  List<TagAutocomplete> _suggestions = const [];
  int _highlightedIndex = -1;
  bool _dismissed = false;
  bool _applyingSuggestion = false;
  bool _pendingQueryAfterLoad = false;

  late String _lastText;
  late TextSelection _lastSelection;

  bool _sameSource(VeneraSource a, VeneraSource b) =>
      a.key == b.key &&
      a.scriptUrl == b.scriptUrl &&
      a.version == b.version &&
      a.profileId == b.profileId;

  @override
  void initState() {
    super.initState();
    if (widget.focusNode == null) {
      _ownedFocusNode = FocusNode(onKeyEvent: _handleKeyEvent);
    }
    _tagDb = widget.tagDb;
    _tagDbLoaded = widget.tagDb != null;
    _lastText = widget.controller.text;
    _lastSelection = widget.controller.selection;
    widget.controller.addListener(_onControllerChanged);
    if (widget.enabled && !_tagDbLoaded) {
      _ensureTagDbLoaded();
    }
  }

  @override
  void didUpdateWidget(covariant SourceTagSearchField oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (oldWidget.focusNode != widget.focusNode) {
      _ownedFocusNode?.dispose();
      _ownedFocusNode = widget.focusNode == null
          ? FocusNode(onKeyEvent: _handleKeyEvent)
          : null;
    }

    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      _lastText = widget.controller.text;
      _lastSelection = widget.controller.selection;
      _invalidateSuggestions(clearDismissed: true);
    }

    if (oldWidget.tagDb != widget.tagDb) {
      _dbGen++;
      _tagDbLoading = false;
      _tagDb = widget.tagDb;
      _tagDbLoaded = widget.tagDb != null;
    }

    final sourceChanged = !_sameSource(oldWidget.source, widget.source);
    final enabledChanged = oldWidget.enabled != widget.enabled;
    final dismissChanged = oldWidget.dismissToken != widget.dismissToken;

    if (sourceChanged || enabledChanged) {
      _invalidateSuggestions(clearDismissed: true);
      if (widget.enabled) {
        final hasActiveToken =
            _focusNode.hasFocus &&
            _activePrefix(widget.controller.value) != null;
        if (!_tagDbLoaded) {
          if (hasActiveToken) {
            _pendingQueryAfterLoad = true;
          }
          _ensureTagDbLoaded();
        } else if (_tagDb != null && hasActiveToken) {
          final cursor = _effectiveCursor(widget.controller.value);
          if (cursor != null) {
            _scheduleLookup(widget.controller.text, cursor);
          }
        }
      }
    } else if (dismissChanged) {
      _invalidateSuggestions(markDismissed: true);
    } else if (widget.enabled && !_tagDbLoaded) {
      _ensureTagDbLoaded();
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _contextGen++;
    _queryGen++;
    _applyGen++;
    _dbGen++;
    widget.controller.removeListener(_onControllerChanged);
    _ownedFocusNode?.dispose();
    super.dispose();
  }

  void _invalidateSuggestions({
    bool clearDismissed = false,
    bool markDismissed = false,
  }) {
    _debounce?.cancel();
    _contextGen++;
    _queryGen++;
    _applyGen++;
    _pendingQueryAfterLoad = false;
    _suggestions = const [];
    _highlightedIndex = -1;
    if (clearDismissed) {
      _dismissed = false;
    } else if (markDismissed) {
      _dismissed = true;
    }
  }

  void _dismissSuggestions() {
    _debounce?.cancel();
    _queryGen++;
    _applyGen++;
    _pendingQueryAfterLoad = false;
    if (!_dismissed || _suggestions.isNotEmpty || _highlightedIndex != -1) {
      setState(() {
        _dismissed = true;
        _suggestions = const [];
        _highlightedIndex = -1;
      });
    }
  }

  Future<void> _ensureTagDbLoaded() async {
    if (_tagDbLoaded || _tagDbLoading || !widget.enabled) return;
    _tagDbLoading = true;
    final gen = ++_dbGen;
    try {
      final loader = widget.loadTagDb;
      final db = loader != null ? await loader() : await SearchTags.load();
      if (!mounted || gen != _dbGen) return;
      _tagDb = db;
      _tagDbLoaded = true;
      _tagDbLoading = false;
      if (db != null &&
          widget.enabled &&
          !_dismissed &&
          _pendingQueryAfterLoad) {
        _pendingQueryAfterLoad = false;
        _evaluateSuggestionsNow();
      }
    } catch (_) {
      if (!mounted || gen != _dbGen) return;
      _tagDbLoaded = true;
      _tagDbLoading = false;
      _pendingQueryAfterLoad = false;
    }
  }

  int? _effectiveCursor(TextEditingValue value) {
    final sel = value.selection;
    if (!sel.isValid) {
      return value.text.length;
    }
    if (!sel.isCollapsed) {
      return null;
    }
    return sel.baseOffset.clamp(0, value.text.length);
  }

  String? _activePrefix(TextEditingValue value) {
    final cursor = _effectiveCursor(value);
    if (cursor == null || cursor <= 0) return null;
    final prefix = value.text.substring(0, cursor);
    if (prefix.isEmpty || _trailingWhitespaceRe.hasMatch(prefix)) {
      return null;
    }
    return prefix;
  }

  void _onControllerChanged() {
    if (_applyingSuggestion) return;
    final value = widget.controller.value;
    final textChanged = value.text != _lastText;
    final selectionChanged = value.selection != _lastSelection;
    _lastText = value.text;
    _lastSelection = value.selection;
    if (!textChanged && !selectionChanged) return;

    _applyGen++;

    // 失焦导致 selection 变为无效且文本未变化时，不重新拉起建议列表。
    if (!textChanged && !value.selection.isValid) {
      return;
    }

    if (!widget.enabled) {
      if (_suggestions.isNotEmpty || _highlightedIndex != -1) {
        setState(() {
          _suggestions = const [];
          _highlightedIndex = -1;
        });
      }
      return;
    }

    _dismissed = false;
    final prefix = _activePrefix(value);
    if (prefix == null) {
      _debounce?.cancel();
      _queryGen++;
      _pendingQueryAfterLoad = false;
      if (_suggestions.isNotEmpty || _highlightedIndex != -1) {
        setState(() {
          _suggestions = const [];
          _highlightedIndex = -1;
        });
      }
      return;
    }

    if (!_tagDbLoaded) {
      _pendingQueryAfterLoad = true;
      _ensureTagDbLoaded();
      return;
    }
    if (_tagDb == null) return;

    final cursor = _effectiveCursor(value);
    if (cursor == null) return;
    _scheduleLookup(value.text, cursor);
  }

  void _scheduleLookup(String expectedText, int expectedCursor) {
    _debounce?.cancel();
    final ctxGen = _contextGen;
    final qGen = ++_queryGen;
    if (widget.debounceDuration <= Duration.zero) {
      _evaluateSuggestionsNow();
      return;
    }
    _debounce = Timer(widget.debounceDuration, () {
      if (!mounted ||
          !widget.enabled ||
          _dismissed ||
          ctxGen != _contextGen ||
          qGen != _queryGen) {
        return;
      }
      final current = widget.controller.value;
      if (current.text != expectedText ||
          _effectiveCursor(current) != expectedCursor) {
        return;
      }
      _evaluateSuggestionsNow();
    });
  }

  void _evaluateSuggestionsNow() {
    if (!mounted || !widget.enabled || _dismissed) return;
    final db = _tagDb;
    if (db == null) return;
    final value = widget.controller.value;
    final prefix = _activePrefix(value);
    if (prefix == null) {
      if (_suggestions.isNotEmpty || _highlightedIndex != -1) {
        setState(() {
          _suggestions = const [];
          _highlightedIndex = -1;
        });
      }
      return;
    }
    final matches = db.searchTags(prefix, limit: widget.suggestionLimit);
    setState(() {
      _suggestions = matches;
      _highlightedIndex = -1;
    });
  }

  Future<void> _applySuggestion(TagAutocomplete suggestion) async {
    if (!mounted || !widget.enabled) return;

    final value = widget.controller.value;
    final cursor = _effectiveCursor(value);
    if (cursor == null) return;
    if (suggestion.matchStart < 0 ||
        suggestion.matchEnd > cursor ||
        suggestion.matchStart > suggestion.matchEnd) {
      return;
    }

    final snapshotText = value.text;
    final snapshotCursor = cursor;
    final source = widget.source;
    final ctxGen = _contextGen;
    final applyGen = ++_applyGen;

    _debounce?.cancel();
    _queryGen++;
    if (_suggestions.isNotEmpty || _highlightedIndex != -1) {
      setState(() {
        _suggestions = const [];
        _highlightedIndex = -1;
      });
    }

    String rawFormatted;
    try {
      rawFormatted = await VeneraLibrary.instance.formatSearchTag(
        source,
        suggestion.namespace,
        suggestion.key,
      );
    } catch (_) {
      return;
    }

    if (!mounted ||
        !widget.enabled ||
        ctxGen != _contextGen ||
        applyGen != _applyGen ||
        !_sameSource(widget.source, source)) {
      return;
    }

    final currentValue = widget.controller.value;
    final currentCursor = _effectiveCursor(currentValue);
    if (currentValue.text != snapshotText || currentCursor != snapshotCursor) {
      return;
    }

    final formatted = rawFormatted.trim();
    if (formatted.isEmpty) return;

    final op = suggestion.operator ?? '';
    final token = '$op$formatted';
    final prefix = snapshotText.substring(0, suggestion.matchStart);
    final suffix = snapshotText.substring(suggestion.matchEnd);
    final trimmedSuffix = suffix.replaceFirst(_leadingHorizontalSpaceRe, '');
    final nextText = '$prefix$token $trimmedSuffix';
    final nextOffset = prefix.length + token.length + 1;

    _applyingSuggestion = true;
    try {
      final nextValue = TextEditingValue(
        text: nextText,
        selection: TextSelection.collapsed(offset: nextOffset),
        composing: TextRange.empty,
      );
      widget.controller.value = nextValue;
      _lastText = nextValue.text;
      _lastSelection = nextValue.selection;
    } finally {
      _applyingSuggestion = false;
    }

    _focusNode.requestFocus();
  }

  void _handleSubmitted(String value) {
    _dismissSuggestions();
    widget.onSubmitted?.call(value);
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (!widget.enabled || _dismissed || _suggestions.isEmpty) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      _dismissSuggestions();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      setState(() {
        _highlightedIndex = (_highlightedIndex + 1) % _suggestions.length;
      });
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      setState(() {
        if (_highlightedIndex <= 0) {
          _highlightedIndex = _suggestions.length - 1;
        } else {
          _highlightedIndex -= 1;
        }
      });
      return KeyEventResult.handled;
    }
    if ((key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter) &&
        _highlightedIndex >= 0 &&
        _highlightedIndex < _suggestions.length) {
      _applySuggestion(_suggestions[_highlightedIndex]);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final showSuggestions =
        widget.enabled && !_dismissed && _suggestions.isNotEmpty;

    return TapRegion(
      groupId: EditableText,
      onTapOutside: (_) {
        if (showSuggestions) {
          _dismissSuggestions();
        }
      },
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: widget.fieldKey,
                  controller: widget.controller,
                  focusNode: _focusNode,
                  textInputAction: TextInputAction.search,
                  onSubmitted: _handleSubmitted,
                  decoration:
                      widget.decoration ??
                      const InputDecoration(
                        isDense: true,
                        border: OutlineInputBorder(),
                        hintText: '输入关键词搜索',
                      ),
                ),
              ),
              for (final action in widget.actions) ...[
                const SizedBox(width: 8),
                action,
              ],
            ],
          ),
          if (showSuggestions) _buildSuggestionPanel(theme),
        ],
      ),
    );
  }

  Widget _buildSuggestionPanel(ThemeData theme) {
    final cs = theme.colorScheme;
    final items = _suggestions;

    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Semantics(
        container: true,
        label: '标签建议列表',
        child: Material(
          color: cs.surfaceContainerLow,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: cs.outlineVariant),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '标签建议',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: cs.onSurfaceVariant,
                          letterSpacing: 0.3,
                        ),
                      ),
                    ),
                    Semantics(
                      button: true,
                      label: '关闭标签建议',
                      child: Tooltip(
                        message: '关闭标签建议',
                        excludeFromSemantics: true,
                        child: InkResponse(
                          canRequestFocus: false,
                          radius: 16,
                          onTap: _dismissSuggestions,
                          child: Padding(
                            padding: const EdgeInsets.all(6),
                            child: Icon(
                              Icons.close,
                              size: 16,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, thickness: 1, color: cs.outlineVariant),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 220),
                child: ListView.separated(
                  shrinkWrap: true,
                  padding: EdgeInsets.zero,
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.manual,
                  itemCount: items.length,
                  separatorBuilder: (context, index) => Divider(
                    height: 1,
                    thickness: 1,
                    indent: 12,
                    endIndent: 12,
                    color: cs.outlineVariant,
                  ),
                  itemBuilder: (context, index) => _buildSuggestionTile(
                    theme,
                    items[index],
                    highlighted: index == _highlightedIndex,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSuggestionTile(
    ThemeData theme,
    TagAutocomplete suggestion, {
    required bool highlighted,
  }) {
    final cs = theme.colorScheme;
    final hasTranslation =
        suggestion.zh.isNotEmpty && suggestion.zh != suggestion.key;
    final rawTag = '${suggestion.namespace}:${suggestion.key}';
    final op = suggestion.operator;
    final semanticLabel = hasTranslation
        ? '${op ?? ''}${suggestion.nsZh} ${suggestion.zh} $rawTag'
        : '${op ?? ''}${suggestion.nsZh} $rawTag';

    return Semantics(
      button: true,
      label: semanticLabel,
      hint: '插入标签',
      excludeSemantics: true,
      child: Material(
        color: highlighted
            ? cs.secondaryContainer.withAlpha(110)
            : Colors.transparent,
        child: InkWell(
          canRequestFocus: false,
          onTap: () => _applySuggestion(suggestion),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                if (op != null) ...[
                  Text(
                    op,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: cs.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(width: 4),
                ],
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: cs.secondaryContainer,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    suggestion.nsZh,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: cs.onSecondaryContainer,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        hasTranslation ? suggestion.zh : suggestion.key,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: cs.onSurface,
                        ),
                      ),
                      Text(
                        rawTag,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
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

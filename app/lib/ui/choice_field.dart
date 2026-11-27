import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'field_body_hit_boundary.dart';

/// A modern Material 3 selector compatible with existing [DropdownMenuItem]
/// data, controlled [value] or [initialValue], [InputDecoration], disabled
/// states, nullable option values, keyboard navigation, and reduced motion.
class ChoiceField<T> extends FormField<T> {
  ChoiceField({
    super.key,
    required this.items,
    this.value,
    T? initialValue,
    this.onChanged,
    this.onTap,
    this.decoration,
    this.hint,
    this.disabledHint,
    this.selectedItemBuilder,
    this.isExpanded = true,
    this.isDense = false,
    this.compact = false,
    this.focusNode,
    this.autofocus = false,
    this.menuMaxHeight = 320,
    this.style,
    this.icon,
    this.iconSize,
    this.alignment = AlignmentDirectional.centerStart,
    this.borderRadius,
    super.onSaved,
    super.validator,
    super.autovalidateMode,
    super.restorationId,
    bool enabled = true,
  }) : assert(
         value == null || initialValue == null || value == initialValue,
         'Cannot provide different values for value and initialValue.',
       ),
       super(
         initialValue: value ?? initialValue,
         enabled: enabled && onChanged != null,
         builder: (FormFieldState<T> field) {
           final _ChoiceFieldState<T> state = field as _ChoiceFieldState<T>;
           return FieldBodyHitBoundary(
             child: state._buildField(field.context),
           );
         },
       );

  final List<DropdownMenuItem<T>>? items;
  final T? value;
  final ValueChanged<T?>? onChanged;
  final VoidCallback? onTap;
  final InputDecoration? decoration;
  final Widget? hint;
  final Widget? disabledHint;
  final DropdownButtonBuilder? selectedItemBuilder;
  final bool isExpanded;
  final bool isDense;
  final bool compact;
  final FocusNode? focusNode;
  final bool autofocus;
  final double? menuMaxHeight;
  final TextStyle? style;
  final Widget? icon;
  final double? iconSize;
  final AlignmentGeometry alignment;
  final BorderRadius? borderRadius;

  @override
  FormFieldState<T> createState() => _ChoiceFieldState<T>();
}

class _ChoiceFieldState<T> extends FormFieldState<T> {
  static const Map<ShortcutActivator, Intent> _shortcuts =
      <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.arrowDown): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.arrowUp): ActivateIntent(),
      };

  final GlobalKey _triggerKey = GlobalKey();
  FocusNode? _internalFocusNode;
  bool _isOpen = false;
  bool _isHovered = false;
  bool _isFocused = false;

  @override
  ChoiceField<T> get widget => super.widget as ChoiceField<T>;

  FocusNode get _effectiveFocusNode => widget.focusNode ?? _internalFocusNode!;

  List<DropdownMenuItem<T>> get _items =>
      widget.items ?? <DropdownMenuItem<T>>[];

  bool get _isEnabled => widget.enabled && widget.onChanged != null;

  bool get _canOpen => _isEnabled && _items.isNotEmpty;

  int get _selectedIndex =>
      _items.indexWhere((DropdownMenuItem<T> item) => item.value == value);

  @override
  void initState() {
    super.initState();
    if (widget.focusNode == null) {
      _internalFocusNode = FocusNode(debugLabel: 'ChoiceField');
    }
  }

  @override
  void didUpdateWidget(ChoiceField<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialValue != widget.initialValue) {
      setValue(widget.initialValue);
    }
    if (oldWidget.focusNode != widget.focusNode) {
      if (oldWidget.focusNode == null) {
        _internalFocusNode?.dispose();
        _internalFocusNode = null;
      }
      if (widget.focusNode == null) {
        _internalFocusNode = FocusNode(debugLabel: 'ChoiceField');
      }
      _isFocused = _effectiveFocusNode.hasFocus;
    }
  }

  @override
  void dispose() {
    _internalFocusNode?.dispose();
    super.dispose();
  }

  @override
  void didChange(T? value) {
    super.didChange(value);
    widget.onChanged?.call(value);
  }

  @override
  void reset() {
    super.reset();
    widget.onChanged?.call(value);
  }

  Future<void> _openMenu() async {
    if (!_canOpen || _isOpen) {
      return;
    }
    widget.onTap?.call();

    final BuildContext? triggerContext = _triggerKey.currentContext;
    final NavigatorState navigator = Navigator.of(context);
    final OverlayState? overlayState = navigator.overlay;
    if (triggerContext == null || overlayState == null) {
      return;
    }
    final RenderBox? button = triggerContext.findRenderObject() as RenderBox?;
    final RenderBox? overlay =
        overlayState.context.findRenderObject() as RenderBox?;
    if (button == null ||
        overlay == null ||
        !button.hasSize ||
        !overlay.hasSize) {
      return;
    }

    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final EdgeInsets viewPadding = MediaQuery.paddingOf(context);
    final bool disableAnimations = MediaQuery.disableAnimationsOf(context);
    final List<DropdownMenuItem<T>> snapshot = List<DropdownMenuItem<T>>.of(
      _items,
    );
    if (snapshot.isEmpty) {
      return;
    }

    const double edgeMargin = 8.0;
    const double menuGap = 6.0;
    final Size overlaySize = overlay.size;
    final Offset topLeft = button.localToGlobal(Offset.zero, ancestor: overlay);
    final Offset bottomRight = button.localToGlobal(
      button.size.bottomRight(Offset.zero),
      ancestor: overlay,
    );
    final Rect buttonRect = Rect.fromPoints(topLeft, bottomRight);

    final double maxAvailableWidth = math.max(
      0.0,
      overlaySize.width - viewPadding.horizontal - edgeMargin * 2,
    );
    final double desiredMinWidth = widget.isExpanded
        ? buttonRect.width
        : math.max(buttonRect.width, 168.0);
    final double desiredMaxWidth = widget.isExpanded
        ? math.max(buttonRect.width, 220.0)
        : math.max(buttonRect.width, 280.0);
    final double menuMaxWidth = math.min(desiredMaxWidth, maxAvailableWidth);
    final double menuMinWidth = math.min(desiredMinWidth, menuMaxWidth);

    final double safeTop = viewPadding.top + edgeMargin;
    final double safeBottom =
        overlaySize.height - viewPadding.bottom - edgeMargin;
    final double totalSafeHeight = math.max(80.0, safeBottom - safeTop);
    final double spaceBelow = math.max(
      0.0,
      safeBottom - (buttonRect.bottom + menuGap),
    );
    final double spaceAbove = math.max(
      0.0,
      (buttonRect.top - menuGap) - safeTop,
    );

    final double estimatedHeight = 12.0 + snapshot.length * 43.0;
    final double preferredMaxHeight = math.min(
      widget.menuMaxHeight ?? 320.0,
      totalSafeHeight,
    );
    final double expectedHeight = math.min(estimatedHeight, preferredMaxHeight);
    final bool openAbove =
        spaceBelow < expectedHeight && spaceAbove > spaceBelow;
    final double maxMenuHeight = math.min(
      preferredMaxHeight,
      math.max(
        math.min(120.0, totalSafeHeight),
        openAbove ? spaceAbove : spaceBelow,
      ),
    );
    final double clampedExpectedHeight = math.min(
      estimatedHeight,
      maxMenuHeight,
    );
    final double targetTop = openAbove
        ? math.max(safeTop, buttonRect.top - menuGap - clampedExpectedHeight)
        : math.min(
            safeBottom - clampedExpectedHeight,
            buttonRect.bottom + menuGap,
          );

    final double left = buttonRect.left.clamp(0.0, overlaySize.width);
    final double right = (overlaySize.width - buttonRect.right).clamp(
      0.0,
      overlaySize.width,
    );
    final RelativeRect position = RelativeRect.fromLTRB(
      left,
      targetTop,
      right,
      math.max(0.0, overlaySize.height - targetTop),
    );

    final int currentIndex = snapshot.indexWhere(
      (DropdownMenuItem<T> item) => item.value == value,
    );
    final int initialFocusIndex =
        (currentIndex >= 0 && snapshot[currentIndex].enabled)
        ? currentIndex
        : snapshot.indexWhere((DropdownMenuItem<T> item) => item.enabled);

    final AnimationStyle animationStyle = disableAnimations
        ? AnimationStyle.noAnimation
        : const AnimationStyle(
            duration: Duration(milliseconds: 180),
            reverseDuration: Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            reverseCurve: Curves.easeInCubic,
          );

    if (_effectiveFocusNode.canRequestFocus) {
      _effectiveFocusNode.requestFocus();
    }
    setState(() => _isOpen = true);

    int? pickedIndex;
    try {
      pickedIndex = await showMenu<int>(
        context: context,
        position: position,
        constraints: BoxConstraints(
          minWidth: menuMinWidth,
          maxWidth: menuMaxWidth,
          maxHeight: maxMenuHeight,
        ),
        elevation: 6,
        color: colors.surfaceContainer,
        shadowColor: colors.shadow.withValues(alpha: 0.18),
        surfaceTintColor: Colors.transparent,
        clipBehavior: Clip.antiAlias,
        menuPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: colors.outlineVariant),
        ),
        semanticLabel: widget.decoration?.labelText,
        popUpAnimationStyle: animationStyle,
        items: <PopupMenuEntry<int>>[
          for (int i = 0; i < snapshot.length; i++)
            _ChoiceMenuEntry<T>(
              index: i,
              item: snapshot[i],
              selected: i == currentIndex,
              autofocus: i == initialFocusIndex,
              disableAnimations: disableAnimations,
              textStyle: widget.style,
            ),
        ],
      );
    } finally {
      if (mounted && _isOpen) {
        setState(() => _isOpen = false);
      }
    }

    if (!mounted) {
      return;
    }

    if (mounted &&
        _isEnabled &&
        pickedIndex != null &&
        pickedIndex >= 0 &&
        pickedIndex < snapshot.length) {
      final DropdownMenuItem<T> selectedItem = snapshot[pickedIndex];
      DropdownMenuItem<T>? currentItem;
      for (final DropdownMenuItem<T> item in _items) {
        if (item.enabled && item.value == selectedItem.value) {
          currentItem = item;
          break;
        }
      }
      if (currentItem != null) {
        currentItem.onTap?.call();
        if (mounted && _isEnabled) {
          didChange(currentItem.value);
        }
      }
    }

    if (mounted && _isEnabled && _effectiveFocusNode.canRequestFocus) {
      _effectiveFocusNode.requestFocus();
    }
  }

  Widget _buildField(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final bool disableAnimations = MediaQuery.disableAnimationsOf(context);
    final int selectedIndex = _selectedIndex;

    final Widget? fallbackHint = !_isEnabled
        ? (widget.disabledHint ?? widget.hint)
        : widget.hint;
    Widget? displayChild;
    AlignmentGeometry selectedAlignment = widget.alignment;
    bool isHint = false;

    if (selectedIndex >= 0) {
      final DropdownMenuItem<T> item = _items[selectedIndex];
      selectedAlignment = item.alignment;
      if (widget.selectedItemBuilder != null) {
        final List<Widget> customWidgets = widget.selectedItemBuilder!(context);
        if (selectedIndex < customWidgets.length) {
          displayChild = customWidgets[selectedIndex];
        }
      }
      displayChild ??= item.child;
    } else if (fallbackHint != null) {
      displayChild = fallbackHint;
      isHint = true;
    } else {
      displayChild = const SizedBox.shrink();
    }

    final TextStyle baseStyle =
        widget.style ??
        (widget.compact
            ? theme.textTheme.bodyMedium
            : (theme.textTheme.bodyLarge ?? theme.textTheme.bodyMedium)) ??
        const TextStyle(fontSize: 14);
    final Color textColor = !_isEnabled
        ? colors.onSurface.withValues(alpha: 0.38)
        : isHint
        ? colors.onSurfaceVariant
        : (baseStyle.color ?? colors.onSurface);
    final TextStyle resolvedTextStyle = baseStyle.copyWith(color: textColor);

    final Widget styledValue = DefaultTextStyle.merge(
      style: resolvedTextStyle,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      softWrap: false,
      child: IconTheme.merge(
        data: IconThemeData(size: 18, color: textColor),
        child: AnimatedSwitcher(
          duration: disableAnimations
              ? Duration.zero
              : const Duration(milliseconds: 160),
          reverseDuration: disableAnimations
              ? Duration.zero
              : const Duration(milliseconds: 120),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          layoutBuilder: (Widget? currentChild, List<Widget> previousChildren) {
            return Stack(
              alignment: selectedAlignment,
              children: <Widget>[...previousChildren, ?currentChild],
            );
          },
          transitionBuilder: (Widget child, Animation<double> animation) {
            if (disableAnimations) {
              return child;
            }
            return FadeTransition(opacity: animation, child: child);
          },
          child: KeyedSubtree(
            key: ValueKey<Object?>((selectedIndex, value, _isEnabled)),
            child: Align(
              alignment: selectedAlignment,
              widthFactor: widget.isExpanded ? null : 1.0,
              child: displayChild,
            ),
          ),
        ),
      ),
    );

    final double resolvedIconSize =
        widget.iconSize ?? (widget.compact ? 18 : 20);
    final Widget chevron = AnimatedRotation(
      turns: _isOpen ? 0.5 : 0.0,
      duration: disableAnimations
          ? Duration.zero
          : const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      child:
          widget.icon ??
          Icon(
            Icons.keyboard_arrow_down_rounded,
            size: resolvedIconSize,
            color: !_isEnabled
                ? colors.onSurface.withValues(alpha: 0.38)
                : (_isOpen || _isFocused
                      ? colors.primary
                      : colors.onSurfaceVariant),
          ),
    );

    final double maxCompactLabelWidth = math.max(
      80.0,
      MediaQuery.sizeOf(context).width * 0.5,
    );
    final Widget triggerRow = Row(
      mainAxisSize: widget.isExpanded ? MainAxisSize.max : MainAxisSize.min,
      children: <Widget>[
        if (widget.isExpanded)
          Expanded(child: styledValue)
        else
          Flexible(
            fit: FlexFit.loose,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxCompactLabelWidth),
              child: styledValue,
            ),
          ),
        SizedBox(width: widget.compact ? 4 : 8),
        chevron,
      ],
    );

    final Widget fieldBody;
    if (widget.compact && widget.decoration == null) {
      final BorderRadius radius =
          widget.borderRadius ?? BorderRadius.circular(10);
      final Color fill = !_isEnabled
          ? colors.surfaceContainerHighest.withValues(alpha: 0.45)
          : _isOpen
          ? Color.alphaBlend(
              colors.primary.withValues(alpha: 0.08),
              colors.surfaceContainerHigh,
            )
          : _isHovered
          ? Color.alphaBlend(
              colors.onSurface.withValues(alpha: 0.05),
              colors.surfaceContainerHigh,
            )
          : colors.surfaceContainerHigh;
      final Color borderColor = !_isEnabled
          ? colors.outlineVariant.withValues(alpha: 0.6)
          : (_isFocused || _isOpen)
          ? colors.primary
          : colors.outlineVariant;
      fieldBody = AnimatedContainer(
        key: _triggerKey,
        duration: disableAnimations
            ? Duration.zero
            : const Duration(milliseconds: 150),
        curve: Curves.easeOutCubic,
        padding: EdgeInsets.symmetric(
          horizontal: 10,
          vertical: widget.isDense ? 5 : 7,
        ),
        decoration: BoxDecoration(
          color: fill,
          borderRadius: radius,
          border: Border.all(
            color: borderColor,
            width: (_isFocused || _isOpen) && _isEnabled ? 1.5 : 1.0,
          ),
        ),
        child: triggerRow,
      );
    } else {
      InputDecoration effectiveDecoration =
          (widget.decoration ?? const InputDecoration()).applyDefaults(
            theme.inputDecorationTheme,
          );
      if (widget.isDense && widget.decoration?.isDense == null) {
        effectiveDecoration = effectiveDecoration.copyWith(isDense: true);
      }
      effectiveDecoration = effectiveDecoration.copyWith(
        enabled: _isEnabled,
        errorText: errorText ?? effectiveDecoration.errorText,
      );
      if (effectiveDecoration.filled == true) {
        final Color baseFill =
            effectiveDecoration.fillColor ?? colors.surfaceContainerHigh;
        final Color resolvedFill = !_isEnabled
            ? baseFill.withValues(alpha: 0.55)
            : _isOpen
            ? Color.alphaBlend(colors.primary.withValues(alpha: 0.06), baseFill)
            : _isHovered
            ? Color.alphaBlend(
                colors.onSurface.withValues(alpha: 0.04),
                baseFill,
              )
            : baseFill;
        effectiveDecoration = effectiveDecoration.copyWith(
          fillColor: resolvedFill,
        );
      }
      fieldBody = InputDecorator(
        key: _triggerKey,
        decoration: effectiveDecoration,
        isFocused: _isFocused || _isOpen,
        isHovering: _isHovered,
        isEmpty: selectedIndex < 0 && !isHint,
        baseStyle: resolvedTextStyle,
        child: triggerRow,
      );
    }

    return Semantics(
      button: true,
      enabled: _isEnabled,
      expanded: _isOpen,
      onTap: _canOpen ? _openMenu : null,
      child: FocusableActionDetector(
        enabled: _isEnabled,
        focusNode: _effectiveFocusNode,
        autofocus: widget.autofocus,
        shortcuts: _shortcuts,
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (ActivateIntent intent) {
              if (_canOpen && !_isOpen) {
                _openMenu();
              }
              return null;
            },
          ),
          ButtonActivateIntent: CallbackAction<ButtonActivateIntent>(
            onInvoke: (ButtonActivateIntent intent) {
              if (_canOpen && !_isOpen) {
                _openMenu();
              }
              return null;
            },
          ),
        },
        mouseCursor: _canOpen
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        onShowHoverHighlight: (bool hovered) {
          if (_isHovered != hovered) {
            setState(() => _isHovered = hovered);
          }
        },
        onFocusChange: (bool focused) {
          if (_isFocused != focused) {
            setState(() => _isFocused = focused);
          }
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _canOpen ? _openMenu : null,
          child: fieldBody,
        ),
      ),
    );
  }
}

class _ChoiceMenuEntry<T> extends PopupMenuEntry<int> {
  const _ChoiceMenuEntry({
    required this.index,
    required this.item,
    required this.selected,
    required this.autofocus,
    required this.disableAnimations,
    this.textStyle,
  });

  final int index;
  final DropdownMenuItem<T> item;
  final bool selected;
  final bool autofocus;
  final bool disableAnimations;
  final TextStyle? textStyle;

  @override
  double get height => 44;

  @override
  bool represents(int? value) => value == index;

  @override
  State<_ChoiceMenuEntry<T>> createState() => _ChoiceMenuEntryState<T>();
}

class _ChoiceMenuEntryState<T> extends State<_ChoiceMenuEntry<T>> {
  bool _hovered = false;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    if (widget.autofocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          Scrollable.ensureVisible(
            context,
            alignment: 0.5,
            duration: Duration.zero,
          );
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final bool enabled = widget.item.enabled;
    final bool selected = widget.selected;
    final Duration animDuration = widget.disableAnimations
        ? Duration.zero
        : const Duration(milliseconds: 150);

    final Color backgroundColor = !enabled
        ? Colors.transparent
        : selected && (_hovered || _focused)
        ? Color.alphaBlend(
            colors.primary.withValues(alpha: 0.08),
            colors.secondaryContainer.withValues(alpha: 0.85),
          )
        : selected
        ? colors.secondaryContainer.withValues(alpha: 0.72)
        : _focused
        ? colors.primary.withValues(alpha: 0.10)
        : _hovered
        ? colors.onSurface.withValues(alpha: 0.06)
        : Colors.transparent;

    final TextStyle baseStyle =
        widget.textStyle ??
        theme.textTheme.bodyMedium ??
        const TextStyle(fontSize: 13.5);
    final Color foregroundColor = !enabled
        ? colors.onSurface.withValues(alpha: 0.38)
        : selected
        ? colors.onSecondaryContainer
        : colors.onSurface;
    final TextStyle effectiveTextStyle = baseStyle.copyWith(
      color: foregroundColor,
      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
    );

    return Semantics(
      selected: selected,
      enabled: enabled,
      button: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 1.5),
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            autofocus: widget.autofocus && enabled,
            canRequestFocus: enabled,
            borderRadius: BorderRadius.circular(8),
            onTap: enabled
                ? () => Navigator.of(context).pop(widget.index)
                : null,
            onHover: enabled
                ? (bool value) {
                    if (_hovered != value) {
                      setState(() => _hovered = value);
                    }
                  }
                : null,
            onFocusChange: enabled
                ? (bool value) {
                    if (_focused != value) {
                      setState(() => _focused = value);
                    }
                  }
                : null,
            hoverColor: Colors.transparent,
            focusColor: Colors.transparent,
            splashColor: colors.primary.withValues(alpha: 0.10),
            highlightColor: colors.primary.withValues(alpha: 0.06),
            child: AnimatedContainer(
              duration: animDuration,
              curve: Curves.easeOutCubic,
              constraints: const BoxConstraints(minHeight: 40),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: backgroundColor,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: _focused && enabled
                      ? colors.primary.withValues(alpha: 0.55)
                      : Colors.transparent,
                  width: 1.2,
                ),
              ),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Align(
                      alignment: widget.item.alignment,
                      child: DefaultTextStyle.merge(
                        style: effectiveTextStyle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        softWrap: false,
                        child: IconTheme.merge(
                          data: IconThemeData(size: 18, color: foregroundColor),
                          child: widget.item.child,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 18,
                    height: 18,
                    child: selected
                        ? Icon(
                            Icons.check_rounded,
                            size: 18,
                            color: enabled
                                ? colors.primary
                                : colors.onSurface.withValues(alpha: 0.38),
                          )
                        : null,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Smoothly expands, collapses, or transitions dependent option sections
/// without layout flicker while respecting [MediaQuery.disableAnimationsOf].
class ChoiceSectionTransition extends StatelessWidget {
  const ChoiceSectionTransition({
    super.key,
    required this.child,
    this.duration = const Duration(milliseconds: 180),
    this.alignment = Alignment.topCenter,
  });

  final Widget child;
  final Duration duration;
  final AlignmentGeometry alignment;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) {
      return child;
    }
    return AnimatedSize(
      duration: duration,
      reverseDuration: const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
      alignment: alignment,
      clipBehavior: Clip.hardEdge,
      child: AnimatedSwitcher(
        duration: duration,
        reverseDuration: Duration.zero,
        switchInCurve: Curves.easeOutCubic,
        layoutBuilder: (Widget? currentChild, List<Widget> previousChildren) {
          return currentChild ?? const SizedBox.shrink();
        },
        transitionBuilder: (Widget child, Animation<double> animation) {
          return FadeTransition(opacity: animation, child: child);
        },
        child: child,
      ),
    );
  }
}

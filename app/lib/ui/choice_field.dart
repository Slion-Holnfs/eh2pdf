import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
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
           return FieldBodyHitBoundary(child: state._buildField(field.context));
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
  final GlobalKey _triggerRowKey = GlobalKey();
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
    final bool disableAnimations = MediaQuery.disableAnimationsOf(context);
    final List<DropdownMenuItem<T>> snapshot = List<DropdownMenuItem<T>>.of(
      _items,
    );
    if (snapshot.isEmpty) {
      return;
    }

    const double edgeMargin = 8.0;
    final CapturedThemes capturedThemes = InheritedTheme.capture(
      from: context,
      to: navigator.context,
    );
    final TextDirection textDirection = Directionality.of(context);
    Rect? resolveAnchorRect() {
      final BuildContext? currentTriggerContext = _triggerKey.currentContext;
      final RenderObject? triggerObject = currentTriggerContext
          ?.findRenderObject();
      if (triggerObject is! RenderBox ||
          !triggerObject.attached ||
          !triggerObject.hasSize) {
        return null;
      }
      final bool hasOwnDecorator =
          currentTriggerContext?.widget is InputDecorator;
      final BuildContext? rowContext = hasOwnDecorator
          ? _triggerRowKey.currentContext
          : null;
      final RenderBox? rawContainerBox = rowContext == null
          ? null
          : InputDecorator.containerOf(rowContext);
      final RenderBox? containerBox =
          (rawContainerBox != null &&
              rawContainerBox.attached &&
              rawContainerBox.hasSize)
          ? rawContainerBox
          : null;
      final RenderBox anchorBox = containerBox ?? triggerObject;
      final RenderObject? overlayObject = navigator.overlay?.context
          .findRenderObject();
      if (overlayObject is! RenderBox || !overlayObject.attached) {
        return null;
      }
      final Rect anchorRect = MatrixUtils.transformRect(
        anchorBox.getTransformTo(overlayObject),
        anchorBox.paintBounds,
      );
      final RenderObject? decoratorObject = containerBox?.parent;
      if (decoratorObject == null || !decoratorObject.attached) {
        return anchorRect;
      }
      double top = anchorRect.top;
      decoratorObject.visitChildren((RenderObject child) {
        if (child == containerBox ||
            child is! RenderBox ||
            !child.attached ||
            !child.hasSize ||
            child.paintBounds.isEmpty) {
          return;
        }
        final Rect childBounds = MatrixUtils.transformRect(
          child.getTransformTo(overlayObject),
          child.paintBounds,
        );
        if (!childBounds.isEmpty &&
            childBounds.top.isFinite &&
            childBounds.top < top) {
          top = childBounds.top;
        }
      });
      return Rect.fromLTRB(
        anchorRect.left,
        top,
        anchorRect.right,
        anchorRect.bottom,
      );
    }

    final Rect initialAnchorRect =
        resolveAnchorRect() ??
        (button.localToGlobal(Offset.zero, ancestor: overlay) & button.size);
    final int currentIndex = snapshot.indexWhere(
      (DropdownMenuItem<T> item) => item.value == value,
    );
    final int initialFocusIndex =
        (currentIndex >= 0 && snapshot[currentIndex].enabled)
        ? currentIndex
        : snapshot.indexWhere((DropdownMenuItem<T> item) => item.enabled);

    if (_effectiveFocusNode.canRequestFocus) {
      _effectiveFocusNode.requestFocus();
    }
    setState(() => _isOpen = true);

    final ChoiceField<T> trigger = widget;
    int? pickedIndex;
    try {
      pickedIndex = await navigator.push<int>(
        RawDialogRoute<int>(
          barrierDismissible: true,
          barrierColor: Colors.transparent,
          barrierLabel: MaterialLocalizations.of(context)
              .modalBarrierDismissLabel,
          transitionDuration: disableAnimations
              ? Duration.zero
              : const Duration(milliseconds: 180),
          pageBuilder:
              (
                BuildContext routeContext,
                Animation<double> animation,
                Animation<double> secondaryAnimation,
              ) {
                return capturedThemes.wrap(
                  Directionality(
                    textDirection: textDirection,
                    child: _ChoiceMenuPopup<T>(
                      initialAnchorRect: initialAnchorRect,
                      resolveAnchorRect: resolveAnchorRect,
                      edgeMargin: edgeMargin,
                      isExpanded: trigger.isExpanded,
                      maxMenuHeight: trigger.menuMaxHeight ?? 320.0,
                      textDirection: textDirection,
                      items: snapshot,
                      currentIndex: currentIndex,
                      initialFocusIndex: initialFocusIndex,
                      disableAnimations: disableAnimations,
                      colors: colors,
                      textStyle: trigger.style,
                      menuPadding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 6,
                      ),
                      triggerMediaQuery: () => mounted
                          ? context
                                .getInheritedWidgetOfExactType<MediaQuery>()
                                ?.data
                          : null,
                    ),
                  ),
                );
              },
          transitionBuilder:
              (
                BuildContext routeContext,
                Animation<double> animation,
                Animation<double> secondaryAnimation,
                Widget child,
              ) {
                if (disableAnimations) {
                  return child;
                }
                return FadeTransition(
                  opacity: animation.drive(_ChoiceMenuLayoutDelegate.fadeTween),
                  child: child,
                );
              },
        ),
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
              heightFactor: 1.0,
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
      key: _triggerRowKey,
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

class _ChoiceMenuPopup<T> extends StatefulWidget {
  const _ChoiceMenuPopup({
    required this.initialAnchorRect,
    required this.resolveAnchorRect,
    required this.edgeMargin,
    required this.isExpanded,
    required this.maxMenuHeight,
    required this.textDirection,
    required this.items,
    required this.currentIndex,
    required this.initialFocusIndex,
    required this.disableAnimations,
    required this.colors,
    required this.textStyle,
    required this.menuPadding,
    required this.triggerMediaQuery,
  });

  final Rect initialAnchorRect;
  final Rect? Function() resolveAnchorRect;
  final double edgeMargin;
  final bool isExpanded;
  final double maxMenuHeight;
  final TextDirection textDirection;
  final List<DropdownMenuItem<T>> items;
  final int currentIndex;
  final int initialFocusIndex;
  final bool disableAnimations;
  final ColorScheme colors;
  final TextStyle? textStyle;
  final EdgeInsetsGeometry menuPadding;
  final MediaQueryData? Function() triggerMediaQuery;

  @override
  State<_ChoiceMenuPopup<T>> createState() => _ChoiceMenuPopupState<T>();
}

class _ChoiceMenuPopupState<T> extends State<_ChoiceMenuPopup<T>> {
  late Rect _anchorRect = widget.initialAnchorRect;
  bool _anchorSyncScheduled = false;

  void _scheduleAnchorProbe() {
    if (_anchorSyncScheduled || !mounted) {
      return;
    }
    _anchorSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _anchorSyncScheduled = false;
      if (!mounted) {
        return;
      }
      final Rect? nextRect = widget.resolveAnchorRect();
      if (nextRect != null && nextRect != _anchorRect) {
        setState(() => _anchorRect = nextRect);
      }
      _scheduleAnchorProbe();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scheduleAnchorProbe();
  }

  EdgeInsets _safeInsetsFrom(MediaQueryData data) {
    return EdgeInsets.fromLTRB(
      math.max(data.padding.left + data.viewInsets.left, data.viewPadding.left),
      math.max(data.padding.top + data.viewInsets.top, data.viewPadding.top),
      math.max(
        data.padding.right + data.viewInsets.right,
        data.viewPadding.right,
      ),
      math.max(
        data.padding.bottom + data.viewInsets.bottom,
        data.viewPadding.bottom,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final MediaQueryData routeMedia = MediaQuery.of(context);
    final MediaQueryData? triggerMedia = widget.triggerMediaQuery();
    final EdgeInsets routeInsets = _safeInsetsFrom(routeMedia);
    final EdgeInsets safeInsets;
    final MediaQueryData effectiveMedia;
    if (triggerMedia == null) {
      safeInsets = routeInsets;
      effectiveMedia = routeMedia;
    } else {
      final EdgeInsets triggerInsets = _safeInsetsFrom(triggerMedia);
      safeInsets = EdgeInsets.fromLTRB(
        math.max(routeInsets.left, triggerInsets.left),
        math.max(routeInsets.top, triggerInsets.top),
        math.max(routeInsets.right, triggerInsets.right),
        math.max(routeInsets.bottom, triggerInsets.bottom),
      );
      effectiveMedia = routeMedia.copyWith(
        textScaler: triggerMedia.textScaler,
        boldText: triggerMedia.boldText,
      );
    }

    return MediaQuery(
      data: effectiveMedia,
      child: CustomSingleChildLayout(
        delegate: _ChoiceMenuLayoutDelegate(
          anchorRect: _anchorRect,
          safeInsets: safeInsets,
          edgeMargin: widget.edgeMargin,
          isExpanded: widget.isExpanded,
          maxMenuHeight: widget.maxMenuHeight,
          textDirection: widget.textDirection,
        ),
        child: Material(
          type: MaterialType.card,
          color: widget.colors.surfaceContainer,
          surfaceTintColor: Colors.transparent,
          elevation: 6.0,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: const BorderRadius.all(Radius.circular(12.0)),
            side: BorderSide(color: widget.colors.outlineVariant),
          ),
          child: Semantics(
            scopesRoute: true,
            namesRoute: true,
            explicitChildNodes: true,
            label: MaterialLocalizations.of(context).popupMenuLabel,
            child: IntrinsicWidth(
              child: SingleChildScrollView(
                primary: false,
                padding: widget.menuPadding,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    for (int i = 0; i < widget.items.length; i++)
                      _ChoiceMenuEntry<T>(
                        index: i,
                        item: widget.items[i],
                        selected: i == widget.currentIndex,
                        autofocus: i == widget.initialFocusIndex,
                        disableAnimations: widget.disableAnimations,
                        textStyle: widget.textStyle,
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ChoiceMenuLayoutDelegate extends SingleChildLayoutDelegate {
  const _ChoiceMenuLayoutDelegate({
    required this.anchorRect,
    required this.safeInsets,
    required this.edgeMargin,
    required this.isExpanded,
    required this.maxMenuHeight,
    required this.textDirection,
  });

  static final Animatable<double> fadeTween = CurveTween(
    curve: Curves.easeOutCubic,
  );
  static const double _compactMinWidth = 168.0;
  static const double _compactMaxWidth = 280.0;

  final Rect anchorRect;
  final EdgeInsets safeInsets;
  final double edgeMargin;
  final bool isExpanded;
  final double maxMenuHeight;
  final TextDirection textDirection;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final Size size = constraints.biggest;
    final double safeLeft = safeInsets.left + edgeMargin;
    final double safeTop = safeInsets.top + edgeMargin;
    final double safeRight = size.width - safeInsets.right - edgeMargin;
    final double safeBottom = size.height - safeInsets.bottom - edgeMargin;
    final double availableWidth = math.max(0.0, safeRight - safeLeft);
    final double availableHeight = math.max(0.0, safeBottom - safeTop);

    final double minWidth;
    final double maxWidth;
    if (isExpanded) {
      final double width = math.min(anchorRect.width, availableWidth);
      minWidth = width;
      maxWidth = width;
    } else {
      minWidth = math.min(
        availableWidth,
        math.max(_compactMinWidth, anchorRect.width),
      );
      maxWidth = math.min(availableWidth, math.max(_compactMaxWidth, minWidth));
    }

    final double spaceBelow = math.max(
      0.0,
      safeBottom - math.max(anchorRect.bottom, safeTop),
    );
    final double spaceAbove = math.max(
      0.0,
      math.min(anchorRect.top, safeBottom) - safeTop,
    );
    final double bestSideSpace = math.max(spaceBelow, spaceAbove);
    final double maxHeight = math.max(
      0.0,
      math.min(
        maxMenuHeight,
        bestSideSpace > 0.0
            ? math.min(availableHeight, bestSideSpace)
            : availableHeight,
      ),
    );

    return BoxConstraints(
      minWidth: minWidth,
      maxWidth: maxWidth,
      minHeight: 0.0,
      maxHeight: maxHeight,
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final double safeLeft = safeInsets.left + edgeMargin;
    final double safeTop = safeInsets.top + edgeMargin;
    final double safeRight = size.width - safeInsets.right - edgeMargin;
    final double safeBottom = size.height - safeInsets.bottom - edgeMargin;

    final double rawX = textDirection == TextDirection.rtl
        ? anchorRect.right - childSize.width
        : anchorRect.left;
    final double maxX = math.max(safeLeft, safeRight - childSize.width);
    final double dx = rawX.clamp(safeLeft, maxX).toDouble();

    final double spaceBelow = math.max(
      0.0,
      safeBottom - math.max(anchorRect.bottom, safeTop),
    );
    final double spaceAbove = math.max(
      0.0,
      math.min(anchorRect.top, safeBottom) - safeTop,
    );
    final bool openAbove =
        childSize.height > spaceBelow + 0.01 && spaceAbove > spaceBelow;

    final double rawY = openAbove
        ? anchorRect.top - childSize.height
        : anchorRect.bottom;
    final double maxY = math.max(safeTop, safeBottom - childSize.height);
    final double dy = rawY.clamp(safeTop, maxY).toDouble();

    return Offset(dx, dy);
  }

  @override
  bool shouldRelayout(_ChoiceMenuLayoutDelegate oldDelegate) {
    return anchorRect != oldDelegate.anchorRect ||
        safeInsets != oldDelegate.safeInsets ||
        edgeMargin != oldDelegate.edgeMargin ||
        isExpanded != oldDelegate.isExpanded ||
        maxMenuHeight != oldDelegate.maxMenuHeight ||
        textDirection != oldDelegate.textDirection;
  }
}

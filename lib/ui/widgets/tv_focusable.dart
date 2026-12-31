import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../theme/cupo_theme.dart';

bool isTvActivateKey(LogicalKeyboardKey key) =>
    key == LogicalKeyboardKey.select ||
    key == LogicalKeyboardKey.enter ||
    key == LogicalKeyboardKey.numpadEnter ||
    key == LogicalKeyboardKey.space ||
    key == LogicalKeyboardKey.gameButtonA;

/// Tracks recent real directional-key / D-Pad navigation so focus changes from
/// window background->foreground switches, mouse exits, or Sliver recycling
/// never trigger `Scrollable.ensureVisible` or `autoSelectOnFocus` jumps.
abstract final class CupoFocusNavigationTracker {
  static const Duration activeWindow = Duration(milliseconds: 350);

  static final _ensuredTargetsThisFrame = <RenderObject>{};
  static bool _installed = false;
  static DateTime? _lastDirectionalAt;

  static bool _isDirectionalKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.arrowUp ||
      key == LogicalKeyboardKey.arrowDown ||
      key == LogicalKeyboardKey.arrowLeft ||
      key == LogicalKeyboardKey.arrowRight ||
      key == LogicalKeyboardKey.tab ||
      key == LogicalKeyboardKey.pageUp ||
      key == LogicalKeyboardKey.pageDown;

  static void ensureInitialized() {
    if (_installed) return;
    _installed = true;
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
  }

  static bool _handleHardwareKey(KeyEvent event) {
    recordKeyEvent(event);
    return false;
  }

  static void recordKeyEvent(KeyEvent event) {
    if ((event is KeyDownEvent || event is KeyRepeatEvent) &&
        _isDirectionalKey(event.logicalKey)) {
      _lastDirectionalAt = DateTime.now();
    }
  }

  static void markDirectionalNavigation() {
    _lastDirectionalAt = DateTime.now();
  }

  static void reset() {
    _ensuredTargetsThisFrame.clear();
    _lastDirectionalAt = null;
  }

  static bool get isRecentDirectionalNavigation {
    final ts = _lastDirectionalAt;
    if (ts == null) return false;
    return DateTime.now().difference(ts) <= activeWindow;
  }

  static bool _isNeverScrollable(ScrollPhysics? physics) {
    var current = physics;
    while (current != null) {
      if (current is NeverScrollableScrollPhysics) return true;
      current = current.parent;
    }
    return false;
  }

  static void ensureTargetVisible(
    BuildContext context, {
    double verticalAlignment = 0.42,
    Duration duration = const Duration(milliseconds: 220),
  }) {
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) return;
    if (!_ensuredTargetsThisFrame.add(renderObject)) return;
    if (_ensuredTargetsThisFrame.length == 1) {
      scheduleMicrotask(_ensuredTargetsThisFrame.clear);
    }
    RenderBox target = renderObject;
    RenderBox? innerVertical;
    var horizontal = false;
    var vertical = false;
    context.visitAncestorElements((element) {
      if (element is! StatefulElement || element.state is! ScrollableState) {
        return true;
      }
      final scroll = element.state as ScrollableState;
      final viewport = element.findRenderObject();
      if (viewport is! RenderBox || !viewport.hasSize) return true;
      final position = scroll.position;
      final axis = axisDirectionToAxis(scroll.axisDirection);
      if (!_isNeverScrollable(scroll.widget.physics) &&
          position.hasContentDimensions &&
          position.maxScrollExtent > 0) {
        final offset = target.localToGlobal(Offset.zero, ancestor: viewport);
        if (axis == Axis.horizontal && !horizontal) {
          horizontal = true;
          final left = offset.dx;
          final right = left + target.size.width;
          if (left < 16 || right > viewport.size.width - 16) {
            position.ensureVisible(
              target,
              alignmentPolicy: left < 16
                  ? ScrollPositionAlignmentPolicy.keepVisibleAtStart
                  : ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
              duration: duration,
              curve: Curves.easeOutCubic,
            );
          }
        } else if (axis == Axis.vertical && !vertical) {
          vertical = true;
          final height = viewport.size.height;
          final top = offset.dy;
          final bottom = top + target.size.height;
          if (top < height * 0.14 || bottom > height * 0.82) {
            // Resolve the outer viewport while revealing only the focused item.
            position.ensureVisible(
              innerVertical ?? target,
              targetRenderObject: target,
              alignment: verticalAlignment,
              duration: duration,
              curve: Curves.easeOutCubic,
            );
          }
        }
      }
      // Reveal the horizontal strip in its parent, using the parent's viewport.
      if (axis == Axis.horizontal) {
        target = viewport;
        innerVertical = null;
      } else if (!vertical) {
        innerVertical = viewport;
      }
      return !(horizontal && vertical);
    });
  }
}

/// Replace Flutter's immediate reveal with a single smooth D-Pad transition.
class CupoSmoothFocusTraversalPolicy extends ReadingOrderTraversalPolicy {
  CupoSmoothFocusTraversalPolicy() : super(requestFocusCallback: _request) {
    CupoFocusNavigationTracker.ensureInitialized();
  }

  static void _request(
    FocusNode node, {
    ScrollPositionAlignmentPolicy? alignmentPolicy,
    double? alignment,
    Duration? duration,
    Curve? curve,
  }) {
    node.requestFocus();
    // HardwareKeyboard handlers may run after the traversal shortcut.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = node.context;
      if (node.hasPrimaryFocus &&
          context != null &&
          CupoFocusNavigationTracker.isRecentDirectionalNavigation) {
        CupoFocusNavigationTracker.ensureTargetVisible(context);
      }
    });
  }
}

/// Unified TV/Desktop/Mobile focusable pill with crisp white D-Pad focus rim
/// and optional 120ms debounced focus-to-switch behavior (while keeping instant
/// tap/click/confirm responsiveness across mouse, touch, and TV remote).
class CupoFocusPill extends StatefulWidget {
  const CupoFocusPill({
    super.key,
    required this.label,
    required this.selected,
    required this.onSelect,
    this.autoSelectOnFocus = false,
    this.autoSelectDelay = const Duration(milliseconds: 120),
    this.showSelectedCheck = false,
    this.leading,
    this.trailing,
    this.focusNode,
    this.autofocus = false,
    this.onFocusChange,
    this.onKeyEvent,
    this.padding = const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
    this.borderRadius = 12,
    this.fontSize = 13,
    this.selectedColor = CupoColors.red,
    this.backgroundColor = CupoColors.surface,
  });

  final String label;
  final bool selected;
  final VoidCallback onSelect;
  final bool autoSelectOnFocus;
  final Duration autoSelectDelay;
  final bool showSelectedCheck;
  final Widget? leading;
  final Widget? trailing;
  final FocusNode? focusNode;
  final bool autofocus;
  final ValueChanged<bool>? onFocusChange;
  final KeyEventResult Function(FocusNode node, KeyEvent event)? onKeyEvent;
  final EdgeInsetsGeometry padding;
  final double borderRadius;
  final double fontSize;
  final Color selectedColor;
  final Color backgroundColor;

  @override
  State<CupoFocusPill> createState() => _CupoFocusPillState();
}

class _CupoFocusPillState extends State<CupoFocusPill> {
  Timer? _autoSelectTimer;
  bool _focused = false;
  bool _hovered = false;

  @override
  void initState() {
    super.initState();
    CupoFocusNavigationTracker.ensureInitialized();
  }

  @override
  void dispose() {
    _autoSelectTimer?.cancel();
    super.dispose();
  }

  void _activateNow() {
    _autoSelectTimer?.cancel();
    widget.onSelect();
  }

  void _handleFocusChange(bool focused) {
    if (_focused != focused) {
      setState(() => _focused = focused);
    }
    widget.onFocusChange?.call(focused);
    _autoSelectTimer?.cancel();
    if (!focused) return;

    // Only real keyboard/D-Pad navigation may auto-scroll or auto-select.
    // Window refocus, Sliver recycling, or mouse movement must preserve scroll.
    if (!CupoFocusNavigationTracker.isRecentDirectionalNavigation) {
      return;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_focused) return;
      CupoFocusNavigationTracker.ensureTargetVisible(
        context,
        verticalAlignment: 0.45,
        duration: const Duration(milliseconds: 140),
      );
    });

    if (widget.autoSelectOnFocus && !widget.selected) {
      _autoSelectTimer = Timer(widget.autoSelectDelay, () {
        if (!mounted || !_focused || widget.selected) return;
        widget.onSelect();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final bgColor = widget.selected
        ? widget.selectedColor
        : (_focused || _hovered
            ? CupoColors.surfaceElevated
            : widget.backgroundColor);

    final borderColor = _focused
        ? Colors.white.withValues(alpha: 0.98)
        : (widget.selected
            ? widget.selectedColor
            : (_hovered ? CupoColors.hairlineStrong : CupoColors.hairline));

    return Focus(
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      canRequestFocus: true,
      skipTraversal: false,
      onFocusChange: _handleFocusChange,
      onKeyEvent: (node, event) {
        CupoFocusNavigationTracker.recordKeyEvent(event);
        final customResult = widget.onKeyEvent?.call(node, event);
        if (customResult == KeyEventResult.handled) {
          return KeyEventResult.handled;
        }
        if (event is KeyDownEvent && isTvActivateKey(event.logicalKey)) {
          _activateNow();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) {
          if (!_hovered) setState(() => _hovered = true);
        },
        onExit: (_) {
          if (_hovered) setState(() => _hovered = false);
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _activateNow,
          child: AnimatedScale(
            scale: _focused ? 1.04 : 1.0,
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 150),
              curve: Curves.easeOutCubic,
              padding: widget.padding,
              decoration: BoxDecoration(
                color: bgColor,
                borderRadius: BorderRadius.circular(widget.borderRadius),
                border: Border.all(
                  color: borderColor,
                  width: _focused ? (widget.selected ? 2.4 : 2.0) : 1.0,
                ),
                boxShadow: _focused
                    ? [
                        BoxShadow(
                          color: Colors.white.withValues(alpha: 0.28),
                          blurRadius: 10,
                          spreadRadius: 0.5,
                        ),
                      ]
                    : const [],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.leading != null) ...[
                    widget.leading!,
                    const SizedBox(width: 6),
                  ] else if (widget.showSelectedCheck && widget.selected) ...[
                    const Icon(
                      Icons.check_rounded,
                      size: 13,
                      color: Colors.white,
                    ),
                    const SizedBox(width: 4),
                  ],
                  Text(
                    widget.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: widget.selected || _focused
                          ? Colors.white
                          : CupoColors.textPrimary,
                      fontSize: widget.fontSize,
                      fontWeight: widget.selected || _focused
                          ? FontWeight.w700
                          : FontWeight.w600,
                    ),
                  ),
                  if (widget.trailing != null) ...[
                    const SizedBox(width: 6),
                    widget.trailing!,
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Single-FocusNode interactive container for TV D-Pad cards/tiles/buttons.
/// Avoids double focus stops (Focus + InkWell) and always activates on tap or
/// TV Select/Enter/GameButtonA.
class CupoFocusableBox extends StatefulWidget {
  const CupoFocusableBox({
    super.key,
    required this.onTap,
    required this.builder,
    this.focusNode,
    this.autofocus = false,
    this.canRequestFocus = true,
    this.skipTraversal = false,
    this.ensureVisibleOnFocus = true,
    this.onFocusChange,
    this.onHoverChange,
    this.onLongPress,
    this.onKeyEvent,
  });

  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final Widget Function(BuildContext context, bool focused, bool hovered) builder;
  final FocusNode? focusNode;
  final bool autofocus;
  final bool canRequestFocus;
  final bool skipTraversal;
  final bool ensureVisibleOnFocus;
  final ValueChanged<bool>? onFocusChange;
  final ValueChanged<bool>? onHoverChange;
  final KeyEventResult Function(FocusNode node, KeyEvent event)? onKeyEvent;

  @override
  State<CupoFocusableBox> createState() => _CupoFocusableBoxState();
}

class _CupoFocusableBoxState extends State<CupoFocusableBox> {
  bool _focused = false;
  bool _hovered = false;

  @override
  void initState() {
    super.initState();
    CupoFocusNavigationTracker.ensureInitialized();
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      canRequestFocus: widget.canRequestFocus,
      skipTraversal: widget.skipTraversal,
      onFocusChange: (focused) {
        if (_focused != focused) setState(() => _focused = focused);
        if (focused &&
            widget.ensureVisibleOnFocus &&
            CupoFocusNavigationTracker.isRecentDirectionalNavigation) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || !_focused) return;
            CupoFocusNavigationTracker.ensureTargetVisible(
              context,
              verticalAlignment: 0.35,
              duration: const Duration(milliseconds: 160),
            );
          });
        }
        widget.onFocusChange?.call(focused);
      },
      onKeyEvent: (node, event) {
        CupoFocusNavigationTracker.recordKeyEvent(event);
        final customResult = widget.onKeyEvent?.call(node, event);
        if (customResult == KeyEventResult.handled) {
          return KeyEventResult.handled;
        }
        if (event is KeyDownEvent &&
            widget.onTap != null &&
            isTvActivateKey(event.logicalKey)) {
          widget.onTap!();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: MouseRegion(
        cursor: widget.onTap != null
            ? SystemMouseCursors.click
            : MouseCursor.defer,
        onEnter: (_) {
          if (!_hovered) setState(() => _hovered = true);
          widget.onHoverChange?.call(true);
        },
        onExit: (_) {
          if (_hovered) setState(() => _hovered = false);
          widget.onHoverChange?.call(false);
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          onLongPress: widget.onLongPress,
          child: widget.builder(context, _focused, _hovered),
        ),
      ),
    );
  }
}

/// Visual variants for [CupoTvActionButton].
enum CupoTvActionButtonVariant {
  primary,
  secondary,
  ghost,
}

/// High-contrast TV D-Pad / Desktop / Mobile action button backed by a single
/// [CupoFocusableBox] focus stop. Renders a crisp white focus rim, outer glow,
/// and subtle scale-up on TV focus while activating cleanly on tap, click, or
/// TV Select/Enter/Space/GameButtonA.
class CupoTvActionButton extends StatelessWidget {
  const CupoTvActionButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.variant = CupoTvActionButtonVariant.secondary,
    this.focusNode,
    this.autofocus = false,
    this.ensureVisibleOnFocus = false,
    this.onFocusChange,
    this.padding = const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final CupoTvActionButtonVariant variant;
  final FocusNode? focusNode;
  final bool autofocus;
  final bool ensureVisibleOnFocus;
  final ValueChanged<bool>? onFocusChange;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return CupoFocusableBox(
      focusNode: focusNode,
      autofocus: autofocus,
      canRequestFocus: onPressed != null,
      skipTraversal: onPressed == null,
      ensureVisibleOnFocus: ensureVisibleOnFocus,
      onFocusChange: onFocusChange,
      onTap: onPressed,
      builder: (_, focused, hovered) {
        final Color bgColor;
        final Color borderColor;
        final Color fgColor;

        switch (variant) {
          case CupoTvActionButtonVariant.primary:
            bgColor = focused || hovered ? CupoColors.redHover : CupoColors.red;
            borderColor = focused ? Colors.white : CupoColors.red;
            fgColor = Colors.white;
          case CupoTvActionButtonVariant.secondary:
            bgColor = focused
                ? Colors.white.withValues(alpha: 0.18)
                : (hovered
                    ? Colors.white.withValues(alpha: 0.10)
                    : CupoColors.surfaceElevated);
            borderColor = focused
                ? Colors.white
                : (hovered
                    ? Colors.white.withValues(alpha: 0.45)
                    : CupoColors.hairlineStrong);
            fgColor = focused ? Colors.white : CupoColors.textPrimary;
          case CupoTvActionButtonVariant.ghost:
            bgColor = focused
                ? Colors.white.withValues(alpha: 0.16)
                : (hovered
                    ? Colors.white.withValues(alpha: 0.08)
                    : Colors.transparent);
            borderColor = focused
                ? Colors.white
                : (hovered ? CupoColors.hairlineStrong : CupoColors.hairline);
            fgColor = focused ? Colors.white : CupoColors.textSecondary;
        }

        return AnimatedScale(
          scale: focused ? 1.04 : 1.0,
          duration: const Duration(milliseconds: 130),
          curve: Curves.easeOutCubic,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            padding: padding,
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: borderColor,
                width: focused ? 2.4 : 1.1,
              ),
              boxShadow: focused
                  ? [
                      BoxShadow(
                        color: Colors.white.withValues(alpha: 0.34),
                        blurRadius: 12,
                        spreadRadius: 0.5,
                      ),
                    ]
                  : const [],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 18, color: fgColor),
                  const SizedBox(width: 7),
                ],
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: fgColor,
                    fontSize: 13.5,
                    fontWeight: focused ||
                            variant == CupoTvActionButtonVariant.primary
                        ? FontWeight.w700
                        : FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// TV-friendly TextField wrapper: D-Pad traversal focuses the outer shell
/// without forcing Android TV's soft keyboard to pop up and trap arrow keys.
/// Pressing Select/Enter (or tapping/clicking on mobile/desktop) enters real
/// text editing; pressing Back/Escape or submitting exits editing cleanly.
class CupoTvTextField extends StatefulWidget {
  const CupoTvTextField({
    super.key,
    required this.controller,
    required this.decoration,
    this.onSubmitted,
    this.onChanged,
    this.textInputAction,
    this.style,
  });

  final TextEditingController controller;
  final InputDecoration decoration;
  final ValueChanged<String>? onSubmitted;
  final ValueChanged<String>? onChanged;
  final TextInputAction? textInputAction;
  final TextStyle? style;

  @override
  State<CupoTvTextField> createState() => _CupoTvTextFieldState();
}

class _CupoTvTextFieldState extends State<CupoTvTextField> {
  final FocusNode _outerFocus = FocusNode(debugLabel: 'CupoTvFieldOuter');
  final FocusNode _inputFocus = FocusNode(debugLabel: 'CupoTvFieldInput');
  bool _outerFocused = false;
  bool _editing = false;

  @override
  void initState() {
    super.initState();
    CupoFocusNavigationTracker.ensureInitialized();
    _inputFocus.addListener(_onInputFocusChanged);
  }

  @override
  void dispose() {
    _inputFocus.removeListener(_onInputFocusChanged);
    _inputFocus.dispose();
    _outerFocus.dispose();
    super.dispose();
  }

  void _onInputFocusChanged() {
    if (!_inputFocus.hasFocus && _editing && mounted) {
      setState(() => _editing = false);
    }
  }

  void _beginEditing() {
    if (!_editing) {
      setState(() => _editing = true);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _inputFocus.requestFocus();
    });
  }

  void _endEditing({bool restoreOuterFocus = true}) {
    if (_editing) {
      setState(() => _editing = false);
    }
    if (restoreOuterFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _outerFocus.requestFocus();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final highlighted = _outerFocused || _editing;
    return Focus(
      focusNode: _outerFocus,
      canRequestFocus: !_editing,
      skipTraversal: _editing,
      onFocusChange: (focused) {
        if (_outerFocused != focused) setState(() => _outerFocused = focused);
        if (focused && CupoFocusNavigationTracker.isRecentDirectionalNavigation) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || !_outerFocused) return;
            CupoFocusNavigationTracker.ensureTargetVisible(
              context,
              verticalAlignment: 0.35,
              duration: const Duration(milliseconds: 160),
            );
          });
        }
      },
      onKeyEvent: (_, event) {
        CupoFocusNavigationTracker.recordKeyEvent(event);
        if (event is KeyDownEvent &&
            !_editing &&
            isTvActivateKey(event.logicalKey)) {
          _beginEditing();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: _editing ? null : _beginEditing,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(13),
            border: Border.all(
              color: highlighted
                  ? Colors.white.withValues(alpha: 0.95)
                  : Colors.transparent,
              width: highlighted ? 1.8 : 0.0,
            ),
            boxShadow: highlighted
                ? [
                    BoxShadow(
                      color: Colors.white.withValues(alpha: 0.14),
                      blurRadius: 10,
                    ),
                  ]
                : const [],
          ),
          child: Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onKeyEvent: (_, event) {
              if (_editing &&
                  event is KeyDownEvent &&
                  (event.logicalKey == LogicalKeyboardKey.escape ||
                      event.logicalKey == LogicalKeyboardKey.goBack)) {
                _endEditing(restoreOuterFocus: true);
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
            child: IgnorePointer(
              ignoring: !_editing,
              child: TextField(
                controller: widget.controller,
                focusNode: _inputFocus,
                readOnly: !_editing,
                canRequestFocus: _editing,
                textInputAction: widget.textInputAction,
                style: widget.style ??
                    const TextStyle(color: CupoColors.textPrimary),
                decoration: widget.decoration,
                onChanged: widget.onChanged,
                onSubmitted: (value) {
                  widget.onSubmitted?.call(value);
                  _endEditing(restoreOuterFocus: true);
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

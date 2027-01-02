import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// The focused video owns its overlay, including while the controls are hidden.
class TvVideoFocus extends FocusNode {
  TvVideoFocus() : super(debugLabel: 'TV video');
}

bool isTv(BuildContext context) =>
    context.findAncestorWidgetOfExactType<TvNavigation>() != null;

/// One focus outline for the whole TV application, including menus and dialogs.
/// A translucent InkWell highlight alone is often invisible over a poster.
class TvNavigation extends StatefulWidget {
  const TvNavigation({super.key, required this.child});
  final Widget child;

  @override
  State<TvNavigation> createState() => _TvNavigationState();
}

class _TvNavigationState extends State<TvNavigation> {
  final _rect = ValueNotifier<Rect?>(null);
  bool _scheduled = false;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_update);
    FocusManager.instance.addEarlyKeyEventHandler(_leaveField);
  }

  // Single-line editors consume vertical arrows even after the TV IME closes.
  KeyEventResult _leaveField(KeyEvent event) {
    final direction = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => TraversalDirection.up,
      LogicalKeyboardKey.arrowDown => TraversalDirection.down,
      _ => null,
    };
    final node = FocusManager.instance.primaryFocus;
    if (direction == null ||
        event is KeyUpEvent ||
        node == null ||
        node.context?.findAncestorWidgetOfExactType<EditableText>()?.maxLines !=
            1) {
      return KeyEventResult.ignored;
    }
    return node.focusInDirection(direction)
        ? KeyEventResult.handled
        : KeyEventResult.ignored;
  }

  void _update() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted) return;
      final focus = FocusManager.instance.primaryFocus;
      final target = focus?.context;
      final box = target != null && target.mounted
          ? target.findRenderObject()
          : null;
      if (focus is FocusScopeNode ||
          focus is TvVideoFocus ||
          box is! RenderBox ||
          !box.attached ||
          !box.hasSize ||
          box.size.isEmpty) {
        _rect.value = null;
        return;
      }
      final route = ModalRoute.of(target!);
      if (route != null && !route.isCurrent) {
        _rect.value = null;
        return;
      }
      if (route?.animation?.isAnimating == true ||
          route?.secondaryAnimation?.isAnimating == true) {
        _update();
      }
      final origin = box.localToGlobal(
        Offset.zero,
        ancestor: context.findRenderObject(),
      );
      _rect.value = origin.isFinite ? origin & box.size : null;
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_update);
    FocusManager.instance.removeEarlyKeyEventHandler(_leaveField);
    _rect.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _update();
    return MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(navigationMode: NavigationMode.directional),
      child: NotificationListener<ScrollNotification>(
        onNotification: (_) {
          _update();
          return false;
        },
        child: Stack(
          fit: StackFit.expand,
          children: [
            widget.child,
            ValueListenableBuilder<Rect?>(
              valueListenable: _rect,
              builder: (_, rect, _) => rect == null
                  ? const SizedBox.shrink()
                  : Positioned.fromRect(
                      rect: rect.inflate(2),
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: const Color(0xffc5ff80),
                              width: 3,
                            ),
                          ),
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

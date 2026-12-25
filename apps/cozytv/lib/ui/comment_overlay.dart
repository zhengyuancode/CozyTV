import 'package:flutter/widgets.dart';

import '../engine/danmaku.dart';

typedef CozyCommentStyle = ({
  double size,
  double opacity,
  double area,
  double speed,
});

const defaultCommentStyle = (size: 18.0, opacity: 1.0, area: .5, speed: 1.0);

class _Line {
  _Line(this.painter, this.lane, this.left);
  final TextPainter painter;
  final int lane;
  double left;
}

/// Admit each timestamp once. A busy lane drops the new comment instead of
/// resurrecting it halfway across the screen when an earlier comment exits.
class CozyCommentFlow {
  final _lines = <_Line>[];
  int? _last;
  Size? _size;
  CozyCommentStyle? _style;

  @visibleForTesting
  List<double> get leftEdges => [for (final line in _lines) line.left];

  void clear() {
    for (final line in _lines) {
      line.painter.dispose();
    }
    _lines.clear();
    _last = null;
  }

  void advance(
    List<CozyComment> comments,
    int now,
    Size size,
    CozyCommentStyle style,
  ) {
    if (size != _size ||
        style.size != _style?.size ||
        style.area != _style?.area ||
        (_last != null && (now < _last! || now - _last! > 1200))) {
      clear();
    }
    _size = size;
    _style = style;
    final previous = _last ?? now - 300;
    _last = now;
    if (now == previous || size.isEmpty) return;
    final lanes = ((size.height * style.area - 8) ~/ (style.size + 8)).clamp(
      1,
      24,
    );
    final distance = (now - previous) * (size.width + 80) * style.speed / 7000;
    final busy = <int>{};
    _lines.removeWhere((line) {
      line.left -= distance;
      final right = line.left + line.painter.width;
      if (right <= 0) {
        line.painter.dispose();
        return true;
      }
      if (right + 24 > size.width) busy.add(line.lane);
      return false;
    });

    var low = 0;
    var high = comments.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (comments[mid].milliseconds <= previous) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    for (
      var index = low;
      index < comments.length && busy.length < lanes;
      index++
    ) {
      final comment = comments[index];
      if (comment.milliseconds > now) break;
      var lane = 0;
      while (busy.contains(lane)) {
        lane++;
      }
      busy.add(lane);
      final text = TextPainter(
        text: TextSpan(
          text: comment.text,
          style: TextStyle(
            color: const Color(0xffffffff),
            fontSize: style.size,
            height: 1.1,
            fontWeight: FontWeight.w600,
            shadows: const [Shadow(color: Color(0xff000000), blurRadius: 4)],
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      _lines.add(_Line(text, lane, size.width));
    }
  }

  void paint(Canvas canvas) {
    for (final line in _lines) {
      line.painter.paint(
        canvas,
        Offset(line.left, 8 + line.lane * (_style!.size + 8)),
      );
    }
  }
}

class CozyCommentOverlay extends StatefulWidget {
  const CozyCommentOverlay({
    super.key,
    required this.comments,
    required this.position,
    required this.style,
  });
  final List<CozyComment> comments;
  final int position;
  final CozyCommentStyle style;

  @override
  State<CozyCommentOverlay> createState() => _CozyCommentOverlayState();
}

class _CozyCommentOverlayState extends State<CozyCommentOverlay> {
  final _flow = CozyCommentFlow();
  int _clock = 0;
  @override
  void didUpdateWidget(CozyCommentOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    final delta = widget.position - oldWidget.position;
    if (delta < 0 || delta > 1200) {
      _clock++;
      _flow.clear();
    }
  }

  @override
  void dispose() {
    _flow.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ClipRect(
    child: Opacity(
      opacity: widget.style.opacity,
      child: RepaintBoundary(
        child: TweenAnimationBuilder<double>(
          key: ValueKey(_clock),
          tween: Tween(
            begin: widget.position.toDouble(),
            end: widget.position.toDouble(),
          ),
          duration: const Duration(milliseconds: 150),
          builder: (_, time, _) => CustomPaint(
            painter: _CommentPainter(
              _flow,
              widget.comments,
              time.round(),
              widget.style,
            ),
          ),
        ),
      ),
    ),
  );
}

class _CommentPainter extends CustomPainter {
  const _CommentPainter(this.flow, this.comments, this.position, this.style);
  final CozyCommentFlow flow;
  final List<CozyComment> comments;
  final int position;
  final CozyCommentStyle style;

  @override
  void paint(Canvas canvas, Size size) {
    flow.advance(comments, position, size, style);
    flow.paint(canvas);
  }

  @override
  bool shouldRepaint(_CommentPainter oldDelegate) =>
      oldDelegate.comments != comments ||
      oldDelegate.position != position ||
      oldDelegate.style != style ||
      oldDelegate.flow != flow;
}

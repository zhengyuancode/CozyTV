import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../engine/danmaku.dart';
import 'danmaku_settings.dart';

typedef _Flight = ({
  CozyComment comment,
  int lane,
  int start,
  int clearance,
  int end,
});

/// Schedule against the video clock. Measure only the current window, even
/// when seeking into a long episode with thousands of comments.
class DanmakuSchedule {
  DanmakuSchedule(
    List<CozyComment> comments, {
    required int lanes,
    required int density,
    required this.width,
    required this.measure,
    this.gap = 18,
  }) : _comments = comments,
       lanes = (lanes * density / 100).ceil() {
    // At most five short comments per row. Account for fractional rows
    // so density still works on screens that only fit one row.
    _minInterval = (crossingMs * this.lanes / (lanes * density / 100 * 5))
        .ceil();
  }

  // One viewport per nine seconds of *video*. Length affects the time a
  // tail remains on screen, never the velocity or the next cue's timestamp.
  static const crossingMs = 9000;
  static const maxTextFraction = .8;
  static const _historyMs = crossingMs * 2 + _spread;
  final int lanes;

  late final int _minInterval;
  final double width, gap;
  final double Function(String) measure;
  List<CozyComment> _comments;
  final _active = <_Flight>[];
  late final _last = List<_Flight?>.filled(lanes, null);
  int? _time;
  int _next = 0;
  int _indexOffset = 0;
  int _firstLane = 0;
  static const _spread = 800;

  static int _after(List<CozyComment> list, int time) {
    var start = 0;
    var end = list.length;
    while (start < end) {
      final mid = (start + end) ~/ 2;
      if (list[mid].milliseconds <= time) {
        start = mid + 1;
      } else {
        end = mid;
      }
    }
    return start;
  }

  // A sliding provider window can drop an old page and append the next one.
  // Keep the lanes of comments already on screen when their input is unchanged.
  void replaceComments(List<CozyComment> comments) {
    final time = _time;
    if (time != null) {
      final next = _after(comments, time);
      final cutoff = time - _historyMs;
      final count = _next - _after(_comments, cutoff);
      if (next - _after(comments, cutoff) != count) {
        _time = null;
      } else {
        for (var i = 1; i <= count; i++) {
          if (_comments[_next - i] != comments[next - i]) {
            _time = null;
            break;
          }
        }
      }
      // Preserve the starting row on rewind if a prefix was evicted.
      _indexOffset = (_indexOffset + _next - next) % lanes;
      _next = next;
    }
    _comments = comments;
  }

  void _add(CozyComment comment, int start) {
    var lane = -1;
    for (var j = 0; j < lanes; j++) {
      final i = (_firstLane + j) % lanes;
      final previous = _last[i];
      if (previous == null) {
        lane = i;
        break;
      }
      if (start - previous.start < previous.clearance) continue;
      if (lane < 0 || previous.start < _last[lane]!.start) lane = i;
    }
    if (lane < 0) return;
    // At a shared velocity, the initial gap remains constant. Only the
    // previous comment's tail has to clear the right edge before reuse.
    final w = measure(comment.text);
    final clearance = math.max(
      _minInterval,
      (crossingMs * (w + gap) / width).ceil(),
    );
    final flight = (
      comment: comment,
      lane: lane,
      start: start,
      clearance: clearance,
      end: start + crossingMs + (crossingMs * w / width).ceil(),
    );
    _last[lane] = flight;
    _active.add(flight);
  }

  // Stagger ties only. A burst must never move a different timestamp, even
  // when this frame spans multiple bursts (fast playback or dropped frames).
  void _scheduleTimestamp() {
    final t = _comments[_next].milliseconds;
    var end = _next + 1;
    while (end < _comments.length && _comments[end].milliseconds == t) {
      end++;
    }
    final window = end == _comments.length
        ? _spread
        : math.min(_spread, _comments[end].milliseconds - t);
    final count = math.min(lanes, end - _next);
    for (var i = 0; i < count; i++) {
      _add(_comments[_next + i], t + window * i ~/ lanes);
    }
    _next = end;
  }

  Iterable<({CozyComment comment, int lane, double left})> visible(
    int timeMs,
  ) sync* {
    final last = _time;
    if (last == null || timeMs < last || timeMs - last > crossingMs) {
      _active.clear();
      _last.fillRange(0, lanes, null);
      // Include long tails, plus a warm-up interval for occupied lanes.
      _next = _after(_comments, timeMs - _historyMs - crossingMs);
      _firstLane = (_indexOffset + _next) % lanes;
    }
    _time = timeMs;
    while (_next < _comments.length &&
        _comments[_next].milliseconds <= timeMs) {
      _scheduleTimestamp();
    }
    _active.removeWhere((entry) => entry.end <= timeMs);
    for (final entry in _active) {
      if (entry.start > timeMs) break;
      yield (
        comment: entry.comment,
        lane: entry.lane,
        left: width - width * (timeMs - entry.start) / crossingMs,
      );
    }
  }
}

class DanmakuOverlay extends StatelessWidget {
  const DanmakuOverlay({
    super.key,
    required this.settings,
    required this.comments,
    required this.positionMs,
  });
  final CozyDanmakuSettings settings;
  final List<CozyComment> comments;
  final ValueListenable<int> positionMs;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: positionMs,
    builder: (context, ms, _) => _Frame(
      timeMs: ms - settings.offsetMs,
      comments: comments,
      density: settings[DanmakuOption.density],
      font: settings[DanmakuOption.fontSize].toDouble(),
      opacity: settings[DanmakuOption.opacity] / 100,
      area: settings[DanmakuOption.area] / 100,
    ),
  );
}

class _Frame extends StatefulWidget {
  const _Frame({
    required this.timeMs,
    required this.comments,
    required this.density,
    required this.font,
    required this.opacity,
    required this.area,
  });
  final int timeMs, density;
  final double font, opacity, area;
  final List<CozyComment> comments;
  @override
  State<_Frame> createState() => _FrameState();
}

class _FrameState extends State<_Frame> {
  DanmakuSchedule? schedule;
  int? _laneLimit;
  final _texts = <String, TextPainter>{};

  void _clearTexts() {
    for (final text in _texts.values) {
      text.dispose();
    }
    _texts.clear();
  }

  @override
  void dispose() {
    _clearTexts();
    super.dispose();
  }

  @override
  void didUpdateWidget(_Frame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.font != widget.font || oldWidget.opacity != widget.opacity) {
      _clearTexts();
    }
    if (oldWidget.font != widget.font || oldWidget.density != widget.density) {
      schedule = null;
    } else if (oldWidget.comments != widget.comments) {
      schedule?.replaceComments(widget.comments);
    }
  }

  TextPainter _layout(String value) => _texts.putIfAbsent(value, () {
    final style = TextStyle(
      color: Colors.white.withValues(alpha: widget.opacity),
      fontSize: widget.font,
      height: 1.2,
      shadows: [
        Shadow(
          color: Colors.black.withValues(alpha: widget.opacity),
          blurRadius: 4,
        ),
      ],
    );
    return TextPainter(
      text: TextSpan(text: value, style: style),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout(maxWidth: schedule!.width * DanmakuSchedule.maxTextFraction);
  });

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      if (box.maxWidth <= 0 || box.maxHeight <= 0) {
        return const SizedBox.shrink();
      }
      final lanes = ((box.maxHeight * widget.area - 6) ~/ (widget.font * 1.4))
          .clamp(1, 48);
      if (schedule == null ||
          _laneLimit != lanes ||
          schedule!.width != box.maxWidth) {
        _clearTexts();
        _laneLimit = lanes;
        schedule = DanmakuSchedule(
          widget.comments,
          lanes: lanes,
          density: widget.density,
          width: box.maxWidth,
          gap: widget.font,
          measure: (s) => _layout(s).width,
        );
      }
      final painting = <({TextPainter text, Offset at})>[];
      final used = <String>{};
      for (final entry in schedule!.visible(widget.timeMs)) {
        final value = entry.comment.text;
        used.add(value);
        final text = _layout(value);
        painting.add((
          text: text,
          at: Offset(entry.left, 6 + entry.lane * widget.font * 1.4),
        ));
      }
      _texts.removeWhere((value, text) {
        if (used.contains(value)) return false;
        text.dispose();
        return true;
      });
      return RepaintBoundary(
        child: ClipRect(
          child: CustomPaint(
            size: box.biggest,
            painter: _CommentPainter(painting),
          ),
        ),
      );
    },
  );
}

class _CommentPainter extends CustomPainter {
  const _CommentPainter(this.painting);
  final List<({TextPainter text, Offset at})> painting;

  @override
  void paint(Canvas canvas, Size size) {
    for (final entry in painting) {
      entry.text.paint(canvas, entry.at);
    }
  }

  @override
  bool shouldRepaint(_CommentPainter oldDelegate) => true;
}

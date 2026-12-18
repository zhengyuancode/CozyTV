import 'dart:convert';

typedef CozyBreak = ({Duration start, Duration end, bool marked});

/// Only a complete VOD playlist gives us absolute seek offsets. A timestamp
/// discontinuity is a possible boundary, never sufficient to identify an ad.
class CozyBreaks {
  const CozyBreaks(this.total, this.ranges);
  static const empty = CozyBreaks(Duration.zero, []);
  final Duration total;
  final List<CozyBreak> ranges;

  CozyBreak? at(Duration position, Duration duration, {required bool reset}) {
    if (ranges.isEmpty || (duration - total).abs().inSeconds > 2) return null;
    for (final range in ranges) {
      if (position >= range.end) continue;
      final delta = position - range.start;
      if (range.marked &&
          (!delta.isNegative ||
              (reset && delta >= const Duration(seconds: -2)))) {
        return range;
      }
      if (!range.marked && reset && delta.abs() <= const Duration(seconds: 2)) {
        return range;
      }
    }
    return null;
  }

  static CozyBreaks parse(String text) {
    if (!text.startsWith('#EXTM3U') ||
        !text.contains('#EXT-X-ENDLIST') ||
        (!text.contains('#EXT-X-CUE-OUT') &&
            !text.contains('#EXT-X-DISCONTINUITY'))) {
      return empty;
    }
    final marked = <CozyBreak>[];
    final boundaries = <CozyBreak>[];
    var time = Duration.zero;
    Duration? segment;
    Duration? cue;
    Duration? cut;
    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line == '#EXT-X-ENDLIST') {
        if (segment != null || cue != null) return empty;
        return CozyBreaks(
          time,
          [...marked, ...boundaries]..removeWhere((item) => item.end >= time),
        );
      }
      if (line.startsWith('#EXTINF:')) {
        final seconds = double.tryParse(line.substring(8).split(',').first);
        if (segment != null ||
            seconds == null ||
            !seconds.isFinite ||
            seconds <= 0 ||
            seconds > 86400) {
          return empty;
        }
        segment = Duration(microseconds: (seconds * 1000000).round());
      } else if (!line.startsWith('#')) {
        if (segment == null) return empty;
        time += segment;
        segment = null;
      } else if (line == '#EXT-X-CUE-OUT' ||
          line.startsWith('#EXT-X-CUE-OUT:')) {
        if (cue != null) return empty;
        cue = time;
      } else if (line == '#EXT-X-CUE-IN') {
        if (cue != null && time > cue) {
          marked.add((start: cue, end: time, marked: true));
        }
        cue = null;
      } else if (line == '#EXT-X-DISCONTINUITY') {
        if (cut != null &&
            time - cut >= const Duration(seconds: 3) &&
            time - cut <= const Duration(minutes: 2)) {
          boundaries.add((start: cut, end: time, marked: false));
        }
        cut = time;
      }
    }
    return empty;
  }
}

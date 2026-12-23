/// All offsets are milliseconds added to the comment's original timestamp.
/// Positive means later. Zero-valued, missing skip ranges are not chapters.
class CozyTimeline {
  const CozyTimeline({
    this.durationMs,
    this.introEndMs,
    this.outroStartMs,
    this.outroLengthMs,
    this.startsWithIntro = false,
    this.offsetMs,
  });

  final int? durationMs;
  final int? introEndMs;
  final int? outroStartMs;
  final int? outroLengthMs;
  final bool startsWithIntro;
  final int? offsetMs;

  static int? _ms(Object? value, {int factor = 1, int min = 1}) {
    final n = double.tryParse('$value');
    if (n == null || !n.isFinite || n * factor < min || n * factor > 86400000) {
      return null;
    }
    return (n * factor).round();
  }

  factory CozyTimeline.fromMetadata(Map data) {
    final offset = _ms(data['offsetMs'], min: -180000);
    return CozyTimeline(
      durationMs: _ms(data['durationMs']),
      introEndMs: _ms(data['introEndMs']),
      outroStartMs: _ms(data['outroStartMs']),
      offsetMs: offset != null && offset.abs() <= 180000 ? offset : null,
    );
  }

  factory CozyTimeline.bilibili(Map episode) {
    final duration = _ms(episode['duration']);
    final skip = episode['skip'];
    (int, int)? range(String name) {
      if (skip is! Map || skip[name] is! Map) return null;
      final start = _ms(skip[name]['start'], factor: 1000, min: 0);
      final end = _ms(skip[name]['end'], factor: 1000);
      if (start == null ||
          end == null ||
          end <= start ||
          (duration != null && end > duration + 1000)) {
        return null;
      }
      return (start, end);
    }

    final op = range('op');
    final ed = range('ed');
    return CozyTimeline(
      durationMs: duration,
      introEndMs: op?.$2,
      startsWithIntro: op?.$1 == 0,
      outroStartMs: ed?.$1,
      outroLengthMs: ed == null ? null : ed.$2 - ed.$1,
    );
  }

  /// Read only labelled chapter boundaries. A generic "Chapter 1" is not an intro.
  factory CozyTimeline.chapters(
    int durationMs,
    List<({int at, String title})> chapters,
  ) {
    final openings = <int>{};
    final endings = <int>{};
    for (final (index, chapter) in chapters.indexed) {
      final title = chapter.title.trim().toLowerCase();
      if (chapter.at < 0 || chapter.at >= durationMs) continue;
      if (RegExp(r'^(正片|本篇|main feature|main program)$').hasMatch(title)) {
        openings.add(chapter.at);
      } else if (RegExp(r'^(op|opening|intro|opening credits|片头曲?|片頭曲?)$')
              .hasMatch(title) &&
          index + 1 < chapters.length) {
        final end = chapters[index + 1].at;
        if (end > chapter.at) openings.add(end);
      } else if (RegExp(r'^(ed|ending|outro|end credits|credits|片尾曲?)$')
          .hasMatch(title)) {
        endings.add(chapter.at);
      }
    }
    return CozyTimeline(
      durationMs: durationMs > 0 ? durationMs : null,
      introEndMs: openings.length == 1 ? openings.single : null,
      outroStartMs: endings.length == 1 ? endings.single : null,
    );
  }
}

typedef CozyCalibration = ({int offsetMs, String reason});

CozyCalibration calibrateDanmaku(CozyTimeline reference, CozyTimeline video) {
  CozyCalibration result(String reason, [int delta = 0]) =>
      (offsetMs: delta, reason: reason);
  if (reference.offsetMs case final offset?) {
    return result('采用片源时间偏移', offset);
  }
  final ref = reference.durationMs;
  final actual = video.durationMs;
  final diff = ref != null && actual != null ? actual - ref : null;
  if (diff != null && (diff.abs() > 180000 || diff.abs() > ref! * .15)) {
    return result('时长差异过大，请核对版本或集数');
  }
  int? anchor(int? source, int? target, {bool ending = false}) {
    if (source == null || target == null) return null;
    if (ending) {
      if (ref == null ||
          actual == null ||
          source < ref * .6 ||
          target < actual * .6 ||
          source >= ref ||
          target >= actual) {
        return null;
      }
    } else if (source > 600000 ||
        target > 600000 ||
        (ref != null && source >= ref) ||
        (actual != null && target >= actual)) {
      return null;
    }
    return target - source;
  }

  final intro = anchor(reference.introEndMs, video.introEndMs);
  final outro = anchor(
    reference.outroStartMs,
    video.outroStartMs,
    ending: true,
  );
  if (intro != null && outro != null && (intro - outro).abs() > 2000) {
    return result('片头和片尾偏差不一致，保留原时间');
  }
  if (intro != null && intro.abs() <= 180000) {
    return result(intro == 0 ? '正片起点一致' : '已按正片起点对齐', intro);
  }
  if (outro != null &&
      diff != null &&
      (diff - outro).abs() <= 1500 &&
      outro.abs() <= 180000) {
    return result('已按片尾标记和时长对齐', outro);
  }
  // No local chapters: only infer a removed opening if the entire opening
  // accounts for the gap, and removing the credits cannot explain the same gap.
  final opening = reference.introEndMs;
  final ending = reference.outroStartMs;
  final credits = reference.outroLengthMs;
  if (diff != null &&
      reference.startsWithIntro &&
      opening != null &&
      opening >= 15000 &&
      opening <= 180000 &&
      ending != null &&
      video.introEndMs == null &&
      video.outroStartMs == null &&
      ending > ref! * .6 &&
      ending > opening &&
      ref > ending &&
      credits != null &&
      (diff + credits).abs() > 5000 &&
      (diff + opening).abs() <= 1000 &&
      (diff + ref - ending).abs() > 5000) {
    return result('推测当前版本省略了片头', -opening);
  }
  if (diff == null) return result('缺少可比时间标记，保留原时间');
  if (diff.abs() <= 1500) return result('时长相近，保留原时间');
  return result('时长相差 ${(diff.abs() / 1000).toStringAsFixed(1)} 秒，无法确定剪辑位置');
}

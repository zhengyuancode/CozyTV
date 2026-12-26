enum DanmakuOption {
  density('密度', 10, 100, 10, 100, '%'),
  fontSize('字号', 12, 36, 1, 18, ''),
  opacity('不透明度', 10, 100, 5, 100, '%'),
  area('显示区域', 20, 100, 5, 45, '%');

  const DanmakuOption(
    this.label,
    this.min,
    this.max,
    this.step,
    this.initial,
    this.unit,
  );
  final String label;
  final int min, max, step, initial;
  final String unit;
}

/// Presentation only. Online permissions, source URLs and searches stay local.
typedef DanmakuStyle = ({
  int platforms,
  bool visible,
  bool automatic,
  bool manual,
  int density,
  int fontSize,
  int opacity,
  int area,
});

extension DanmakuStylePacket on DanmakuStyle {
  int operator [](DanmakuOption option) => switch (option) {
    DanmakuOption.density => density,
    DanmakuOption.fontSize => fontSize,
    DanmakuOption.opacity => opacity,
    DanmakuOption.area => area,
  };

  Map<String, Object> get packet => {
    'platforms': platforms,
    'visible': visible,
    'automatic': automatic,
    'manual': manual,
    for (final o in DanmakuOption.values) o.name: this[o],
  };

  static DanmakuStyle? parse(Object? data) {
    if (data is! Map<String, dynamic> ||
        data['visible'] is! bool ||
        data['automatic'] is! bool ||
        data['manual'] is! bool) {
      return null;
    }
    final platforms = data['platforms'] ?? 0;
    if (platforms is! int || platforms < 0 || platforms > 4095) return null;
    for (final o in DanmakuOption.values) {
      final value = data[o.name];
      if (value is! int || value < o.min || value > o.max) return null;
    }
    return (
      platforms: platforms,
      visible: data['visible'] as bool,
      automatic: data['automatic'] as bool,
      manual: data['manual'] as bool,
      density: data['density'] as int,
      fontSize: data['fontSize'] as int,
      opacity: data['opacity'] as int,
      area: data['area'] as int,
    );
  }
}

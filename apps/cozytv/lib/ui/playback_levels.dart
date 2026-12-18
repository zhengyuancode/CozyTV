import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Normalized system levels. Keep the player gain independent on iOS.
class CozyPlaybackLevels {
  static const _channel = MethodChannel('cozytv/playback_levels');
  final brightness = ValueNotifier(1.0);
  final volume = ValueNotifier(0.5);
  final error = ValueNotifier<String?>(null);
  // media_kit snapshots the two initial gesture values only when mounted.
  final baseline = ValueNotifier(0);
  bool _disposed = false;
  int _revision = 0;

  bool get system => defaultTargetPlatform == TargetPlatform.iOS && !kIsWeb;

  Future<void> read() async {
    if (!system || _disposed) return;
    final revision = ++_revision;
    try {
      final levels = await _channel.invokeMapMethod<String, double>('read');
      if (_disposed || revision != _revision || levels == null) return;
      brightness.value = (levels['brightness'] ?? brightness.value).clamp(0, 1);
      volume.value = (levels['volume'] ?? volume.value).clamp(0, 1);
      error.value = null;
      baseline.value++;
    } on PlatformException {
      if (!_disposed) error.value = '请在控制中心调整亮度和音量';
    }
  }

  Future<void> setLevel({required bool sound, required double value}) async {
    if (_disposed) return;
    final level = value.clamp(0.0, 1.0);
    final target = sound ? volume : brightness;
    target.value = level;
    if (!system) return;
    final revision = ++_revision;
    try {
      await _channel.invokeMethod<void>(sound ? 'volume' : 'brightness', level);
      if (!_disposed && revision == _revision) error.value = null;
    } on PlatformException {
      if (!_disposed && revision == _revision) {
        error.value = sound ? '当前输出设备请使用音量键调节' : '请在控制中心调节亮度';
      }
    }
  }

  void dispose() {
    _disposed = true;
    if (system) unawaited(_channel.invokeMethod<void>('release'));
    brightness.dispose();
    volume.dispose();
    baseline.dispose();
    error.dispose();
  }
}

/// Read fresh values on entering full screen and after using Control Center.
class CozySystemControls extends StatefulWidget {
  const CozySystemControls({
    super.key,
    required this.levels,
    required this.builder,
  });
  final CozyPlaybackLevels levels;
  final WidgetBuilder builder;
  @override
  State<CozySystemControls> createState() => _CozySystemControlsState();
}

class _CozySystemControlsState extends State<CozySystemControls> {
  late final AppLifecycleListener _listener;

  @override
  void initState() {
    super.initState();
    _listener = AppLifecycleListener(onResume: widget.levels.read);
    widget.levels.read();
  }

  @override
  void dispose() {
    _listener.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: widget.levels.baseline,
    builder: (context, revision, _) =>
        KeyedSubtree(key: ValueKey(revision), child: widget.builder(context)),
  );
}

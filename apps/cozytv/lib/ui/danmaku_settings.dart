import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../engine/danmaku_style.dart';
import '../engine/danmaku_sync.dart';

export '../engine/danmaku_style.dart';

class CozyDanmakuSettings extends ChangeNotifier {
  static const _name = 'cozytv.danmaku.';
  static const _history = '${_name}offsets';
  final _values = <DanmakuOption, int>{};
  SharedPreferences? _prefs;
  String _key = '';
  int? _manual;
  bool _auto = true;
  bool _visible = true;
  bool saveFailed = false;
  bool _disposed = false;
  CozyCalibration _calibration = (offsetMs: 0, reason: '');

  DanmakuStyle? _roomStyle;
  int localPlatforms = 0;
  int get roomPlatforms => _roomStyle?.platforms ?? 0;
  DanmakuStyle get style =>
      _roomStyle ??
      (
        platforms: localPlatforms,
        visible: visible,
        automatic: automatic,
        manual: manual,
        density: this[DanmakuOption.density],
        fontSize: this[DanmakuOption.fontSize],
        opacity: this[DanmakuOption.opacity],
        area: this[DanmakuOption.area],
      );
  int operator [](DanmakuOption option) =>
      _roomStyle?[option] ?? _values[option] ?? option.initial;
  bool get visible => _roomStyle?.visible ?? _visible;
  bool get automatic => _roomStyle?.automatic ?? _auto;
  int? _roomOffset;
  bool get following => _roomOffset != null;
  void followOffset(int? ms, {DanmakuStyle? style}) {
    if (_disposed || (_roomOffset == ms && _roomStyle == style)) return;
    _roomStyle = ms == null ? null : style;
    _roomOffset = ms;
    notifyListeners();
  }

  int get offsetMs =>
      _roomOffset ?? _manual ?? (_auto ? _calibration.offsetMs : 0);
  bool get manual => _roomStyle?.manual ?? (_manual != null);
  String get explanation => manual
      ? '已记住本集这条线路的调整'
      : _auto
      ? _calibration.reason
      : '使用弹幕原始时间';

  void init(SharedPreferences prefs) {
    if (_prefs != null) return;
    _prefs = prefs;
    _visible = prefs.getBool('${_name}visible') ?? true;
    _auto = prefs.getBool('${_name}auto') ?? true;
    for (final o in DanmakuOption.values) {
      final raw = prefs.getInt('$_name${o.name}') ?? o.initial;
      _values[o] = raw.clamp(o.min, o.max);
    }
    notifyListeners();
  }

  // Per-view override, without changing preferences for unrelated titles.
  void restore(Map snapshot) {
    final saved = DanmakuStylePacket.parse(snapshot['style']);
    if (saved == null || following) return;
    _visible = saved.visible;
    _auto = saved.automatic;
    final ms = snapshot['offset'];
    _manual = saved.manual && ms is int ? ms.clamp(-180000, 180000) : null;
    for (final o in DanmakuOption.values) {
      _values[o] = saved[o];
    }
    notifyListeners();
  }

  void bind(SharedPreferences prefs, List<String> identity) {
    init(prefs);
    // Never persist share links, signed URLs or local file names in preferences.
    _key = sha256.convert(utf8.encode(jsonEncode(identity))).toString();
    _manual = null;
    for (final entry in prefs.getStringList(_history) ?? const <String>[]) {
      if (entry.startsWith('$_key=')) {
        _manual = int.tryParse(entry.substring(_key.length + 1))
            ?.clamp(-180000, 180000);
        break;
      }
    }
    notifyListeners();
  }

  void calibrate(CozyTimeline reference, CozyTimeline video) {
    final result = calibrateDanmaku(reference, video);
    if (result == _calibration) return;
    _calibration = result;
    notifyListeners();
  }

  Future<void> _save(Future<bool>? operation) async {
    if (operation == null) return;
    var success = false;
    try {
      success = await operation;
    } catch (_) {
      // Keep the live controls usable even when device storage is unavailable.
    }
    if (!_disposed && saveFailed != !success) {
      saveFailed = !success;
      notifyListeners();
    }
  }

  void setVisible(bool value) {
    if (following) return;
    _visible = value;
    unawaited(_save(_prefs?.setBool('${_name}visible', value)));
    notifyListeners();
  }

  void setAutomatic(bool value) {
    if (following) return;
    _auto = value;
    unawaited(_save(_prefs?.setBool('${_name}auto', value)));
    notifyListeners();
  }

  void setOffset(int? value, {bool save = true}) {
    if (following) return;
    _manual = value?.clamp(-180000, 180000);
    if (save && _key.isNotEmpty) {
      final history = _prefs?.getStringList(_history) ?? [];
      final next = [
        if (_manual != null) '$_key=$_manual',
        ...history.where((entry) => !entry.startsWith('$_key=')),
      ];
      unawaited(
        _save(_prefs?.setStringList(_history, next.take(200).toList())),
      );
    }
    notifyListeners();
  }

  void setOption(DanmakuOption option, int value, {bool save = true}) {
    if (following) return;
    _values[option] = value.clamp(option.min, option.max);
    if (save) {
      unawaited(_save(_prefs?.setInt('$_name${option.name}', this[option])));
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class DanmakuSettingsPanel extends StatelessWidget {
  const DanmakuSettingsPanel({
    super.key,
    required this.settings,
    required this.hasComments,
  });
  final CozyDanmakuSettings settings;
  final bool hasComments;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: settings,
    builder: (context, _) {
      final ms = settings.offsetMs;
      final seconds = (ms.abs() / 1000).toStringAsFixed(ms % 100 == 0 ? 1 : 3);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('显示弹幕'),
            subtitle: const Text('滚动跟随视频进度，暂停和倍速同步生效'),
            value: settings.visible,
            onChanged: settings.following ? null : settings.setVisible,
          ),
          if (settings.following)
            Text(
              '${settings._roomStyle == null ? "弹幕时间" : "弹幕设置"}跟随房主 · ${settings.manual
                  ? "手动"
                  : settings.automatic
                  ? "自动校准"
                  : "原始时间"} · ${ms < 0 ? "提前" : "延后"} $seconds 秒',
            )
          else
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('自动校准时间'),
              subtitle: Text(
                hasComments ? settings.explanation : '加载弹幕后根据时间标记校准',
              ),
              value: settings.automatic,
              onChanged: settings.setAutomatic,
            ),
          if (hasComments && !settings.following) ...[
            const Divider(),
            Text(
              ms == 0 ? '时间偏移 0 秒' : '弹幕${ms > 0 ? "延后" : "提前"} $seconds 秒',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Slider(
              min: -180,
              max: 180,
              divisions: 720,
              value: ms / 1000,
              onChanged: (v) =>
                  settings.setOffset((v * 1000).round(), save: false),
              onChangeEnd: (v) => settings.setOffset((v * 1000).round()),
            ),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              children: [
                TextButton(
                  onPressed: ms <= -180000
                      ? null
                      : () => settings.setOffset(ms - 500),
                  child: const Text('提前 0.5 秒'),
                ),
                TextButton(
                  onPressed: ms >= 180000
                      ? null
                      : () => settings.setOffset(ms + 500),
                  child: const Text('延后 0.5 秒'),
                ),
                TextButton(
                  onPressed: settings.manual
                      ? () => settings.setOffset(null)
                      : null,
                  child: Text(settings.automatic ? '恢复自动' : '归零'),
                ),
              ],
            ),
          ],
          const Divider(),
          for (final option in DanmakuOption.values) ...[
            Row(
              children: [
                Text(option.label),
                const Spacer(),
                Text('${settings[option]}${option.unit}'),
              ],
            ),
            Slider(
              semanticFormatterCallback: (value) =>
                  '${option.label} ${value.round()}${option.unit}',
              min: option.min.toDouble(),
              max: option.max.toDouble(),
              divisions: (option.max - option.min) ~/ option.step,
              value: settings[option].toDouble(),
              onChanged: settings.following
                  ? null
                  : (v) => settings.setOption(option, v.round(), save: false),
              onChangeEnd: settings.following
                  ? null
                  : (v) => settings.setOption(option, v.round()),
            ),
          ],
          if (!settings.following)
            TextButton(
              onPressed: () {
                for (final o in DanmakuOption.values) {
                  settings.setOption(o, o.initial);
                }
              },
              child: const Text('恢复默认样式'),
            ),
          if (settings.saveFailed) const Text('设置仅本次生效，未能保存到设备'),
        ],
      );
    },
  );
}

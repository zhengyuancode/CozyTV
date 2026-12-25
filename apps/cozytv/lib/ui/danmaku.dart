import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import '../engine/models.dart';

import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../engine/danmaku.dart';
import 'buffering_indicator.dart';
import 'cozy_player.dart';
import 'comment_overlay.dart';
import 'seek_bar.dart';
import 'playback_levels.dart';
import 'tv_cast.dart';

class CozyDanmaku extends ChangeNotifier {
  CozyDanmakuClient? _client;
  final _levels = CozyPlaybackLevels();
  List<CozyLine> lines = const [];
  CozyEpisode? selected;
  void Function(CozyEpisode)? selectEpisode;
  List<({String label, bool selected, VoidCallback choose})> Function()?
  qualities;
  Future<double?> Function()? sampleRate;
  String? message;
  CozyPlayback? castMedia;
  bool _opening = false;

  void showOpening() {
    if (_disposed) return;
    _opening = true;
    castMedia = null;
    message = null;
    notifyListeners();
  }

  void showMessage(String? value) {
    if (_disposed) return;
    _opening = false;
    if (value != null) castMedia = null;
    message = value;
    notifyListeners();
  }

  int _request = 0;
  bool _disposed = false;
  bool enabled = true;
  bool loading = false;
  String? status;
  String _title = '';
  String _episode = '';
  String _year = '';
  StreamSubscription<int>? _positions;
  Player? _player;
  OnlineComments? _track;

  void follow(CozyPlayer player) {
    _player = player;
    _positions?.cancel();
    _positions = player.stream.position
        .map(
          (time) => player.interruption.value?.pinned == true
              ? player.state.position.inSeconds
              : time.inSeconds,
        )
        .distinct()
        .listen((seconds) {
          if (enabled) unawaited(_updateWindow(Duration(seconds: seconds)));
        });
  }

  Future<void> _updateWindow(Duration time) async {
    final track = _track;
    if (track == null || !track.segmented) return;
    if (await track.update(time) && !_disposed && identical(track, _track)) {
      comments = track.items;
      notifyListeners();
    }
  }

  List<CozyComment> comments = const [];

  void reset(String title, String episode, {String year = ''}) {
    _client?.close();
    _client = null;
    _year = year;
    _track = null;
    _request++;
    _supplied = null;
    _inline = null;
    _title = title;
    _episode = episode;

    comments = const [];
    status = null;
    loading = false;
    notifyListeners();
  }

  static const _onlineKey = 'cozytv.onlineComments';
  bool _online = false;
  Uri? _supplied;
  String? _inline;

  Future<void> load({Uri? supplied, String? inline}) async {
    if (_disposed) return;
    _client?.close();
    final client = _client = CozyDanmakuClient();
    _supplied = supplied;
    _inline = inline;
    final request = ++_request;
    loading = true;
    _track = null;
    comments = const [];
    status = null;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_request != request) return;
      _online = prefs.getBool(_onlineKey) ?? false;
      if (inline != null) {
        try {
          comments = parseCozyDanmaku(inline);
        } catch (_) {
          status = '片源内嵌弹幕格式无效';
        }
      }
      if (comments.isEmpty && supplied != null) {
        try {
          final result = await client.read(supplied);
          if (_request != request) return;
          comments = result;
        } catch (_) {
          if (_request != request) return;
          status = '片源弹幕加载失败';
        }
      }
      if (comments.isEmpty && _online) {
        final result = await client.match(
          _title,
          _episode,
          year: _year,
          position: _player?.state.position ?? Duration.zero,
        );
        if (_request != request) return;
        _track = result;
        comments = result?.items ?? const [];
        if (result != null) {
          unawaited(_updateWindow(_player?.state.position ?? Duration.zero));
        }
        status = '未匹配到同名同集弹幕';
      }
      status ??= '本集暂无片源弹幕';
    } catch (_) {
      if (_request == request) status = '联网弹幕暂不可用';
    } finally {
      if (_request == request) {
        loading = false;
        notifyListeners();
      }
    }
  }

  Future<void> _setOnline(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_onlineKey, enabled);
    if (!_disposed) await load(supplied: _supplied, inline: _inline);
  }

  static const _styleKey = 'cozytv.commentStyle.v1';
  var _style = defaultCommentStyle;
  bool _changed = false;

  CozyDanmaku() {
    unawaited(_restoreStyle());
  }

  Future<void> _restoreStyle() async {
    final prefs = await SharedPreferences.getInstance();
    if (_disposed || _changed) return;
    final values = prefs.getStringList(_styleKey);
    if (values == null || values.length != 5) return;
    double read(int index, double fallback, double min, double max) {
      final v = double.tryParse(values[index]);
      return v != null && v.isFinite ? v.clamp(min, max) : fallback;
    }

    enabled = values[0] != 'false';
    _style = (
      size: read(1, 18, 12, 36),
      opacity: read(2, 1, .2, 1),
      area: read(3, .5, .25, 1),
      speed: read(4, 1, .5, 2),
    );
    notifyListeners();
  }

  Future<void> _saveStyle() async {
    _changed = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_styleKey, [
      '$enabled',
      '${_style.size}',
      '${_style.opacity}',
      '${_style.area}',
      '${_style.speed}',
    ]);
  }

  void _updateStyle({
    double? size,
    double? opacity,
    double? area,
    double? speed,
  }) {
    _changed = true;
    _style = (
      size: size ?? _style.size,
      opacity: opacity ?? _style.opacity,
      area: area ?? _style.area,
      speed: speed ?? _style.speed,
    );
    notifyListeners();
  }

  Widget settingsButton() => Builder(
    builder: (context) => TextButton.icon(
      onPressed: () => _commentPanel(context),
      icon: const Icon(Icons.tune, size: 18),
      label: const Text('弹幕设置'),
    ),
  );

  Widget _control(
    String name,
    String label,
    double value,
    double min,
    double max,
    int divisions,
    ValueChanged<double> change,
  ) => Column(
    children: [
      Row(
        children: [
          Expanded(child: Text(name)),
          Text(label),
        ],
      ),
      Slider(
        value: value,
        min: min,
        max: max,
        divisions: divisions,
        label: label,
        onChanged: change,
        onChangeEnd: (_) => unawaited(_saveStyle()),
      ),
    ],
  );

  void _commentPanel(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (dialog) => SafeArea(
        child: Align(
          alignment: Alignment.centerRight,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 350),
            padding: const EdgeInsets.all(12),
            child: Material(
              borderRadius: BorderRadius.circular(22),
              color: const Color(0xf51a201e),
              child: ListenableBuilder(
                listenable: this,
                builder: (_, _) => ListView(
                  padding: const EdgeInsets.all(18),
                  children: [
                    Row(
                      children: [
                        const Expanded(
                          child: Text(
                            '弹幕设置',
                            style: TextStyle(
                              fontSize: 19,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: '关闭弹幕设置',
                          onPressed: () => Navigator.pop(dialog),
                          icon: const Icon(Icons.close),
                        ),
                      ],
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('显示弹幕'),
                      subtitle: Text(
                        loading
                            ? '正在加载弹幕…'
                            : comments.isEmpty
                            ? status ?? '等待播放'
                            : '${_track?.source ?? "片源"} · ${comments.length} 条',
                      ),
                      value: enabled,
                      onChanged: (_) => _toggle(),
                    ),
                    const SizedBox(height: 8),
                    _control(
                      '字号',
                      '${_style.size.round()}',
                      _style.size,
                      12,
                      36,
                      12,
                      (v) => _updateStyle(size: v),
                    ),
                    _control(
                      '不透明度',
                      '${(_style.opacity * 100).round()}%',
                      _style.opacity,
                      .2,
                      1,
                      16,
                      (v) => _updateStyle(opacity: v),
                    ),
                    _control(
                      '滚动速度',
                      '${_style.speed.toStringAsFixed(2)}×',
                      _style.speed,
                      .5,
                      2,
                      6,
                      (v) => _updateStyle(speed: v),
                    ),
                    _control(
                      '显示区域',
                      '顶部 ${(_style.area * 100).round()}%',
                      _style.area,
                      .25,
                      1,
                      3,
                      (v) => _updateStyle(area: v),
                    ),
                    TextButton(
                      onPressed: () {
                        _style = defaultCommentStyle;
                        unawaited(_saveStyle());
                        notifyListeners();
                      },
                      child: const Text('恢复默认样式'),
                    ),
                    const Divider(),
                    onlineSwitch(),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _toggle() {
    enabled = !enabled;
    unawaited(_saveStyle());
    if (enabled) {
      unawaited(_updateWindow(_player?.state.position ?? Duration.zero));
    }
    notifyListeners();
  }

  void _panel(BuildContext context, Player player, {bool episodes = false}) {
    if (!episodes) _levels.read();
    showDialog<void>(
      context: context,
      builder: (ctx) {
        final options = qualities?.call() ?? [];
        return SafeArea(
          child: Align(
            alignment: Alignment.centerRight,
            child: Container(
              constraints: const BoxConstraints(maxWidth: 350),
              padding: const EdgeInsets.all(12),
              child: Material(
                color: const Color(0xf51a201e),
                borderRadius: BorderRadius.circular(22),
                child: ListView(
                  padding: const EdgeInsets.all(18),
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            episodes ? '选集与线路' : '播放设置',
                            style: const TextStyle(
                              fontSize: 19,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        IconButton(
                          onPressed: () => Navigator.pop(ctx),
                          icon: const Icon(Icons.close),
                        ),
                      ],
                    ),
                    if (episodes)
                      for (final line in lines) ...[
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          child: Text(line.name),
                        ),
                        Wrap(
                          spacing: 7,
                          runSpacing: 6,
                          children: [
                            for (final ep in line.episodes)
                              ChoiceChip(
                                label: Text(ep.name),
                                selected: selected == ep,
                                onSelected: (_) {
                                  Navigator.pop(ctx);
                                  if (selected != ep) selectEpisode?.call(ep);
                                },
                              ),
                          ],
                        ),
                      ]
                    else ...[
                      Text(_levels.system ? '屏幕亮度' : '视频亮度'),
                      ValueListenableBuilder<double>(
                        valueListenable: _levels.brightness,
                        builder: (_, v, _) => Slider(
                          value: v,
                          onChanged: (v) =>
                              _levels.setLevel(sound: false, value: v),
                        ),
                      ),
                      if (_levels.system) ...[
                        const Text('设备音量'),
                        const Padding(
                          padding: EdgeInsets.fromLTRB(16, 10, 16, 0),
                          child: SizedBox(
                            height: 44,
                            child: UiKitView(viewType: 'cozytv/volume_control'),
                          ),
                        ),
                        ValueListenableBuilder<String?>(
                          valueListenable: _levels.error,
                          builder: (_, text, _) => text == null
                              ? const SizedBox.shrink()
                              : Text(text),
                        ),
                      ] else ...[
                        const Text('播放音量'),
                        StreamBuilder<double>(
                          stream: player.stream.volume,
                          initialData: player.state.volume,
                          builder: (_, v) => Slider(
                            value: (v.data ?? 100).clamp(0.0, 100.0),
                            max: 100,
                            onChanged: player.setVolume,
                          ),
                        ),
                      ],
                      const Text('播放速度'),
                      Wrap(
                        spacing: 6,
                        children: [
                          for (final rate in [0.75, 1.0, 1.25, 1.5, 2.0])
                            ChoiceChip(
                              label: Text('$rate×'),
                              selected: player.state.rate == rate,
                              onSelected: (_) {
                                player.setRate(rate);
                                Navigator.pop(ctx);
                              },
                            ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      button(active: true, inSettings: true),
                      settingsButton(),
                      const SizedBox(height: 14),
                      const Text('清晰度'),
                      if (options.isEmpty)
                        const Text(
                          '当前线路仅提供一个版本',
                          style: TextStyle(color: Colors.white60),
                        ),
                      for (final option in options)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(option.label),
                          trailing: option.selected
                              ? const Icon(Icons.check)
                              : null,
                          onTap: () {
                            Navigator.pop(ctx);
                            if (!option.selected) option.choose();
                          },
                        ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    ).whenComplete(() {
      if (!episodes && !_disposed) _levels.read();
    });
  }

  Widget controls(VideoState state, CozyPlayer player) =>
      ValueListenableBuilder(
        valueListenable: player.interruption,
        builder: (context, item, _) => Stack(
          fit: StackFit.expand,
          children: [
            if (!_levels.system)
              IgnorePointer(
                child: ValueListenableBuilder<double>(
                  valueListenable: _levels.brightness,
                  builder: (_, value, _) => ColoredBox(
                    color: Colors.black.withValues(alpha: (1 - value) * .85),
                  ),
                ),
              ),
            if (item?.pinned != true)
              IgnorePointer(
                child: ListenableBuilder(
                  listenable: this,
                  builder: (context, _) => !enabled || comments.isEmpty
                      ? const SizedBox.shrink()
                      : StreamBuilder<Duration>(
                          stream: player.stream.position,
                          initialData: player.state.position,
                          builder: (context, position) => CozyCommentOverlay(
                            comments: comments,
                            position: position.data!.inMilliseconds,
                            style: _style,
                          ),
                        ),
                ),
              ),
            IgnorePointer(
              child: ListenableBuilder(
                listenable: this,
                builder: (context, _) =>
                    (_opening || message != null) && isFullscreen(context)
                    ? Center(
                        child: Container(
                          padding: const EdgeInsets.all(12),
                          color: Colors.black87,
                          child: _opening
                              ? CozyBufferingIndicator(
                                  sample:
                                      sampleRate ?? () => cozyCacheRate(player),
                                )
                              : Text(message!, textAlign: TextAlign.center),
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
            ),
            Material(
              type: MaterialType.transparency,
              child: _levels.system && isFullscreen(state.context)
                  ? CozySystemControls(
                      levels: _levels,
                      builder: (_) => _videoControls(state, player),
                    )
                  : _videoControls(state, player),
            ),
            if (item != null)
              Positioned(
                bottom: 54,
                right: 10,
                left: 10,
                child: SafeArea(
                  top: false,
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: CozyBreakActions(player: player, item: item),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );

  Widget _videoControls(VideoState state, CozyPlayer player) {
    Widget indicator(BuildContext context) => ListenableBuilder(
      listenable: this,
      builder: (_, _) => _opening || message != null
          ? const SizedBox.shrink()
          : CozyBufferingIndicator(
              sample: sampleRate ?? () => cozyCacheRate(player),
            ),
    );
    final heading = Expanded(
      child: ListenableBuilder(
        listenable: this,
        builder: (_, _) => Text(
          [
            _title,
            if (_episode.isNotEmpty && _episode != _title) _episode,
          ].join(' · '),
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 15,
            fontWeight: FontWeight.w600,
            shadows: [Shadow(blurRadius: 6)],
          ),
        ),
      ),
    );
    final actions = Material(
      type: MaterialType.transparency,
      child: Builder(
        builder: (ctx) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListenableBuilder(
              listenable: this,
              builder: (_, _) => TvCastButton(player: player, media: castMedia),
            ),
            ListenableBuilder(
              listenable: this,
              builder: (_, _) => IconButton(
                tooltip: enabled ? '关闭弹幕' : '开启弹幕',
                onPressed: _toggle,
                icon: Text(
                  '弹',
                  style: TextStyle(
                    color: enabled ? const Color(0xffcae99f) : Colors.white70,
                    fontWeight: FontWeight.bold,
                    fontSize: 18,
                    decoration: enabled ? null : TextDecoration.lineThrough,
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: '弹幕设置',
              onPressed: () => _commentPanel(ctx),
              icon: const Icon(Icons.subtitles_outlined, color: Colors.white),
            ),
            if (lines.isNotEmpty)
              TextButton(
                onPressed: () => _panel(ctx, player, episodes: true),
                child: const Text('选集', style: TextStyle(color: Colors.white)),
              ),
            IconButton(
              tooltip: '播放设置',
              onPressed: () => _panel(ctx, player),
              icon: const Icon(Icons.tune, color: Colors.white),
            ),
          ],
        ),
      ),
    );
    final top = <Widget>[
      Expanded(
        child: LayoutBuilder(
          builder: (_, bounds) => Row(
            children: [
              heading,
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: bounds.maxWidth),
                child: FittedBox(fit: BoxFit.scaleDown, child: actions),
              ),
            ],
          ),
        ),
      ),
    ];
    final fullscreenTop = <Widget>[
      Builder(
        builder: (context) => IconButton(
          tooltip: '退出全屏',
          icon: const Icon(Icons.arrow_back_ios_new, color: Colors.white),
          onPressed: () => exitFullscreen(context),
        ),
      ),
      ...top,
    ];
    final item = player.interruption.value;
    final hold = item != null && item.pinned ? item : null;
    final pinnedTime = hold == null
        ? null
        : Text(
            '${cozyTime(hold.anchor)} / ${cozyTime(hold.total)}',
            style: const TextStyle(color: Colors.white, fontSize: 12),
          );
    final timeline = Expanded(
      child: CozySeekBar(player: player, hold: hold),
    );
    switch (Theme.of(state.context).platform) {
      case TargetPlatform.macOS:
      case TargetPlatform.windows:
      case TargetPlatform.linux:
        final buttons = [
          const MaterialDesktopPlayOrPauseButton(),
          const MaterialDesktopVolumeButton(),
          pinnedTime ?? const MaterialDesktopPositionIndicator(),
          timeline,
          const MaterialDesktopFullscreenButton(),
        ];
        return MaterialDesktopVideoControlsTheme(
          normal: kDefaultMaterialDesktopVideoControlsThemeData.copyWith(
            topButtonBar: top,
            displaySeekBar: false,
            bufferingIndicatorBuilder: indicator,
            bottomButtonBar: buttons,
          ),
          fullscreen: kDefaultMaterialDesktopVideoControlsThemeDataFullscreen
              .copyWith(
                displaySeekBar: false,
                bufferingIndicatorBuilder: indicator,
                topButtonBar: fullscreenTop,
                bottomButtonBar: buttons,
              ),
          child: MaterialDesktopVideoControls(state),
        );
      case TargetPlatform.android:
      case TargetPlatform.iOS:
        final buttons = [
          pinnedTime ?? const MaterialPositionIndicator(),
          timeline,
          const MaterialFullscreenButton(),
        ];
        return MaterialVideoControlsTheme(
          normal: kDefaultMaterialVideoControlsThemeData.copyWith(
            topButtonBar: top,
            displaySeekBar: false,
            bufferingIndicatorBuilder: indicator,
            bottomButtonBar: buttons,
          ),
          fullscreen: kDefaultMaterialVideoControlsThemeDataFullscreen.copyWith(
            backdropColor: const Color(0x55000000),
            initialBrightness: _levels.brightness.value,
            onBrightnessChanged: (v) =>
                _levels.setLevel(sound: false, value: v),
            initialVolume: _levels.system
                ? _levels.volume.value
                : (player.state.volume / 100).clamp(0.0, 1.0),
            onVolumeChanged: (v) => _levels.system
                ? _levels.setLevel(sound: true, value: v)
                : player.setVolume(v * 100),
            bottomButtonBarMargin: const EdgeInsets.fromLTRB(16, 0, 8, 8),
            primaryButtonBar: [
              IconButton(
                onPressed: () => player.seek(
                  player.state.position - const Duration(seconds: 10),
                ),
                icon: const Icon(
                  Icons.replay_10,
                  color: Colors.white,
                  size: 30,
                ),
              ),
              const SizedBox(width: 24),
              const MaterialPlayOrPauseButton(iconSize: 54),
              const SizedBox(width: 24),
              IconButton(
                onPressed: () => player.seek(
                  player.state.position + const Duration(seconds: 10),
                ),
                icon: const Icon(
                  Icons.forward_10,
                  color: Colors.white,
                  size: 30,
                ),
              ),
            ],
            topButtonBar: fullscreenTop,
            displaySeekBar: false,
            bufferingIndicatorBuilder: indicator,
            bottomButtonBar: buttons,
          ),
          child: MaterialVideoControls(state),
        );
      default:
        return AdaptiveVideoControls(state);
    }
  }

  Widget onlineSwitch() => ListenableBuilder(
    listenable: this,
    builder: (_, _) => SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: const Text('联网匹配弹幕'),
      subtitle: const Text(
        '片源没有弹幕时，向 360 影视搜索片名，匹配腾讯视频、爱奇艺或优酷的同集弹幕，未找到时再查哔哩哔哩。',
      ),
      value: _online,
      onChanged: _setOnline,
    ),
  );

  Widget button({required bool active, bool inSettings = false}) =>
      ListenableBuilder(
        listenable: this,
        builder: (context, _) => comments.isEmpty && _track == null
            ? Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(loading ? '正在加载弹幕…' : status ?? '等待播放'),
                  if (active &&
                      !loading &&
                      status != null &&
                      (!inSettings || _online))
                    TextButton(
                      onPressed: () async {
                        if (!_online) {
                          final agree = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => AlertDialog(
                              title: const Text('开启联网匹配弹幕？'),
                              content: const Text(
                                '片源没有弹幕时，将片名发给 360 影视搜索，按集匹配腾讯视频、爱奇艺或优酷的弹幕。未找到时再查哔哩哔哩。不会发送播放地址或网盘账号。可在播放设置中关闭。',
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(ctx, false),
                                  child: const Text('取消'),
                                ),
                                FilledButton(
                                  onPressed: () => Navigator.pop(ctx, true),
                                  child: const Text('开启'),
                                ),
                              ],
                            ),
                          );
                          if (agree == true) await _setOnline(true);
                        } else {
                          await load(supplied: _supplied, inline: _inline);
                        }
                      },
                      child: Text(_online ? '重试弹幕' : '联网匹配弹幕'),
                    ),
                ],
              )
            : FilterChip(
                label: Text(
                  _track?.segmented == true
                      ? '${_track!.source}弹幕 · 分段加载'
                      : '${_track?.source ?? "片源"}弹幕 · ${comments.length}',
                ),
                selected: enabled,
                onSelected: active ? (_) => _toggle() : null,
              ),
      );

  @override
  void dispose() {
    _disposed = true;
    _request++;
    _positions?.cancel();
    _levels.dispose();
    _client?.close();
    super.dispose();
  }
}

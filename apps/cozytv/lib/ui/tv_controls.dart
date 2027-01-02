import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'cozy_player.dart';
import 'seek_bar.dart';
import 'tv_navigation.dart';

/// Only the focused video owns transport keys. A dialog above it must keep
/// its own directional navigation and the system handles Back and volume.
class TvControls extends StatefulWidget {
  const TvControls({
    super.key,
    required this.player,
    required this.title,
    required this.actions,
    required this.indicator,
  });
  final Player player;
  final String title;
  final Map<String, VoidCallback> actions;
  final WidgetBuilder indicator;

  @override
  State<TvControls> createState() => _TvControlsState();
}

class _TvControlsState extends State<TvControls> {
  Timer? _hide;
  bool _visible = true;
  final _focus = TvVideoFocus();

  @override
  void initState() {
    super.initState();
    _reveal();
  }

  void _reveal() {
    if (!_visible) setState(() => _visible = true);
    _hide?.cancel();
    _hide = Timer(const Duration(seconds: 5), () {
      if (mounted && widget.player.state.playing) {
        setState(() => _visible = false);
      }
    });
  }

  @override
  void dispose() {
    _hide?.cancel();
    _commit?.cancel();
    _feedback?.cancel();
    _focus.dispose();
    super.dispose();
  }

  int _index = 1;
  Duration? _preview;
  Timer? _commit;
  Timer? _feedback;

  void _dismiss() {
    _hide?.cancel();
    _feedback?.cancel();
    setState(() {
      _visible = false;
      _preview = null;
    });
  }

  // On slow TV decoders a seek per repeat can reopen the stream faster
  // than it can buffer. Preview locally, then commit the last target.
  void _scrub(bool forward, bool repeat) {
    final player = widget.player;
    final end = player.state.duration.inMilliseconds;
    if (end <= 0) return;
    final position =
        _preview ??
        (player is CozyPlayer
            ? player.retryPosition
            : player.programmePosition);
    final step = repeat ? 5000 : 10000;
    final target = Duration(
      milliseconds: (position.inMilliseconds + (forward ? step : -step)).clamp(
        0,
        end,
      ),
    );
    _feedback?.cancel();
    _commit?.cancel();
    setState(() => _preview = target);
    _commit = Timer(const Duration(milliseconds: 220), () {
      unawaited(player.seek(target));
      _feedback = Timer(const Duration(milliseconds: 800), () {
        if (mounted) setState(() => _preview = null);
      });
    });
  }

  void _seek(int seconds) {
    final player = widget.player;
    final end = player.state.duration.inMilliseconds;
    if (end <= 0) return;
    final position = player is CozyPlayer
        ? player.retryPosition
        : player.programmePosition;
    final ms = position.inMilliseconds + seconds * 1000;
    unawaited(player.seek(Duration(milliseconds: ms.clamp(0, end))));
  }

  List<(IconData, String, VoidCallback)> _buttons(bool playing) {
    final full = isFullscreen(context);
    return [
      (Icons.replay_10_rounded, '快退', () => _seek(-10)),
      (
        playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
        playing ? '暂停' : '播放',
        widget.player.playOrPause,
      ),
      (Icons.forward_10_rounded, '快进', () => _seek(10)),
      (
        full ? Icons.fullscreen_exit_rounded : Icons.fullscreen_rounded,
        full ? '退出全屏' : '全屏',
        () {
          if (!full) {
            unawaited(toggleFullscreen(context));
            return;
          }
          _dismiss();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && isFullscreen(context)) {
              unawaited(toggleFullscreen(context));
            }
          });
        },
      ),
      for (final action in widget.actions.entries)
        (
          switch (action.key) {
            '选集与线路' => Icons.video_library_outlined,
            '弹幕设置' => Icons.subtitles_outlined,
            '一起看' => Icons.people_outline,
            _ => Icons.tune_rounded,
          },
          switch (action.key) {
            '选集与线路' => '选集',
            '弹幕设置' => '弹幕',
            '播放设置' => '设置',
            _ => action.key,
          },
          action.value,
        ),
    ];
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final repeat = event is KeyRepeatEvent;
    final player = widget.player;
    final buttons = _buttons(player.state.playing);
    final hidden = !_visible;
    switch (key) {
      case LogicalKeyboardKey.arrowLeft:
      case LogicalKeyboardKey.arrowRight:
        if (hidden && isFullscreen(context)) {
          _scrub(key == LogicalKeyboardKey.arrowRight, repeat);
          return KeyEventResult.handled;
        }
        if (!hidden) {
          final step = key == LogicalKeyboardKey.arrowLeft ? -1 : 1;
          setState(() => _index = (_index + step).clamp(0, buttons.length - 1));
        }
      case LogicalKeyboardKey.arrowUp:
      case LogicalKeyboardKey.arrowDown:
        if (!hidden && !isFullscreen(context)) return KeyEventResult.ignored;
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
      case LogicalKeyboardKey.select:
      case LogicalKeyboardKey.gameButtonA:
        if (!repeat && !hidden) {
          buttons[_index.clamp(0, buttons.length - 1)].$3();
        }
      case LogicalKeyboardKey.contextMenu:
        setState(() => _index = 4.clamp(0, buttons.length - 1));
      case LogicalKeyboardKey.mediaRewind:
      case LogicalKeyboardKey.mediaFastForward:
        _seek(key == LogicalKeyboardKey.mediaRewind ? -10 : 10);
      case LogicalKeyboardKey.space:
      case LogicalKeyboardKey.mediaPlayPause:
        if (!repeat) unawaited(player.playOrPause());
      case LogicalKeyboardKey.mediaPlay:
        if (!repeat) unawaited(player.play());
      case LogicalKeyboardKey.mediaPause:
        if (!repeat) unawaited(player.pause());
      default:
        return KeyEventResult.ignored;
    }
    if (!hidden && !_visible) {
      return KeyEventResult.handled;
    }
    _reveal();
    return KeyEventResult.handled;
  }

  Widget _toolbar(bool playing) {
    final buttons = _buttons(playing);
    return LayoutBuilder(
      builder: (context, box) {
        final compact = box.maxWidth < 620;
        return Row(
          children: [
            for (final (i, button) in buttons.indexed)
              Expanded(
                child: Builder(
                  builder: (context) {
                    final active =
                        _focus.hasFocus &&
                        i == _index.clamp(0, buttons.length - 1);
                    final color = active
                        ? const Color(0xff112009)
                        : Colors.white;
                    return Semantics(
                      button: true,
                      selected: active,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () {
                          _focus.requestFocus();
                          setState(() => _index = i);
                          _reveal();
                          button.$3();
                        },
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 110),
                          margin: EdgeInsets.symmetric(
                            horizontal: compact ? 2 : 4,
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 3,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: active
                                ? const Color(0xffc5ff80)
                                : const Color(0x25ffffff),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                button.$1,
                                color: color,
                                size: compact ? 23 : 28,
                              ),
                              FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  button.$2,
                                  style: TextStyle(
                                    color: color,
                                    fontSize: compact ? 13 : 15,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    final full = isFullscreen(context);
    return PopScope(
      canPop: !full || !_visible,
      onPopInvokedWithResult: (popped, _) {
        if (popped || !full) return;
        if (_visible) {
          _dismiss();
        } else {
          unawaited(toggleFullscreen(context));
        }
      },
      child: Focus(
        focusNode: _focus,
        autofocus: true,
        onKeyEvent: _key,
        onFocusChange: (focused) {
          if (mounted) setState(() {});
          if (focused) _reveal();
        },
        child: StreamBuilder<bool>(
          stream: player.stream.playing,
          initialData: player.state.playing,
          builder: (context, playing) => Stack(
            fit: StackFit.expand,
            children: [
              StreamBuilder<bool>(
                stream: player.stream.buffering,
                initialData: player.state.buffering,
                builder: (context, buffering) => buffering.data == true
                    ? Center(child: widget.indicator(context))
                    : const SizedBox.shrink(),
              ),
              if (!_visible && _preview != null)
                Center(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: const Color(0xe0111714),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 22,
                        vertical: 14,
                      ),
                      child: Text(
                        '${_time(_preview)}  /  ${_time(player.state.duration)}',
                        style: const TextStyle(
                          color: Color(0xffc5ff80),
                          fontSize: 22,
                        ),
                      ),
                    ),
                  ),
                ),
              if (_visible || (!full && playing.data != true))
                Align(
                  alignment: Alignment.bottomCenter,
                  child: DecoratedBox(
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Color(0x00111614),
                          Color(0xc0080c0a),
                          Color(0xfa080c0a),
                        ],
                        stops: [0, .32, 1],
                      ),
                    ),

                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 28, 12, 12),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  widget.title,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w600,
                                    shadows: [Shadow(blurRadius: 5)],
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              StreamBuilder<Duration>(
                                stream: player.programmePositions,
                                initialData: player.programmePosition,
                                builder: (_, frame) => Text(
                                  '${_time(frame.data)} / ${_time(player.state.duration)}',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    shadows: [Shadow(blurRadius: 5)],
                                  ),
                                ),
                              ),
                            ],
                          ),
                          SizedBox(
                            height: 30,
                            child: ExcludeFocus(
                              child: CozySeekBar(player: player),
                            ),
                          ),
                          _toolbar(playing.data == true),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  String _time(Duration? value) =>
      (value ?? Duration.zero).toString().split('.').first;
}

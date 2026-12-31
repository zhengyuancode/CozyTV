import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'cozy_player.dart';
import 'seek_bar.dart';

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
  final _focus = FocusNode(debugLabel: 'TV video');

  @override
  void initState() {
    super.initState();
    _reveal();
  }

  void _reveal() {
    if (!_visible) setState(() => _visible = true);
    _hide?.cancel();
    _hide = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _visible = false);
    });
  }

  @override
  void dispose() {
    _hide?.cancel();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _options() async {
    final full = isFullscreen(context);
    final commands = <String, VoidCallback>{
      ...widget.actions,
      full ? '退出全屏' : '全屏播放': () => toggleFullscreen(context),
      if (!full)
        '浏览下方内容': () => _focus.focusInDirection(TraversalDirection.down),
      if (!full)
        '返回顶部工具栏': () => _focus.focusInDirection(TraversalDirection.up),
    };
    final choice = await showDialog<String>(
      context: context,
      builder: (dialog) => SimpleDialog(
        title: const Text('播放菜单'),
        children: [
          for (final name in commands.keys)
            ListTile(
              autofocus: name == commands.keys.first,
              title: Text(name),
              onTap: () => Navigator.pop(dialog, name),
            ),
        ],
      ),
    );
    if (mounted && choice != null) commands[choice]?.call();
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final player = widget.player;
    final repeat = event is KeyRepeatEvent;
    switch (key) {
      case LogicalKeyboardKey.arrowLeft:
      case LogicalKeyboardKey.arrowRight:
      case LogicalKeyboardKey.mediaRewind:
      case LogicalKeyboardKey.mediaFastForward:
        final forward =
            key == LogicalKeyboardKey.arrowRight ||
            key == LogicalKeyboardKey.mediaFastForward;
        final end = player.state.duration.inMilliseconds;
        if (end > 0) {
          final position = player is CozyPlayer
              ? player.retryPosition
              : player.programmePosition;
          final ms = position.inMilliseconds + (forward ? 10000 : -10000);
          unawaited(player.seek(Duration(milliseconds: ms.clamp(0, end))));
        }
      case LogicalKeyboardKey.select:
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
      case LogicalKeyboardKey.gameButtonA:
      case LogicalKeyboardKey.space:
      case LogicalKeyboardKey.mediaPlayPause:
        if (!repeat) unawaited(player.playOrPause());
      case LogicalKeyboardKey.mediaPlay:
        if (!repeat) unawaited(player.play());
      case LogicalKeyboardKey.mediaPause:
        if (!repeat) unawaited(player.pause());
      case LogicalKeyboardKey.arrowUp:
      case LogicalKeyboardKey.contextMenu:
        if (!repeat) unawaited(_options());
      case LogicalKeyboardKey.arrowDown:
        if (!repeat) unawaited(toggleFullscreen(context));
      default:
        return KeyEventResult.ignored;
    }
    _reveal();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: _key,
      onFocusChange: (focused) {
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
            if (_visible || playing.data != true)
              Align(
                alignment: Alignment.bottomCenter,
                child: ColoredBox(
                  color: const Color(0xd9111714),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 22,
                      vertical: 12,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Icon(
                              playing.data == true
                                  ? Icons.pause
                                  : Icons.play_arrow,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                widget.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            StreamBuilder<Duration>(
                              stream: player.programmePositions,
                              initialData: player.programmePosition,
                              builder: (_, frame) => Text(
                                '${_time(frame.data)} / ${_time(player.state.duration)}',
                              ),
                            ),
                          ],
                        ),
                        ExcludeFocus(child: CozySeekBar(player: player)),
                        Text(
                          '确定  播放 / 暂停      ← →  快退 / 快进 10 秒      ↑  菜单      ↓  ${isFullscreen(context) ? "退出全屏" : "全屏"}',
                          style: const TextStyle(color: Color(0xffc5ff80)),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  String _time(Duration? value) =>
      (value ?? Duration.zero).toString().split('.').first;
}

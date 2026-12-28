import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import 'cozy_player.dart';

class CozySeekBar extends StatefulWidget {
  const CozySeekBar({super.key, required this.player});

  final Player player;

  @override
  State<CozySeekBar> createState() => _CozySeekBarState();
}

class _CozySeekBarState extends State<CozySeekBar> {
  double? _dragPosition;
  bool _seeking = false;
  int _commitId = 0;

  Future<void> _commit(double fraction, Duration duration) async {
    if (duration <= Duration.zero) return;
    final id = ++_commitId;
    final target = Duration(
      milliseconds: (duration.inMilliseconds * fraction).round().clamp(
        0,
        duration.inMilliseconds,
      ),
    );
    setState(() => _seeking = true);
    try {
      await widget.player.seek(target);
    } catch (_) {
      if (!mounted || id != _commitId) return;
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(const SnackBar(content: Text('无法跳转到该位置，请稍后重试')));
    } finally {
      if (mounted && id == _commitId) {
        setState(() {
          _seeking = false;
          _dragPosition = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<Duration>(
    key: ObjectKey(widget.player),
    stream: widget.player.stream.duration,
    initialData: widget.player.state.duration,
    builder: (context, total) {
      final duration = total.data ?? Duration.zero;
      final milliseconds = duration.inMilliseconds;
      return StreamBuilder<Duration>(
        stream: widget.player.programmePositions,
        initialData: widget.player.programmePosition,
        builder: (context, progress) {
          final position = progress.data?.inMilliseconds ?? 0;
          final value = milliseconds <= 0
              ? 0.0
              : (_dragPosition ?? position / milliseconds).clamp(0.0, 1.0);
          final enabled = milliseconds > 0 && (!_seeking || widget.player is CozyPlayer);
          return StreamBuilder<Duration>(
            stream: widget.player.stream.buffer,
            initialData: widget.player.state.buffer,
            builder: (context, cache) {
              // mpv reports an absolute end timestamp, including while paused.
              final end = cache.data?.inMilliseconds ?? 0;
              final buffered =
                  milliseconds > 0 &&
                      end > position &&
                      _dragPosition == null &&
                      !_seeking
                  ? (end / milliseconds).clamp(0.0, 1.0)
                  : null;
              // media_kit's fullscreen Material is from flutter/material.dart.
              // This Slider needs the matching material_ui ancestor.
              return Material(
                type: MaterialType.transparency,
                child: SliderTheme(
                  data: SliderTheme.of(context)
                      .copyWith(showValueIndicator: ShowValueIndicator.onDrag),
                  child: Slider(
                    value: value,
                    secondaryTrackValue: buffered,
                    activeColor: const Color(0xffb6e681),
                    secondaryActiveColor: const Color(0xffb0b5b5),
                    inactiveColor: const Color(0xff414545),
                    label: Duration(
                      milliseconds: (milliseconds * value).round(),
                    ).toString().split('.').first,
                    semanticFormatterCallback: (fraction) {
                      final seconds = (duration.inSeconds * fraction).round();
                      return '${seconds ~/ 60} 分 ${seconds % 60} 秒';
                    },
                    onChangeStart: enabled ? (_) => _commitId++ : null,
                    onChanged: enabled
                        ? (fraction) => setState(() => _dragPosition = fraction)
                        : null,
                    onChangeEnd: enabled
                        ? (fraction) => _commit(fraction, duration)
                        : null,
                  ),
                ),
              );
            },
          );
        },
      );
    },
  );
}

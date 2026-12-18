import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import 'cozy_player.dart';

String cozyTime(Duration time) {
  final clock = time.toString().split('.').first;
  return time.inHours == 0 ? clock.substring(2) : clock;
}

class CozyBreakActions extends StatelessWidget {
  const CozyBreakActions({super.key, required this.player, required this.item});
  final CozyPlayer player;
  final CozyInterruption item;

  @override
  Widget build(BuildContext context) {
    final range = item.range;
    final target = range?.end ?? item.anchor + const Duration(seconds: 15);
    final time = cozyTime(item.anchor);
    const style = TextStyle(color: Colors.white, fontSize: 13);
    return Material(
      color: Colors.black87,
      borderRadius: BorderRadius.circular(24),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!item.canSeek)
            Padding(
              padding: const EdgeInsets.only(left: 14),
              child: Text('正片 $time · 等待恢复', style: style),
            )
          else ...[
            if (item.pinned)
              TextButton(
                onPressed: () => player.seek(item.anchor),
                child: Text('回到 $time', style: style),
              ),
            if (target < item.total)
              TextButton(
                onPressed: () => player.seek(target),
                child: Text(
                  range == null
                      ? '从这里 +15 秒'
                      : range.marked
                      ? '跳过广告'
                      : '跳至 ${cozyTime(target)}',
                  style: style.copyWith(color: const Color(0xffcae99f)),
                ),
              ),
          ],
          IconButton(
            tooltip: '关闭提示并跟随当前进度',
            onPressed: player.dismissInterruption,
            icon: const Icon(Icons.close, color: Colors.white70, size: 17),
          ),
        ],
      ),
    );
  }
}

class CozySeekBar extends StatefulWidget {
  const CozySeekBar({super.key, required this.player, this.hold});

  final Player player;
  final CozyInterruption? hold;

  @override
  State<CozySeekBar> createState() => _CozySeekBarState();
}

class _CozySeekBarState extends State<CozySeekBar> {
  double? _dragPosition;
  bool _seeking = false;

  Future<void> _commit(double fraction, Duration duration) async {
    if (_seeking || duration <= Duration.zero) return;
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
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(const SnackBar(content: Text('无法跳转到该位置，请稍后重试')));
    } finally {
      if (mounted) {
        setState(() {
          _seeking = false;
          _dragPosition = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<Duration>(
    stream: widget.player.stream.duration,
    initialData: widget.player.state.duration,
    builder: (context, total) {
      final duration = widget.hold?.total ?? total.data ?? Duration.zero;
      final milliseconds = duration.inMilliseconds;
      return StreamBuilder<Duration>(
        stream: widget.player.stream.position,
        initialData: widget.player.state.position,
        builder: (context, progress) {
          final position =
              widget.hold?.anchor.inMilliseconds ??
              progress.data?.inMilliseconds ??
              0;
          final value = milliseconds <= 0
              ? 0.0
              : (_dragPosition ?? position / milliseconds).clamp(0.0, 1.0);
          final enabled =
              milliseconds > 0 && !_seeking && widget.hold?.canSeek != false;
          // media_kit's fullscreen Material is from flutter/material.dart.
          // This Slider needs the matching material_ui ancestor.
          return Material(
            type: MaterialType.transparency,
            child: SliderTheme(
              data: SliderTheme.of(context)
                  .copyWith(showValueIndicator: ShowValueIndicator.onDrag),
              child: Slider(
                value: value,
                label: Duration(milliseconds: (milliseconds * value).round())
                    .toString()
                    .split('.')
                    .first,
                semanticFormatterCallback: (fraction) {
                  final seconds = (duration.inSeconds * fraction).round();
                  return '${seconds ~/ 60} 分 ${seconds % 60} 秒';
                },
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
}

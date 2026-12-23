import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

double? cozyOriginalRate(int? size, Duration duration, double speed) {
  if (size == null ||
      size <= 0 ||
      duration.inMilliseconds <= 0 ||
      speed <= 0 ||
      !speed.isFinite) {
    return null;
  }
  return size * 1000 * speed / duration.inMilliseconds;
}

String cozyRateLabel(double? rate) {
  if (rate == null || !rate.isFinite || rate < 0) return '— KB/s';
  if (rate < 1024) return '${rate.round()} B/s';
  if (rate < 1024 * 1024) return '${(rate / 1024).toStringAsFixed(1)} KB/s';
  return '${(rate / (1024 * 1024)).toStringAsFixed(2)} MB/s';
}

Future<double?> cozyCacheRate(Player player) async {
  final native = player.platform;
  if (native is! NativePlayer) return null;
  return double.tryParse(await native.getProperty('cache-speed'));
}

/// Mounted only while opening a video or filling the playback buffer.
class CozyBufferingIndicator extends StatefulWidget {
  const CozyBufferingIndicator({
    super.key,
    required this.sample,
    this.requiredRate,
  });
  final double? Function()? requiredRate;
  final Future<double?> Function() sample;

  @override
  State<CozyBufferingIndicator> createState() => _BufferingState();
}

class _BufferingState extends State<CozyBufferingIndicator> {
  Timer? _timer;
  double? _rate;
  double? _required;

  @override
  void initState() {
    super.initState();
    _poll();
  }

  Future<void> _poll() async {
    double? rate;
    try {
      rate = await widget.sample();
    } catch (_) {
      // The player may be changing media or shutting down.
    }
    if (!mounted) return;
    final required = widget.requiredRate?.call();
    if (rate != _rate || required != _required) {
      setState(() {
        _rate = rate;
        _required = required;
      });
    }
    _timer = Timer(const Duration(milliseconds: 800), _poll);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: FittedBox(
      fit: BoxFit.scaleDown,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox.square(
            dimension: 30,
            child: CircularProgressIndicator(
              color: Colors.white,
              strokeWidth: 3,
            ),
          ),
          const SizedBox(height: 8),
          DecoratedBox(
            decoration: BoxDecoration(
              color: Colors.black54,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
              child: Text(
                _required == null
                    ? '↓ ${cozyRateLabel(_rate)}'
                    : '↓ ${cozyRateLabel(_rate)}  ·  原画平均需 ${cozyRateLabel(_required)}',
                style: const TextStyle(
                  fontSize: 13,
                  color: Colors.white,
                  decoration: TextDecoration.none,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

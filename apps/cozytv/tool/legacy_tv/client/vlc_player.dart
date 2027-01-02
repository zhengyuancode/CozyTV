import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:media_kit/media_kit.dart';

// Only the platform transport changes. CozyPlayer still owns seek recovery,
// watch progress, room synchronization, danmaku and the TV control overlay.
class VlcPlayer extends PlatformPlayer {
  VlcPlayer() : super(configuration: const PlayerConfiguration()) {
    sessionId = _create();
  }
  static const factory = MethodChannel('cozytv/vlc');
  late final Future<int> sessionId;
  late final MethodChannel channel;
  int generation = 0;
  bool closed = false;
  var firstFrame = Completer<void>();
  final outputActive = ValueNotifier(false);

  Future<int> _create() async {
    final id = (await factory.invokeMethod<int>('create'))!;
    channel = MethodChannel('cozytv/vlc/$id');
    channel.setMethodCallHandler(_event);
    completer.complete();
    return id;
  }

  Future<void> _event(MethodCall event) async {
    final data = event.arguments as Map;
    if (closed || data['generation'] != generation) return;
    final value = data['value'];
    switch (event.method) {
      case "frame":
        outputActive.value = true;
        if (!firstFrame.isCompleted) firstFrame.complete();
      case 'playing':
        state = state.copyWith(playing: value);
        playingController.add(value);
      case 'position':
        final position = Duration(milliseconds: value);
        state = state.copyWith(position: position);
        positionController.add(position);
      case 'duration':
        final length = Duration(milliseconds: value);
        state = state.copyWith(duration: length);
        durationController.add(length);
      case 'buffering':
        state = state.copyWith(buffering: value);
        bufferingController.add(value);
      case 'size':
        final w = value[0] as int, h = value[1] as int;
        if (w <= 0 || h <= 0) return;

        final params = VideoParams(w: w, h: h, dw: w, dh: h, aspect: w / h);
        state = state.copyWith(videoParams: params, width: w, height: h);
        videoParamsController.add(params);
        widthController.add(w);
        heightController.add(h);
      case 'end':
        state = state.copyWith(completed: true, playing: false);
        completedController.add(true);
        playingController.add(false);
      case 'error':
        errorController.add('视频解码或网络读取失败');
    }
  }

  Future<void> _send(String name, [Object? value]) async {
    await sessionId;
    if (!closed) await channel.invokeMethod<void>(name, value);
  }

  void _reset() {
    generation++;
    outputActive.value = false;
    state = PlayerState(volume: state.volume, rate: state.rate);
    positionController.add(Duration.zero);
    durationController.add(Duration.zero);
    completedController.add(false);
    playingController.add(false);
    bufferingController.add(false);
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    final media = playable as Media;
    firstFrame = Completer<void>();
    _reset();
    await _send('open', {
      'generation': generation,
      'url': media.uri,
      'headers': media.httpHeaders,
      'start': media.start?.inMilliseconds ?? 0,
      'play': play,
      'volume': state.volume,
      'rate': state.rate,
    });
  }

  @override
  Future<void> stop() {
    _reset();
    return _send('stop');
  }

  @override
  Future<void> play() => _send('play');
  @override
  Future<void> pause() => _send('pause');
  @override
  Future<void> playOrPause() => state.playing ? pause() : play();
  @override
  Future<void> seek(Duration duration) =>
      _send('seek', duration.inMilliseconds);
  @override
  Future<void> setRate(double rate) async {
    await _send('rate', rate);
    if (closed) return;
    state = state.copyWith(rate: rate);
    rateController.add(rate);
  }

  @override
  Future<void> setVolume(double volume) async {
    await _send('volume', volume);
    if (closed) return;
    state = state.copyWith(volume: volume);
    volumeController.add(volume);
  }

  @override
  Future<void> dispose() async {
    if (closed) return;
    closed = true;
    try {
      await sessionId;
      channel.setMethodCallHandler(null);
      await channel.invokeMethod<void>('dispose');
    } finally {
      outputActive.dispose();
      await super.dispose();
    }
  }
}

// VLC can present several frames before its first time event. Expose the
// output immediately, without changing the clock used for history or rooms.
class VlcOpeningMask extends StatelessWidget {
  const VlcOpeningMask({
    super.key,
    required this.controller,
    required this.opening,
    required this.child,
  });
  final VideoController controller;
  final bool opening;
  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: controller.backend.outputActive,
    child: RepaintBoundary(
      child: ColoredBox(color: Colors.black, child: child),
    ),
    builder: (_, active, mask) =>
        opening && active ? const SizedBox.shrink() : mask!,
  );
}

class VideoController {
  VideoController(Player player) : backend = player.platform! as VlcPlayer;
  final key = GlobalKey();
  final VlcPlayer backend;
  Future<void> get waitUntilFirstFrameRendered => backend.firstFrame.future;
}

// Reparent the existing video so changing display mode never detaches VLC.
class VideoPage extends StatefulWidget {
  const VideoPage({
    super.key,
    required this.controller,
    required this.controls,
    required this.child,
  });
  final VideoController controller;
  final Widget Function(VideoState) controls;
  final Widget child;
  @override
  State<VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends State<VideoPage> {
  bool fullscreen = false;
  void toggle() => setState(() => fullscreen = !fullscreen);
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !fullscreen,
    onPopInvokedWithResult: (popped, _) {
      if (popped) {
        // Hybrid Android views can outlive the Flutter route transition.
        unawaited(widget.controller.backend._send('leave'));
      }
    },
    child: fullscreen
        ? Scaffold(
            backgroundColor: Colors.black,
            body: Video(
              key: widget.controller.key,
              controller: widget.controller,
              controls: widget.controls,
            ),
          )
        : widget.child,
  );
}

bool isFullscreen(BuildContext context) =>
    context.findAncestorStateOfType<_VideoPageState>()?.fullscreen ?? false;

Future<void> toggleFullscreen(BuildContext context) async {
  context.findAncestorStateOfType<_VideoPageState>()?.toggle();
}

class Video extends StatefulWidget {
  const Video({super.key, required this.controller, required this.controls});
  final VideoController controller;
  final Widget Function(VideoState) controls;

  @override
  State<Video> createState() => VideoState();
}

class VideoState extends State<Video> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  @override
  Widget build(BuildContext context) {
    super.build(context);
    final player = widget.controller.backend;
    return ColoredBox(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          FutureBuilder<int>(
            future: player.sessionId,
            builder: (_, result) {
              if (!result.hasData) return const SizedBox.shrink();
              return PlatformViewLink(
                viewType: 'cozytv/surface',
                surfaceFactory: (_, controller) => AndroidViewSurface(
                  controller: controller as AndroidViewController,
                  hitTestBehavior: PlatformViewHitTestBehavior.transparent,
                  gestureRecognizers: const {},
                ),
                onCreatePlatformView: (params) =>
                    PlatformViewsService.initExpensiveAndroidView(
                        id: params.id,
                        viewType: params.viewType,
                        layoutDirection: TextDirection.ltr,
                        creationParams: result.data!,
                        creationParamsCodec: const StandardMessageCodec(),
                      )
                      ..addOnPlatformViewCreatedListener(
                        params.onPlatformViewCreated,
                      )
                      ..create(),
              );
            },
          ),
          widget.controls(this),
        ],
      ),
    );
  }
}

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../engine/models.dart';
import 'cozy_player.dart';
import 'buffering_indicator.dart';
import 'danmaku.dart';
import 'seek_bar.dart';

class CozyDirectWatch extends StatefulWidget {
  const CozyDirectWatch({
    super.key,
    required this.title,
    required this.movieTitle,
    required this.playback,
    this.start,
    required this.refresh,
    this.preview,
  });
  final String title;
  final String movieTitle;
  final CozyPlayback playback;
  final Duration? start;
  final Future<CozyPlayback> Function() refresh;
  final Future<CozyPlayback> Function()? preview;
  @override
  State<CozyDirectWatch> createState() => _CozyDirectWatchState();
}

class _CozyDirectWatchState extends State<CozyDirectWatch> {
  late final CozyPlayer _player;
  late final VideoController _controller;
  Duration? _retryAt;
  int _attempt = 0;
  late CozyPlaybackKind _kind = widget.playback.kind;
  bool _previewOnly = false;
  late CozyPlayback _current = widget.playback;
  bool _failed = false;
  bool _retried = false;
  bool _loading = true;
  final _danmaku = CozyDanmaku();

  @override
  void initState() {
    super.initState();
    _player = CozyPlayer(
      reopenAt: (target) {
        if (!mounted || _loading) return;
        final rendition = _current.renditions.entries
            .where((item) => item.value == _current.url)
            .firstOrNull
            ?.key;
        unawaited(_open(start: target, rendition: rendition));
      },
      onFailure: (error) {
        if (mounted && !_failed && !_retried && cozyNetworkReadFailure(error)) {
          _retried = true;
          unawaited(_open(start: _loading ? _retryAt : _player.retryPosition));
        } else {
          _fail();
        }
      },
    );
    _controller = VideoController(_player);
    _danmaku.follow(_player);
    _danmaku.reset(widget.movieTitle, widget.title);
    _danmaku.qualities = () => [
      if (!_loading && _current.renditions.length > 1)
        for (final item in _current.renditions.entries)
          (
            label: item.key,
            selected: item.value == _current.url,
            choose: () {
              _previewOnly = _kind == CozyPlaybackKind.sharePreview;
              _open(start: _player.state.position, rendition: item.key);
            },
          ),
      if (widget.preview != null && !_loading)
        (
          label: _kind != CozyPlaybackKind.sharePreview ? '切到分享预览' : '尝试原文件',
          selected: false,
          choose: _changeQuality,
        ),
    ];
    _open(start: widget.start);
  }

  Future<void> _open({Duration? start, String? rendition}) async {
    final attempt = ++_attempt;
    _danmaku.showOpening();
    _player.resetSeek();
    _retryAt = start;
    if (_failed || !_loading) {
      setState(() {
        _failed = false;
        _loading = true;
      });
    }
    try {
      if (attempt > 1) await _player.stop();
      if (!mounted || _failed || attempt != _attempt) return;
      final resolve = _previewOnly
          ? widget.preview ?? widget.refresh
          : widget.refresh;
      final playback = attempt == 1
          ? widget.playback
          : (await resolve()).rendition(rendition);
      if (!mounted || _failed || attempt != _attempt) return;
      _current = playback;
      _kind = playback.kind;
      final native = _player.platform;
      if (native is NativePlayer) {
        await native.setProperty('options/hls-bitrate', 'max');
      }
      if (!mounted || _failed || attempt != _attempt) return;
      await _player
          .open(
            Media(
              playback.url.toString(),
              httpHeaders: playback.headers,
              start: start,
            ),
          )
          .timeout(const Duration(seconds: 60));
      await _controller.waitUntilFirstFrameRendered.timeout(
        const Duration(seconds: 90),
      );
      if (mounted && !_failed && attempt == _attempt) {
        _danmaku.castMedia = playback;
        _danmaku.showMessage(null);
        setState(() => _loading = false);
        unawaited(
          _danmaku.load(
            supplied: playback.danmaku,
            inline: playback.inlineDanmaku,
          ),
        );
      }
    } catch (_) {
      if (attempt == _attempt) _fail();
    }
  }

  void _fail() {
    if (!mounted || _failed) return;
    _danmaku.showMessage('加载失败，请退出全屏重试');
    if (!_loading) _retryAt = _player.retryPosition;
    unawaited(_player.stop());
    setState(() {
      _failed = true;
      _loading = false;
    });
  }

  void _changeQuality() {
    _previewOnly = _kind != CozyPlaybackKind.sharePreview;
    _open(start: _failed ? _retryAt : _player.state.position);
  }

  Widget _switchQuality() => TextButton(
    onPressed: _changeQuality,
    child: Text(_kind != CozyPlaybackKind.sharePreview ? '切到分享预览' : '尝试原文件'),
  );

  @override
  void dispose() {
    _danmaku.dispose();
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.title)),
    body: Center(
      child: _failed
          ? Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('播放失败，请重试或返回分享页。'),
                if (widget.preview != null) _switchQuality(),
                if ((_retryAt ?? Duration.zero) > Duration.zero)
                  TextButton(
                    onPressed: () => _open(start: _retryAt),
                    child: const Text('从上次位置重试'),
                  ),
                TextButton(
                  onPressed: () => _open(),
                  child: Text(
                    (_retryAt ?? Duration.zero) > Duration.zero
                        ? '从头播放'
                        : '重试播放',
                  ),
                ),
              ],
            )
          : Column(
              children: [
                Expanded(
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Video(
                        controller: _controller,
                        controls: (state) => _danmaku.controls(state, _player),
                      ),
                      if (_loading)
                        CozyBufferingIndicator(
                          sample: () => cozyCacheRate(_player),
                        ),
                    ],
                  ),
                ),
                if (!_loading)
                  Wrap(
                    spacing: 12,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      _danmaku.button(active: true),
                      _danmaku.settingsButton(),
                      if (widget.preview != null) _switchQuality(),
                      if (_current.renditions.length > 1)
                        PopupMenuButton<String>(
                          onSelected: (label) {
                            _previewOnly =
                                _kind == CozyPlaybackKind.sharePreview;
                            _open(
                              start: _player.state.position,
                              rendition: label,
                            );
                          },
                          itemBuilder: (_) => [
                            for (final item in _current.renditions.entries)
                              CheckedPopupMenuItem(
                                value: item.key,
                                checked: item.value == _current.url,
                                child: Text(item.key),
                              ),
                          ],
                          child: const Text('选择画质'),
                        ),
                      StreamBuilder<VideoParams>(
                        stream: _player.stream.videoParams,
                        initialData: _player.state.videoParams,
                        builder: (_, frame) {
                          final height = frame.data?.h;
                          final width = frame.data?.w;
                          final origin = switch (_kind) {
                            CozyPlaybackKind.originalFile => '网盘原文件',
                            CozyPlaybackKind.sharePreview ||
                            CozyPlaybackKind.driveTranscode => cloudVideoLabel(
                              _current,
                              _player.state.duration,
                            ),
                            CozyPlaybackKind.stream => '网盘视频',
                          };
                          return Text(
                            width != null &&
                                    width > 0 &&
                                    height != null &&
                                    height > 0
                                ? '$origin · $width × $height'
                                : origin,
                          );
                        },
                      ),
                    ],
                  ),
              ],
            ),
    ),
  );
}

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../engine/cozy_engine.dart';
import '../engine/models.dart';
import '../engine/hls_preparer.dart';
import '../engine/media_probe.dart';
import 'cozy_player.dart';
import '../engine/danmaku.dart';
import 'buffering_indicator.dart';
import 'danmaku.dart';
import 'seek_bar.dart';

String qualityLabel(CozyHlsQuality quality) {
  final rate = '${(quality.bitrate / 1000000).toStringAsFixed(1)} Mbps';
  return quality.height > 0 ? '${quality.height}p · $rate' : rate;
}

/// The idle player must not compete with the episode list for vertical drags.
class CozyVideoSurface extends StatelessWidget {
  const CozyVideoSurface({
    super.key,
    required this.hasEpisode,
    required this.child,
  });
  final bool hasEpisode;
  final Widget child;

  @override
  Widget build(BuildContext context) => hasEpisode
      ? child
      : const ColoredBox(
          color: Colors.black,
          child: Center(
            child: Text('选择下方剧集开始播放', style: TextStyle(color: Colors.white70)),
          ),
        );
}

class CozyWatch extends StatefulWidget {
  CozyWatch({
    super.key,
    required CozyEngine engine,
    required CozySource source,
    required this.video,
    this.sourceAction,
  }) : readDetail = (() => engine.detail(source, video.id)),
       resolvePlayback = ((episode) => engine.play(source, episode)),
       resolvePreview = null,
       autoPlaySingle = false,
       onUnavailable = null,
       onChangeSource = null;

  const CozyWatch.resolved({
    super.key,
    required this.video,
    required this.readDetail,
    required this.resolvePlayback,
    this.resolvePreview,
    this.autoPlaySingle = false,
    this.sourceAction,
    this.onUnavailable,
    this.onChangeSource,
  });

  final Future<CozyVideo> Function() readDetail;
  final Future<CozyPlayback> Function(CozyEpisode) resolvePlayback;
  final Future<CozyPlayback> Function(CozyEpisode)? resolvePreview;
  final bool autoPlaySingle;
  final Widget? sourceAction;
  final void Function(Object)? onUnavailable;
  final VoidCallback? onChangeSource;
  final CozyVideo video;
  @override
  State<CozyWatch> createState() => _CozyWatchState();
}

class _CozyWatchState extends State<CozyWatch> {
  late final CozyPlayer _player;
  late final VideoController _controller;
  final _scroll = ScrollController();
  Duration? _retryAt;
  CozyVideo? _detail;
  String? _error;
  String? _episode;
  bool _loading = true;
  bool _opening = false;
  String _status = '';
  final _probeClock = Stopwatch();
  int _bytesRead = 0;

  Future<double?> _rate() async {
    if (!_probeClock.isRunning) return cozyCacheRate(_player);
    final ms = _probeClock.elapsedMilliseconds;
    if (ms < 100) return null;
    final rate = _bytesRead * 1000 / ms;
    _bytesRead = 0;
    _probeClock.reset();
    return rate;
  }

  CozyEpisode? _currentEpisode;
  Completer<void>? _ready;
  final _probe = CozyHlsPreparer(readBreaks: true);
  CozyPreparedPlayback? _prepared;
  final _danmaku = CozyDanmaku();
  List<CozyHlsQuality> _qualities = const [];
  int? _bitrate;
  bool _previewOnly = false;
  bool _reconnected = false;
  String? _rendition;
  Map<String, Uri> _choices = const {};

  Iterable<CozyEpisode> get _alternates sync* {
    final current = _currentEpisode;
    if (current == null || widget.resolvePreview != null) return;
    final number = CozyDanmakuClient.episodeNumber(current.name);
    for (final line in _detail?.lines ?? const <CozyLine>[]) {
      if (line.episodes.contains(current)) continue;
      final matches = line.episodes.where(
        (e) => number == null
            ? e.name == current.name
            : CozyDanmakuClient.episodeNumber(e.name) == number,
      );
      if (matches.length == 1 && matches.single.url != current.url) {
        yield matches.single;
      }
    }
  }

  void _switchLine(CozyEpisode episode) {
    _play(episode, retryAt: _error == null ? _player.state.position : _retryAt);
  }

  void _switchRendition(String name) {
    _play(
      _currentEpisode!,
      rendition: name,
      previewOnly:
          _lastKind == CozyPlaybackKind.sharePreview &&
          widget.resolvePreview != null,
      switching: _error == null,
      retryAt: _error == null ? null : _retryAt,
    );
  }

  CozyPlaybackKind? _lastKind;
  @override
  void initState() {
    super.initState();
    _player = CozyPlayer(
      reopenAt: (target) {
        if (!mounted || _opening || _currentEpisode == null) return;
        unawaited(
          _play(
            _currentEpisode!,
            retryAt: target,
            switching: true,
            bitrate: _bitrate,
            rendition: _rendition,
          ),
        );
      },
      onFailure: (error) {
        if (_opening) {
          final ready = _ready;
          if (ready != null && !ready.isCompleted) {
            ready.completeError(StateError(error));
          }
          return;
        }
        if (!mounted || _error != null || _currentEpisode == null) return;
        if (!_reconnected && cozyNetworkReadFailure(error)) {
          unawaited(
            _play(
              _currentEpisode!,
              retryAt: _player.retryPosition,
              bitrate: _bitrate,
              rendition: _rendition,
              reconnect: true,
            ),
          );
          return;
        }
        _danmaku.showMessage('播放中断，请切换剧集或退出全屏重试');
        _retryAt = _player.retryPosition;
        setState(() => _error = '播放失败：$error');
        unawaited(_player.stop());
      },
    );
    _controller = VideoController(_player);
    _danmaku.follow(_player);
    _danmaku.selectEpisode = (episode) => _play(episode);
    _danmaku.qualities = () => [
      if (!_opening && _currentEpisode != null) ...[
        if (widget.resolvePreview != null && _lastKind != null)
          (
            label: _lastKind != CozyPlaybackKind.sharePreview
                ? '切到分享预览'
                : '尝试原文件',
            selected: false,
            choose: () {
              _play(
                _currentEpisode!,
                previewOnly: _lastKind != CozyPlaybackKind.sharePreview,
                switching: true,
              );
            },
          ),
        for (final other in _alternates)
          (
            label: '同集线路 · ${other.flag}',
            selected: false,
            choose: () => _switchLine(other),
          ),
        if (_choices.length > 1)
          for (final key in _choices.keys)
            (
              label: key,
              selected: key == _rendition,
              choose: () => _switchRendition(key),
            ),
        if (_qualities.length > 1)
          for (final q in _qualities)
            (
              label: qualityLabel(q),
              selected: q.bitrate == (_bitrate ?? _qualities.first.bitrate),
              choose: () {
                _play(_currentEpisode!, bitrate: q.bitrate, switching: true);
              },
            ),
      ],
    ];
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final detail = await widget.readDetail();
      if (!mounted) return;
      _danmaku.lines = detail.lines;
      setState(() => _detail = detail);
      if (widget.autoPlaySingle &&
          _currentEpisode == null &&
          detail.lines.length == 1 &&
          detail.lines.single.episodes.length == 1) {
        final episode = detail.lines.single.episodes.single;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _currentEpisode == null) _play(episode);
        });
      }
    } catch (e) {
      if (mounted) {
        widget.onUnavailable?.call(e);
        setState(() => _error = '加载详情失败：$e');
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _play(
    CozyEpisode episode, {
    int? bitrate,
    bool switching = false,
    Duration? retryAt,
    bool? previewOnly,
    bool reconnect = false,
    bool allowFallback = true,
    String? rendition,
  }) async {
    if (_opening) return;
    if (_scroll.hasClients && _scroll.offset > 0) {
      unawaited(
        _scroll.animateTo(
          0,
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOut,
        ),
      );
    }
    _reconnected = reconnect;
    if (episode != _currentEpisode) {
      _lastKind = null;
      _choices = const {};
      _rendition = null;
    }
    if (previewOnly != null &&
        previewOnly != (_lastKind == CozyPlaybackKind.sharePreview)) {
      // An automatic fallback may have selected a preview resolution with the
      // same label as a drive transcode. Do not carry it into an original retry.
      _rendition = null;
    }
    _rendition = rendition ?? _rendition;
    _previewOnly = previewOnly ?? (episode == _currentEpisode && _previewOnly);
    final resolve = _previewOnly
        ? widget.resolvePreview!
        : widget.resolvePlayback;
    final resume = retryAt ?? (switching ? _player.state.position : null);
    _player.resetSeek();
    _retryAt = resume;
    final keepPaused = switching && !_player.state.playing;
    _danmaku.selected = episode;
    _bytesRead = 0;
    _probeClock
      ..reset()
      ..start();
    _danmaku.sampleRate = _rate;
    _danmaku.showOpening();
    if (!switching) {
      _danmaku.reset(
        widget.video.title,
        episode.name,
        year: widget.video.year.isNotEmpty
            ? widget.video.year
            : _detail?.year ?? '',
      );
    }
    setState(() {
      _opening = true;
      _error = null;
      _currentEpisode = episode;
      _episode = episode.url.toString();
      _status = reconnect
          ? '网络读取中断，正在重新连接…'
          : widget.resolvePreview != null
          ? '正在获取网盘播放地址…'
          : '正在检查清单和视频分片…';
      if (!switching) _qualities = const [];
      _bitrate = bitrate;
    });
    StreamSubscription<Duration>? position;
    try {
      await _player.stop();
      await _prepared?.close();
      _prepared = null;
      // Cloud resolution may wait for explicit consent. Its requests have their own deadlines.
      final request = resolve(episode);
      final original = widget.resolvePreview == null
          ? await request.timeout(const Duration(seconds: 45))
          : await request;
      if (!mounted) return;
      _choices = original.renditions;
      if (!_choices.containsKey(_rendition)) {
        _rendition = _choices.keys.firstOrNull;
      }
      final playback = original.rendition(_rendition);
      _lastKind = playback.kind;
      CozyPreparedPlayback prepared;
      try {
        // The drive resolver has already checked the file signature and byte range.
        prepared = playback.kind == CozyPlaybackKind.originalFile
            ? CozyPreparedPlayback(playback)
            : await _probe.prepare(
                playback,
                bitrate: bitrate,
                onBytes: (n) => _bytesRead += n,
                // Keep other options visible even if this rendition is unavailable.
                onQualities: (options) {
                  if (mounted) setState(() => _qualities = options);
                },
              );
      } on TimeoutException {
        // Discovery still requires a successful sample. During playback, let
        // the native player try the stream even if the small probe timed out.
        prepared = CozyPreparedPlayback(playback, qualities: _qualities);
      } finally {
        _probeClock.stop();
      }
      if (!mounted) {
        await prepared.close();
        return;
      }
      _prepared = prepared;
      _bitrate = prepared.fallbackBitrate ?? bitrate;
      final native = _player.platform;
      if (native is NativePlayer) {
        await native.setProperty(
          'options/hls-bitrate',
          _bitrate?.toString() ?? 'max',
        );
      }
      if (!mounted) return;
      setState(() {
        _status = '正在加载视频…';
        _qualities = prepared.qualities;
      });
      final ready = _ready = Completer<void>();
      var opened = false;
      position = _player.stream.position.listen((value) {
        if (opened && value > Duration.zero && !ready.isCompleted) {
          ready.complete();
        }
      });
      final open = _player
          .open(
            Media(
              prepared.media.url.toString(),
              httpHeaders: prepared.media.headers,
              start: resume,
            ),
            breaks: prepared.breaks,
          )
          .timeout(const Duration(seconds: 60))
          .then((_) {
            opened = true;
          });
      await Future.wait<void>([
        open,
        ready.future.timeout(const Duration(seconds: 90)),
      ], eagerError: true);
      if (!mounted) return;
      if (keepPaused) await _player.pause();
      if (!mounted) return;
      _danmaku.castMedia = prepared.media;
      if (!switching) {
        unawaited(
          _danmaku.load(
            supplied: playback.danmaku,
            inline: playback.inlineDanmaku,
          ),
        );
      }
    } catch (e) {
      if (mounted &&
          allowFallback &&
          !switching &&
          e is FormatException &&
          episode.flag == 'feifan') {
        final direct = _alternates
            .where((alt) => alt.flag == 'ffm3u8')
            .firstOrNull;
        if (direct != null) {
          _opening = false;
          return await _play(direct, retryAt: resume, allowFallback: false);
        }
      }
      if (mounted &&
          !reconnect &&
          (cozyNetworkReadFailure(e.toString()) ||
              e is CozyMediaConnectionFailure)) {
        await position?.cancel();
        position = null;
        _ready = null;
        if (!mounted) return;
        _opening = false;
        return await _play(
          episode,
          bitrate: bitrate,
          reconnect: true,
          retryAt: resume,
          rendition: _rendition,
        );
      }
      if (mounted) {
        widget.onUnavailable?.call(e);
        setState(
          () => _error =
              e is TimeoutException || cozyNetworkReadFailure(e.toString())
              ? '网络读取超时，请重试或切换线路'
              : e is FormatException
              ? '无法播放：${e.message}'
              : '无法播放：$e',
        );
        await _player.stop();
        await _prepared?.close();
        _prepared = null;
      }
    } finally {
      await position?.cancel();
      _ready = null;
      if (mounted) {
        _danmaku.showMessage(_error == null ? null : '加载失败，请切换剧集或退出全屏重试');
        setState(() => _opening = false);
      }
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    _probe.close();
    _danmaku.dispose();
    if (_ready case final ready? when !ready.isCompleted) {
      ready.completeError(StateError('播放已取消'));
    }
    final prepared = _prepared;
    unawaited(
      _player.dispose().whenComplete(() async {
        await prepared?.close();
      }),
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.video.title),
      actions: [if (widget.sourceAction case final action?) action],
    ),
    body: _loading
        ? const Center(child: CircularProgressIndicator())
        : ListView(
            controller: _scroll,
            padding: const EdgeInsets.all(12),
            children: [
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1100),
                  child: AspectRatio(
                    aspectRatio: 16 / 9,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        CozyVideoSurface(
                          hasEpisode: _currentEpisode != null,
                          child: Video(
                            controller: _controller,
                            controls: (state) =>
                                _danmaku.controls(state, _player),
                          ),
                        ),
                        if (_opening || _error != null)
                          ColoredBox(
                            color: const Color(0xff000000),
                            child: Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (_opening)
                                    CozyBufferingIndicator(sample: _rate)
                                  else
                                    const Icon(Icons.error_outline, size: 40),
                                  const SizedBox(height: 12),
                                  Text(
                                    _opening ? _status : '当前资源无法播放，请重试或换源搜索',
                                  ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
              if (_currentEpisode != null)
                Wrap(
                  spacing: 12,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (_prepared?.fallbackBitrate != null)
                      const Text('高码率线路不可用，已自动切换'),
                    if (_error == null && !_opening)
                      _danmaku.button(active: true),
                    _danmaku.settingsButton(),
                    if (_prepared?.media case final media?
                        when media.kind == CozyPlaybackKind.sharePreview ||
                            media.kind == CozyPlaybackKind.driveTranscode)
                      StreamBuilder<Duration>(
                        stream: _player.stream.duration,
                        initialData: _player.state.duration,
                        builder: (_, time) => Text(
                          cloudVideoLabel(media, time.data ?? Duration.zero),
                        ),
                      )
                    else if (_prepared?.media.kind ==
                        CozyPlaybackKind.originalFile)
                      const Text('网盘原文件'),
                    if (widget.resolvePreview != null &&
                        !_opening &&
                        _lastKind != null)
                      TextButton(
                        onPressed: () => _play(
                          _currentEpisode!,
                          previewOnly:
                              _lastKind != CozyPlaybackKind.sharePreview,
                          switching: _error == null,
                          retryAt: _error == null ? null : _retryAt,
                        ),
                        child: Text(
                          _lastKind != CozyPlaybackKind.sharePreview
                              ? '切到分享预览'
                              : '尝试原文件',
                        ),
                      ),
                    StreamBuilder<VideoParams>(
                      stream: _player.stream.videoParams,
                      initialData: _player.state.videoParams,
                      builder: (_, frame) {
                        final width = frame.data?.w;
                        final height = frame.data?.h;
                        return Text(
                          width != null &&
                                  height != null &&
                                  width > 0 &&
                                  height > 0
                              ? '当前 $width × $height'
                              : '清晰度',
                        );
                      },
                    ),
                    if (_alternates.isNotEmpty)
                      PopupMenuButton<CozyEpisode>(
                        enabled: !_opening,
                        onSelected: _switchLine,
                        itemBuilder: (_) => [
                          for (final item in _alternates)
                            PopupMenuItem(
                              value: item,
                              child: Text('${item.flag} · ${item.name}'),
                            ),
                        ],
                        child: const Text('同集换线'),
                      ),
                    if (_choices.length > 1)
                      PopupMenuButton<String>(
                        enabled: !_opening,
                        onSelected: _switchRendition,
                        itemBuilder: (_) => [
                          for (final name in _choices.keys)
                            CheckedPopupMenuItem(
                              value: name,
                              checked: name == _rendition,
                              child: Text(name),
                            ),
                        ],
                        child: Text('画质 · ${_rendition ?? "选择"}'),
                      ),
                    if (_qualities.length > 1 &&
                        _player.platform is NativePlayer)
                      PopupMenuButton<int>(
                        tooltip: '切换清晰度',
                        enabled: !_opening,
                        onSelected: (rate) => _play(
                          _currentEpisode!,
                          bitrate: rate == 0 ? null : rate,
                          switching: _error == null,
                          previewOnly:
                              widget.resolvePreview != null &&
                              _lastKind == CozyPlaybackKind.sharePreview,
                          retryAt: _error == null ? null : _retryAt,
                        ),
                        itemBuilder: (_) => [
                          CheckedPopupMenuItem(
                            value: 0,
                            checked: _bitrate == null,
                            child: const Text('最高码率（默认）'),
                          ),
                          for (final quality in _qualities)
                            CheckedPopupMenuItem(
                              value: quality.bitrate,
                              checked: _bitrate == quality.bitrate,
                              child: Text(qualityLabel(quality)),
                            ),
                        ],
                        child: const Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 12,
                          ),
                          child: Text('切换清晰度'),
                        ),
                      )
                    else if (!_opening &&
                        _error == null &&
                        _choices.length < 2 &&
                        widget.resolvePreview == null)
                      const Text('当前线路仅提供一个版本'),
                  ],
                ),
              if (_error != null)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: SelectableText(_error!),
                  ),
                ),
              if (_error != null && _currentEpisode != null)
                Wrap(
                  spacing: 12,
                  children: [
                    TextButton(
                      onPressed: _opening
                          ? null
                          : () => _play(
                              _currentEpisode!,
                              bitrate: _bitrate,
                              retryAt: _retryAt,
                            ),
                      child: Text(
                        (_retryAt ?? Duration.zero) > Duration.zero
                            ? '从上次位置重试'
                            : '重试播放',
                      ),
                    ),
                    if ((_retryAt ?? Duration.zero) > Duration.zero)
                      TextButton(
                        onPressed: _opening
                            ? null
                            : () => _play(_currentEpisode!, bitrate: _bitrate),
                        child: const Text('从头播放'),
                      ),
                    TextButton(
                      onPressed: _opening
                          ? null
                          : widget.onChangeSource ??
                                () => Navigator.pop(context, true),
                      child: const Text('换源搜索'),
                    ),
                  ],
                ),
              if (_detail == null)
                Wrap(
                  children: [
                    TextButton(onPressed: _load, child: const Text('重试详情')),
                    if (widget.onChangeSource case final changeSource?)
                      TextButton(
                        onPressed: changeSource,
                        child: const Text('返回并换源'),
                      ),
                  ],
                ),
              if (_detail != null) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Text(
                    _detail!.description.isEmpty
                        ? '暂无简介'
                        : _detail!.description,
                  ),
                ),
                if (_detail!.lines.isEmpty) const Text('此影片没有可用线路。请切换内容源。'),
                for (final line in _detail!.lines) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      line.name,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: line.episodes
                        .map(
                          (e) => ChoiceChip(
                            label: Text(e.name),
                            selected: _episode == e.url.toString(),
                            onSelected: _opening ? null : (_) => _play(e),
                          ),
                        )
                        .toList(),
                  ),
                ],
              ],
            ],
          ),
  );
}

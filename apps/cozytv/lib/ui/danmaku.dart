import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import '../engine/models.dart';

import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../engine/danmaku.dart';
import 'buffering_indicator.dart';
import 'seek_bar.dart';
import '../engine/danmaku_sync.dart';
import 'danmaku_settings.dart';
import 'danmaku_search.dart';
import 'room_panel.dart';
import 'room_chat.dart';
import 'room_playback.dart';
import 'danmaku_overlay.dart';
import 'cozy_player.dart';
import 'tv_navigation.dart';
import 'tv_controls.dart';
import 'tv_episodes.dart';

class CozyDanmaku extends ChangeNotifier {
  CozyDanmaku({CozyDanmakuClient? client})
    : _client = client ?? CozyDanmakuClient() {
    settings.addListener(_refreshTime);
  }

  final CozyDanmakuClient _client;
  DanmakuSelection? _manual;
  RoomPlayback? _roomPlayback;
  RoomPlayback? get roomPlayback => _roomPlayback;
  set roomPlayback(RoomPlayback? value) {
    _roomPlayback = value;
    notifyListeners();
  }

  final brightness = ValueNotifier<double>(1);
  final _barVisible = ValueNotifier(false);
  final _controlsVisible = _ControlsFlag();
  void _visibility(bool value) {
    if (!_disposed) _barVisible.value = value;
  }

  List<CozyLine> lines = const [];
  CozyEpisode? selected;
  void Function(CozyEpisode)? selectEpisode;
  List<({String label, bool selected, VoidCallback choose})> Function()?
  qualities;
  Future<double?> Function()? sampleRate;
  double? Function()? requiredRate;
  String? message;
  bool _opening = false;

  void showOpening() {
    if (_disposed) return;
    _opening = true;
    message = null;
    notifyListeners();
  }

  void showMessage(String? value) {
    if (_disposed) return;
    _opening = false;
    message = value;
    notifyListeners();
  }

  int _request = 0;
  bool _disposed = false;
  final settings = CozyDanmakuSettings();
  String _scope = '';
  CozyTimeline _reference = const CozyTimeline();
  CozyTimeline _video = const CozyTimeline();
  int _mediaRequest = 0;
  StreamSubscription<Duration>? _duration;

  // Read chapter markers only after opening the current rendition. A seek
  // changes the clock, not the reference or the per-episode adjustment.
  Future<void> mediaReady(Player player) async {
    if (_disposed) return;
    final token = ++_mediaRequest;
    unawaited(_duration?.cancel());
    unawaited(_position?.cancel());
    final chapters = <({int at, String title})>[];
    void update(Duration duration) {
      if (_disposed || token != _mediaRequest) return;
      _video = CozyTimeline.chapters(duration.inMilliseconds, chapters);
      settings.calibrate(_reference, _video);
      if (_selected.length > 1) _rebuildComments();
    }

    _clock.value = player.programmePosition.inMilliseconds;
    _position = player.programmePositions.listen((value) {
      if (_disposed || token != _mediaRequest) return;
      _clock.value = value.inMilliseconds;
      unawaited(_updateWindow());
    });
    update(player.state.duration);
    unawaited(_updateWindow());
    _duration = player.stream.duration.distinct().listen(update);
    final native = player.platform;
    if (native is! NativePlayer) return;
    try {
      final count =
          int.tryParse(await native.getProperty('chapter-list/count')) ?? 0;
      for (var i = 0; i < count && i < 64; i++) {
        if (_disposed || token != _mediaRequest) return;
        final at = double.tryParse(
          await native.getProperty('chapter-list/$i/time'),
        );
        if (at == null || !at.isFinite || at < 0) break;
        final title = await native.getProperty('chapter-list/$i/title');
        chapters.add((at: (at * 1000).round(), title: title));
      }
      if (!_disposed && token == _mediaRequest) update(player.state.duration);
    } catch (_) {
      // Files without chapters still support source offsets and manual sync.
    }
  }

  bool restoreFailed = false;
  bool loading = false;
  String? status;
  String _title = '';
  String _episode = '';
  String _line = '';

  List<CozyComment> comments = const [];

  void reset(
    String title,
    String episode, {
    String scope = '',
    String year = '',
    String line = '',
  }) {
    _mediaRequest++;
    _duration?.cancel();
    _duration = null;
    _scope = scope;
    _position?.cancel();
    _position = null;
    _tracks.clear();
    _localSelection.clear();
    settings.localPlatforms = 0;
    _year = year;
    _clock.value = 0;
    _line = line;
    _reference = const CozyTimeline();
    _video = const CozyTimeline();
    _request++;
    _manual = null;
    _matched = false;
    _supplied = null;
    _inline = null;
    _title = title;
    _episode = episode;

    comments = const [];
    status = null;
    loading = false;
    notifyListeners();
  }

  static const _multiKey = 'cozytv.multiPlatformComments';
  bool _multi = false;
  String _year = '';
  // Only the player's presentation position drives both rendering and page
  // selection. Seeking, buffering and playback rate need no separate timer.
  final _clock = ValueNotifier<int>(0);
  int get positionMs => _clock.value;
  StreamSubscription<Duration>? _position;
  final _tracks = <DanmakuPlatform, DanmakuTrack>{};
  final _localSelection = <DanmakuPlatform>{};
  int _lastPlatforms = 0;

  // Only reuse tracks that this device has already matched. A peer cannot
  // provide a URL or enable a provider on the guest's behalf.
  Set<DanmakuPlatform>? get _roomSelection {
    final mask = settings.roomPlatforms;
    if (mask == 0) return null;
    final wanted = DanmakuPlatform.values
        .where((p) => (p.roomBit & mask) != 0)
        .toSet();
    return wanted.every(_tracks.containsKey) ? wanted : null;
  }

  Set<DanmakuPlatform> get _selected => _roomSelection ?? _localSelection;
  SharedPreferences? _prefs;
  bool _lastAuto = true;
  bool _refreshing = false;
  int? _lastBucket;

  void _refreshTime() {
    final switched = _lastPlatforms != settings.roomPlatforms;
    if (switched || _lastAuto != settings.automatic) {
      _lastPlatforms = settings.roomPlatforms;
      _lastAuto = settings.automatic;
      if (switched || _selected.length > 1) {
        _rebuildComments();
        _lastBucket = null;
      }
    }
    // A timing adjustment can move a paused video to another page. Wait
    // until bind/calibrate finish so we only fetch the final selection.
    if (_selected.isNotEmpty) scheduleMicrotask(_updateWindow);
  }

  void _bindSelection() {
    settings.localPlatforms = _localSelection.fold(
      0,
      (mask, p) => mask | p.roomBit,
    );
    final selected = _localSelection.map((p) => _tracks[p]!).toList();
    final first = selected.first.episode;
    _reference = selected.length == 1 ? first.timeline : const CozyTimeline();
    settings.bind(_prefs!, [
      _scope,
      _title,
      _episode,
      if (selected.length == 1 && first.platform == DanmakuPlatform.bili)
        'bilibili'
      else
        ...(_localSelection.map((p) => p.name).toList()..sort()),
      if (_manual != null)
        for (final item in selected) item.episode.cid,
    ]);
    settings.calibrate(_reference, _video);
    _rebuildComments();
    _lastBucket = null;
    unawaited(_updateWindow());
  }

  void _rebuildComments() {
    if (_disposed || _selected.isEmpty) return;
    final selected = _selected.map((p) => _tracks[p]!);
    comments = selected.length == 1
        ? selected.single.comments
        : combineDanmaku(selected, _video, automatic: settings.automatic);
    status = comments.isNotEmpty
        ? null
        : selected.any((t) => t.incomplete)
        ? '弹幕分段加载失败，稍后重试'
        : '当前时段暂无弹幕';
    notifyListeners();
  }

  Future<void> _updateWindow({bool retry = false}) async {
    if (_disposed || _selected.isEmpty || _refreshing) return;
    final ms = positionMs - settings.offsetMs;
    final bucket = ms ~/ 5000;
    if (_lastBucket == bucket) return;
    _lastBucket = bucket;
    final request = _request;
    _refreshing = true;
    try {
      final changed = await Future.wait(
        _selected.map((p) async {
          final track = _tracks[p]!;
          final offset = _selected.length > 1 && settings.automatic
              ? calibrateDanmaku(track.episode.timeline, _video).offsetMs
              : 0;
          try {
            return await track.at(ms - offset, retry: retry);
          } catch (_) {
            return true;
          }
        }),
      );
      if (!_disposed && request == _request && changed.contains(true)) {
        _rebuildComments();
      }
    } finally {
      _refreshing = false;
      if (!_disposed &&
          _lastBucket != (positionMs - settings.offsetMs) ~/ 5000) {
        unawaited(_updateWindow());
      }
    }
  }

  Widget _sources() => Wrap(
    spacing: 6,
    children: [
      for (final platform in _tracks.keys)
        FilterChip(
          label: Text(platform.label),
          selected: _selected.contains(platform),
          onSelected: _roomSelection != null
              ? null
              : (value) {
                  if (value) {
                    _localSelection.add(platform);
                  } else if (_selected.length > 1) {
                    _localSelection.remove(platform);
                  } else {
                    return;
                  }
                  _bindSelection();
                },
        ),
    ],
  );

  Widget _multiSwitch() => SwitchListTile(
    contentPadding: EdgeInsets.zero,
    title: const Text('多平台自动匹配'),
    subtitle: const Text(
      '片名发给哔哩哔哩、爱奇艺、优酷、巴哈姆特动画疯、搜狐视频、爱壹帆、弹弹play、韩剧TV、人人视频和 AcFun，腾讯视频、芒果TV 的作品由优酷检索。只在本机核对集数。',
    ),
    value: _multi,
    onChanged: (v) async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_multiKey, v);
      if (_disposed) return;
      _manual = null;
      await load(supplied: _supplied, inline: _inline);
    },
  );
  static const _onlineKey = 'cozytv.onlineComments';
  bool _online = false;
  bool _matched = false;
  Uri? _supplied;
  String? _inline;

  Map<String, Object> snapshot() => {
    'style': settings.style.packet,
    'offset': settings.offsetMs,
    'tracks': [
      for (final p in _localSelection)
        if (_tracks[p]?.episode case final e?)
          {
            'p': p.name,
            'id': e.cid,
            'album': e.album,
            'title': e.title,
            'subtitle': e.subtitle,
            if (e.platform == DanmakuPlatform.iqiyi) 'variety': e.isVariety,
            'seconds': (e.timeline.durationMs ?? 0) ~/ 1000,
          },
    ],
  };

  Future<void> load({Uri? supplied, String? inline, Map? restore}) async {
    if (_disposed) return;
    restoreFailed = false;
    _supplied = supplied;
    _inline = inline;
    // Reconnecting or changing quality on the same video keeps the chosen
    // comments. reset() clears the selection when another episode opens.
    if (_manual != null && _online) return;
    final request = ++_request;
    _tracks.clear();
    _localSelection.clear();
    settings.localPlatforms = 0;
    var metadata = const CozyTimeline();
    void capture(CozyTimeline timeline) => metadata = timeline;
    loading = true;
    _matched = false;
    comments = const [];
    status = null;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_request != request) return;
      _prefs = prefs;
      _online = prefs.getBool(_onlineKey) ?? false;
      _multi = prefs.getBool(_multiKey) ?? false;
      settings.bind(prefs, [_scope, _title, _episode, 'source']);
      if (restore?['tracks'] case final List tracks when tracks.isNotEmpty) {
        if (!_online) {
          status = '联网弹幕已关闭';
          return;
        }
        var uncertainIssue = false;
        for (final row in tracks.whereType<Map>().take(5)) {
          final p = DanmakuPlatform.values
              .where((p) => p.name == row['p'])
              .firstOrNull;
          final id = row['id'], album = row['album'];
          if (p == null ||
              (!_multi && p != DanmakuPlatform.bili) ||
              id is! String ||
              album is! String ||
              !RegExp(r'^[\w=-]{1,100}$').hasMatch(id) ||
              !RegExp(r'^[\w=-]{0,100}$').hasMatch(album)) {
            continue;
          }
          try {
            var ep = DanmakuEpisode.platform(
              p,
              id,
              row['title'],
              album: album,
              subtitle: row['subtitle'],
              isVariety: row['variety'] == true,
              seconds: row['seconds'],
            );
            if (p == DanmakuPlatform.iqiyi && !row.containsKey('variety')) {
              final checked = await _client.recheckIqiyi(ep, _title, _episode);
              if (request != _request) return;
              if (checked == null) {
                uncertainIssue = true;
                continue;
              }
              ep = checked;
            }
            final track = await _client.track(ep, positionMs);
            if (request != _request) return;
            _tracks[p] = track;
            _localSelection.add(p);
          } catch (_) {
            if (request != _request) return;
          }
        }
        if (_localSelection.isEmpty) {
          restoreFailed = true;
          status = uncertainIssue ? '旧版弹幕无法确认期数，请按日期或上下集重新选择' : '原弹幕暂不可用，请重新选择';
          return;
        }
        _matched = true;
        final first = _tracks.values.first;
        _manual = (
          title: _title,
          filter: first.episode.title,
          episode: first.episode,
          track: first,
          merge: _localSelection.length > 1,
        );
        _bindSelection();
        return;
      }
      if (inline != null) {
        try {
          comments = parseCozyDanmaku(inline, onTimeline: capture);
        } catch (_) {
          status = '片源内嵌弹幕格式无效';
        }
      }
      if (comments.isEmpty && supplied != null) {
        try {
          metadata = const CozyTimeline();
          final result = await _client.read(supplied, onTimeline: capture);
          if (_request != request) return;
          comments = result;
        } catch (_) {
          if (_request != request) return;
          status = '片源弹幕加载失败';
        }
      }
      if (comments.isEmpty && _online) {
        final tracks = await _client
            .matchTracks(
              _title,
              _episode,
              year: _year,
              line: _line,
              video: _video,
              positionMs: positionMs,
              platforms: _multi
                  ? DanmakuPlatform.values.toSet()
                  : {DanmakuPlatform.bili},
            )
            .timeout(const Duration(seconds: 34));
        if (_request != request) return;
        if (tracks.isNotEmpty) {
          _matched = true;
          for (final track in tracks) {
            _tracks[track.episode.platform] = track;
          }
          _localSelection.add(tracks.first.episode.platform);
          _bindSelection();
          return;
        }
        status = '未匹配到同名同集弹幕';
      }
      if (comments.isNotEmpty) {
        _reference = metadata;
        settings.calibrate(_reference, _video);
        status = null;
      } else {
        status ??= '本集暂无片源弹幕';
      }
    } catch (_) {
      if (_request == request) status = '联网弹幕暂不可用';
    } finally {
      if (_request == request) {
        if (restore != null) settings.restore(restore);
        loading = false;
        notifyListeners();
      }
    }
  }

  Future<void> _setOnline(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    if (enabled) await prefs.setBool(_multiKey, true);
    await prefs.setBool(_onlineKey, enabled);
    if (!enabled) _manual = null;
    if (!_disposed) await load(supplied: _supplied, inline: _inline);
  }

  Future<void> _customSearch(BuildContext context) async {
    final request = _request;
    final choice = await showDialog<DanmakuSelection>(
      context: context,
      builder: (_) => DanmakuSearchDialog(
        client: _client,
        positionMs: () => positionMs,
        allPlatforms: _multi,
        canMerge: _selected.isNotEmpty,
        current: _currentManual,
        title:
            _manual?.title ??
            (CozyDanmakuClient.validTitle(_title) ? _title : ''),
        filter:
            _manual?.filter ??
            CozyDanmakuClient.episodeNumber(_episode)?.toString() ??
            '',
      ),
    );
    if (choice == null || _disposed || request != _request) return;
    final prefs = await SharedPreferences.getInstance();
    if (_disposed ||
        request != _request ||
        !_online ||
        _roomSelection != null) {
      return;
    }
    _request++;
    restoreFailed = false;
    _manual = choice;
    _matched = true;
    status = null;
    _prefs = prefs;
    if (!choice.merge) {
      _localSelection.clear();
      _tracks.clear();
    } else {
      _tracks.removeWhere((p, t) => !choice.episode.canMergeWith(t.episode));
      _localSelection.retainAll(_tracks.keys);
    }
    _tracks[choice.episode.platform] = choice.track;
    _localSelection.add(choice.episode.platform);
    _bindSelection();
  }

  DanmakuEpisode? get _currentManual {
    final episode = _manual?.episode;
    return episode != null && _selected.contains(episode.platform)
        ? episode
        : null;
  }

  bool get _canSearch => _online && !loading && (status != null || _matched);

  Widget _searchButton(BuildContext context) => TextButton(
    onPressed: _roomSelection != null ? null : () => _customSearch(context),
    child: const Text('自定义搜索'),
  );

  Future<void> _danmakuPanel(BuildContext context) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_disposed || !context.mounted) return;
      settings.init(prefs);
    } catch (_) {
      if (_disposed || !context.mounted) return;
      settings.saveFailed = true;
    }
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black26,
      builder: (ctx) => SafeArea(
        child: Align(
          alignment: Alignment.centerRight,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 350),
            padding: const EdgeInsets.all(12),
            child: Material(
              color: const Color(0xf51a201e),
              borderRadius: BorderRadius.circular(22),
              clipBehavior: Clip.antiAlias,
              child: ListView(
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
                        autofocus: isTv(ctx),
                        onPressed: () => Navigator.pop(ctx),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                  if (isTv(ctx))
                    ListenableBuilder(
                      listenable: this,
                      builder: (_, _) => SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('联网匹配弹幕'),
                        value: _online,
                        onChanged: _setOnline,
                      ),
                    ),
                  ListenableBuilder(
                    listenable: this,
                    builder: (context, _) => Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (_currentManual case final episode?)
                          Text(
                            '已选 ${episode.platform.label} · ${episode.label}',
                          ),
                        if (_tracks.length > 1) ...[
                          Text(
                            _roomSelection == null
                                ? '选择弹幕来源，可多选合并'
                                : '弹幕来源跟随房主',
                          ),
                          _sources(),
                        ],
                        if (_online && !loading) _searchButton(context),
                        if (_online) _multiSwitch(),
                      ],
                    ),
                  ),
                  ListenableBuilder(
                    listenable: this,
                    builder: (_, _) => DanmakuSettingsPanel(
                      settings: settings,
                      hasComments: comments.isNotEmpty,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void showEpisodes(BuildContext context, Player player) =>
      _panel(context, player, episodes: true);

  void _panel(BuildContext context, Player player, {bool episodes = false}) {
    if (episodes && roomPlayback?.sourceLocked == true) return;
    Widget panel(BuildContext ctx) {
      final options = (episodes ? null : qualities?.call()) ?? const [];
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
                        autofocus: isTv(ctx) && !episodes,
                        onPressed: () => Navigator.pop(ctx),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                  if (episodes && isTv(ctx))
                    TvEpisodes(lines: lines, selected: selected)
                  else if (episodes)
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
                                if (selected != ep &&
                                    roomPlayback?.sourceLocked != true) {
                                  selectEpisode?.call(ep);
                                }
                              },
                            ),
                        ],
                      ),
                    ]
                  else ...[
                    const Text('视频亮度'),
                    ValueListenableBuilder<double>(
                      valueListenable: brightness,
                      builder: (_, v, _) => Slider(
                        value: v,
                        onChanged: (v) => brightness.value = v,
                      ),
                    ),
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
                    button(active: true),
                    ListenableBuilder(
                      listenable: this,
                      builder: (_, _) => SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('联网匹配弹幕'),
                        subtitle: const Text(
                          '片源缺少弹幕时搜索片名，在本机匹配集数。开启后默认搜索哔哩哔哩、爱奇艺和优酷等平台。',
                        ),
                        value: _online,
                        onChanged: _setOnline,
                      ),
                    ),
                    ListenableBuilder(
                      listenable: this,
                      builder: (_, _) =>
                          _online ? _multiSwitch() : const SizedBox.shrink(),
                    ),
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
    }

    // Avoid a full-screen fade over a live Android video surface. The picker
    // should be gone before the next decoder and overlay start rendering.
    final choice = episodes && isTv(context)
        ? showGeneralDialog<CozyEpisode>(
            context: context,
            barrierDismissible: true,
            barrierLabel: MaterialLocalizations.of(context)
                .modalBarrierDismissLabel,
            barrierColor: Colors.transparent,
            transitionDuration: Duration.zero,
            pageBuilder: (ctx, _, _) => panel(ctx),
          )
        : showDialog<CozyEpisode>(context: context, builder: panel);
    choice.then((ep) {
      if (!_disposed &&
          ep != null &&
          ep != selected &&
          roomPlayback?.sourceLocked != true) {
        selectEpisode?.call(ep);
      }
    });
  }

  // The controls may already be mounted when the guest joins.
  Widget roomStatus() => ListenableBuilder(
    listenable: this,
    builder: (_, _) {
      final playback = roomPlayback;
      if (playback == null) return const SizedBox.shrink();
      return ListenableBuilder(
        listenable: playback.room,
        builder: (_, _) => _peerSlowPill(playback),
      );
    },
  );

  // A stall caused by the other side's network is invisible otherwise: this
  // side just keeps stopping. Shown in the inline player and the fullscreen
  // route, because it lives in the video controls stack.
  Widget _peerSlowPill(RoomPlayback playback) {
    final room = playback.room;
    if (!room.connected) return const SizedBox.shrink();
    final skipping = room.showAdNotice;
    // Landing diagnostics belong in room settings, including while a new
    // round settles. Only actionable failures belong over the picture.
    if (!skipping && !room.peerSlow && !playback.needsManualSync) {
      return const SizedBox.shrink();
    }
    final label = skipping
        ? '正在跳过广告，请稍后…'
        : playback.needsManualSync
        ? '播放未恢复，请点「一键同步」'
        : (room.host ? '好友网络波动，正在缓冲…' : '房主网络波动，正在缓冲…');
    return Material(
      color: const Color(0xd91a201e),
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(
                strokeWidth: 1.6,
                color: Colors.white70,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              label,
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  Widget seekIndicator(CozyPlayer player) => IgnorePointer(
    child: ListenableBuilder(
      listenable: Listenable.merge([this, player.seekLoading]),
      builder: (_, _) =>
          !player.seekLoading.value || _opening || message != null
          ? const SizedBox.shrink()
          // During a shared seek either peer may be waiting for the other.
          // Don't add synchronous mpv speed reads to the room's decoder checks.
          : player.roomControlsTransport?.call() == true
          ? const Center(
              child: SizedBox.square(
                dimension: 30,
                child: CircularProgressIndicator(
                  color: Colors.white,
                  strokeWidth: 3,
                ),
              ),
            )
          : Center(
              child: CozyBufferingIndicator(
                sample: sampleRate ?? () => cozyCacheRate(player),
                requiredRate: requiredRate,
              ),
            ),
    ),
  );

  Widget controls(VideoState state, Player player) => Stack(
    fit: StackFit.expand,
    children: [
      IgnorePointer(
        child: ValueListenableBuilder<double>(
          valueListenable: brightness,
          builder: (_, value, _) => value == 1
              ? const SizedBox.shrink()
              : ColoredBox(
                  color: Colors.black.withValues(alpha: (1 - value) * .85),
                ),
        ),
      ),
      IgnorePointer(
        child: ListenableBuilder(
          listenable: this,
          builder: (context, _) => ListenableBuilder(
            listenable: settings,
            builder: (_, _) => !settings.visible || comments.isEmpty
                ? const SizedBox.shrink()
                : DanmakuOverlay(
                    settings: settings,
                    comments: comments,
                    positionMs: _clock,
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
                            sample: sampleRate ?? () => cozyCacheRate(player),
                            requiredRate: requiredRate,
                          )
                        : Text(message!, textAlign: TextAlign.center),
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ),
      Material(
        type: MaterialType.transparency,
        child: _videoControls(state, player),
      ),
      if (player is CozyPlayer) seekIndicator(player),
      Positioned(
        top: 0,
        left: 0,
        child: IgnorePointer(
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: roomStatus(),
            ),
          ),
        ),
      ),
      ListenableBuilder(
        listenable: this,
        builder: (context, _) {
          final playback = roomPlayback;
          if (playback == null || !isFullscreen(context)) {
            return const SizedBox.shrink();
          }
          return ListenableBuilder(
            listenable: playback.room,
            builder: (_, _) => playback.inRoom
                ? ValueListenableBuilder<bool>(
                    valueListenable: _barVisible,
                    builder: (_, visible, _) => RoomChat(
                      room: playback.room,
                      fullscreen: true,
                      controlsVisible: visible,
                    ),
                  )
                : const SizedBox.shrink(),
          );
        },
      ),
    ],
  );

  Widget _videoControls(VideoState state, Player player) {
    Widget indicator(BuildContext context) => ListenableBuilder(
      listenable: Listenable.merge([
        this,
        if (player is CozyPlayer) player.seekLoading,
      ]),
      builder: (_, _) =>
          _opening ||
              message != null ||
              (player is CozyPlayer && player.seekLoading.value)
          ? const SizedBox.shrink()
          : CozyBufferingIndicator(
              sample: sampleRate ?? () => cozyCacheRate(player),
              requiredRate: requiredRate,
            ),
    );
    if (isTv(state.context)) {
      return ListenableBuilder(
        listenable: Listenable.merge([this, roomPlayback?.room ?? watchRoom]),
        builder: (ctx, _) {
          if (lines.isNotEmpty && selected == null) {
            return const SizedBox.shrink();
          }
          final playback = roomPlayback;
          return TvControls(
            player: player,
            title: [
              _title,
              if (_episode.isNotEmpty && _episode != _title) _episode,
            ].join(' · '),
            indicator: indicator,
            actions: {
              if (lines.isNotEmpty && playback?.sourceLocked != true)
                '选集与线路': () => showEpisodes(ctx, player),
              '播放设置': () => _panel(ctx, player),
              '弹幕设置': () => _danmakuPanel(ctx),
              if (playback != null && playback.room.active)
                '一起看': () => showWatchRoom(ctx, playback: playback),
            },
          );
        },
      );
    }
    final top = <Widget>[
      _ControlsPresence(visible: _controlsVisible),
      Expanded(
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
      ),
      Material(
        type: MaterialType.transparency,
        child: Builder(
          builder: (ctx) => Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListenableBuilder(
                listenable: Listenable.merge([
                  this,
                  roomPlayback?.room ?? watchRoom,
                ]),
                builder: (_, _) {
                  final playback = roomPlayback;
                  if (playback == null || !playback.room.active) {
                    return const SizedBox.shrink();
                  }
                  return RoomButton(playback: playback, compact: true);
                },
              ),
              ListenableBuilder(
                listenable: Listenable.merge([
                  this,
                  roomPlayback?.room ?? watchRoom,
                ]),
                builder: (_, _) =>
                    lines.isEmpty || roomPlayback?.sourceLocked == true
                    ? const SizedBox.shrink()
                    : TextButton(
                        onPressed: () => _panel(ctx, player, episodes: true),
                        child: const Text(
                          '选集',
                          style: TextStyle(color: Colors.white),
                        ),
                      ),
              ),
              IconButton(
                tooltip: '弹幕设置',
                onPressed: () => _danmakuPanel(ctx),
                icon: const Icon(Icons.subtitles_outlined, color: Colors.white),
              ),
              IconButton(
                tooltip: '播放设置',
                onPressed: () => _panel(ctx, player),
                icon: const Icon(Icons.tune, color: Colors.white),
              ),
            ],
          ),
        ),
      ),
    ];
    String timeLabel(Duration d) =>
        d.toString().split('.').first.replaceFirst(RegExp(r'^0:'), '');
    final elapsed = StreamBuilder<Duration>(
      stream: player.programmePositions,
      initialData: player.programmePosition,
      builder: (_, snapshot) => Text(
        '${timeLabel(snapshot.data ?? Duration.zero)} / ${timeLabel(player.state.duration)}',
        style: const TextStyle(color: Colors.white, fontSize: 12),
      ),
    );
    final timeline = Expanded(
      child: Builder(
        builder: (context) {
          final bar = CozySeekBar(player: player);
          return isFullscreen(context)
              ? RoomBarVisibility(onChanged: _visibility, child: bar)
              : bar;
        },
      ),
    );

    switch (Theme.of(state.context).platform) {
      case TargetPlatform.macOS:
      case TargetPlatform.windows:
      case TargetPlatform.linux:
        final buttons = [
          const MaterialDesktopPlayOrPauseButton(),
          const MaterialDesktopVolumeButton(),
          elapsed,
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
                topButtonBar: top,
                bottomButtonBar: buttons,
              ),
          child: _TapPlayPause(
            player: player,
            controlsVisible: _controlsVisible,
            centerButtons: false,
            child: MaterialDesktopVideoControls(state),
          ),
        );
      case TargetPlatform.android:
      case TargetPlatform.iOS:
        final buttons = [elapsed, timeline, const MaterialFullscreenButton()];
        return MaterialVideoControlsTheme(
          normal: kDefaultMaterialVideoControlsThemeData.copyWith(
            topButtonBar: top,
            displaySeekBar: false,
            bufferingIndicatorBuilder: indicator,
            bottomButtonBar: buttons,
          ),
          fullscreen: kDefaultMaterialVideoControlsThemeDataFullscreen.copyWith(
            backdropColor: const Color(0x55000000),
            initialBrightness: brightness.value,
            onBrightnessChanged: (v) => brightness.value = v.clamp(0.0, 1.0),
            initialVolume: (player.state.volume / 100).clamp(0.0, 1.0),
            onVolumeChanged: (v) => player.setVolume(v * 100),
            bottomButtonBarMargin: const EdgeInsets.fromLTRB(16, 0, 8, 8),
            primaryButtonBar: [
              IconButton(
                onPressed: () => player.seek(
                  player.programmePosition - const Duration(seconds: 10),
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
                  player.programmePosition + const Duration(seconds: 10),
                ),
                icon: const Icon(
                  Icons.forward_10,
                  color: Colors.white,
                  size: 30,
                ),
              ),
            ],
            topButtonBar: top,
            displaySeekBar: false,
            bufferingIndicatorBuilder: indicator,
            bottomButtonBar: buttons,
          ),
          child: MaterialVideoControls(state),
        );
      default:
        return _TapPlayPause(
          player: player,
          controlsVisible: _controlsVisible,
          child: AdaptiveVideoControls(state),
        );
    }
  }

  Widget button({required bool active}) => ListenableBuilder(
    listenable: this,
    builder: (context, _) => comments.isEmpty
        ? Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(loading ? '正在加载弹幕…' : status ?? '等待播放'),
              if (active && !loading && status != null)
                TextButton(
                  onPressed: () async {
                    if (!_online) {
                      final agree = await showDialog<bool>(
                        context: context,
                        builder: (ctx) => AlertDialog(
                          title: const Text('开启联网弹幕？'),
                          content: const Text(
                            '片源没有弹幕时，将片名发给哔哩哔哩、爱奇艺、优酷、巴哈姆特动画疯、搜狐视频、爱壹帆、弹弹play、韩剧TV、人人视频和 AcFun 搜索。腾讯视频、芒果TV 的作品通过优酷检索。集数仅在本机匹配，可在播放设置中关闭。',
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
                    } else if (_manual != null) {
                      _lastBucket = null;
                      await _updateWindow(retry: true);
                    } else {
                      await load(supplied: _supplied, inline: _inline);
                    }
                  },
                  child: Text(_online ? '重试弹幕' : '联网匹配弹幕'),
                ),
              if (active && _canSearch) _searchButton(context),
            ],
          )
        : Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ListenableBuilder(
                listenable: settings,
                builder: (_, _) => FilterChip(
                  label: Text(
                    '${_matched ? _selected.map((p) => p.label).join("+") : "片源"}弹幕 · ${comments.length}',
                  ),
                  selected: settings.visible,
                  onSelected: active && !settings.following
                      ? settings.setVisible
                      : null,
                ),
              ),
              if (_currentManual case final episode?)
                Text(
                  '已选 ${episode.platform.label} · ${episode.label}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              TextButton(
                onPressed: active ? () => _danmakuPanel(context) : null,
                child: const Text('弹幕设置'),
              ),
              if (active && _canSearch) _searchButton(context),
            ],
          ),
  );

  @override
  void dispose() {
    _disposed = true;
    _request++;
    _mediaRequest++;
    _duration?.cancel();
    _position?.cancel();
    _clock.dispose();
    settings.dispose();
    brightness.dispose();
    _barVisible.dispose();
    _client.close();
    super.dispose();
  }
}

class _ControlsFlag {
  bool value = false;
}

// media_kit mounts the button bars only while controls are visible. This
// observer lets the tap handler tell a background tap from a button tap.
class _ControlsPresence extends StatefulWidget {
  const _ControlsPresence({required this.visible});
  final _ControlsFlag visible;
  @override
  State<_ControlsPresence> createState() => _ControlsPresenceState();
}

class _ControlsPresenceState extends State<_ControlsPresence> {
  @override
  void initState() {
    super.initState();
    widget.visible.value = true;
  }

  @override
  void dispose() {
    widget.visible.value = false;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

// MaterialVideoControls on mobile only toggles controls visibility on tap,
// which is the expected touch behaviour: tapping the video reveals or hides
// the controls instead of pausing playback. On desktop, listen without
// entering the gesture arena so buttons and drag gestures keep working, and
// toggle playback for mouse clicks on the video area.
class _TapPlayPause extends StatefulWidget {
  const _TapPlayPause({
    required this.player,
    required this.controlsVisible,
    required this.child,
    this.centerButtons = true,
  });
  final Player player;
  final _ControlsFlag controlsVisible;
  final Widget child;
  final bool centerButtons;
  @override
  State<_TapPlayPause> createState() => _TapPlayPauseState();
}

class _TapPlayPauseState extends State<_TapPlayPause> {
  int? _pointer;
  Offset? _down;
  DateTime? _downAt;
  bool _controlsAtDown = false;
  Timer? _pending;
  DateTime? _lastTap;

  bool _onControls(Offset position) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null) return true;
    if (!_controlsAtDown) return false;
    final size = box.size;
    if (position.dy < 60 || position.dy > size.height - 104) return true;
    if (widget.centerButtons) {
      final dx = (position.dx - size.width / 2).abs();
      final dy = (position.dy - size.height / 2).abs();
      if (dx < 170 && dy < 56) return true;
    }
    return false;
  }

  void _onDown(PointerDownEvent event) {
    if (_pointer != null) return;
    _pending?.cancel();
    _pending = null;
    _pointer = event.pointer;
    _down = event.localPosition;
    _downAt = DateTime.now();
    _controlsAtDown = widget.controlsVisible.value;
  }

  void _up(PointerUpEvent event) {
    if (_pointer != event.pointer) return;
    final down = _down;
    final at = _downAt;
    _pointer = null;
    _down = null;
    _downAt = null;
    if (down == null || at == null) return;
    final now = DateTime.now();
    if ((event.localPosition - down).distance > 18 ||
        now.difference(at) > const Duration(milliseconds: 350)) {
      return;
    }
    if (_onControls(event.localPosition)) return;
    final last = _lastTap;
    _lastTap = now;
    if (last != null &&
        now.difference(last) < const Duration(milliseconds: 300)) {
      _pending?.cancel();
      _pending = null;
      return;
    }
    _pending?.cancel();
    _pending = Timer(const Duration(milliseconds: 320), () {
      _pending = null;
      if (!mounted) return;
      final player = widget.player;
      if (player.state.duration <= Duration.zero || player.state.completed) {
        return;
      }
      player.playOrPause();
    });
  }

  void _cancel(PointerCancelEvent event) {
    if (_pointer != event.pointer) return;
    _pointer = null;
    _down = null;
    _downAt = null;
    _pending?.cancel();
    _pending = null;
  }

  @override
  void dispose() {
    _pending?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.translucent,
    onPointerDown: _onDown,
    onPointerUp: _up,
    onPointerCancel: _cancel,
    child: widget.child,
  );
}

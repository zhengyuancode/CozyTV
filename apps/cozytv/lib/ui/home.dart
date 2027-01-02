import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../engine/cozy_engine.dart';
import '../engine/room_source.dart';
import '../engine/watch_room.dart';
import '../engine/ali_share.dart';
import '../engine/cloud_catalog.dart';
import '../engine/cloud_index.dart';
import '../engine/content_safety.dart';
import '../engine/douban_posters.dart';
import '../engine/douban_recommendations.dart';
import '../engine/global_search.dart';
import '../engine/local_data.dart';
import '../engine/title_match.dart';
import '../engine/models.dart';
import '../engine/source_discovery.dart';
import '../engine/uninstall.dart';
import 'source_manager.dart';
import '../engine/watch_history.dart';
import 'watch_history_page.dart';
import 'ali_share_page.dart';
import 'quark_account.dart';
import 'drive_account.dart';
import '../engine/network_path.dart';
import 'cloud_catalog_page.dart';
import 'watch.dart';
import 'room_panel.dart';
import 'room_playback.dart';
import 'network_image.dart';
import 'search_suggestions.dart';
import 'tv_search.dart';
import 'tv_navigation.dart';

typedef _SearchKey = (CozySource, String, String);
typedef _SearchGroup = MapEntry<_SearchKey, List<CozySearchHit>>;

class CozyHome extends StatefulWidget {
  const CozyHome({
    super.key,
    this.engine,
    this.discoveryFactory,
    this.recommendations,
    this.drive,
    this.cloudCatalog,
    this.cloudPosters,
    this.roomLinks,
  });
  final Stream<String>? roomLinks;
  final CozyEngine? engine;
  final CozySourceDiscovery Function()? discoveryFactory;
  final CozyRecommendations? recommendations;
  final CozyAliShareClient? drive;
  final CozyCloudCatalog? cloudCatalog;
  final CozyDoubanPosters? cloudPosters;
  @override
  State<CozyHome> createState() => _CozyHomeState();
}

class _CozyHomeState extends State<CozyHome> with WidgetsBindingObserver {
  late final _engine = widget.engine ?? CozyHttpEngine();
  late final _recommendations =
      widget.recommendations ?? CozyDoubanRecommendations();
  late final _drive =
      widget.drive ??
      CozyAliShareClient(sessionStore: const _AliDeviceSession());
  late final _catalog = widget.cloudCatalog ?? CozyCloudCatalog();
  static const _catalogKey = 'cozytv.cloudCatalog';
  late final Future<SharedPreferences> _catalogReady;
  late final _cloudPosters = widget.cloudPosters ?? CozyDoubanPosters();
  late final _globalSearch = CozyGlobalSearch(
    _engine,
    lookAhead: true,
    browse: (source, query, page) {
      if (_catalog.owns(source)) return _catalog.browse(source, query, page);
      return _catalog
          .engineFor(source, _engine)
          .browse(source, query: query, page: page);
    },
  );
  final _search = TextEditingController();
  final _searchFocus = FocusNode(debugLabel: '搜索与历史建议');
  final _suggestionRevision = ValueNotifier(0);
  late final _searchSuggestionChanges = Listenable.merge([
    _search,
    _searchFocus,
    _suggestionRevision,
  ]);
  late final Future<void> _sourcesReady;
  late final Future<SharedPreferences> _historyReady;
  Future<void> _historyWrites = Future.value();
  static const _historyKey = 'cozytv.searchHistory';
  static const _suggestKey = 'cozytv.doubanSuggestions';
  bool _onlineSuggestions = false;
  List<String> _history = [];
  List<CozySource> _sources = [];
  CozySearchRun? _searchRun;
  CozyRecommendationPage? _page;
  String? _recommendationError;
  bool _loading = true;
  bool _managing = false;
  bool _showOtherResults = false;
  bool _preferCloudResults = false;
  bool _sourcesLoaded = false;
  bool _catalogLoaded = false;
  bool _handlingRoom = false;
  bool _roomWasActive = false;
  String? _roomUiKey;
  String? _roomSearchKey;
  String? _guestMatchKey;
  bool _guestMatching = false;
  final _unavailableShares = <String>{};
  int _request = 0;
  int _recommendationRequest = 0;
  int _requestedPage = 1;

  StreamSubscription<String>? _roomLinks;

  // Advertise only sources the local search would actually use. A paused
  // source (too many failed checks) is hidden on this device, so the host
  // must not pick it or the guest can neither search nor match it.
  Iterable<CozySource> get _roomEligibleSources => _catalog
      .searchSources(_sources)
      .where((s) => cozySourceNameSafety(s) == null && allowsRoomSource(s));

  Iterable<CozySource> get _activeSearchSources {
    final base = _catalog
        .searchSources(_sources)
        .where((s) => cozySourceNameSafety(s) == null);
    if (!watchRoom.active ||
        !watchRoom.host ||
        !watchRoom.peerSupportsSources) {
      return base;
    }
    final shared = watchRoom.sharedSourceKeys;
    return base.where(
      (source) =>
          allowsRoomSource(source) && shared.contains(roomSourceKey(source)),
    );
  }

  String get _roomScopeKey {
    if (!watchRoom.active ||
        !watchRoom.host ||
        !watchRoom.peerSupportsSources) {
      return 'all';
    }
    final keys = watchRoom.sharedSourceKeys.toList()..sort();
    return 'room:${watchRoom.peerSourcesReady}:${keys.join(",")}';
  }

  String get _roomUiSignature {
    final room = watchRoom;
    final shared = room.sharedSourceKeys.toList()..sort();
    return [
      room.phase.name,
      room.host,
      room.connected,
      room.hostSelecting,
      room.peerSourcesReady,
      room.peerSupportsSources,
      shared.join(','),
      room.remote != null,
      room.guestBlocked,
      room.guestUnavailable,
      room.notice,
    ].join('|');
  }

  void _syncRoomSources() {
    if (!_sourcesLoaded || !_catalogLoaded) return;
    final keys = _roomEligibleSources.map(roomSourceKey).toSet();
    watchRoom.setLocalSourceKeys(keys);
  }

  void _onRoomChanged() {
    if (!mounted || _handlingRoom) return;
    _handlingRoom = true;
    try {
      final active = watchRoom.active;
      if (_roomWasActive &&
          !active &&
          watchRoom.notice != null &&
          ModalRoute.of(context)?.isCurrent == true) {
        _message(watchRoom.notice!);
      }
      _roomWasActive = active;
      _syncRoomSources();
      final signature = _roomUiSignature;
      if (signature != _roomUiKey) {
        _roomUiKey = signature;
        setState(() {});
      }
      final scope = _roomScopeKey;
      if (scope != _roomSearchKey) {
        _roomSearchKey = scope;
        final run = _searchRun;
        if (run != null && _search.text.trim().isNotEmpty) {
          _startSearch(_search.text.trim(), suggestSimilar: run.suggestSimilar);
        }
      }
      _maybeMatchGuestRoom();
    } finally {
      _handlingRoom = false;
    }
  }

  void _maybeMatchGuestRoom() {
    if (!mounted ||
        watchRoom.panelOpen ||
        watchRoom.host ||
        !watchRoom.connected) {
      return;
    }
    final frame = watchRoom.remote;
    if (frame == null || frame.target == null || watchRoom.hostSelecting) {
      _guestMatchKey = null;
      return;
    }
    if (watchRoom.viewer != null || _guestMatching) return;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    final key = '${watchRoom.generation}:${frame.revision}:${frame.target}';
    if (_guestMatchKey == key) return;
    _guestMatchKey = key;
    _guestMatching = true;
    unawaited(_matchGuestRoom(frame, key));
  }

  Future<void> _matchGuestRoom(RoomFrame frame, String key) async {
    final generation = watchRoom.generation;
    final target = frame.target;
    bool active() =>
        mounted &&
        watchRoom.connected &&
        !watchRoom.host &&
        !watchRoom.hostSelecting &&
        watchRoom.generation == generation &&
        watchRoom.remote?.target == target &&
        watchRoom.viewer == null;
    try {
      final open = await _roomLookup(frame, active).timeout(roomLookupTimeout);
      if (!mounted || !active()) return;
      if (open != null) {
        open();
      } else {
        watchRoom.report(false, false, mismatch: true);
      }
    } catch (_) {
      if (mounted && active()) {
        watchRoom.report(false, false, unavailable: true);
        _message('片源检查失败，请检查网络后重新匹配');
      }
    } finally {
      _guestMatching = false;
    }
  }

  Future<VoidCallback?> _roomLookup(
    RoomFrame frame,
    bool Function() active,
  ) async {
    final generation = watchRoom.generation;
    final target = frame.target;
    if (target == null) return null;
    await _sourcesReady;
    await _catalogReady;
    if (!mounted || !active()) return null;
    final selection = await findRoomSelection(
      sources: _catalog.searchSources(_sources),
      engineFor: (source) => _catalog.engineFor(source, _engine),
      title: frame.title,
      target: target,
      active: active,
    );
    if (selection == null) return null;
    return () {
      if (!mounted ||
          watchRoom.generation != generation ||
          !watchRoom.connected ||
          watchRoom.viewer != null ||
          watchRoom.remote?.target != target) {
        return;
      }
      _searchFocus.unfocus();
      final navigator = Navigator.of(context);
      navigator.popUntil((route) => route.isFirst);
      unawaited(
        navigator
            .push<bool>(
              MaterialPageRoute(
                builder: (_) => CozyWatch(
                  engine: _catalog.engineFor(selection.source, _engine),
                  source: selection.source,
                  video: selection.video,
                  roomLookup: _roomLookup,
                  roomStart: (
                    selection: selection,
                    generation: generation,
                    target: target,
                  ),
                ),
              ),
            )
            .whenComplete(() {
              if (mounted) _maybeMatchGuestRoom();
            }),
      );
    };
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _roomWasActive = watchRoom.active;
    watchRoom.addListener(_onRoomChanged);
    _roomLinks = widget.roomLinks?.listen((link) {
      if (!mounted || watchRoom.active || watchRoom.panelOpen) return;
      unawaited(showWatchRoom(context, lookup: _roomLookup, external: link));
    }, onError: (Object _) {});
    _sourcesReady = _restoreSources();
    _catalogReady = SharedPreferences.getInstance().then((prefs) {
      if (mounted) {
        _catalog.restore(prefs.getString(_catalogKey));
        setState(() => _catalogLoaded = true);
        _syncRoomSources();
      }
      return prefs;
    });
    _historyReady = SharedPreferences.getInstance().then((prefs) {
      if (mounted) {
        setState(() {
          _history = prefs.getStringList(_historyKey) ?? [];
          _onlineSuggestions = prefs.getBool(_suggestKey) ?? true;
        });
      }
      return prefs;
    });
    _loadRecommendations();
  }

  Future<void> _restoreSources() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('cozytv.sources');
      final sources = raw == null
          ? <CozySource>[]
          : (jsonDecode(raw) as List)
                .whereType<Map>()
                .map(
                  (entry) =>
                      CozySource.fromJson(Map<String, dynamic>.from(entry)),
                )
                .toList();
      if (mounted) {
        setState(() {
          _sources = sources;
          _sourcesLoaded = true;
        });
        _syncRoomSources();
      }
    } catch (error) {
      if (mounted) setState(() => _sourcesLoaded = true);
      _syncRoomSources();
      _message('读取内容源失败，请到源管理检查：$error');
    }
  }

  Future<void> _loadRecommendations({
    int page = 1,
    bool refresh = false,
  }) async {
    final request = ++_recommendationRequest;
    _requestedPage = page;
    setState(() {
      _loading = true;
      _recommendationError = null;
    });
    try {
      final result = await _recommendations.load(page: page, refresh: refresh);
      if (mounted && request == _recommendationRequest) {
        setState(() => _page = result);
      }
    } catch (error) {
      if (mounted && request == _recommendationRequest) {
        setState(() => _recommendationError = '$error');
      }
    } finally {
      if (mounted && request == _recommendationRequest) {
        setState(() => _loading = false);
      }
    }
  }

  void _message(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _manageSources() async {
    if (_managing) return;
    _managing = true;
    await _catalogReady;
    if (!mounted) return;
    _catalog.cancelBackgroundUpdate();
    _searchRun?.cancel();
    try {
      await Navigator.push<void>(
        context,
        MaterialPageRoute(
          builder: (_) => CozySourceManager(
            engine: _engine,
            discoveryFactory: widget.discoveryFactory,
            openCloudShares: _openCloudAccounts,
            cloudCatalog: _catalog,
          ),
        ),
      );
      if (!mounted) return;
      await _restoreSources();
      if (!mounted) return;
      if (_searchRun != null) {
        _startSearch(
          _searchRun!.query,
          suggestSimilar: _searchRun!.suggestSimilar,
        );
      }
    } finally {
      _managing = false;
    }
  }

  Future<void> _uninstall() async {
    final blocked = cozyUninstallBlockedReason();
    if (blocked != null) {
      _message(blocked);
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('卸载 CozyTV'),
        content: const Text(
          '将删除 CozyTV 程序目录，以及保存在本机的设置、观看历史、搜索历史和网盘账号令牌，'
          '并移除指向 CozyTV 的桌面和开始菜单快捷方式。此操作无法撤销。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('卸载'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final started = await launchCozyUninstaller();
    if (!mounted) return;
    if (!started) {
      _message('无法启动卸载程序，请手动删除安装目录与 %APPDATA%\\app.cozytv\\CozyTV');
      return;
    }
    quitCozyApp();
  }

  Future<void> _clearLocalData() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('清除本机数据'),
        content: const Text(
          '将清除保存在本机的设置、观看历史、搜索历史、源配置和网盘账号令牌。'
          'CozyTV 随后会退出，应用本体不会被删除。此操作无法撤销。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await clearCozyLocalData();
    } catch (_) {
      if (mounted) _message('清除本机数据失败，请稍后重试');
      return;
    }
    quitCozyApp();
  }

  Future<void> _submitSearch({bool suggestSimilar = true}) async {
    _searchFocus.unfocus();
    await _sourcesReady;
    await _historyReady;
    await _catalogReady;
    if (!mounted) return;
    final query = _search.text.trim();
    if (query.isEmpty) {
      _showRecommendations();
      return;
    }
    _saveHistory(
      [
        query,
        ..._history.where(
          (entry) => entry.toLowerCase() != query.toLowerCase(),
        ),
      ].take(50).toList(),
    );
    _startSearch(query, suggestSimilar: suggestSimilar);
  }

  void _saveHistory(List<String> entries) {
    setState(() => _history = entries);
    _suggestionRevision.value++;
    _historyWrites = _historyWrites
        .then((_) async {
          final prefs = await _historyReady;
          if (!await prefs.setStringList(_historyKey, entries)) {
            throw StateError('保存失败');
          }
        })
        .catchError((Object _) => _message('搜索历史保存失败'));
  }

  void _removeHistory(String term) {
    if (!_history.contains(term)) return;
    _saveHistory(_history.where((entry) => entry != term).toList());
  }

  void _clearHistory() {
    if (_history.isEmpty) return;
    _saveHistory([]);
  }

  void _startSearch(String query, {required bool suggestSimilar}) {
    if (_catalog.due) unawaited(_checkCatalogSilently());
    final request = ++_request;
    _searchRun?.cancel();
    final run = _globalSearch.create(
      query,
      _activeSearchSources.toList(),
      suggestSimilar: suggestSimilar,
      filterTitles: true,
      onChanged: () {
        if (mounted && request == _request) setState(() {});
      },
    );
    setState(() {
      _searchRun = run;
      _showOtherResults = false;
      _preferCloudResults = false;
    });
    unawaited(
      NetworkPath.shared.refresh(force: true).then((_) {
        if (mounted && request == _request) return run.start();
      }),
    );
  }

  void _showRecommendations() {
    _searchFocus.unfocus();
    ++_request;
    _searchRun?.cancel();
    setState(() {
      _searchRun = null;
      _search.clear();
    });
  }

  Future<void> _searchDetails() async {
    final run = _searchRun;
    if (run == null) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('全源搜索详情'),
        content: SizedBox(
          width: 520,
          height: 360,
          child: ListView(
            children: [
              if (run.skipped > 0) Text('${run.skipped} 个尚未适配的源未参与搜索'),
              for (final state in run.sources)
                ListTile(
                  title: Text(state.source.name),
                  subtitle: Text(
                    state.error ??
                        (state.loading
                            ? '正在搜索…'
                            : state.page == 0
                            ? (run.cancelled ? '已取消' : '等待搜索')
                            : '源站返回 ${state.count} 条结果'),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('完成'),
          ),
        ],
      ),
    );
  }

  bool _restoring = false;
  Future<void> _watchHistory() async {
    if (_restoring) return;
    _searchFocus.unfocus();
    setState(() => _restoring = true);
    try {
      final prefs = await _catalogReady;
      await _sourcesReady;
      if (!mounted) return;
      final record = await Navigator.push<WatchEntry>(
        context,
        MaterialPageRoute(builder: (_) => WatchHistoryPage(prefs)),
      );
      if (!mounted || record == null) return;
      final source = _catalog
          .configuredSources(_sources)
          .where(_catalog.enabled)
          .where((s) => watchSource(s) == record.source)
          .firstOrNull;
      if (source == null) {
        _message('原片源已停用或移除，请在源管理中恢复');
        return;
      }
      if (watchRoom.active && !watchRoom.host) {
        _message('房间中由房主选择影片，请等待房主选片');
        return;
      }
      if (watchRoom.active && !_roomAllowsSource(source)) {
        _message(
          watchRoom.peerSourcesReady ? '该片源不在双方共有的普通片源中' : '等待好友同步共同片源后再选片',
        );
        return;
      }
      final direct = record.data['direct'];
      CozyVideo? video;
      if (direct is String && !_catalog.owns(source)) {
        video = CozyVideo(id: direct, title: record.title);
      } else {
        // Re-discover opaque IDs without writing signed URLs to disk.
        for (int n = 1; n <= 3 && mounted; n++) {
          final page =
              await (_catalog.owns(source)
                      ? _catalog.browse(source, record.title, n)
                      : _catalog
                            .engineFor(source, _engine)
                            .browse(source, query: record.title, page: n))
                  .timeout(const Duration(seconds: 16));
          video = page.videos
              .where((v) => watchFingerprint(v.id) == record.id)
              .firstOrNull;
          if (video != null || page.pages <= n) break;
        }
      }
      if (!mounted) return;
      if (video == null) {
        _message('原影片已失效或未找到，请重新搜索《${record.title}》');
        return;
      }
      if (ModalRoute.of(context)?.isCurrent != true) return;
      await _open(CozySearchHit(source, video), history: record);
    } catch (_) {
      if (mounted) _message('暂时无法读取观看记录或原片源，请稍后重试');
    } finally {
      if (mounted) setState(() => _restoring = false);
    }
  }

  bool _roomAllowsSource(CozySource source) {
    if (!watchRoom.active ||
        !watchRoom.host ||
        !watchRoom.peerSupportsSources) {
      return true;
    }
    return watchRoom.peerSourcesReady &&
        watchRoom.sharedSourceKeys.contains(roomSourceKey(source));
  }

  Future<void> _open(
    CozySearchHit hit, {
    bool fromVariants = false,
    WatchEntry? history,
  }) async {
    if (watchRoom.active && !watchRoom.host) {
      _message('房间中由房主选择影片，请等待房主选片');
      return;
    }
    if (watchRoom.active && !_roomAllowsSource(hit.source)) {
      _message(
        watchRoom.peerSourcesReady ? '该片源不在双方共有的普通片源中' : '等待好友同步共同片源后再选片',
      );
      return;
    }
    Widget? switchLine(BuildContext route) => fromVariants
        ? TextButton(
            onPressed: () => Navigator.of(route).pop(),
            child: const Text('切换线路'),
          )
        : null;
    if (_catalog.owns(hit.source)) {
      final unavailable = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (route) => CozyCatalogTitle(
            history: history,
            historySource: hit.source,
            sourceAction: switchLine(route),
            catalog: _catalog,
            video: hit.video,
            drive: _drive,
          ),
        ),
      );
      if (mounted && unavailable == true) {
        setState(() => _unavailableShares.add(hit.video.id));
        _message('已隐藏失效分享，可从其他结果继续播放');
      }
      return;
    }
    final searchAgain = await Navigator.push<bool>(
      context,
      MaterialPageRoute<bool>(
        builder: (route) => CozyWatch(
          history: history,
          roomLookup: _roomLookup,
          roomHost: watchRoom.active && watchRoom.host,
          engine: _catalog.engineFor(hit.source, _engine),
          source: hit.source,
          video: hit.video,
          sourceAction: switchLine(route),
        ),
      ),
    );
    if (mounted && searchAgain == true) {
      _search.text = hit.video.title;
      await _submitSearch(suggestSimilar: false);
    }
  }

  Widget _card({
    required Key key,
    required String title,
    required String poster,
    String? badge,
    String? posterBadge,
    required VoidCallback onTap,
    Map<String, String> headers = const {},
    Future<String> Function()? posterLookup,
  }) => Card(
    key: key,
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                _posterImage(poster, headers, fallback: posterLookup),
                if (posterBadge != null)
                  Positioned(
                    right: 6,
                    bottom: 6,
                    left: 6,
                    child: Align(
                      alignment: Alignment.bottomRight,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: const Color(0xcc000000),
                          borderRadius: BorderRadius.circular(5),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 3,
                          ),
                          child: Tooltip(
                            message: posterBadge,
                            child: Text(
                              posterBadge,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.labelSmall
                                  ?.copyWith(color: const Color(0xffffffff)),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
                if (badge != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    badge,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall,
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    ),
  );

  Widget _posterImage(
    String poster,
    Map<String, String> headers, {
    Future<String> Function()? fallback,
  }) {
    Widget missing() => fallback == null
        ? const Icon(Icons.movie_outlined, size: 48)
        : FutureBuilder<String>(
            future: fallback(),
            builder: (_, result) => _posterImage(
              result.data ?? '',
              CozyDoubanRecommendations.posterHeaders,
            ),
          );
    final uri = Uri.tryParse(poster.trim());
    if (uri == null ||
        !{'https', 'http'}.contains(uri.scheme) ||
        uri.host.isEmpty) {
      return missing();
    }
    return Image(
      image: CozyNetworkImage(uri.toString(), headers: headers),
      fit: BoxFit.cover,
      errorBuilder: (_, _, _) => missing(),
    );
  }

  Future<void> _openResult(List<CozySearchHit> entries) async {
    if (entries.length == 1) {
      await _open(entries.single);
      return;
    }
    final first = entries.first;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => StatefulBuilder(
          builder: (context, refresh) => Scaffold(
            appBar: AppBar(title: Text(first.video.title)),
            body: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Text('${first.source.name} · ${entries.length} 条线路'),
                ),
                for (final (index, hit) in entries.indexed)
                  ListTile(
                    leading: const Icon(Icons.play_circle_outline),
                    title: Text(hit.video.title),
                    subtitle: Text(
                      _unavailableShares.contains(hit.video.id)
                          ? '分享已失效'
                          : '线路 ${index + 1}',
                    ),
                    enabled: !_unavailableShares.contains(hit.video.id),
                    onTap: () async {
                      await _open(hit, fromVariants: true);
                      if (context.mounted) refresh(() {});
                    },
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _searchCard(_SearchGroup group) {
    final entries = group.value;
    final first = entries.first;
    final poster = entries
        .map((hit) => hit.video.poster)
        .firstWhere((url) => url.trim().isNotEmpty, orElse: () => '');
    return _card(
      key: ValueKey(group.key),
      title: first.video.title,
      poster: poster,
      posterBadge: first.source.name,
      posterLookup: () =>
          _cloudPosters.find(first.video.title, year: first.video.year),
      onTap: () => _openResult(entries),
    );
  }

  Widget _recommendationFilters(CozyDoubanRecommendations service) => Row(
    children: [
      Expanded(
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final category in DoubanCategory.values)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(category.label),
                    showCheckmark: false,
                    selected: category == service.category,
                    onSelected: (selected) {
                      if (!selected) return;
                      service.category = category;
                      _page = null;
                      _loadRecommendations();
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
      const SizedBox(width: 8),
      DropdownButton<DoubanFeed>(
        value: service.feed,
        underline: const SizedBox.shrink(),
        items: [
          for (final feed in DoubanFeed.values)
            DropdownMenuItem(value: feed, child: Text(feed.label)),
        ],
        onChanged: (feed) {
          if (feed == null || feed == service.feed) return;
          service.feed = feed;
          _page = null;
          _loadRecommendations();
        },
      ),
      IconButton(
        tooltip: '刷新推荐',
        onPressed: _loading ? null : () => _loadRecommendations(refresh: true),
        icon: const Icon(Icons.refresh),
      ),
    ],
  );

  Widget _recommendationGrid(List<CozyRecommendation> items) => LayoutBuilder(
    builder: (context, constraints) {
      var columns = (constraints.maxWidth / 155).ceil().clamp(1, 8);
      if (items.length >= 10) {
        while (columns > 2 && items.length % columns != 0) {
          columns--;
        }
      }
      return GridView.builder(
        key: ValueKey(
          'douban-${_page?.items.hashCode}-${_page?.page}-$columns',
        ),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          childAspectRatio: .68,
          crossAxisSpacing: 16,
          mainAxisSpacing: 16,
        ),
        itemCount: items.length,
        itemBuilder: (context, index) {
          final movie = items[index];
          return _card(
            key: ValueKey('recommendation-${movie.id}'),
            title: movie.title,
            poster: movie.poster,
            posterLookup: movie.fallbackPoster.isEmpty
                ? null
                : () => Future.value(movie.fallbackPoster),
            posterBadge: movie.releaseLabel,
            badge: movie.rating.isEmpty ? '豆瓣推荐' : '豆瓣 ${movie.rating}',
            headers: CozyDoubanRecommendations.posterHeaders,
            onTap: () {
              _search.text = movie.title;
              _submitSearch(suggestSimilar: false);
            },
          );
        },
      );
    },
  );

  Widget _searchControls(CozySearchRun run, {required bool compact}) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (run.running)
        LinearProgressIndicator(
          value: run.batchTotal == 0 ? null : run.completed / run.batchTotal,
        ),
      Wrap(
        spacing: 12,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (!compact)
            Text(
              '全源搜索 · ${run.cancelled
                  ? '已停止'
                  : run.running
                  ? '搜索中'
                  : '已完成'} · ${run.completed}/${run.batchTotal} 次请求 · ${run.matchedHits.length} 条片名匹配${run.failures == 0 ? '' : ' · ${run.failures} 个失败'}',
            ),
          TextButton(onPressed: _searchDetails, child: const Text('搜索详情')),
          if (run.running)
            TextButton(onPressed: run.cancel, child: const Text('停止搜索')),
          if (!run.running && !run.cancelled && run.failures > 0)
            TextButton(onPressed: run.retryFailed, child: const Text('重试失败源')),
          if (run.showingSimilar && !_showOtherResults)
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text('相近片名，点击重新搜索'),
                for (final title
                    in run.primaryHits
                        .map((h) => h.video.title)
                        .toSet()
                        .take(4))
                  ActionChip(
                    label: Text(title, overflow: TextOverflow.ellipsis),
                    onPressed: () {
                      _search.text = title;
                      _submitSearch(suggestSimilar: false);
                    },
                  ),
              ],
            ),
          if (run.otherHits.isNotEmpty)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ChoiceChip(
                  selected: !_showOtherResults,
                  label: Text(
                    run.showingSimilar
                        ? '相近片名 (${run.primaryHits.length})'
                        : '片名匹配 (${run.matchedHits.length})',
                  ),
                  onSelected: (_) => setState(() => _showOtherResults = false),
                ),
                ChoiceChip(
                  selected: _showOtherResults,
                  label: Text('其他返回 (${run.otherHits.length})'),
                  onSelected: (_) => setState(() => _showOtherResults = true),
                ),
              ],
            ),
        ],
      ),
    ],
  );

  Widget _searchGrid(
    CozySearchRun run,
    List<CozySearchHit> hits, {
    required bool keyboard,
  }) {
    final groups = <_SearchKey, List<CozySearchHit>>{};
    for (final hit in hits) {
      final title = cozyTitleKey(hit.video.title);
      final key = (
        hit.source,
        title.isEmpty ? hit.video.title : title,
        hit.video.year.trim(),
      );
      groups.putIfAbsent(key, () => []).add(hit);
    }
    final regular = <_SearchGroup>[];
    final cloud = <_SearchGroup>[];
    for (final group in groups.entries) {
      final cloudOnly = group.value.every((hit) => hit.isCloud);
      (cloudOnly ? cloud : regular).add(group);
    }
    final showCloud =
        regular.isEmpty || (_preferCloudResults && cloud.isNotEmpty);
    final entries = showCloud ? cloud : regular;
    final tabs = Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: SegmentedButton<bool>(
          showSelectedIcon: false,
          expandedInsets: EdgeInsets.zero,
          segments: [
            ButtonSegment(
              value: false,
              enabled: regular.isNotEmpty,
              icon: const Icon(Icons.movie_outlined),
              label: Text('普通源 (${regular.length})'),
            ),
            ButtonSegment(
              value: true,
              enabled: cloud.isNotEmpty,
              icon: const Icon(Icons.cloud_outlined),
              label: Text('网盘源 (${cloud.length})'),
            ),
          ],
          selected: {showCloud},
          onSelectionChanged: (selection) =>
              setState(() => _preferCloudResults = selection.single),
        ),
      ),
    );
    return LayoutBuilder(
      builder: (context, constraints) => CustomScrollView(
        key: PageStorageKey((_request, _showOtherResults, showCloud)),
        slivers: [
          if (!keyboard)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: _searchControls(
                  run,
                  compact: constraints.maxHeight < 240,
                ),
              ),
            ),
          if (entries.isNotEmpty) ...[
            PinnedHeaderSliver(
              child: ColoredBox(
                color: Theme.of(context).scaffoldBackgroundColor,
                child: tabs,
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.only(top: 8),
              sliver: SliverGrid.builder(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: (constraints.maxWidth / 144).floor().clamp(
                    1,
                    8,
                  ),
                  mainAxisExtent: 210,
                  mainAxisSpacing: 12,
                  crossAxisSpacing: 12,
                ),
                itemCount: entries.length,
                itemBuilder: (context, index) => _searchCard(entries[index]),
              ),
            ),
          ],
          if (!keyboard && run.hasMore && !run.cancelled)
            SliverToBoxAdapter(
              child: Center(
                child: TextButton.icon(
                  onPressed: run.running ? null : run.loadMore,
                  icon: const Icon(Icons.expand_more),
                  label: const Text('加载更多搜索结果'),
                ),
              ),
            ),
          if (entries.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Text(
                  run.running
                      ? '正在搜索，结果会陆续显示…'
                      : _showOtherResults
                      ? '没有其他返回结果'
                      : '未找到相关片名，可更换关键词或继续加载更多',
                ),
              ),
            ),
        ],
      ),
    );
  }

  Future<bool?> _openAliShare({AliShareEntry? result}) => Navigator.of(context)
      .push<bool>(
        MaterialPageRoute(
          builder: (_) => CozyAliSharePage(drive: _drive, result: result),
        ),
      );

  Future<void> _openQuarkAccount() => Navigator.of(context)
      .push<void>(MaterialPageRoute(builder: (_) => const CozyQuarkAccount()));

  void _includeVerifiedSources() {
    if (!mounted || _managing) return;
    final sources = _activeSearchSources;
    unawaited(_searchRun?.addSources(sources));
  }

  Future<List<CozyCatalogUpdate>> _updateCatalog() async {
    final prefs = await _catalogReady;
    try {
      return await _catalog.update(
        onVerified: _includeVerifiedSources,
        repositories: cozyRepositories(
          prefs.getStringList('cozytv.repositories'),
        ),
      );
    } finally {
      await prefs.setString(_catalogKey, _catalog.snapshot);
    }
  }

  Future<void> _checkCatalogSilently() async {
    try {
      await _updateCatalog();
      _syncRoomSources();
      _includeVerifiedSources();
    } catch (_) {
      // Searching can continue with the bundled and last verified addresses.
    }
  }

  Future<void> _openCloudAccounts() => Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => Scaffold(
        appBar: AppBar(title: const Text('网盘账号')),
        body: ListView(
          children: [
            for (final provider in CozyCloudProvider.values)
              ListTile(
                leading: const Icon(Icons.cloud_outlined),
                title: Text(provider.label),
                subtitle: Text(switch (provider) {
                  CozyCloudProvider.alipan => '在 CozyTV 管理授权',
                  CozyCloudProvider.quark => '在 CozyTV 扫码登录、退出或切换账号',
                  _ => '管理登录、自动转存和临时副本',
                }),
                onTap: switch (provider) {
                  CozyCloudProvider.alipan => _openAliShare,
                  CozyCloudProvider.quark => _openQuarkAccount,
                  _ => () => Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) => CozyDriveAccount(provider),
                    ),
                  ),
                },
              ),
          ],
        ),
      ),
    ),
  );

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Switching to the background must keep the room alive. Announce the
    // suspension so the peer pauses its heartbeat deadline, and only end on
    // an actual engine detach / process teardown.
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      watchRoom.setBackground(true);
    } else if (state == AppLifecycleState.resumed) {
      unawaited(NetworkPath.shared.refresh(force: true));
      watchRoom.setBackground(false);
    } else if (state == AppLifecycleState.detached && watchRoom.active) {
      watchRoom.end('已退出应用，房间已关闭');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_roomLinks?.cancel());
    watchRoom.removeListener(_onRoomChanged);
    if (watchRoom.active) watchRoom.end();
    ++_request;
    ++_recommendationRequest;
    _searchRun?.cancel();
    _searchFocus.dispose();
    _suggestionRevision.dispose();
    _search.dispose();
    _recommendations.close();
    _engine.close();
    if (widget.cloudCatalog == null) _catalog.close();
    if (widget.cloudPosters == null) _cloudPosters.close();
    if (widget.drive == null) _drive.close();
    super.dispose();
  }

  Widget _roomBanner() {
    final room = watchRoom;
    final String status;
    if (!room.connected) {
      status = room.phase == RoomPhase.inviting ? '等待好友加入房间…' : '正在建立一起看连接…';
    } else if (room.host) {
      if (!room.peerSourcesReady) {
        status = '已连接，正在同步双方的共同片源…';
      } else if (room.sharedSourceKeys.isEmpty) {
        status = '双方没有共同可用的普通片源，请在源管理中启用相同片源';
      } else if (room.hostSelecting || room.remote == null) {
        status = '已连接 · 双方共有 ${room.sharedSourceKeys.length} 个普通片源，搜索并选择影片';
      } else {
        status = '正在一起看 · 双方共有 ${room.sharedSourceKeys.length} 个普通片源';
      }
    } else {
      final frame = room.remote;
      if (frame == null || room.hostSelecting) {
        status = room.hostSelecting
            ? '房主正在重新选择双方共有的片源…'
            : '已加入房间，等待房主选择双方共有的片源…';
      } else {
        status = '房主选择了《${frame.title}》，正在匹配本机片源…';
      }
    }
    return Material(
      color: Theme.of(context).colorScheme.secondaryContainer,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
        child: Row(
          children: [
            const Icon(Icons.people_outline, size: 18),
            const SizedBox(width: 8),
            Expanded(child: Text(status)),
            TextButton(
              onPressed: () => showWatchRoom(context, lookup: _roomLookup),
              child: const Text('打开房间'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _searchField() {
    if (isTv(context)) {
      return OutlinedButton.icon(
        autofocus: true,
        style: OutlinedButton.styleFrom(
          alignment: Alignment.centerLeft,
          minimumSize: const Size.fromHeight(54),
        ),
        onPressed: () async {
          final previous = _search.text;
          final prefs = await _historyReady;
          if (!mounted) return;
          const key = 'cozytv.tvInitialSuggestions';
          final term = await showDialog<String>(
            context: context,
            builder: (_) => TvSearch(
              local: [
                ..._history,
                if (previous.isNotEmpty) previous,
                ...?_page?.items.map((item) => item.title),
              ],
              online: prefs.getBool(key) ?? _onlineSuggestions,
              toggleOnline: (enabled) async {
                try {
                  if (!await prefs.setBool(key, enabled)) {
                    throw StateError('保存失败');
                  }
                } catch (_) {
                  if (mounted) _message('联想设置仅本次生效');
                }
              },
              systemKeyboard: (query) async {
                _search.text = query.isEmpty ? previous : query;
                return showDialog<String>(
                  context: context,
                  builder: (dialog) => Dialog(
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 620),
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          TextField(
                            autofocus: true,
                            controller: _search,
                            textInputAction: TextInputAction.search,
                            decoration: const InputDecoration(
                              hintText: '搜索全部内容源',
                            ),
                            onSubmitted: (text) => Navigator.pop(dialog, text),
                          ),
                          Flexible(child: _suggestions(dialog: dialog)),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              TextButton(
                                onPressed: () => Navigator.pop(dialog),
                                child: const Text('取消'),
                              ),
                              FilledButton(
                                onPressed: () =>
                                    Navigator.pop(dialog, _search.text),
                                child: const Text('搜索'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          );
          if (!mounted) return;
          _search.text = term ?? previous;
          if (term != null) await _submitSearch();
        },
        icon: const Icon(Icons.search),
        label: Text(
          _search.text.isEmpty ? '搜索全部内容源 · 支持拼音首字母' : _search.text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      );
    }
    return Focus(
      focusNode: _searchFocus,
      canRequestFocus: false,
      skipTraversal: true,
      child: TextField(
        controller: _search,
        textInputAction: TextInputAction.search,
        onSubmitted: (_) => _submitSearch(),
        onTapOutside: (_) => _searchFocus.unfocus(),
        decoration: InputDecoration(
          hintText: '搜索全部内容源',
          border: const OutlineInputBorder(),
          suffixIcon: IconButton(
            onPressed: _submitSearch,
            icon: const Icon(Icons.search),
          ),
        ),
      ),
    );
  }

  Future<void> _toggleSuggestions(bool enabled) async {
    setState(() => _onlineSuggestions = enabled);
    _suggestionRevision.value++;
    try {
      final prefs = await _historyReady;
      if (!await prefs.setBool(_suggestKey, enabled)) throw StateError('保存失败');
    } catch (_) {
      _message('联想设置仅本次生效');
    }
  }

  Widget _suggestions({BuildContext? dialog}) => ListenableBuilder(
    listenable: _searchSuggestionChanges,
    builder: (context, _) {
      if (dialog == null && !_searchFocus.hasFocus) {
        return const SizedBox.shrink();
      }
      final value = _search.value;
      final composing =
          value.isComposingRangeValid && !value.composing.isCollapsed;
      return Padding(
        padding: EdgeInsets.only(
          bottom: dialog == null ? MediaQuery.viewInsetsOf(context).bottom : 0,
        ),
        child: CozySearchSuggestions(
          key: ValueKey(composing),
          query: value.text.trim(),
          history: _history,
          local: (_page?.items ?? const <CozyRecommendation>[]).map(
            (item) => item.title,
          ),
          online: _onlineSuggestions,
          toggleOnline: _toggleSuggestions,
          suggest: composing
              ? (_) async => const <String>[]
              : _cloudPosters.suggest,
          select: (term) {
            if (dialog != null) {
              Navigator.pop(dialog, term);
              return;
            }
            _search.text = term;
            _submitSearch();
          },
          removeHistory: _removeHistory,
          clearHistory: _clearHistory,
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final home = LayoutBuilder(builder: _buildHome);
    if (!isTv(context)) return home;
    return PopScope(
      canPop: _searchRun == null,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && _searchRun != null) _showRecommendations();
      },
      child: home,
    );
  }

  Widget _buildHome(BuildContext context, BoxConstraints viewport) {
    final run = _searchRun;
    final results =
        (_showOtherResults ? run?.otherHits : run?.primaryHits) ??
        <CozySearchHit>[];
    final hits = results
        .where(
          (hit) =>
              !_catalog.owns(hit.source) ||
              !_unavailableShares.contains(hit.video.id),
        )
        .toList();
    final recommendations = _page?.items ?? <CozyRecommendation>[];
    final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    final compact = keyboard || viewport.maxHeight < 500;
    return Scaffold(
      // The search box stays at the top while suggestions cover the grid.
      resizeToAvoidBottomInset: false,
      appBar: AppBar(
        title: const FittedBox(fit: BoxFit.scaleDown, child: Text('CozyTV')),
        actions: [
          IconButton(
            tooltip: '观看历史',
            onPressed: _restoring ? null : _watchHistory,
            icon: _restoring
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.ondemand_video),
          ),
          RoomButton(lookup: _roomLookup, compact: viewport.maxWidth < 460),
          TextButton.icon(
            onPressed: _manageSources,
            icon: const Icon(Icons.settings_input_component),
            label: const Text('源管理'),
          ),
          if (cozyUninstallAvailable || cozyClearLocalDataAvailable)
            PopupMenuButton<String>(
              tooltip: '更多',
              icon: const Icon(Icons.more_vert),
              itemBuilder: (context) => [
                if (cozyClearLocalDataAvailable)
                  const PopupMenuItem<String>(
                    value: 'clear-data',
                    child: Text('清除本机数据…'),
                  ),
                if (cozyUninstallAvailable)
                  const PopupMenuItem<String>(
                    value: 'uninstall',
                    child: Text('卸载 CozyTV…'),
                  ),
              ],
              onSelected: (value) {
                if (value == 'uninstall') _uninstall();
                if (value == 'clear-data') _clearLocalData();
              },
            ),
          const SizedBox(width: 12),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1400),
          child: SafeArea(
            top: false,
            minimum: EdgeInsets.all(compact ? 8 : 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!compact) ...[
                  Text(
                    run == null ? '豆瓣推荐' : '全源搜索',
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    run == null
                        ? '发现好片，点击影片即可全源查找播放。'
                        : '普通源和网盘源分开展示，数量按合并后的影片卡片计算。',
                  ),
                  const SizedBox(height: 16),
                ],
                if (watchRoom.active) ...[
                  _roomBanner(),
                  const SizedBox(height: 10),
                ],
                Row(
                  key: const ValueKey('search-row'),
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: _searchField()),
                    if (run != null) ...[
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: _showRecommendations,
                        child: const Text('返回推荐'),
                      ),
                    ],
                  ],
                ),
                Expanded(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (run != null)
                        _searchGrid(run, hits, keyboard: keyboard)
                      else
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SizedBox(height: compact ? 4 : 16),
                            if (!keyboard) ...[
                              if (_recommendations
                                  case final CozyDoubanRecommendations service)
                                _recommendationFilters(service),
                              if (_loading) const LinearProgressIndicator(),
                              if (_recommendationError != null)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 8),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        '推荐加载失败：$_recommendationError',
                                        maxLines: 3,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      TextButton(
                                        onPressed: _loading
                                            ? null
                                            : () => _loadRecommendations(
                                                page: _requestedPage,
                                                refresh: true,
                                              ),
                                        child: const Text('重试推荐'),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                            const SizedBox(height: 8),
                            Expanded(
                              child: recommendations.isEmpty
                                  ? Center(
                                      child: Text(
                                        _loading
                                            ? '正在加载豆瓣推荐…'
                                            : _recommendationError != null
                                            ? '暂时无法获取豆瓣推荐，请稍后重试'
                                            : '本页暂无更多推荐',
                                      ),
                                    )
                                  : _recommendationGrid(recommendations),
                            ),
                            if (!keyboard)
                              Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  IconButton(
                                    tooltip: '上一页',
                                    onPressed:
                                        !_loading &&
                                            _page != null &&
                                            _page!.page > 1
                                        ? () => _loadRecommendations(
                                            page: _page!.page - 1,
                                          )
                                        : null,
                                    icon: const Icon(Icons.chevron_left),
                                  ),
                                  Text('第 ${_page?.page ?? 1} 页 · 推荐来自豆瓣'),
                                  IconButton(
                                    tooltip: '下一页',
                                    onPressed:
                                        !_loading && (_page?.hasMore ?? false)
                                        ? () => _loadRecommendations(
                                            page: _page!.page + 1,
                                          )
                                        : null,
                                    icon: const Icon(Icons.chevron_right),
                                  ),
                                ],
                              ),
                          ],
                        ),
                      Align(
                        alignment: Alignment.topLeft,
                        child: _suggestions(),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AliDeviceSession implements AliSessionStore {
  const _AliDeviceSession();
  static const _key = 'cozytv.alipan.refresh';
  static const _storage = FlutterSecureStorage(
    mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  );

  @override
  Future<String?> read() => _storage.read(key: _key);

  @override
  Future<void> write(String? token) => token == null
      ? _storage.delete(key: _key)
      : _storage.write(key: _key, value: token);
}

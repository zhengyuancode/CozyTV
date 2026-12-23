import 'package:material_ui/material_ui.dart';

import '../engine/cloud_index.dart';
import '../engine/quark_share.dart';
import '../engine/models.dart';
import 'watch.dart';

class CozyQuarkSharePage extends StatefulWidget {
  const CozyQuarkSharePage({
    super.key,
    required this.title,
    required this.share,
    required this.session,
  });
  final String title;
  final CozyCloudShare share;
  final String? Function() session;

  @override
  State<CozyQuarkSharePage> createState() => _CozyQuarkSharePageState();
}

class _CozyQuarkSharePageState extends State<CozyQuarkSharePage> {
  late final _client = CozyQuarkShare(widget.share, session: widget.session);
  final _path = <({String id, String name})>[];
  List<QuarkShareFile> _files = [];
  bool _busy = false;
  bool _hasMore = false;
  int _page = 1;
  String? _error;

  @override
  void initState() {
    super.initState();
    _run(() async {
      var result = await _client.list();
      if (!mounted) return;
      final path = [(id: '0', name: widget.title)];
      while (path.length <= 4 &&
          !result.hasMore &&
          result.files.length == 1 &&
          result.files.single.folder &&
          !path.any((folder) => folder.id == result.files.single.id)) {
        final folder = result.files.single;
        result = await _client.list(folder: folder.id);
        if (!mounted) return;
        path.add((id: folder.id, name: folder.name));
      }
      _showFolder(path, result);
      if (!result.hasMore &&
          result.files.length == 1 &&
          !result.files.single.folder) {
        await _play(result.files.single);
      }
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showFolder(
    List<({String id, String name})> path,
    QuarkSharePage result,
  ) {
    setState(() {
      _path
        ..clear()
        ..addAll(path);
      _files = result.files;
      _page = 1;
      _hasMore = result.hasMore;
    });
  }

  Future<void> _openFolder(List<({String id, String name})> path) =>
      _run(() async {
        final result = await _client.list(folder: path.last.id);
        if (mounted) _showFolder(path, result);
      });

  Future<void> _more() => _run(() async {
    final next = _page + 1;
    final result = await _client.list(folder: _path.last.id, page: next);
    if (!mounted) return;
    final seen = _files.map((file) => file.id).toSet();
    setState(() {
      _files = [..._files, ...result.files.where((file) => seen.add(file.id))];
      _page = next;
      _hasMore = result.hasMore;
    });
  });

  Future<void> _play(QuarkShareFile video) async {
    final episode = CozyEpisode(
      video.name,
      Uri(scheme: 'cozycloud', host: 'episode', pathSegments: [video.id]),
      playId: video.id,
    );
    final detail = CozyVideo(
      id: video.id,
      title: widget.title,
      lines: [
        CozyLine('夸克网盘', [episode], folder: _path.last.name),
      ],
    );
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (route) => CozyWatch.resolved(
          video: detail,
          sourceId: 'quark',
          readDetail: () async => detail,
          resolvePlayback: (_) => _client.playback(video),
          quark: (drive: _client, fileFor: (CozyEpisode _) => video),
          resolvePreview: (_) => _client.preview(video),
          resolveOriginal: (_) => _client.playback(video, originalOnly: true),
          autoPlaySingle: true,
          onChangeSource: () => Navigator.pop(route),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _client.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.title)),
    body: ListView(
      padding: const EdgeInsets.all(20),
      children: [
        if (_busy) const LinearProgressIndicator(),
        if (_error case final error?) ListTile(title: Text(error)),
        if (_path.length > 1)
          ListTile(
            leading: const Icon(Icons.arrow_upward),
            title: Text(_path.last.name),
            subtitle: const Text('返回上一级'),
            onTap: _busy
                ? null
                : () => _openFolder(_path.sublist(0, _path.length - 1)),
          ),
        for (final file in _files)
          ListTile(
            leading: Icon(
              file.folder ? Icons.folder_outlined : Icons.play_circle_outline,
            ),
            title: Text(file.name),
            onTap: _busy
                ? null
                : () => file.folder
                      ? _openFolder([..._path, (id: file.id, name: file.name)])
                      : _run(() => _play(file)),
          ),
        if (!_busy && _path.isNotEmpty && _files.isEmpty)
          const ListTile(title: Text('本页没有可预览的视频或目录')),
        if (_hasMore)
          TextButton(
            onPressed: _busy ? null : _more,
            child: const Text('加载更多文件'),
          ),
      ],
    ),
  );
}

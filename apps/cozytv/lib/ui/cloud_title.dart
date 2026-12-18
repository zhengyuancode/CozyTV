import 'package:material_ui/material_ui.dart';

import 'transfer_settings.dart';

import '../engine/ali_share.dart';
import '../engine/cloud_episodes.dart';
import '../engine/cloud_index.dart';
import '../engine/models.dart';
import '../engine/quark_share.dart';
import 'ali_share_page.dart';
import 'quark_account.dart';
import 'quark_share_page.dart';
import 'watch.dart';

class CozyCloudTitle extends StatefulWidget {
  const CozyCloudTitle({
    super.key,
    required this.video,
    required this.share,
    required this.ali,
    this.sourceAction,
  });

  final CozyVideo video;
  final CozyCloudShare share;
  final CozyAliShareClient ali;
  final Widget? sourceAction;

  @override
  State<CozyCloudTitle> createState() => _CozyCloudTitleState();
}

class _CozyCloudTitleState extends State<CozyCloudTitle> {
  late final _transfers = playerTransfers(context);
  late final _aliShare = AliShare.parse(widget.share.url.toString());
  CozyQuarkShare? _quark;
  String? _quarkSession;
  bool _authorizing = true;
  bool _ready = false;
  bool _unavailable = false;
  String? _error;

  bool get _isAli => widget.share.provider == CozyCloudProvider.alipan;

  late final _aliEpisodes = CozyCloudEpisodes<AliShareFile>(
    root: 'root',
    label: '阿里云盘',
    read: (folder, cursor) async {
      final result = await widget.ali.list(
        _aliShare!,
        folder: folder,
        marker: cursor,
      );
      return (
        entries: [
          for (final file in result.files)
            (id: file.id, name: file.name, folder: file.folder, file: file),
        ],
        next: result.next,
      );
    },
  );

  late final _quarkEpisodes = CozyCloudEpisodes<QuarkShareFile>(
    root: '0',
    label: '夸克网盘',
    read: (folder, cursor) async {
      final page = int.tryParse(cursor) ?? 1;
      final result = await _quark!.list(folder: folder, page: page);
      return (
        entries: [
          for (final file in result.files)
            (id: file.id, name: file.name, folder: file.folder, file: file),
        ],
        next: result.hasMore ? '${page + 1}' : '',
      );
    },
  );

  @override
  void initState() {
    super.initState();
    if (!_isAli) {
      _quark = CozyQuarkShare(widget.share, session: () => _quarkSession);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _authorize();
    });
  }

  Future<void> _authorize() async {
    setState(() {
      _authorizing = true;
      _error = null;
    });
    try {
      final allowed = _isAli
          ? await ensureCozyAliLogin(context, widget.ali)
          : (_quarkSession = await ensureCozyQuarkLogin(context)) != null;
      if (mounted) setState(() => _ready = allowed);
    } catch (_) {
      if (mounted) setState(() => _error = '暂时无法验证网盘账号，请重试');
    } finally {
      if (mounted) setState(() => _authorizing = false);
    }
  }

  Future<CozyVideo> _readDetail() async {
    if (_isAli) return _aliEpisodes.detail(widget.video, active: () => mounted);
    try {
      return await _quarkEpisodes.detail(widget.video, active: () => mounted);
    } on QuarkLoginRequired {
      if (!mounted) rethrow;
      _quarkSession = await ensureCozyQuarkLogin(context, force: true);
      if (_quarkSession == null || !mounted) rethrow;
      return _quarkEpisodes.detail(widget.video, active: () => mounted);
    }
  }

  Future<CozyPlayback> _resolve(
    CozyEpisode episode, {
    bool previewOnly = false,
  }) async {
    if (previewOnly) await _transfers.release();
    if (!_isAli) {
      final file = _quarkEpisodes.fileFor(episode);
      Future<CozyPlayback> resolve() => previewOnly
          ? _quark!.preview(file)
          : _quark!.playback(file, transfers: _transfers);
      try {
        return await resolve();
      } on QuarkLoginRequired {
        if (!mounted) rethrow;
        _quarkSession = await ensureCozyQuarkLogin(context, force: true);
        if (_quarkSession == null) rethrow;
        return resolve();
      }
    }
    final file = _aliEpisodes.fileFor(episode);
    Future<CozyPlayback> resolve() => previewOnly
        ? widget.ali.preview(_aliShare!, file)
        : widget.ali.playback(_aliShare!, file, transfers: _transfers);
    try {
      return await resolve();
    } on AliLoginRequired {
      if (!mounted || !await ensureCozyAliLogin(context, widget.ali)) {
        throw const AliLoginRequired();
      }
      return resolve();
    }
  }

  Future<void> _openFiles() async {
    final unavailable = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => _isAli
            ? CozyAliSharePage(
                drive: widget.ali,
                result: (title: widget.video.title, share: _aliShare!),
              )
            : CozyQuarkSharePage(
                title: widget.video.title,
                share: widget.share,
                session: () => _quarkSession,
              ),
      ),
    );
    if (mounted && unavailable == true) Navigator.pop(context, true);
  }

  @override
  void dispose() {
    _transfers.close().whenComplete(() => _quark?.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _ready
      ? CozyWatch.resolved(
          video: widget.video,
          readDetail: _readDetail,
          resolvePlayback: _resolve,
          resolvePreview: (episode) => _resolve(episode, previewOnly: true),
          autoPlaySingle: true,
          onUnavailable: (error) => _unavailable =
              error is AliShareUnavailable || error is QuarkShareUnavailable,
          onChangeSource: () => Navigator.pop(context, _unavailable),
          sourceAction: Wrap(
            children: [
              if (widget.sourceAction case final action?) action,
              TextButton(onPressed: _openFiles, child: const Text('浏览网盘文件')),
            ],
          ),
        )
      : Scaffold(
          appBar: AppBar(
            title: Text(widget.video.title),
            actions: [if (widget.sourceAction case final action?) action],
          ),
          body: Center(
            child: _authorizing
                ? const CircularProgressIndicator()
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_error case final error?) Text(error),
                      FilledButton(
                        onPressed: _authorize,
                        child: const Text('打开分享'),
                      ),
                    ],
                  ),
          ),
        );
}

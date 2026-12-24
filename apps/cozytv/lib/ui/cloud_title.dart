import 'dart:async';

import '../engine/drive_session.dart';
import '../engine/drive_transfer.dart';
import 'drive_account.dart';

import 'package:material_ui/material_ui.dart';

import '../engine/ali_share.dart';
import '../engine/cloud_episodes.dart';
import '../engine/cloud_index.dart';
import '../engine/models.dart';
import '../engine/public_share.dart';
import '../engine/cloud_media.dart';
import '../engine/quark_share.dart';
import '../engine/quark_vault.dart';
import 'ali_share_page.dart';
import 'quark_account.dart';
import 'quark_share_page.dart';
import 'watch.dart';
import '../engine/watch_history.dart';

class CozyCloudTitle extends StatefulWidget {
  const CozyCloudTitle({
    super.key,
    required this.video,
    required this.share,
    this.alternatives = const [],
    required this.ali,
    this.sourceAction,
    this.history,
    this.historySource,
  });

  final CozyVideo video;
  final WatchEntry? history;
  final CozySource? historySource;
  final CozyCloudShare share;
  final List<CozyCloudShare> alternatives;
  final CozyAliShareClient ali;
  final Widget? sourceAction;

  @override
  State<CozyCloudTitle> createState() => _CozyCloudTitleState();
}

class _CozyCloudTitleState extends State<CozyCloudTitle> {
  late final _aliShare = AliShare.parse(widget.share.url.toString());
  CozyQuarkShare? _quark;
  CozyPublicShare? _public;
  DriveTransfer? _transfer;
  Future<CozyPlayback>? _pending;
  int _generation = 0;
  CozyEpisode? _resume;
  CozyEpisode? _selected;
  Future<void> _account() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => CozyDriveAccount(widget.share.provider),
      ),
    );
    if (!mounted) return;
    try {
      final next = await connectDrive(widget.share.provider);
      if (!mounted) {
        await next?.session.close();
        return;
      }
      _releaseAccount();
      _transfer = next;
      setState(() {
        _generation++;
        _resume = _selected;
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(e is DriveProblem ? e.message : '暂时无法验证网盘账号')),
        );
      }
    }
  }

  void _releaseAccount() {
    final drive = _transfer;
    if (drive == null) return;
    _transfer = null;
    final pending = _pending;
    drive.close();
    unawaited(() async {
      try {
        await pending;
      } catch (_) {}
      try {
        if (drive.enabled == true) {
          final sweep = DriveTransfer(drive.session, drive.prefs);
          await sweep.clean(released: drive.played);
        }
      } catch (_) {
        // An uncertain copy stays untouched for manual review.
      } finally {
        await drive.session.close();
      }
    }());
  }

  Future<CozyPlayback> _playShare(CozyEpisode episode) async {
    final public = _public!;
    _selected = episode;
    final generation = _generation;
    if (widget.share.provider == CozyCloudProvider.uc) {
      final direct = await public.checkedOriginal(episode);
      if (!mounted || generation != _generation || _selected != episode) {
        throw const DriveProblem('已退出播放或切换剧集');
      }
      if (direct != null) return direct;
    }
    try {
      if (_transfer == null) {
        final opened = await connectDrive(widget.share.provider);
        if (!mounted || generation != _generation || _selected != episode) {
          await opened?.session.close();
          throw const DriveProblem('已退出播放或切换剧集');
        }
        if (_transfer != null) {
          await opened?.session.close();
        } else {
          _transfer = opened;
        }
      }
      final drive = _transfer;
      if (drive != null && drive.enabled == true) {
        final pending = drive.play(public.selected(episode));
        _pending = pending;
        try {
          return await pending;
        } finally {
          if (identical(_pending, pending)) _pending = null;
        }
      }
      if (!public.playable(episode)) {
        throw DriveProblem(
          drive == null ? '请点「网盘账号」登录并开启自动转存' : '请在「网盘账号」开启自动转存',
        );
      }
    } on DriveProblem catch (e) {
      if (!public.playable(episode) ||
          !mounted ||
          generation != _generation ||
          _selected != episode) {
        rethrow;
      }
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('${e.message}，仅尝试分享预览')));
    } catch (_) {
      if (!mounted || generation != _generation || _selected != episode) {
        rethrow;
      }
      if (!public.playable(episode)) throw const DriveProblem('无法验证网盘账号，请重新登录');
    }
    return public.playback(episode);
  }

  String? _quarkSession;
  bool _authorizing = true;
  bool _ready = false;
  bool _unavailable = false;
  String? _error;

  bool get _isAli => widget.share.provider == CozyCloudProvider.alipan;

  late final _aliEpisodes = CozyCloudEpisodes<AliShareFile>(
    root: 'root',
    label: '阿里云盘 · 原文件',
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
    final provider = widget.share.provider;
    if (provider == CozyCloudProvider.uc ||
        provider == CozyCloudProvider.baidu) {
      _public = CozyPublicShare(widget.share);
      return;
    }
    if (!_isAli) {
      _quark = CozyQuarkShare(
        widget.share,
        session: () => _quarkSession,
        alternatives: widget.alternatives,
      );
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
    } on QuarkVaultLocked catch (e) {
      if (mounted) setState(() => _error = e.toString());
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
    bool originalOnly = false,
  }) async {
    if (!_isAli) {
      final file = _quarkEpisodes.fileFor(episode);
      Future<CozyPlayback> resolve() => previewOnly
          ? _quark!.preview(file)
          : _quark!.playback(file, originalOnly: originalOnly);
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
    try {
      return await widget.ali.playback(_aliShare!, file);
    } on AliLoginRequired {
      if (!mounted || !await ensureCozyAliLogin(context, widget.ali)) {
        throw const AliLoginRequired();
      }
      return widget.ali.playback(_aliShare!, file);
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
    _releaseAccount();
    _public?.close();
    _quark?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_public case final drive?) {
      return CozyWatch.resolved(
        key: ValueKey(_generation),
        history: _resume == null ? widget.history : null,
        historySource: widget.historySource,
        shareKey: watchFingerprint(widget.share.url.toString()),
        video: widget.video,
        sourceId: widget.share.provider.name,
        readDetail: () => drive.detail(widget.video),
        resolvePlayback: _playShare,
        allowsAddress: (uri) =>
            _transfer?.serves(uri) == true ||
            allowsCloudMedia(widget.share.provider, uri),
        autoPlaySingle: true,
        resumeEpisodeId: _resume?.playId,
        onChangeSource: () => Navigator.pop(context),
        sourceAction: Wrap(
          children: [
            if (widget.sourceAction case final action?) action,
            TextButton(onPressed: _account, child: const Text('网盘账号')),
          ],
        ),
      );
    }
    return _ready
        ? CozyWatch.resolved(
            video: widget.video,
            history: widget.history,
            historySource: widget.historySource,
            shareKey: watchFingerprint(widget.share.url.toString()),
            readDetail: _readDetail,
            resolvePlayback: _resolve,
            quark: _isAli
                ? null
                : (drive: _quark!, fileFor: _quarkEpisodes.fileFor),
            resolveOriginal: _isAli
                ? null
                : (episode) => _resolve(episode, originalOnly: true),
            resolvePreview: _isAli
                ? null
                : (episode) => _resolve(episode, previewOnly: true),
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
}

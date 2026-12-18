import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'transfer_settings.dart';

import 'package:qr_flutter/qr_flutter.dart';

import '../engine/ali_share.dart';
import '../engine/models.dart';
import '../engine/qr_login.dart';
import 'direct_watch.dart';

class CozyAliSharePage extends StatefulWidget {
  const CozyAliSharePage({super.key, required this.drive, this.result});
  final CozyAliShareClient drive;
  final AliShareEntry? result;

  @override
  State<CozyAliSharePage> createState() => _CozyAliSharePageState();
}

class _CozyAliSharePageState extends State<CozyAliSharePage> {
  late final _transfers = playerTransfers(context);
  final _link = TextEditingController();
  final _code = TextEditingController();
  final _folders = <({String id, String title})>[];
  final _files = <AliShareFile>[];
  AliShare? _share;
  String _next = '';
  String? _error;
  bool _busy = false;
  bool _unavailable = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.result == null) {
        _run(widget.drive.restoreSession);
      } else {
        _openResult();
      }
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _unavailable = false;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = '$error';
          _unavailable = error is AliShareUnavailable;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _login({bool switchAccount = false}) async {
    final signedIn = await ensureCozyAliLogin(
      context,
      widget.drive,
      switchAccount: switchAccount,
    );
    if (mounted && signedIn) setState(() {});
    return signedIn;
  }

  Future<void> _openResult() => _run(() async {
    final result = widget.result!;
    if (!await _login()) return;
    await _loadShare(result.share, result.title);
    if (mounted &&
        _next.isEmpty &&
        _files.length == 1 &&
        !_files.single.folder) {
      await _playVideo(_files.single);
    }
  });

  Future<void> _openLink() async {
    final share = AliShare.parse(_link.text, code: _code.text);
    if (share == null) {
      setState(() => _error = '请输入阿里云盘分享链接');
      return;
    }
    await _run(() => _loadShare(share, '分享文件'));
  }

  Future<void> _loadShare(AliShare share, String title) async {
    final page = await widget.drive.list(share);
    if (!mounted) return;
    setState(() {
      _share = share;
      _folders
        ..clear()
        ..add((id: 'root', title: title));
      _files
        ..clear()
        ..addAll(page.files);
      _next = page.next;
    });
  }

  Future<void> _openFolder(String id, String title, {bool back = false}) =>
      _run(() async {
        final page = await widget.drive.list(_share!, folder: id);
        if (!mounted) return;
        setState(() {
          if (back) {
            _folders.removeLast();
          } else {
            _folders.add((id: id, title: title));
          }
          _files
            ..clear()
            ..addAll(page.files);
          _next = page.next;
        });
      });

  Future<void> _more() => _run(() async {
    final marker = _next;
    final page = await widget.drive.list(
      _share!,
      folder: _folders.last.id,
      marker: marker,
    );
    if (!mounted) return;
    final ids = _files.map((file) => file.id).toSet();
    setState(() {
      _files.addAll(page.files.where((file) => ids.add(file.id)));
      _next = page.next == marker ? '' : page.next;
    });
  });

  Future<void> _playVideo(AliShareFile file) async {
    final share = _share!;
    if (!await _login()) return;
    final CozyPlayback playback;
    try {
      playback = await widget.drive.playback(
        share,
        file,
        transfers: _transfers,
      );
    } on AliLoginRequired {
      if (!mounted || !await _login()) return;
      await _watch(
        file,
        await widget.drive.playback(share, file, transfers: _transfers),
      );
      return;
    }
    await _watch(file, playback);
  }

  Future<void> _watch(AliShareFile file, CozyPlayback playback) async {
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => CozyDirectWatch(
          refresh: () =>
              widget.drive.playback(_share!, file, transfers: _transfers),
          preview: () => widget.drive.preview(_share!, file),
          title: file.name,
          movieTitle: widget.result?.title ?? _folders.first.title,
          playback: playback,
        ),
      ),
    );
    await _transfers.release();
  }

  @override
  void dispose() {
    unawaited(_transfers.close());
    _link.dispose();
    _code.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final share = _share;
    final result = widget.result;
    return Scaffold(
      appBar: AppBar(
        title: Text(result?.title ?? '阿里云盘'),
        actions: [
          if (result == null) ...[
            if (widget.drive.signedIn)
              TextButton(
                onPressed: _busy
                    ? null
                    : () => _run(() async {
                        await _login(switchAccount: true);
                      }),
                child: const Text('切换账号'),
              ),
            TextButton(
              onPressed: _busy
                  ? null
                  : widget.drive.signedIn
                  ? () => _run(widget.drive.signOut)
                  : () => _run(() async {
                      await _login();
                    }),
              child: Text(widget.drive.signedIn ? '退出登录' : '扫码登录'),
            ),
            const SizedBox(width: 12),
          ],
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 900),
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              if (result == null) ...[
                ListTile(
                  title: const Text('参与全源搜索'),
                  subtitle: Text(widget.drive.signedIn ? '已登录' : '未登录'),
                ),
                if (widget.drive.signedIn)
                  ListTile(
                    title: const Text('临时播放'),
                    subtitle: const Text('自动转存与副本清理'),
                    onTap: _busy
                        ? null
                        : () => showDialog<void>(
                            context: context,
                            builder: (_) => TransferSettings(
                              open: widget.drive.accountDrive,
                            ),
                          ),
                  ),
                TextField(
                  controller: _link,
                  enabled: !_busy,
                  onSubmitted: (_) => _openLink(),
                  decoration: const InputDecoration(labelText: '阿里云盘分享链接'),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _code,
                  enabled: !_busy,
                  onSubmitted: (_) => _openLink(),
                  decoration: const InputDecoration(labelText: '提取码（如有）'),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: _busy ? null : _openLink,
                    child: const Text('打开分享'),
                  ),
                ),
              ] else if (_unavailable)
                FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: const Text('返回并换源'),
                )
              else if (share == null && !_busy)
                FilledButton(onPressed: _openResult, child: const Text('打开分享')),
              if (_busy) const LinearProgressIndicator(),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(_error!),
                ),
              if (share != null) ...[
                ListTile(
                  title: Text(_folders.last.title),
                  leading: _folders.length > 1
                      ? IconButton(
                          tooltip: '上一级目录',
                          onPressed: _busy
                              ? null
                              : () {
                                  final parent = _folders[_folders.length - 2];
                                  _openFolder(
                                    parent.id,
                                    parent.title,
                                    back: true,
                                  );
                                },
                          icon: const Icon(Icons.arrow_upward),
                        )
                      : null,
                ),
                for (final file in _files)
                  ListTile(
                    leading: Icon(
                      file.folder
                          ? Icons.folder_outlined
                          : Icons.play_circle_outline,
                    ),
                    title: Text(file.name),
                    onTap: _busy
                        ? null
                        : () => file.folder
                              ? _openFolder(file.id, file.name)
                              : _run(() => _playVideo(file)),
                  ),
                if (_files.isEmpty) const ListTile(title: Text('本页暂无视频或子目录')),
                if (_next.isNotEmpty)
                  TextButton(
                    onPressed: _busy ? null : _more,
                    child: const Text('加载更多文件'),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

Future<bool> ensureCozyAliLogin(
  BuildContext context,
  CozyAliShareClient drive, {
  bool switchAccount = false,
}) async {
  if (!switchAccount) await drive.restoreSession();
  if (!context.mounted) return false;
  if (!switchAccount && drive.signedIn) return true;
  final token = await showDialog<String>(
    context: context,
    builder: (_) => _AliLoginDialog(drive: drive),
  );
  if (!context.mounted || token == null) return false;
  await drive.signIn(token);
  return context.mounted;
}

class _AliLoginDialog extends StatefulWidget {
  const _AliLoginDialog({required this.drive});
  final CozyAliShareClient drive;
  @override
  State<_AliLoginDialog> createState() => _AliLoginDialogState();
}

class _AliLoginDialogState extends State<_AliLoginDialog> {
  AliQrCode? _code;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ModalRoute.of(context)?.isCurrent == true) _login();
    });
  }

  Future<void> _login() async {
    setState(() {
      _code = null;
      _error = null;
    });
    try {
      final token = await waitForQrLogin(
        start: widget.drive.startLogin,
        poll: widget.drive.pollLogin,
        showCode: (code) => setState(() => _code = code),
        active: () => mounted && ModalRoute.of(context)?.isCurrent == true,
        lifetime: const Duration(minutes: 2),
      );
      if (mounted &&
          token != null &&
          ModalRoute.of(context)?.isCurrent == true) {
        Navigator.pop(context, token);
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('扫码登录阿里云盘'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_error != null)
          Text(_error!)
        else if (_code == null)
          const CircularProgressIndicator()
        else ...[
          SizedBox.square(
            dimension: 200,
            child: QrImageView(
              data: _code!.imageData,
              size: 200,
              backgroundColor: const Color(0xffffffff),
            ),
          ),
          const SizedBox(height: 8),
          const Text('用阿里云盘 App 扫码并确认。授权保存在本机，可在源管理中退出或切换账号。'),
        ],
      ],
    ),
    actions: [
      if (_error != null)
        TextButton(onPressed: _login, child: const Text('重新生成')),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
    ],
  );
}

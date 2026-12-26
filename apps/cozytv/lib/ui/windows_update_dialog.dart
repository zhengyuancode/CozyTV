import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../engine/app_update.dart';
import '../engine/uninstall.dart';
import '../engine/windows_update.dart';
import 'update_dialog.dart';

Future<void> _openReleasePage(CozyUpdate update) async {
  final opened = await openCozyReleasePage(update.release.page);
  if (!opened) {
    await Clipboard.setData(
      ClipboardData(text: update.release.page.toString()),
    );
  }
}

/// 应用内更新入口：先做前置检查，再弹出下载、校验、解压和重启进度。
Future<void> runCozyWindowsUpdate(
  BuildContext context,
  CozyUpdate update,
) async {
  final blocked = cozyWindowsUpdateBlockedReason();
  if (blocked != null) {
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('暂时无法应用内更新'),
        content: SizedBox(
          width: 420,
          child: Text('$blocked。\n\n也可以前往发布页手动下载新版 ZIP 覆盖更新，设置和历史记录不会丢失。'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('关闭'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              unawaited(_openReleasePage(update));
            },
            child: const Text('前往发布页'),
          ),
        ],
      ),
    );
    return;
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => CozyWindowsUpdateDialog(update: update),
  );
}

class CozyWindowsUpdateDialog extends StatefulWidget {
  const CozyWindowsUpdateDialog({super.key, required this.update});

  final CozyUpdate update;

  @override
  State<CozyWindowsUpdateDialog> createState() =>
      _CozyWindowsUpdateDialogState();
}

class _CozyWindowsUpdateDialogState extends State<CozyWindowsUpdateDialog> {
  CozyWindowsUpdateCancelToken _cancelToken = CozyWindowsUpdateCancelToken();
  CozyPreparedWindowsUpdate? _prepared;
  CozyWindowsUpdateStage _stage = CozyWindowsUpdateStage.preparing;
  int _receivedBytes = 0;
  int? _totalBytes;
  String? _error;
  bool _cancelling = false;
  bool _handedOff = false;

  @override
  void initState() {
    super.initState();
    unawaited(_prepare());
  }

  @override
  void dispose() {
    if (!_handedOff) {
      _cancelToken.cancel();
      final prepared = _prepared;
      _prepared = null;
      if (prepared != null) unawaited(prepared.discard());
    }
    super.dispose();
  }

  Future<void> _prepare() async {
    final token = _cancelToken;
    try {
      final prepared = await prepareCozyWindowsUpdate(
        release: widget.update.release,
        cancelToken: token,
        onProgress: (progress) {
          if (!mounted || _handedOff || token.isCancelled) return;
          setState(() {
            _stage = progress.stage;
            _receivedBytes = progress.receivedBytes;
            _totalBytes = progress.totalBytes;
          });
        },
      );
      if (!mounted) {
        await prepared.discard();
        return;
      }
      _prepared = prepared;
      setState(() => _stage = CozyWindowsUpdateStage.launching);
      // Keep the staging directory alive if the dialog closes while the
      // updater starts; the worker owns cleanup once it has been launched.
      _handedOff = true;
      final launched = await launchCozyWindowsUpdater(
        installDirectory: cozyInstallDirectory,
        stagingDirectory: prepared.stagingDirectory,
        pid: pid,
        version: prepared.version,
      );
      if (!launched) {
        _handedOff = false;
        await prepared.discard();
        _prepared = null;
        if (!mounted) return;
        setState(() => _error = '无法启动更新程序，请重试或前往发布页下载');
        return;
      }
      if (!mounted) return;
      await Future<void>.delayed(const Duration(milliseconds: 350));
      if (!mounted) return;
      quitCozyApp();
    } on CozyWindowsUpdateCancelled {
      if (mounted) Navigator.of(context).pop();
    } catch (error) {
      if (!mounted) return;
      if (_cancelling) {
        Navigator.of(context).pop();
        return;
      }
      final message = error is CozyWindowsUpdateException
          ? error.message
          : '准备更新失败，请重试或前往发布页下载';
      setState(() => _error = message);
    }
  }

  void _cancel() {
    if (_cancelling || _handedOff) return;
    _cancelling = true;
    _cancelToken.cancel();
    setState(() {});
  }

  void _retry() {
    if (_handedOff) return;
    final prepared = _prepared;
    _prepared = null;
    if (prepared != null) unawaited(prepared.discard());
    _cancelToken = CozyWindowsUpdateCancelToken();
    _cancelling = false;
    _error = null;
    _stage = CozyWindowsUpdateStage.preparing;
    _receivedBytes = 0;
    _totalBytes = null;
    setState(() {});
    unawaited(_prepare());
  }

  void _close() {
    final prepared = _prepared;
    _prepared = null;
    if (prepared != null) unawaited(prepared.discard());
    Navigator.of(context).pop();
  }

  Future<void> _goToReleasePage() async {
    _close();
    await _openReleasePage(widget.update);
  }

  String get _stageLabel => switch (_stage) {
    CozyWindowsUpdateStage.preparing => '正在准备更新…',
    CozyWindowsUpdateStage.downloading => '正在下载更新包…',
    CozyWindowsUpdateStage.verifying => '正在校验更新包…',
    CozyWindowsUpdateStage.extracting => '正在解压更新包…',
    CozyWindowsUpdateStage.validating => '正在检查更新内容…',
    CozyWindowsUpdateStage.launching => '更新已准备好，正在关闭并重启…',
  };

  String _formatBytes(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).round()} KB';
    return '$bytes B';
  }

  String? get _downloadLabel {
    if (_stage != CozyWindowsUpdateStage.downloading) return null;
    final total = _totalBytes;
    if (total != null && total > 0) {
      final percent = (_receivedBytes / total * 100).clamp(0, 100).round();
      return '${_formatBytes(_receivedBytes)} / ${_formatBytes(total)}（$percent%）';
    }
    return _receivedBytes > 0 ? _formatBytes(_receivedBytes) : null;
  }

  @override
  Widget build(BuildContext context) {
    final error = _error;
    final canCancel =
        error == null &&
        !_cancelling &&
        !_handedOff &&
        _stage != CozyWindowsUpdateStage.launching;
    final progress = _stage == CozyWindowsUpdateStage.downloading
        ? (_totalBytes != null && _totalBytes! > 0
              ? (_receivedBytes / _totalBytes!).clamp(0.0, 1.0)
              : null)
        : null;
    return AlertDialog(
      title: Text(error == null ? '正在更新 CozyTV' : '更新失败'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('目标版本：${widget.update.release.label}'),
            const SizedBox(height: 12),
            if (error == null) ...[
              Text(_stageLabel),
              const SizedBox(height: 12),
              LinearProgressIndicator(value: progress),
              if (_downloadLabel != null) ...[
                const SizedBox(height: 8),
                Text(_downloadLabel!, style: const TextStyle(fontSize: 12)),
              ],
              const SizedBox(height: 12),
              const Text('不会删除观看历史、设置和登录状态。', style: TextStyle(fontSize: 12)),
            ] else
              Text(
                error,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.error,
                  height: 1.4,
                ),
              ),
          ],
        ),
      ),
      actions: [
        if (error != null) ...[
          TextButton(onPressed: _close, child: const Text('关闭')),
          TextButton(
            onPressed: () => unawaited(_goToReleasePage()),
            child: const Text('查看发布页'),
          ),
          FilledButton(onPressed: _retry, child: const Text('重试')),
        ] else if (canCancel)
          TextButton(
            onPressed: _cancel,
            child: Text(_cancelling ? '正在取消…' : '取消'),
          ),
      ],
    );
  }
}

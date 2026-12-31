import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../engine/cloud_index.dart';
import '../engine/drive_session.dart';
import '../engine/drive_transfer.dart';
import 'drive_mount_dialog.dart';

Future<DriveTransfer?> connectDrive(CozyCloudProvider provider) async {
  final prefs = await SharedPreferences.getInstance();
  final session = await NativeDriveSession.connect(provider);
  return session == null
      ? null
      : DriveTransfer(
          session,
          prefs,
          readMount: provider == CozyCloudProvider.uc
              ? () => readUcMount(session.scope)
              : null,
        );
}

class CozyDriveAccount extends StatefulWidget {
  const CozyDriveAccount(this.provider, {super.key});
  final CozyCloudProvider provider;
  @override
  State<CozyDriveAccount> createState() => _CozyDriveAccountState();
}

class _CozyDriveAccountState extends State<CozyDriveAccount> {
  DriveTransfer? _drive;
  bool _busy = false;
  String? _message;
  bool _changed = false;
  @override
  void initState() {
    super.initState();
    _run(_refresh);
  }

  void _release() {
    final old = _drive;
    _drive = null;
    old?.close();
    if (old != null) unawaited(old.session.close());
  }

  Future<void> _refresh() async {
    _release();
    final drive = await connectDrive(widget.provider);
    if (mounted) {
      _drive = drive;
    } else {
      await drive?.session.close();
    }
  }

  Future<void> _run(Future<void> Function() work) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await work();
    } on DriveProblem catch (e) {
      _message = e.message;
    } catch (_) {
      _message = '暂时无法连接网盘，请重试';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _auth(bool logout) async {
    _release();
    _changed = true;
    final ok = await NativeDriveSession.authorize(
      widget.provider,
      logout: logout,
    );
    if (!mounted) return;
    if (logout && ok) {
      _message = '已退出本机登录';
      return;
    }
    await _refresh();
    if (ok && _drive == null) _message = '未确认登录，请完成验证后再返回';
  }

  @override
  void dispose() {
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final drive = _drive;
    return Scaffold(
      appBar: AppBar(title: Text(widget.provider.label)),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_busy) const LinearProgressIndicator(),
          ListTile(
            title: Text(drive == null ? '尚未确认登录' : '已验证本机账号'),
            subtitle: const Text('授权窗口仅用于登录。选集和播放都在 CozyTV 内完成。'),
          ),
          Wrap(
            spacing: 12,
            children: [
              FilledButton(
                onPressed: _busy ? null : () => _run(() => _auth(false)),
                child: Text(drive == null ? '登录网盘' : '切换账号'),
              ),
              TextButton(
                onPressed: _busy ? null : () => _run(_refresh),
                child: const Text('重新验证'),
              ),
              TextButton(
                onPressed: _busy ? null : () => _run(() => _auth(true)),
                child: const Text('退出本机登录'),
              ),
            ],
          ),
          if (drive != null) ...[
            SwitchListTile(
              title: const Text('自动转存当前视频并播放'),
              subtitle: const Text(
                '开启后会在此账号根目录创建 CozyTV_play_ 开头的独立目录，占用网盘空间。每次只转存选中的视频，优先播放原文件。退出播放后核对并清理本次副本。中断时在下次使用时检查超过 24 小时的副本。请仅转存有权保存的内容。',
              ),
              value: drive.enabled == true,
              onChanged: _busy
                  ? null
                  : (v) => _run(() async {
                      await drive.enable(v);
                      _changed = true;
                    }),
            ),
            if (drive.uc)
              ListTile(
                title: const Text('原画备用挂载（可选）'),
                subtitle: const Text('仅适用于已有原文件读取权限的 WebDAV 服务。'),
                trailing: const Icon(Icons.chevron_right),
                onTap: _busy
                    ? null
                    : () =>
                          _run(() => editUcMount(context, drive.session.scope)),
              ),
            ListTile(
              title: const Text('清理本机创建的临时副本'),
              subtitle: const Text('正在使用或无法核实归属的文件会保留。'),
              onTap: _busy
                  ? null
                  : () => _run(() async {
                      final confirm = await showDialog<bool>(
                        context: context,
                        builder: (ctx) => AlertDialog(
                          title: const Text('清理临时副本？'),
                          content: const Text(
                            '只清理此账号中由本机转存且核对无误的闲置文件，之后播放时需要重新转存。',
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(ctx, false),
                              child: const Text('取消'),
                            ),
                            FilledButton(
                              onPressed: () => Navigator.pop(ctx, true),
                              child: const Text('清理'),
                            ),
                          ],
                        ),
                      );
                      if (confirm != true || !mounted) return;
                      await drive.clean(expiredOnly: false);
                      _message = '已检查临时副本';
                    }),
            ),
            if (_changed)
              TextButton(
                onPressed: _busy ? null : () => Navigator.pop(context),
                child: const Text('完成并返回'),
              ),
          ],
          if (_message != null)
            Padding(padding: const EdgeInsets.all(16), child: Text(_message!)),
        ],
      ),
    );
  }
}

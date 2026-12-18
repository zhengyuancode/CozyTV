import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:material_ui/material_ui.dart';

import '../engine/cloud_transfer.dart';

class _SecureTransfers implements TransferStore {
  const _SecureTransfers();
  static const _storage = FlutterSecureStorage(
    mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  );
  @override
  Future<String?> read(String key) => _storage.read(key: key);
  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
}

const _notice =
    '仅在分享原画不可用时，将当前播放的文件转存到此账号的 CozyTV/临时播放，占用网盘空间。换集或退出播放时自动清理本机创建的副本，不清空回收站。异常退出或网络中断时可能残留。';

CloudTransfers playerTransfers(BuildContext context) =>
    CloudTransfers(const _SecureTransfers(), (provider, name) async {
      if (!context.mounted) return null;
      return showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: Text('允许${provider.label}临时转存？'),
          scrollable: true,
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(name, maxLines: 2, overflow: TextOverflow.ellipsis),
              const SizedBox(height: 12),
              const Text(_notice),
              const SizedBox(height: 12),
              const Text('本机记住此账号的选择。可在「网盘账号」修改或手动清理。'),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('仅用分享'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('允许自动转存'),
            ),
          ],
        ),
      );
    });

class TransferSettings extends StatefulWidget {
  const TransferSettings({super.key, required this.open});
  final Future<TemporaryDrive> Function() open;
  @override
  State<TransferSettings> createState() => _TransferSettingsState();
}

class _TransferSettingsState extends State<TransferSettings> {
  final _manager = CloudTransfers(
    const _SecureTransfers(),
    (_, _) async => null,
  );
  late final _drive = widget.open();
  bool? _enabled;
  bool _loaded = false;
  int _pending = 0;
  bool _busy = true;
  String? _message;

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run({bool? enable, bool clean = false}) async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final drive = await _drive;
      if (enable != null) await _manager.configure(drive, enable);
      if (clean) await _manager.clean(drive);
      _enabled = await _manager.permission(drive);
      _loaded = true;
      _pending = await _manager.pending(drive);
      if (clean) _message = _pending == 0 ? '清理完成' : '正在播放或暂时无法清理，请稍后重试';
    } catch (_) {
      _message = '操作失败，请确认账号和网络后重新打开';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('临时播放'),
    content: SizedBox(
      width: 380,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text(_notice),
          if (_busy) const LinearProgressIndicator(),
          if (_loaded) ...[
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('自动转存当前集'),
              subtitle: _enabled == null ? const Text('首次需要时询问') : null,
              value: _enabled ?? false,
              onChanged: _busy ? null : (value) => _run(enable: value),
            ),
            TextButton(
              onPressed: _busy || _pending == 0
                  ? null
                  : () => _run(clean: true),
              child: Text('清理本机记录的副本（$_pending）'),
            ),
          ],
          if (_message != null) Text(_message!),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('完成'),
      ),
    ],
  );
}

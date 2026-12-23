import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:material_ui/material_ui.dart';

import '../engine/quark_share.dart' show QuarkMount;

const _storage = FlutterSecureStorage(
  mOptions: MacOsOptions(usesDataProtectionKeychain: false),
);

class DriveMountDialog extends StatefulWidget {
  const DriveMountDialog({
    super.key,
    required this.configured,
    this.label = "夸克",
  });
  final bool configured;
  final String label;
  @override
  State<DriveMountDialog> createState() => DriveMountDialogState();
}

class DriveMountDialogState extends State<DriveMountDialog> {
  final _address = TextEditingController();
  final _user = TextEditingController();
  final _password = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _address.dispose();
    _user.dispose();
    _password.dispose();
    super.dispose();
  }

  void _save() {
    try {
      final mount = QuarkMount(
        _address.text,
        user: _user.text,
        password: _password.text,
      );
      Navigator.pop(context, (mount: mount));
    } on FormatException {
      setState(() => _error = '请检查 HTTPS 地址，用户名和密码需同时填写或留空');
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('${widget.label}原画备用挂载'),
    scrollable: true,
    content: SizedBox(
      width: 410,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '填写你信任的 WebDAV 服务中对应此${widget.label}账号根目录的地址。播放时服务将收到临时目录和文件名。只填挂载服务的凭据，请勿填写网盘密码或 Cookie。',
          ),
          TextField(
            controller: _address,
            autocorrect: false,
            enableSuggestions: false,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
              labelText: 'HTTPS 挂载根地址',
              hintText: 'https://dav.example.com/drive/',
            ),
          ),
          TextField(
            controller: _user,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(labelText: '挂载用户名（可选）'),
          ),
          TextField(
            controller: _password,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(labelText: '挂载密码（可选）'),
          ),
          if (_error case final message?) Text(message),
        ],
      ),
    ),
    actions: [
      if (widget.configured)
        TextButton(
          onPressed: () => Navigator.pop(context, (mount: null as QuarkMount?)),
          child: const Text('移除挂载'),
        ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _save, child: const Text('保存')),
    ],
  );
}

Future<String?> readUcMount(String scope) => _storage.read(key: '$scope.mount');
Future<void> editUcMount(BuildContext context, String scope) async {
  final configured = await readUcMount(scope) != null;
  if (!context.mounted) return;
  final result = await showDialog<({QuarkMount? mount})>(
    context: context,
    builder: (_) => DriveMountDialog(configured: configured, label: 'UC'),
  );
  if (result == null) return;
  await _storage.write(
    key: '$scope.mount',
    value: result.mount?.encodeForStorage(),
  );
}

import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../engine/quark_share.dart';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/io_client.dart';
import 'package:material_ui/material_ui.dart';

import 'transfer_settings.dart';

import 'package:qr_flutter/qr_flutter.dart';

import '../engine/quark_login.dart';
import '../engine/qr_login.dart';
import 'system_proxy.dart';

const _storage = FlutterSecureStorage(
  mOptions: MacOsOptions(usesDataProtectionKeychain: false),
);
const _key = 'cozytv.quark.session';

Future<CozyQuarkLogin> _client() async {
  final proxy = await cozyCatalogProxy();
  // Keep local phone-to-desktop sign-in on the direct route when possible.
  String route(Uri uri) {
    final configured = proxy ?? HttpClient.findProxyFromEnvironment(uri);
    return configured == 'DIRECT' ? configured : 'DIRECT; $configured';
  }

  return CozyQuarkLogin(IOClient(HttpClient()..findProxy = route));
}

Future<String?> ensureCozyQuarkLogin(
  BuildContext context, {
  bool force = false,
}) async {
  final previous = await _storage.read(key: _key);
  if (!force && previous != null) {
    final client = await _client();
    try {
      if (await client.isValid(previous)) return previous;
    } finally {
      client.close();
    }
  }
  if (!context.mounted) return null;
  return _login(context);
}

Future<String?> _login(BuildContext context) => showDialog<String>(
  context: context,
  builder: (_) => const _QuarkQrDialog(),
);

class CozyQuarkAccount extends StatefulWidget {
  const CozyQuarkAccount({super.key});

  @override
  State<CozyQuarkAccount> createState() => _CozyQuarkAccountState();
}

class _CozyQuarkAccountState extends State<CozyQuarkAccount> {
  late Future<String?> _session = _storage.read(key: _key);

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('夸克网盘')),
    body: FutureBuilder<String?>(
      future: _session,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) return const Center(child: Text('无法读取本机登录态'));
        final saved = snapshot.data != null;
        return ListView(
          children: [
            ListTile(
              title: Text(saved ? '本机已保存登录态' : '未登录'),
              trailing: FilledButton(
                onPressed: () async {
                  final result = await _login(context);
                  if (mounted && result != null) {
                    setState(() => _session = Future.value(result));
                  }
                },
                child: Text(saved ? '切换账号' : '扫码登录'),
              ),
            ),
            if (saved)
              ListTile(
                title: const Text('临时播放'),
                subtitle: const Text('自动转存与副本清理'),
                onTap: () async {
                  final client = http.Client();
                  try {
                    await showDialog<void>(
                      context: context,
                      builder: (_) => TransferSettings(
                        open: () =>
                            CozyQuarkShare.accountDrive(client, snapshot.data!),
                      ),
                    );
                  } finally {
                    client.close();
                  }
                },
              ),
            if (saved)
              ListTile(
                title: const Text('退出本机账号'),
                onTap: () async {
                  try {
                    await _storage.delete(key: _key);
                    if (mounted) setState(() => _session = Future.value());
                  } catch (_) {
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(
                      context,
                    ).showSnackBar(const SnackBar(content: Text('无法清除本机登录态')));
                  }
                },
              ),
          ],
        );
      },
    ),
  );
}

class _QuarkQrDialog extends StatefulWidget {
  const _QuarkQrDialog();

  @override
  State<_QuarkQrDialog> createState() => _QuarkQrDialogState();
}

class _QuarkQrDialogState extends State<_QuarkQrDialog> {
  CozyQuarkLogin? _clientInstance;
  Uri? _qr;
  String? _error;
  int _attempt = 0;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    if (_saving) return;
    final attempt = ++_attempt;
    _clientInstance?.close();
    _clientInstance = null;
    setState(() {
      _qr = null;
      _error = null;
    });

    bool isActive() =>
        mounted &&
        attempt == _attempt &&
        ModalRoute.of(context)?.isCurrent == true;

    CozyQuarkLogin? client;
    var stage = '初始化夸克登录';
    try {
      final login = client = await _client();
      if (!isActive()) return;
      _clientInstance = login;
      final session = await waitForQrLogin(
        start: () {
          stage = '申请夸克二维码';
          return login.start();
        },
        poll: (challenge) {
          stage = '检查夸克扫码状态';
          return login.poll(challenge.token);
        },
        showCode: (challenge) => setState(() => _qr = challenge?.url),
        active: isActive,
        lifetime: const Duration(minutes: 4),
      );
      if (session == null || !isActive()) return;
      stage = '保存夸克登录状态';
      setState(() => _saving = true);
      await _storage.write(key: _key, value: session);
      if (mounted && isActive()) {
        Navigator.pop(context, session);
      }
    } on LoginQrExpired catch (error) {
      if (isActive()) setState(() => _error = error.toString());
    } catch (error) {
      if (isActive()) {
        final detail = switch (error) {
          PlatformException() when stage == '保存夸克登录状态' => '无法写入系统钥匙串',
          PlatformException() => '本机存储或系统配置不可用',
          TimeoutException() => '连接夸克超时',
          SocketException() => '无法连接夸克',
          _ => '请重新尝试',
        };
        setState(() {
          _saving = false;
          _error = '$stage失败，$detail';
        });
      }
    } finally {
      if (identical(_clientInstance, client)) _clientInstance = null;
      client?.close();
    }
  }

  @override
  void dispose() {
    _clientInstance?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('登录夸克网盘'),
    content: SizedBox(
      width: 270,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_saving)
            const Text('正在保存登录状态…')
          else if (_error case final error?)
            Text(error)
          else if (_qr case final qr?) ...[
            QrImageView(
              data: qr.toString(),
              size: 210,
              backgroundColor: Colors.white,
            ),
            const SizedBox(height: 12),
            const Text('请用夸克 App 扫码并确认登录'),
          ] else
            const CircularProgressIndicator(),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: !_saving && (_qr != null || _error != null) ? _start : null,
        child: const Text('刷新二维码'),
      ),
      TextButton(
        onPressed: _saving ? null : () => Navigator.pop(context),
        child: const Text('取消'),
      ),
    ],
  );
}

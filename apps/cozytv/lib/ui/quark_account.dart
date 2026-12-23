import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/io_client.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../engine/models.dart';
import '../engine/quark_login.dart';
import '../engine/quark_vault.dart';
import '../engine/quark_share.dart';

import 'package:shared_preferences/shared_preferences.dart';

import '../engine/qr_login.dart';
import 'system_proxy.dart';
import 'drive_mount_dialog.dart';

const _storage = FlutterSecureStorage(
  mOptions: MacOsOptions(usesDataProtectionKeychain: false),
);
const _key = QuarkVault.sessionKey;
// flutter_secure_storage expects the native CFString value for
// kSecUseAuthenticationUIFail. Background work must never request a password.
const _silent = MacOsOptions(
  usesDataProtectionKeychain: false,
  authenticationUIBehavior: 'u_AuthUIF',
);
final _vault = QuarkVault((key, background) async {
  try {
    return await _storage.read(key: key, mOptions: background ? _silent : null);
  } on PlatformException {
    throw const QuarkVaultLocked();
  }
});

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
  final previous = force ? null : await _vault.read(_key);
  if (previous != null) {
    final client = await _client();
    try {
      if (await client.isValid(previous)) return previous;
      _vault.replaceSession(null);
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
  late Future<String?> _session = _vault.read(_key);

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('夸克网盘')),
    body: FutureBuilder<String?>(
      future: _session,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('无法读取夸克登录态'),
                if (Platform.isMacOS)
                  const Padding(
                    padding: EdgeInsets.all(16),
                    child: Text('若系统询问是否允许 CozyTV 访问夸克登录态，可在系统弹窗中选“始终允许”。'),
                  ),
                FilledButton(
                  onPressed: () => setState(() => _session = _vault.read(_key)),
                  child: const Text('重新读取'),
                ),
              ],
            ),
          );
        }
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
              _TransferSettings(
                key: ValueKey(snapshot.data.hashCode),
                cookie: snapshot.data!,
              ),
            if (saved)
              _CheckSavedQuality(
                key: ValueKey(snapshot.data.hashCode.toString()),
              ),
            if (saved)
              ListTile(
                title: const Text('退出本机账号'),
                onTap: () async {
                  try {
                    await _storage
                        .delete(key: _key)
                        .then((_) => _vault.replaceSession(null))
                        .timeout(const Duration(seconds: 20));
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
      await _storage
          .write(key: _key, value: session)
          .then((_) => _vault.replaceSession(session))
          .timeout(const Duration(seconds: 20));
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
          TimeoutException() when _saving => '请检查系统钥匙串授权后重试',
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

const _usedTransfer = 'cozytv.quark.hasTransferSettings';

Timer? _maintenance;
void _scheduleMaintenance() {
  _maintenance?.cancel();
  _maintenance = Timer(const Duration(seconds: 5), cleanCozyQuarkOnLaunch);
}

QuarkTemporaryDrive quarkTemporaryDrive(
  String cookie, {
  bool background = false,
}) => QuarkTemporaryDrive(
  cookie,
  onMaintenanceNeeded: _scheduleMaintenance,
  read: (key) => _vault.read(key, background: background),
  write: (key, value) async {
    if (value != null) {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_usedTransfer) != true) {
        await prefs.setBool(_usedTransfer, true);
      }
      await _storage.write(
        key: key,
        value: value,
        mOptions: background ? _silent : null,
      );
    } else {
      await _storage.delete(key: key, mOptions: background ? _silent : null);
    }
  },
);

Future<String> checkCozyQuarkQuality({
  bool background = false,
  bool compareReads = false,
  Future<String> Function(CozyPlayback)? decode,
}) async {
  QuarkTemporaryDrive? drive;
  try {
    Future<String?> readForCheck(String key) => _vault.read(
      key,
      background: background,
      foregroundWait: const Duration(seconds: 90),
    );
    final cookie = await readForCheck(_key);
    if (cookie == null) return '夸克尚未登录';
    drive = QuarkTemporaryDrive(
      cookie,
      read: readForCheck,
      write: (_, _) async => throw StateError('画质检查禁止写入转存记录'),
    );
    return await drive
        .checkSavedQuality(decode: decode, compareReads: compareReads)
        .timeout(
          Duration(
            seconds:
                (decode == null ? 60 : 360) +
                (compareReads ? 85 : 0) +
                (background ? 0 : 90),
          ),
        );
  } on QuarkVaultLocked {
    final record = drive == null ? '夸克登录态' : '夸克转存记录';
    return '需要允许 CozyTV 读取$record。请在系统提示中确认后重试。';
  } on QuarkLoginRequired {
    return '需要重新登录夸克';
  } on TimeoutException {
    return '夸克请求超时';
  } catch (_) {
    return '无法核对夸克副本，请稍后重试';
  } finally {
    await drive?.close();
  }
}

Future<void> cleanCozyQuarkOnLaunch() async {
  try {
    if ((await SharedPreferences.getInstance()).getBool(_usedTransfer) !=
        true) {
      return;
    }
    final cookie = await _vault.read(_key, background: true);
    if (cookie == null) return;
    final drive = quarkTemporaryDrive(cookie, background: true);
    try {
      if (await drive.pending()) await drive.cleanPending(expiredOnly: true);
    } finally {
      await drive.close();
    }
  } catch (_) {
    // Offline or signed out. Keep the record for a later authenticated retry.
  }
}

Future<bool> authorizeQuarkTransfer(
  BuildContext context,
  QuarkTemporaryDrive drive, {
  required bool manual,
  required bool Function() active,
}) async {
  final enabled = await drive.enabled();
  if (!context.mounted || !active()) return false;
  if (enabled == true) return true;
  if (!manual && enabled == false) return false;
  final allow = await confirmTemporaryPlayback(
    context,
    sessionOnly: drive.sessionOnly,
    manual: manual,
  );
  if (allow == null || !context.mounted || !active()) return false;
  if (allow || !manual) await drive.setEnabled(allow);
  return allow;
}

Future<bool?> confirmTemporaryPlayback(
  BuildContext context, {
  bool sessionOnly = false,
  bool manual = false,
}) => showDialog<bool>(
  context: context,
  builder: (dialog) => AlertDialog(
    title: const Text('启用夸克临时转存？'),
    content: SingleChildScrollView(
      child: Text(
        '直连失败或疑似只能试看时，将当前选集保存到夸克网盘 CozyTV/临时播放 下的独立子目录，占用网盘空间。画质取决于账号和文件权限。\n\n'
        '最近两集可重复播放。超过两集或停止使用满 24 小时后，应用运行且账号可用时会自动清理。无法核实的文件会保留。\n\n'
        '${manual
            ? "将核对当前账号并开启自动临时转存。若只能核实本次登录，重新登录需再次授权。"
            : sessionOnly
            ? "本次授权仅限当前登录。请在换号或退出登录前清理临时文件，重新登录需再次授权。"
            : "此选择仅对当前账号生效。"}可在「网盘账号 → 夸克网盘」修改。',
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(dialog, false),
        child: Text(manual ? '取消' : '仅直连'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(dialog, true),
        child: const Text('同意并开启'),
      ),
    ],
  ),
);

class _CheckSavedQuality extends StatefulWidget {
  const _CheckSavedQuality({super.key});
  @override
  State<_CheckSavedQuality> createState() => _CheckSavedQualityState();
}

class _CheckSavedQualityState extends State<_CheckSavedQuality> {
  String? _report;
  bool _busy = false;
  @override
  Widget build(BuildContext context) => ListTile(
    title: const Text('检查转存画质'),
    subtitle: Text(
      _busy ? '正在核对原文件和转码…' : _report ?? '只读检查最近两份副本的可用地址，不转存或删除文件。',
    ),
    trailing: const Icon(Icons.video_file_outlined),
    onTap: _busy
        ? null
        : () async {
            setState(() => _busy = true);
            final report = await checkCozyQuarkQuality();
            if (mounted) {
              setState(() {
                _busy = false;
                _report = report;
              });
            }
          },
  );
}

class _TransferSettings extends StatefulWidget {
  const _TransferSettings({super.key, required this.cookie});
  final String cookie;
  @override
  State<_TransferSettings> createState() => _TransferSettingsState();
}

class _TransferSettingsState extends State<_TransferSettings> {
  bool _enabled = false;
  bool _busy = false;
  bool _pending = false;
  bool _sessionOnly = false;
  bool _hasMount = false;
  String? _message;
  @override
  void initState() {
    super.initState();
    _update();
  }

  Future<void> _update({
    bool? enable,
    bool clean = false,
    bool forget = false,
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    final drive = quarkTemporaryDrive(widget.cookie);
    try {
      _enabled = await drive.enabled() == true;
      _sessionOnly = drive.sessionOnly;
      if (!mounted) return;
      if (enable == true &&
          await confirmTemporaryPlayback(context, sessionOnly: _sessionOnly) !=
              true) {
        return;
      }
      if (!mounted) return;
      if (enable != null) {
        await drive.setEnabled(enable);
        _enabled = enable;
      }
      _hasMount = await drive.hasMount();
      _pending = await drive.pending();
      if (forget && _pending) {
        await drive.forgetPending();
        _pending = false;
        _message = '已移除本机记录，未删除任何网盘文件';
      } else if (clean && _pending) {
        await drive.cleanPending();
        _hasMount = await drive.hasMount();
        _pending = await drive.pending();
        _message = '已提交清理请求';
      } else if (clean) {
        _message = '没有待清理记录';
      }
    } catch (e) {
      _message =
          e is QuarkShareError ||
              e is QuarkLoginRequired ||
              e is QuarkVaultLocked
          ? e.toString()
          : '无法读取或更新转存设置，请稍后重试';
    } finally {
      await drive.close();
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _editMount() async {
    final choice = await showDialog<({QuarkMount? mount})>(
      context: context,
      builder: (_) => DriveMountDialog(configured: _hasMount),
    );
    if (choice == null || !mounted || _busy) return;
    setState(() => _busy = true);
    final drive = quarkTemporaryDrive(widget.cookie);
    try {
      await drive.setMount(choice.mount);
      _hasMount = choice.mount != null;
      _message = _hasMount ? '已保存，将在下次读取副本时验证' : '已移除本机挂载设置';
    } catch (_) {
      _message = '无法更新挂载设置';
    } finally {
      await drive.close();
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      SwitchListTile(
        title: const Text('自动临时转存'),
        value: _enabled,
        onChanged: _busy ? null : (value) => _update(enable: value),
        subtitle: Text(
          _sessionOnly
              ? '仅限本次登录。保留最近两集，停止使用满 24 小时后自动清理。请在换号或退出登录前清理。'
              : '直连失败或只有短预览时自动转存。保留最近两集，停止使用满 24 小时后自动清理。关闭后仍会清理已有副本。',
        ),
      ),
      ListTile(
        title: const Text('原画备用挂载（可选）'),
        subtitle: Text(
          _hasMount ? '已配置 · 夸克未提供原文件时检查同一副本' : '仅适用于已有原文件读取权限的 WebDAV 服务。',
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: _busy ? null : _editMount,
      ),
      ListTile(
        title: const Text('清理临时播放文件'),
        subtitle: Text(
          _busy
              ? '正在检查…'
              : _message ?? (_pending ? '有待核对的转存记录' : '仅清理 CozyTV 创建并核实的文件'),
        ),
        trailing: const Icon(Icons.cleaning_services_outlined),
        onTap: _busy ? null : () => _update(clean: true),
      ),
      if (_pending && !_busy)
        TextButton(
          onPressed: () async {
            final confirmed = await showDialog<bool>(
              context: context,
              builder: (dialog) => AlertDialog(
                title: const Text('仅移除本机清理记录？'),
                content: const Text(
                  '如果文件已自行处理或决定保留，可移除该账号的全部本机记录。网盘文件将保留，CozyTV 之后不会再尝试清理这些副本。',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(dialog),
                    child: const Text('取消'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.pop(dialog, true),
                    child: const Text('保留文件并移除记录'),
                  ),
                ],
              ),
            );
            if (mounted && confirmed == true) await _update(forget: true);
          },
          child: const Text('保留网盘文件，仅移除清理记录'),
        ),
    ],
  );
}

import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:app_links/app_links.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'engine/network_path.dart';
import 'ui/system_proxy.dart';
import 'ui/tv_navigation.dart';
import 'engine/app_update.dart';
import 'engine/drpy_runtime.dart';
import 'engine/models.dart';
import 'ui/cozy_player.dart';
import 'ui/home.dart';
import 'ui/quark_account.dart';
import 'ui/update_dialog.dart';
import 'ui/windows_update_dialog.dart';

void main([List<String> args = const []]) {
  WidgetsFlutterBinding.ensureInitialized();
  NetworkPath.shared.readProxy = readSystemProxy;
  // Checks skip launch maintenance. Keep CLI checks noninteractive unless
  // explicitly launched with the visible account window.
  if (Platform.isMacOS && Platform.environment['COZYTV_CHECK_QUARK'] == '1') {
    final decode = Platform.environment['COZYTV_VERIFY_SEEK'] == '1';
    if (decode) MediaKit.ensureInitialized();
    if (_openQuarkAccount) {
      runApp(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: _QuarkCheck(decode: decode),
        ),
      );
      return;
    }
    unawaited(
      checkCozyQuarkQuality(
        background: true,
        compareReads: Platform.environment['COZYTV_COMPARE_READS'] == '1',
        decode: decode ? _verifySeek : null,
      ).then((report) async {
        stdout.writeln(report);
        await stdout.flush();
        exit(0);
      }),
    );
    return;
  }
  registerCozyExitHandler();
  MediaKit.ensureInitialized();
  final tv = Platform.isAndroid && args.contains('cozy-tv');
  if (tv) {
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
  }
  runApp(CozyTVApp(tv: tv));
  if (_openQuarkAccount) return;
  unawaited(cleanCozyQuarkOnLaunch());
  Timer.periodic(
    const Duration(minutes: 15),
    (_) => unawaited(cleanCozyQuarkOnLaunch()),
  );
}

// Foreground verification uses one app session and lets macOS authorize
// the two necessary records without also reading cleanup or mount settings.
class _QuarkCheck extends StatefulWidget {
  const _QuarkCheck({required this.decode});
  final bool decode;
  @override
  State<_QuarkCheck> createState() => _QuarkCheckState();
}

class _QuarkCheckState extends State<_QuarkCheck> {
  String? _report;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  Future<void> _start() async {
    if (!mounted) return;
    setState(() => _report = null);
    final report = await checkCozyQuarkQuality(
      decode: widget.decode ? _verifySeek : null,
    );
    if (!mounted) return;
    setState(() => _report = report);
    stdout.writeln(report);
    await stdout.flush();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('夸克网盘 · 检查转存画质')),
    body: ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Text(
          widget.decode
              ? '只读核对最近两份副本，静音测试起播和跳播。不转存或清理文件。'
              : '只读核对最近两份副本。不转存或清理文件。',
        ),
        const SizedBox(height: 24),
        if (_report == null) ...[
          const LinearProgressIndicator(),
          const SizedBox(height: 16),
          const Text('正在检查，请在系统提示时确认钥匙串访问。'),
        ] else ...[
          SelectableText(_report!),
          const SizedBox(height: 24),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton(onPressed: _start, child: const Text('重新检查')),
          ),
        ],
      ],
    ),
  );
}

// Keep the platform event loop running while QuickJS unwinds native callbacks.
// Closing the last macOS window also quits this app. Hiding it does not.
AppLifecycleListener registerCozyExitHandler() => AppLifecycleListener(
  onExitRequested: () async {
    await CozyDrpyRuntime.shutdownAll().timeout(
      const Duration(seconds: 1),
      onTimeout: () {},
    );
    return AppExitResponse.exit;
  },
  onDetach: Platform.isMacOS
      ? () => unawaited(CozyDrpyRuntime.shutdownAll())
      : null,
);

bool get _openQuarkAccount =>
    Platform.isMacOS &&
    Platform.environment['COZYTV_OPEN_QUARK_ACCOUNT'] == '1';

class CozyTVApp extends StatefulWidget {
  const CozyTVApp({super.key, this.updateChecker, this.tv = false});
  final bool tv;
  final CozyUpdateChecker? updateChecker;
  @override
  State<CozyTVApp> createState() => _CozyTVAppState();
}

class _CozyTVAppState extends State<CozyTVApp> {
  static const _ignoredUpdateKey = 'cozytv.updateIgnored';
  final _navigatorKey = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    if (!_openQuarkAccount) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_checkUpdate());
      });
    }
  }

  BuildContext? get _dialogContext =>
      _navigatorKey.currentState?.overlay?.context ??
      _navigatorKey.currentContext;

  Future<void> _checkUpdate() async {
    final checker = widget.updateChecker ?? CozyUpdateChecker();
    CozyUpdate? update;
    try {
      update = await checker.check().timeout(const Duration(seconds: 15));
    } catch (_) {
      // Offline or GitHub unavailable; never interrupt startup.
      return;
    } finally {
      if (widget.updateChecker == null) checker.close();
    }
    if (!mounted || update == null) return;
    final release = update.release;
    try {
      final prefs = await SharedPreferences.getInstance();
      final identity = '${release.tag}#${release.build ?? ''}';
      if (prefs.getString(_ignoredUpdateKey) == identity) return;
      if (!mounted) return;
      final dialogContext = _dialogContext;
      if (dialogContext == null || !dialogContext.mounted) return;
      final action = await showCozyUpdateDialog(
        dialogContext,
        update,
        canInstallInApp: Platform.isWindows,
      );
      if (!mounted || action == null) return;
      if (action == CozyUpdateAction.ignore) {
        await prefs.setString(_ignoredUpdateKey, identity);
        return;
      }
      if (action == CozyUpdateAction.update && Platform.isWindows) {
        final updateContext = _dialogContext;
        if (updateContext != null && updateContext.mounted) {
          await runCozyWindowsUpdate(updateContext, update);
        }
        return;
      }
      if (action == CozyUpdateAction.open) {
        final opened = await openCozyReleasePage(release.page);
        if (opened || !mounted) return;
        await Clipboard.setData(ClipboardData(text: release.page.toString()));
        if (!mounted) return;
        final context = _dialogContext;
        if (context == null || !context.mounted) return;
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('发布页链接'),
            content: SelectableText(release.page.toString()),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('关闭'),
              ),
            ],
          ),
        );
      }
    } catch (_) {
      // Update prompts must never disrupt normal startup.
    }
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    navigatorKey: _navigatorKey,
    builder: widget.tv ? (_, child) => TvNavigation(child: child!) : null,
    title: 'CozyTV',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      brightness: Brightness.dark,
      colorSchemeSeed: const Color(0xffb6e681),
      scaffoldBackgroundColor: const Color(0xff111714),
      useMaterial3: true,
    ),
    home: _openQuarkAccount
        ? const CozyQuarkAccount()
        : CozyHome(
            roomLinks:
                (Platform.isIOS || Platform.isMacOS || Platform.isAndroid)
                ? AppLinks().stringLinkStream
                : null,
          ),
  );
}

// Opt-in local diagnostics only. No paths or provider errors in the report.
Future<String> _verifySeek(CozyPlayback media) async {
  var failed = false;
  final player = CozyPlayer(onFailure: (_) => failed = true);
  final clock = Stopwatch()..start();
  try {
    // Without VideoController, media_kit disables the video track. Decode
    // into a null output so this check measures frames even without a window.
    final native = player.platform;
    if (native is NativePlayer) {
      await native.setProperty('vo', 'null');
      await native.setProperty('hwdec', 'no');
      await native.setProperty('vid', 'auto');
      await native.setProperty('ao', 'null');
    }
    await player.configureOriginalBuffer(
      media.url.host == '127.0.0.1' && !media.url.path.endsWith('.m3u8'),
    );
    await player.setVolume(0);
    await player
        .open(Media(media.url.toString(), httpHeaders: media.headers))
        .timeout(const Duration(seconds: 15));
    final points = <int>[];
    var target = 0;
    var seenAtTarget = false;
    var detail = '';
    final times = <String>[];
    final stage = Stopwatch()..start();
    while (stage.elapsed.inSeconds < 65 && clock.elapsed.inSeconds < 145) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final state = player.state;
      final w = state.videoParams.w ?? 0;
      final h = state.videoParams.h ?? 0;
      final sec = state.duration.inSeconds;
      if (w > 0 && h > 0 && sec > 0 && state.position.inMilliseconds > 350) {
        if (sec <= 152) return '解码 $w×$h，时长 $sec 秒，无法跳过 150 秒';
        detail = '解码 $w×$h，时长 $sec 秒';
        final pos = state.position.inMilliseconds;
        if (target > 0) {
          if (pos < target * 1000 || pos > (target + 15) * 1000) continue;
          if (!seenAtTarget) {
            seenAtTarget = true;
            continue;
          }
          if (pos < (target + 2) * 1000) continue;
          times.add('$target 秒后续播用时 ${stage.elapsedMilliseconds} ms');
          points.add(target);
          if (points.length == 2 || sec < 360) {
            return '$detail，跳播至 ${points.join("、")} 秒后各续播至少 2 秒，${times.join("，")}';
          }
        }
        if (target == 0) times.add('起播 ${stage.elapsedMilliseconds} ms');
        stage.reset();
        target = points.isEmpty ? 150 : sec ~/ 2;
        seenAtTarget = false;
        await player
            .seek(Duration(seconds: target))
            .timeout(const Duration(seconds: 8));
      }
      if (failed && !state.playing && !state.buffering) return '播放器读取失败';
    }
    return target > 0 ? '$detail，${times.join("，")}，跳播至 $target 秒未确认' : '起播未确认';
  } on TimeoutException {
    return '播放验证超时';
  } catch (_) {
    return '播放验证失败';
  } finally {
    await player.dispose().timeout(
      const Duration(seconds: 3),
      onTimeout: () {},
    );
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'app_update.dart';
import 'uninstall.dart'
    show
        cozyDefaultDataDirectory,
        cozyExecutableName,
        cozyInstallDirectory,
        cozyUninstallerFileName;

/// Windows 发行包和校验文件的名称，与 GitHub Release 保持一致。
const cozyWindowsUpdateAssetName = 'CozyTV-Windows-x64.zip';
const cozyWindowsUpdaterFileName = 'updater.exe';
const cozyIrohLibraryFileName = 'irohdart_ffi.dll';

const _maxDownloadBytes = 200 * 1024 * 1024;
const _maxExtractedBytes = 600 * 1024 * 1024;
const _checksumBytes = 4096;

enum CozyWindowsUpdateStage {
  preparing,
  downloading,
  verifying,
  extracting,
  validating,
  launching,
}

class CozyWindowsUpdateProgress {
  const CozyWindowsUpdateProgress({
    required this.stage,
    this.receivedBytes = 0,
    this.totalBytes,
  });

  final CozyWindowsUpdateStage stage;
  final int receivedBytes;
  final int? totalBytes;

  double? get fraction {
    final total = totalBytes;
    if (stage != CozyWindowsUpdateStage.downloading ||
        total == null ||
        total <= 0) {
      return null;
    }
    return (receivedBytes / total).clamp(0.0, 1.0);
  }
}

class CozyWindowsUpdateException implements Exception {
  const CozyWindowsUpdateException(this.message);
  final String message;
  @override
  String toString() => message;
}

class CozyWindowsUpdateCancelled implements Exception {
  const CozyWindowsUpdateCancelled();
  @override
  String toString() => '已取消更新';
}

class CozyWindowsUpdateCancelToken {
  final _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;
  Future<void> get whenCancelled => _cancelled.future;

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }

  void throwIfCancelled() {
    if (isCancelled) throw const CozyWindowsUpdateCancelled();
  }
}

typedef CozyWindowsUpdateProgressCallback = void Function(
  CozyWindowsUpdateProgress progress,
);

Uri _releaseAssetUri(String tag, String asset) {
  if (!RegExp(r'^[vV]\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$').hasMatch(tag)) {
    throw ArgumentError.value(tag, 'tag', '不是有效的版本标签');
  }
  return Uri.https(
    'github.com',
    '/$cozyReleaseRepository/releases/download/$tag/$asset',
  );
}

Uri cozyWindowsUpdateZipUri(String tag) =>
    _releaseAssetUri(tag, cozyWindowsUpdateAssetName);

Uri cozyWindowsUpdateChecksumUri(String tag) =>
    _releaseAssetUri(tag, '$cozyWindowsUpdateAssetName.sha256');

/// 解析 GitHub Release 附带的 `sha256sum` 文本，返回 64 位小写摘要。
String? parseCozySha256(String text) {
  for (final line in const LineSplitter().convert(text)) {
    final match = RegExp(r'^([0-9a-fA-F]{64})(?:[ \t]+\*?\S.*)?$')
        .firstMatch(line.trim());
    if (match != null) return match.group(1)!.toLowerCase();
  }
  return null;
}

String _normalizePath(String path) => path
    .trim()
    .replaceAll('\\', '/')
    .replaceAll(RegExp(r'/+$'), '')
    .toLowerCase();

Iterable<String> _protectedDirectories() sync* {
  yield* [
    Platform.environment['WINDIR'],
    Platform.environment['ProgramFiles'],
    Platform.environment['ProgramFiles(x86)'],
    Platform.environment['ProgramData'],
    Platform.environment['APPDATA'],
    Platform.environment['LOCALAPPDATA'],
    Platform.environment['USERPROFILE'],
  ].whereType<String>();
}

String? _checkWritableDirectory(String directory) {
  final probe = File(
    '$directory${Platform.pathSeparator}.cozytv-update-probe-${DateTime.now().microsecondsSinceEpoch}.tmp',
  );
  try {
    probe.writeAsStringSync('probe', flush: true);
    probe.deleteSync();
    return null;
  } catch (_) {
    try {
      if (probe.existsSync()) probe.deleteSync();
    } catch (_) {
      // Ignore cleanup failures on a read-only directory.
    }
    return '程序目录不可写；请把 CozyTV 移到有写入权限的文件夹，或手动下载新版 ZIP 覆盖更新';
  }
}

/// 校验当前环境是否适合应用内更新；返回 null 表示可以开始下载。
String? cozyWindowsUpdateBlockedReason({
  String? installDirectory,
  bool? windows,
  bool checkWritable = true,
}) {
  if (!(windows ?? Platform.isWindows)) return '当前平台不支持应用内更新';
  final directory = (installDirectory ?? cozyInstallDirectory).trim();
  if (directory.isEmpty) return '无法定位程序目录';
  if (RegExp(r'^[A-Za-z]:[\\/]?$').hasMatch(directory)) {
    return '程序目录是磁盘根目录，已阻止更新';
  }
  final normalized = _normalizePath(directory);
  final protectedPaths = <String>[
    ..._protectedDirectories(),
    cozyDefaultDataDirectory(),
  ];
  for (final protectedPath in protectedPaths) {
    if (_normalizePath(protectedPath) == normalized) {
      return '程序目录位于系统关键位置，请手动下载新版 ZIP 更新';
    }
  }
  if (!File('$directory/$cozyExecutableName').existsSync()) {
    return '程序目录中找不到 $cozyExecutableName';
  }
  if (!Directory('$directory/data').existsSync()) {
    return '程序目录缺少 data 子目录，不像完整的 CozyTV 安装';
  }
  if (!File('$directory/$cozyUninstallerFileName').existsSync()) {
    return '程序目录中找不到 $cozyUninstallerFileName';
  }
  if (checkWritable) return _checkWritableDirectory(directory);
  return null;
}

/// 校验解压后的新版发行目录是否完整，返回 null 表示通过。
String? validateCozyWindowsUpdateStaging(Directory staging) {
  if (!staging.existsSync()) return '缺少临时安装目录';
  for (final name in [
    cozyExecutableName,
    cozyUninstallerFileName,
    cozyWindowsUpdaterFileName,
    cozyIrohLibraryFileName,
  ]) {
    if (!File('${staging.path}/$name').existsSync()) {
      return '更新包中找不到 $name';
    }
  }
  final data = Directory('${staging.path}/data');
  if (!data.existsSync()) return '更新包缺少 data 目录';
  for (final name in ['app.so', 'icudtl.dat']) {
    if (!File('${data.path}/$name').existsSync()) {
      return '更新包 data 目录中缺少 $name';
    }
  }
  if (!Directory('${data.path}/flutter_assets').existsSync()) {
    return '更新包 data 目录中缺少 flutter_assets';
  }
  return null;
}

class CozyPreparedWindowsUpdate {
  CozyPreparedWindowsUpdate({
    required this.tag,
    required this.version,
    required this.jobDirectory,
    required this.stagingDirectory,
  });

  final String tag;
  final String version;
  final Directory jobDirectory;
  final Directory stagingDirectory;

  Future<void> discard() async {
    try {
      if (jobDirectory.existsSync()) {
        await jobDirectory.delete(recursive: true);
      }
    } catch (_) {
      // The temporary directory is best-effort cleanup.
    }
  }
}

Future<void> _downloadToFile({
  required http.Client client,
  required Uri uri,
  required File destination,
  required String userAgent,
  required Duration responseTimeout,
  required Duration idleTimeout,
  required int maxBytes,
  required CozyWindowsUpdateProgressCallback onProgress,
  CozyWindowsUpdateCancelToken? cancelToken,
}) async {
  final request = http.Request('GET', uri)
    ..headers['Accept'] = 'application/octet-stream, */*;q=0.1'
    ..headers['User-Agent'] = userAgent;
  final response = await client.send(request).timeout(responseTimeout);
  if (response.statusCode != 200) {
    throw CozyWindowsUpdateException('下载更新失败（HTTP ${response.statusCode}）');
  }
  final declared = response.contentLength;
  if (declared != null && declared > maxBytes) {
    throw const CozyWindowsUpdateException('更新包大小异常，已停止下载');
  }

  final sink = destination.openWrite();
  var received = 0;
  final done = Completer<void>();
  late final StreamSubscription<List<int>> subscription;
  void fail(Object error, [StackTrace? stackTrace]) {
    if (!done.isCompleted) done.completeError(error, stackTrace);
  }

  subscription = response.stream
      .timeout(idleTimeout)
      .listen(
        (chunk) {
          if (done.isCompleted) return;
          if (cancelToken?.isCancelled ?? false) {
            unawaited(subscription.cancel());
            fail(const CozyWindowsUpdateCancelled());
            return;
          }
          received += chunk.length;
          if (received > maxBytes) {
            unawaited(subscription.cancel());
            fail(const CozyWindowsUpdateException('更新包大小异常，已停止下载'));
            return;
          }
          sink.add(chunk);
          onProgress(
            CozyWindowsUpdateProgress(
              stage: CozyWindowsUpdateStage.downloading,
              receivedBytes: received,
              totalBytes: declared,
            ),
          );
        },
        onError: (Object error, StackTrace stackTrace) {
          fail(error, stackTrace);
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );

  final cancelWatcher = cancelToken?.whenCancelled.then((_) {
    if (!done.isCompleted) {
      unawaited(subscription.cancel());
      fail(const CozyWindowsUpdateCancelled());
    }
  });
  try {
    await done.future;
    await sink.flush();
  } catch (_) {
    await sink.close();
    rethrow;
  } finally {
    // The watcher is tied to this single token and completes harmlessly.
    unawaited(cancelWatcher);
  }
  await sink.close();
}

/// 下载、校验并解压 Windows 新版发行包。失败或取消时清理临时目录。
Future<CozyPreparedWindowsUpdate> prepareCozyWindowsUpdate({
  required CozyRelease release,
  required CozyWindowsUpdateProgressCallback onProgress,
  CozyWindowsUpdateCancelToken? cancelToken,
  http.Client? client,
  Directory? tempRoot,
  Duration responseTimeout = const Duration(seconds: 30),
  Duration idleTimeout = const Duration(seconds: 45),
  int maxDownloadBytes = _maxDownloadBytes,
}) async {
  final ownsClient = client == null;
  final httpClient = client ?? http.Client();
  final root = tempRoot ?? Directory.systemTemp;
  final rootPath = root.path.replaceAll(RegExp(r'[\\/]+$'), '');
  final safeTag = release.tag.replaceAll(RegExp(r'[^0-9A-Za-z._-]'), '_');
  final job = Directory(
    '$rootPath${Platform.pathSeparator}cozytv-update-$safeTag-$pid',
  );
  final version = release.version.toString();
  try {
    cancelToken?.throwIfCancelled();
    onProgress(
      const CozyWindowsUpdateProgress(stage: CozyWindowsUpdateStage.preparing),
    );
    if (job.existsSync()) await job.delete(recursive: true);
    await job.create(recursive: true);
    final staging = Directory('${job.path}${Platform.pathSeparator}staging');
    final zip = File(
      '${job.path}${Platform.pathSeparator}$cozyWindowsUpdateAssetName',
    );
    final userAgent = 'CozyTV/$version';

    final checksumResponse = await httpClient
        .get(
          cozyWindowsUpdateChecksumUri(release.tag),
          headers: {'User-Agent': userAgent},
        )
        .timeout(responseTimeout);
    if (checksumResponse.statusCode == 404) {
      throw const CozyWindowsUpdateException('该版本暂未提供 Windows 应用内更新包，请前往发布页下载');
    }
    if (checksumResponse.statusCode != 200) {
      throw CozyWindowsUpdateException(
        '无法获取更新校验信息（HTTP ${checksumResponse.statusCode}）',
      );
    }
    if (checksumResponse.bodyBytes.length > _checksumBytes) {
      throw const CozyWindowsUpdateException('更新校验文件大小异常');
    }
    final expected = parseCozySha256(utf8.decode(checksumResponse.bodyBytes));
    if (expected == null) {
      throw const CozyWindowsUpdateException('更新校验文件格式不正确');
    }
    cancelToken?.throwIfCancelled();

    onProgress(
      const CozyWindowsUpdateProgress(
        stage: CozyWindowsUpdateStage.downloading,
      ),
    );
    await _downloadToFile(
      client: httpClient,
      uri: cozyWindowsUpdateZipUri(release.tag),
      destination: zip,
      userAgent: userAgent,
      responseTimeout: responseTimeout,
      idleTimeout: idleTimeout,
      maxBytes: maxDownloadBytes,
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
    cancelToken?.throwIfCancelled();

    onProgress(
      const CozyWindowsUpdateProgress(stage: CozyWindowsUpdateStage.verifying),
    );
    final digest = await sha256.bind(zip.openRead()).first;
    if (digest.toString() != expected) {
      throw const CozyWindowsUpdateException('更新包校验失败，可能下载不完整，请重试');
    }
    cancelToken?.throwIfCancelled();

    onProgress(
      const CozyWindowsUpdateProgress(stage: CozyWindowsUpdateStage.extracting),
    );
    await staging.create(recursive: true);
    try {
      await extractFileToDisk(
        zip.path,
        staging.path,
        verify: true,
        throwOnError: true,
        maxSize: _maxExtractedBytes,
      );
    } catch (_) {
      throw const CozyWindowsUpdateException('更新包解压失败，请重试或前往发布页下载');
    }
    cancelToken?.throwIfCancelled();

    onProgress(
      const CozyWindowsUpdateProgress(stage: CozyWindowsUpdateStage.validating),
    );
    final invalid = validateCozyWindowsUpdateStaging(staging);
    if (invalid != null) {
      throw CozyWindowsUpdateException('更新包内容不完整：$invalid');
    }
    cancelToken?.throwIfCancelled();
    return CozyPreparedWindowsUpdate(
      tag: release.tag,
      version: version,
      jobDirectory: job,
      stagingDirectory: staging,
    );
  } catch (error) {
    try {
      if (job.existsSync()) await job.delete(recursive: true);
    } catch (_) {
      // Best-effort cleanup after a failed or cancelled preparation.
    }
    if (error is CozyWindowsUpdateException ||
        error is CozyWindowsUpdateCancelled) {
      rethrow;
    }
    if (error is TimeoutException) {
      throw const CozyWindowsUpdateException('下载或校验超时，请检查网络后重试');
    }
    if (error is SocketException ||
        error is HttpException ||
        error is http.ClientException) {
      throw const CozyWindowsUpdateException('无法连接更新服务器，请检查网络后重试');
    }
    throw const CozyWindowsUpdateException('准备更新失败，请重试或前往发布页下载');
  } finally {
    if (ownsClient) httpClient.close();
  }
}

List<String> cozyWindowsUpdaterArguments({
  required String installDirectory,
  required Directory stagingDirectory,
  required int pid,
  required String version,
}) => [
  '--apply-update',
  '--install-dir',
  installDirectory,
  '--staging',
  stagingDirectory.path,
  '--pid',
  '$pid',
  '--version',
  version,
];

/// 启动新版发行包里的 updater.exe；它会复制自身到临时目录并等待应用退出。
Future<bool> launchCozyWindowsUpdater({
  required String installDirectory,
  required Directory stagingDirectory,
  required int pid,
  required String version,
}) async {
  final updater = File(
    '${stagingDirectory.path}${Platform.pathSeparator}$cozyWindowsUpdaterFileName',
  );
  if (!updater.existsSync()) return false;
  try {
    await Process.start(
      updater.path,
      cozyWindowsUpdaterArguments(
        installDirectory: installDirectory,
        stagingDirectory: stagingDirectory,
        pid: pid,
        version: version,
      ),
      workingDirectory: stagingDirectory.path,
      mode: ProcessStartMode.detached,
    );
    return true;
  } catch (_) {
    return false;
  }
}

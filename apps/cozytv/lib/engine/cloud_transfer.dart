import 'dart:async';
import 'dart:convert';

import 'cloud_index.dart';
import 'models.dart';

typedef DriveEntry = ({String id, String name, bool folder, int? size});
typedef TransferPrompt = Future<bool?> Function(
  CozyCloudProvider provider,
  String name,
);

abstract interface class TransferStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

/// An adapter must pin all requests (including cleanup) to the same login.
abstract interface class TemporaryDrive {
  CozyCloudProvider get provider;
  String get account;
  String get root;

  /// Return a complete listing, or throw. Never infer absence from a partial page.
  Future<List<DriveEntry>> list(String parent);
  Future<String> mkdir(String parent, String name);
  Future<void> trash(String fileId);
}

String driveId(Object? value) {
  if (value is! String && value is! int ||
      !RegExp(r'^[a-zA-Z0-9_-]{1,160}$').hasMatch('$value') ||
      value == '0' ||
      value == 0 ||
      value == 'root') {
    throw const FormatException('网盘未返回有效的标识');
  }
  return '$value';
}

typedef _Copy = ({String folder, String id, String name, int? size});

bool _matches(DriveEntry file, _Copy copy) =>
    file.id == copy.id &&
    !file.folder &&
    file.name == copy.name &&
    (copy.size == null || file.size == copy.size);

/// Serialize local ledger changes across the episode player and the file browser.
class CloudTransfers {
  CloudTransfers(this.store, this.prompt);
  final TransferStore store;
  final TransferPrompt prompt;
  static Future<void> _tail = Future.value();
  static final _playing = <(String, String)>{};
  static Future<T> _serial<T>(Future<T> Function() work) {
    final next = _tail.then((_) => work());
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  static String _key(TemporaryDrive drive) =>
      'cozytv.temp.v1.${drive.provider.name}.${driveId(drive.account)}';
  Future<bool?> permission(TemporaryDrive drive) async =>
      bool.tryParse(await store.read('${_key(drive)}.enabled') ?? '');
  Future<void> configure(TemporaryDrive drive, bool enabled) =>
      store.write('${_key(drive)}.enabled', '$enabled');

  Future<List<_Copy>> _ledger(TemporaryDrive drive) async {
    final raw = await store.read(_key(drive));
    if (raw == null) return [];
    return [
      for (final row in jsonDecode(raw) as List)
        (
          folder: driveId(row['folder']),
          id: driveId(row['id']),
          name: row['name'] as String,
          size: row['size'] as int?,
        ),
    ];
  }

  Future<void> _write(TemporaryDrive drive, List<_Copy> copies) => store.write(
    _key(drive),
    jsonEncode([
      for (final c in copies)
        {
          'folder': c.folder,
          'id': c.id,
          'name': c.name,
          if (c.size != null) 'size': c.size,
        },
    ]),
  );

  static Future<String?> _dir(
    TemporaryDrive drive,
    String parent,
    String name, {
    required bool create,
  }) async {
    final matches = (await drive.list(parent)).where((f) => f.name == name);
    if (matches.isEmpty) {
      return create ? driveId(await drive.mkdir(parent, name)) : null;
    }
    if (matches.length != 1 || !matches.single.folder) {
      throw StateError('临时目录名称冲突');
    }
    return driveId(matches.single.id);
  }

  static Future<String?> _folder(
    TemporaryDrive drive, {
    required bool create,
  }) async {
    final parent = await _dir(drive, drive.root, 'CozyTV', create: create);
    if (parent == null) return null;
    return _dir(drive, parent, '临时播放', create: create);
  }

  Future<int> pending(TemporaryDrive drive) async =>
      (await _ledger(drive)).length;
  Future<int> clean(TemporaryDrive drive) => _serial(() => _clean(drive));

  Future<int> _clean(TemporaryDrive drive, {String? awaitingVisibility}) async {
    final copies = await _ledger(drive);
    if (copies.isEmpty) return 0;
    final folder = await _folder(drive, create: false);
    final files = folder == null ? <DriveEntry>[] : await drive.list(folder);
    for (final c in copies.toList()) {
      if (_playing.contains((_key(drive), c.id))) continue;
      // Moved files are no longer temporary. Never remove a folder, a namesake
      // or a file found outside the exact original destination.
      final matches = files.where((file) => file.id == c.id);
      // The first listing after a save can still be stale. Keep the record
      // for the next cleanup instead of forgetting an unseen copy.
      if (matches.isEmpty && c.id == awaitingVisibility) continue;
      if (c.folder == folder &&
          matches.length == 1 &&
          _matches(matches.single, c)) {
        try {
          await drive.trash(c.id);
        } catch (_) {
          continue;
        }
      }
      copies.remove(c);
    }
    await _write(drive, copies);
    return copies.length;
  }

  TemporaryDrive? _drive;
  String? _source;
  _Copy? _saved;
  bool _awaitingVisibility = false;
  bool _closed = false;

  Future<void> _release() async {
    final drive = _drive;
    if (drive == null) return;
    final pendingId = _awaitingVisibility ? _saved!.id : null;
    _awaitingVisibility = false;
    _playing.remove((_key(drive), _saved!.id));
    _drive = null;
    _source = null;
    _saved = null;
    try {
      await _clean(drive, awaitingVisibility: pendingId);
    } catch (_) {
      // Retain the encrypted ledger for the next use or manual cleanup.
    }
  }

  Future<void> release() => _serial(_release);
  Future<void> close() {
    _closed = true;
    return release();
  }

  Future<CozyPlayback?> resolve({
    required TemporaryDrive drive,
    required String share,
    required String file,
    required String name,
    int? size,
    bool verifyCopy = false,
    required Future<String> Function(String folder) save,
    required Future<CozyPlayback?> Function(String id) play,
    void Function(String reason)? onFallback,
  }) => _serial(() async {
    Future<CozyPlayback?> readCopy(_Copy copy) async {
      if (verifyCopy) {
        final clock = Stopwatch()..start();
        _awaitingVisibility = true;
        for (final ms in [0, 400, 900, 1800, 2500]) {
          if (_closed || clock.elapsed.inSeconds >= 8) break;
          if (ms > 0) await Future<void>.delayed(Duration(milliseconds: ms));
          if (_closed) return null;
          final rows = (await drive.list(copy.folder))
              .where((f) => f.id == copy.id);
          if (rows.isEmpty) continue;
          if (rows.length != 1 || !_matches(rows.single, copy)) {
            onFallback?.call('转存副本与所选文件不一致，已停止读取');
            return null;
          }
          _awaitingVisibility = false;
          break;
        }
        if (_awaitingVisibility || _closed) {
          onFallback?.call('转存任务已完成，但临时目录还看不到副本，请稍后再试');
          return null;
        }
      }
      final media = await play(copy.id);
      if (media == null) onFallback?.call('已转存，但网盘尚未提供可播放的原文件或转码');
      return media;
    }

    final source = '${_key(drive)}:$share:${driveId(file)}';
    if (_closed) return null;
    if (_source == source && await permission(drive) == true) {
      _drive = drive;
      return readCopy(_saved!);
    }
    await _release();
    var allowed = await permission(drive);
    if (allowed == null && !_closed) {
      allowed = await prompt(drive.provider, name);
      if (allowed != null && !_closed) await configure(drive, allowed);
    }
    if (allowed != true || _closed) {
      if (!_closed) {
        onFallback?.call(
          allowed == false ? '当前账号已关闭自动转存，可在网盘账号的「临时播放」开启' : '本次未允许临时转存',
        );
      }
      return null;
    }
    await _clean(drive);
    if (_closed) return null;
    final folder = (await _folder(drive, create: true))!;
    final before = await drive.list(folder);
    if (_closed) return null;
    if (before.any((f) => f.name == name)) {
      onFallback?.call('临时播放目录已有同名文件，未覆盖');
      return null;
    }
    final copies = await _ledger(drive);
    if (_closed) return null;
    final id = driveId(await save(folder));
    if (id == file || id == folder || before.any((f) => f.id == id)) {
      throw StateError('未确认新副本，已停止临时播放');
    }
    final copy = (folder: folder, id: id, name: name, size: size);
    copies.add(copy);
    try {
      await _write(drive, copies);
    } catch (_) {
      // If the keychain became unavailable during transfer, best-effort
      // rollback only the newly returned ID, after verifying its location.
      if ((await drive.list(folder)).any((f) => _matches(f, copy))) {
        await drive.trash(id);
      }
      rethrow;
    }
    _source = source;
    _saved = copy;
    _awaitingVisibility = verifyCopy;
    _drive = drive;
    _playing.add((_key(drive), id));
    if (_closed) return null;
    return readCopy(copy);
  });
}

/// Resolve independently. A failed download must not hide playable transcodes
/// (and vice versa). Only an empty, successful lookup means "still pending".
Future<CozyPlayback?> readDriveMedia({
  Duration? sourceDuration,
  required Future<Uri?> Function() original,
  required Future<Map<String, Uri>> Function() streams,
  required Map<String, String> headers,
}) async {
  Object? originalFailure;
  Object? streamFailure;
  final elapsed = Stopwatch()..start();
  // A copy can be visible before its download or transcode is ready.
  // Retry only reads that succeeded but returned no address, never a write.
  for (final delay in [0, 700, 1500]) {
    if (delay > 0) {
      if (elapsed.elapsed.inSeconds >= 6) break;
      await Future<void>.delayed(Duration(milliseconds: delay));
    }
    final result = await (
      originalFailure != null
          ? Future<Uri?>.value()
          : original().onError((Object error, StackTrace _) {
              originalFailure = error;
              return null;
            }),
      streamFailure != null
          ? Future.value(<String, Uri>{})
          : streams().onError((Object error, StackTrace _) {
              streamFailure = error;
              return <String, Uri>{};
            }),
    ).wait;
    final media = drivePlayback(
      result.$1,
      result.$2,
      headers,
      sourceDuration: sourceDuration,
    );
    if (media != null) return media;
    if (originalFailure != null && streamFailure != null) break;
  }
  if (streamFailure != null) throw streamFailure!;
  if (originalFailure != null) throw originalFailure!;
  return null;
}

CozyPlayback? drivePlayback(
  Uri? original,
  Map<String, Uri> streams,
  Map<String, String> headers, {
  Duration? sourceDuration,
}) {
  final choices = <String, Uri>{
    if (original != null) '原画': original,
    for (final item in streams.entries)
      if (item.key != '原画' && item.value != original) item.key: item.value,
  };
  if (choices.isEmpty) return null;
  return CozyPlayback(
    choices.values.first,
    headers: headers,
    renditions: choices,
    sourceDuration: sourceDuration,
    kind: original == null
        ? CozyPlaybackKind.driveTranscode
        : CozyPlaybackKind.originalFile,
  );
}

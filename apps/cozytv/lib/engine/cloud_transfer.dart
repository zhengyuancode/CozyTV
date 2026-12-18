import 'dart:async';
import 'dart:convert';

import 'cloud_index.dart';
import 'models.dart';

typedef DriveEntry = ({String id, String name, bool folder});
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

typedef _Copy = ({String folder, String id, String name});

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
        ),
    ];
  }

  Future<void> _write(TemporaryDrive drive, List<_Copy> copies) => store.write(
    _key(drive),
    jsonEncode([
      for (final c in copies) {'folder': c.folder, 'id': c.id, 'name': c.name},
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

  Future<int> _clean(TemporaryDrive drive) async {
    final copies = await _ledger(drive);
    if (copies.isEmpty) return 0;
    final folder = await _folder(drive, create: false);
    final files = folder == null ? <DriveEntry>[] : await drive.list(folder);
    for (final c in copies.toList()) {
      if (_playing.contains((_key(drive), c.id))) continue;
      // Moved files are no longer temporary. Never remove a folder, a namesake
      // or a file found outside the exact original destination.
      if (c.folder == folder &&
          files.any((f) => f.id == c.id && f.name == c.name && !f.folder)) {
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
  String? _saved;
  bool _closed = false;

  Future<void> _release() async {
    final drive = _drive;
    if (drive == null) return;
    _playing.remove((_key(drive), _saved!));
    _drive = null;
    _source = _saved = null;
    try {
      await _clean(drive);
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
    required Future<String> Function(String folder) save,
    required Future<CozyPlayback?> Function(String id) play,
  }) => _serial(() async {
    final source = '${_key(drive)}:$share:${driveId(file)}';
    if (_closed) return null;
    if (_source == source && await permission(drive) == true) {
      _drive = drive;
      return play(_saved!);
    }
    await _release();
    var allowed = await permission(drive);
    if (allowed == null && !_closed) {
      allowed = await prompt(drive.provider, name);
      if (allowed != null && !_closed) await configure(drive, allowed);
    }
    if (allowed != true || _closed) return null;
    await _clean(drive);
    if (_closed) return null;
    final folder = (await _folder(drive, create: true))!;
    final before = await drive.list(folder);
    if (_closed || before.any((f) => f.name == name)) return null;
    final copies = await _ledger(drive);
    if (_closed) return null;
    final id = driveId(await save(folder));
    if (id == file || id == folder || before.any((f) => f.id == id)) {
      throw StateError('未确认新副本，已停止临时播放');
    }
    copies.add((folder: folder, id: id, name: name));
    try {
      await _write(drive, copies);
    } catch (_) {
      // If the keychain became unavailable during transfer, best-effort
      // rollback only the newly returned ID, after verifying its location.
      if ((await drive.list(folder))
          .any((f) => !f.folder && f.id == id && f.name == name)) {
        await drive.trash(id);
      }
      rethrow;
    }
    _source = source;
    _saved = id;
    _drive = drive;
    _playing.add((_key(drive), id));
    if (_closed) return null;
    return play(id);
  });
}

CozyPlayback? drivePlayback(
  Uri? original,
  Map<String, Uri> streams,
  Map<String, String> headers,
) {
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
    kind: original == null
        ? CozyPlaybackKind.driveTranscode
        : CozyPlaybackKind.originalFile,
  );
}

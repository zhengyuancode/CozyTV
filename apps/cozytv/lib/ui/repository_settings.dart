import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../engine/repositories.dart';

/// Persist choices, never a copy of the current defaults. An updated URL for
/// the same built-in ID inherits its switch; newly added IDs start enabled.
class RepositorySettings {
  const RepositorySettings({
    this.disabled = const {},
    this.custom = const [],
    this.confirmed = false,
  });

  static const key = 'cozytv.repositorySettings.v5';
  final Set<String> disabled;
  final List<String> custom;
  final bool confirmed;

  static final builtIns = cozyBuiltInRepositories.map(
    (id, url) => MapEntry(id, cozyRepositoryUri(url)),
  );

  List<Uri> get active => {
    for (final entry in builtIns.entries)
      if (!disabled.contains(entry.key)) entry.value,
    for (final url in custom) cozyRepositoryUri(url),
  }.toList();

  factory RepositorySettings.read(SharedPreferences prefs) {
    final stored = prefs.getString(key);
    if (stored != null) {
      final data = jsonDecode(stored) as Map;
      return RepositorySettings(
        disabled: Set<String>.from(data['disabled'] as List),
        custom: [
          for (final url in (data['custom'] as List).cast<String>())
            if (!builtIns.containsValue(cozyRepositoryUri(url))) url,
        ],
        confirmed: data['confirmed'] == true,
      );
    }

    final previous = prefs.getStringList('cozytv.repositories');
    if (previous == null) return const RepositorySettings();
    final confirmed = prefs.getBool('cozytv.repositoryV4') == true;
    final saved = previous.map(cozyRepositoryUri).toSet();
    final old = legacyRepositoriesV4.map(
      (id, url) => MapEntry(id, cozyRepositoryUri(url)),
    );
    // Before V4 a clean install could store only qist/tvbox. An absent URL
    // is evidence of an intentional opt-out only for a confirmed V4 list.
    return RepositorySettings(
      confirmed: confirmed,
      disabled: {
        if (confirmed)
          for (final entry in old.entries)
            if (!saved.contains(entry.value)) entry.key,
      },
      custom: [
        for (final uri in saved)
          if (!old.containsValue(uri)) uri.toString(),
      ],
    );
  }

  static Future<void> migrate(SharedPreferences prefs) async {
    if (!prefs.containsKey(key) && prefs.containsKey('cozytv.repositories')) {
      await RepositorySettings.read(prefs).save(prefs);
    }
  }

  Future<void> save(SharedPreferences prefs) async {
    final json = jsonEncode({
      'disabled': disabled.toList(),
      'custom': custom,
      'confirmed': confirmed,
    });
    if (!await prefs.setString(key, json)) {
      throw StateError('仓库清单保存失败');
    }
  }
}

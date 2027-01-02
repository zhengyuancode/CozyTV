import 'dart:convert';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../engine/cozy_engine.dart';
import '../engine/cloud_catalog.dart';
import '../engine/content_safety.dart';
import '../engine/models.dart';
import '../engine/network_path.dart';
import 'source_check_dialog.dart';
import 'source_discovery_dialog.dart';
import '../engine/source_discovery.dart';
import '../engine/source_checker.dart';

class CozySourceManager extends StatefulWidget {
  const CozySourceManager({
    super.key,
    this.engine,
    this.discoveryFactory,
    this.openCloudShares,
    this.cloudCatalog,
  });
  final CozyEngine? engine;
  final CozySourceDiscovery Function()? discoveryFactory;
  final VoidCallback? openCloudShares;
  final CozyCloudCatalog? cloudCatalog;
  @override
  State<CozySourceManager> createState() => _CozySourceManagerState();
}

class _CozySourceManagerState extends State<CozySourceManager> {
  late final CozyEngine _engine = widget.engine ?? CozyHttpEngine();
  final _sources = <CozySource>[];
  final _blocked = <String>{};
  CozySource? _selected;
  bool _hasCleanupBackup = false;
  bool _hasDiscoveryReport = false;
  List<String> _repositories = cozyRepositories(null);
  bool _busy = true;
  @override
  void initState() {
    super.initState();
    _restore();
  }

  Future<void> _restore() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString('cozytv.sources');
      _repositories = cozyRepositories(
        prefs.getStringList('cozytv.repositories'),
      );
      _hasCleanupBackup = prefs.containsKey('cozytv.cleanupBackup');
      _hasDiscoveryReport = prefs.containsKey('cozytv.discoveryReport');
      _blocked
        ..clear()
        ..addAll(
          _readBlockedIdentities(prefs.getString('cozytv.blockedSources')),
        );
      if (!mounted) return;
      if (saved != null) {
        final entries = (jsonDecode(saved) as List)
            .cast<Map<String, dynamic>>();
        _sources.addAll(entries.map(CozySource.fromJson));
      }
      final selected = prefs.getString('cozytv.selected');
      for (final source in _sources) {
        if (source.id == selected && source.supported) _selected = source;
      }
      _selected ??= _sources.where((s) => s.supported).firstOrNull;
      if (_selected != null) {
        await _load();
      } else {
        setState(() => _busy = false);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _message('读取本地配置失败：$e');
        });
      }
    }
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setString(
      'cozytv.sources',
      jsonEncode(_sources.map((s) => s.toJson()).toList()),
    );
    if (!saved) throw StateError('源配置保存失败');
    if (_selected != null) {
      if (!await prefs.setString('cozytv.selected', _selected!.id)) {
        throw StateError('当前源保存失败');
      }
    } else {
      await prefs.remove('cozytv.selected');
    }
  }

  List<CozySource> get _configured =>
      widget.cloudCatalog?.configuredSources(_sources).toList() ?? _sources;

  Future<void> _saveCatalog() async {
    final catalog = widget.cloudCatalog;
    if (catalog == null) return;
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString('cozytv.cloudCatalog', catalog.snapshot)) {
      throw StateError('内容源设置保存失败');
    }
  }

  Future<void> _toggle(bool value, [CozySource? source]) async {
    final catalog = widget.cloudCatalog!;
    final previous = source == null
        ? catalog.automatic
        : catalog.enabled(source);
    void change(bool next) {
      if (source == null) {
        catalog.automatic = next;
      } else {
        catalog.setEnabled(source, next);
      }
    }

    setState(() {
      _busy = true;
      change(value);
    });
    try {
      await _saveCatalog();
    } catch (e) {
      change(previous);
      _message('无法保存设置，已恢复原状态');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _load() async {
    if (mounted) setState(() => _busy = false);
  }

  void _message(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Set<String> _readBlockedIdentities(String? raw) {
    if (raw == null) return {};
    try {
      final list = jsonDecode(raw);
      if (list is! List) return {};
      return {
        for (final entry in list)
          if (entry is Map && entry['identity'] is String)
            entry['identity'] as String
          else if (entry is String)
            entry,
      };
    } catch (_) {
      return {};
    }
  }

  Future<void> _rememberBlocked(
    List<({CozySource source, String reason})> blocked,
  ) async {
    if (blocked.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final existing = <Map<String, dynamic>>[];
    final raw = prefs.getString('cozytv.blockedSources');
    if (raw != null) {
      try {
        final list = jsonDecode(raw);
        if (list is List) {
          existing.addAll(
            list.whereType<Map>().map((e) => Map<String, dynamic>.from(e)),
          );
        }
      } catch (_) {
        // Rebuild the tombstone list if old data was malformed.
      }
    }
    final now = DateTime.now().toUtc().toIso8601String();
    final added = <String>[];
    for (final item in blocked) {
      final identity = cozySourceIdentity(item.source);
      if (_blocked.contains(identity)) continue;
      _blocked.add(identity);
      added.add(identity);
      existing.add({
        'identity': identity,
        'name': item.source.name,
        'api': item.source.api.toString(),
        'reason': item.reason,
        'blockedAt': now,
      });
    }
    if (added.isEmpty) return;
    if (!await prefs.setString('cozytv.blockedSources', jsonEncode(existing))) {
      _blocked.removeAll(added);
      throw StateError('拦截记录保存失败');
    }
  }

  Future<void> _forgetBlocked(Set<String> identities) async {
    if (identities.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('cozytv.blockedSources');
    if (raw == null) return;
    final existing = <Map<String, dynamic>>[];
    try {
      final list = jsonDecode(raw);
      if (list is List) {
        existing.addAll(
          list.whereType<Map>().map((e) => Map<String, dynamic>.from(e)),
        );
      }
    } catch (_) {}
    final kept = existing
        .where((entry) => !identities.contains(entry['identity']))
        .toList();
    _blocked.removeAll(identities);
    if (kept.length == existing.length) return;
    if (!await prefs.setString('cozytv.blockedSources', jsonEncode(kept))) {
      throw StateError('拦截记录更新失败');
    }
  }

  Future<void> _add() async {
    final name = TextEditingController();
    final address = TextEditingController();
    bool config = true;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: const Text('添加内容源'),
          content: SizedBox(
            width: 440,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: true, label: Text('导入配置')),
                    ButtonSegment(value: false, label: Text('添加接口')),
                  ],
                  selected: {config},
                  onSelectionChanged: (value) =>
                      update(() => config = value.first),
                ),
                const SizedBox(height: 20),
                TextField(
                  controller: address,
                  decoration: const InputDecoration(
                    labelText: 'HTTP / HTTPS 地址',
                    border: OutlineInputBorder(),
                  ),
                ),
                if (!config)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: TextField(
                      controller: name,
                      decoration: const InputDecoration(labelText: '源名称（可选）'),
                    ),
                  ),
                const SizedBox(height: 16),
                const Text('支持 XML、JSON 采集接口、兼容的脚本和网盘目录。直接添加接口默认使用 JSON。'),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('添加'),
            ),
          ],
        ),
      ),
    );
    final raw = address.text.trim();
    final label = name.text.trim();
    // Controllers are retained until the dialog route finishes its exit animation.
    Future<void>.delayed(const Duration(seconds: 1), () {
      name.dispose();
      address.dispose();
    });
    if (accepted != true || !mounted) return;
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        !{'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty) {
      _message('请输入有效的 HTTP/HTTPS 地址');
      return;
    }
    setState(() => _busy = true);
    try {
      final imported = config
          ? await _engine.importSources(uri)
          : [
              CozySource(
                id: raw,
                name: label.isEmpty ? uri.host : label,
                api: uri,
              ),
            ];
      final fresh = imported
          .where((s) => !_blocked.contains(cozySourceIdentity(s)))
          .toList();
      final screened = await cozyScreenSources(_engine, fresh);
      final added = screened.allowed;
      if (!mounted) return;
      if (added.isEmpty) {
        _message('配置中没有可添加的站点');
        return;
      }
      for (final source in added) {
        _sources.removeWhere((s) => s.id == source.id);
        _sources.add(source);
      }
      _selected = _sources.where((s) => s.supported).firstOrNull;
      await _save();
      if (!mounted) return;
      _message(
        '已保存 ${added.length} 个站点，其中 ${added.where((s) => s.supported).length} 个支持当前引擎',
      );
      if (_selected != null) {
        await _load();
      } else {
        setState(() {});
      }
    } catch (e) {
      _message('添加失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _checkSources() async {
    if (_busy || _configured.isEmpty) return;
    setState(() => _busy = true);
    final before = List<CozySource>.of(_sources);
    final selectedBefore = _selected;
    try {
      final plan = widget.cloudCatalog?.plan({});
      final results = await showDialog<List<CozySourceCheck>>(
        context: context,
        barrierDismissible: false,
        builder: (_) => SourceCheckDialog(
          engine: _engine,
          sources: _configured
              .where((s) => widget.cloudCatalog?.enabled(s) ?? true)
              .toList(),
          catalog: widget.cloudCatalog,
          plan: plan,
        ),
      );
      if (!mounted) return;
      if (results == null) {
        _message('检测已取消，未移除任何源');
        return;
      }
      if (plan != null) {
        plan.commit(results, complete: false);
        await _saveCatalog();
        if (!mounted) return;
      }
      final removed = results
          .where((r) => r.shouldRemove)
          .map((r) => r.source)
          .toSet();
      final unsafe = results
          .where((r) => r.status == CozySourceStatus.unsafe)
          .toList();
      if (removed.isNotEmpty) {
        final prefs = await SharedPreferences.getInstance();
        final backup = jsonEncode({
          'sources': before.map((s) => s.toJson()).toList(),
          'selected': selectedBefore?.id,
        });
        if (!await prefs.setString('cozytv.cleanupBackup', backup)) {
          throw StateError('备份失败，未清理源');
        }
        if (!mounted) return;
        _hasCleanupBackup = true;
        if (unsafe.isNotEmpty) {
          await _rememberBlocked([
            for (final result in unsafe)
              (source: result.source, reason: result.message),
          ]);
        }
        _sources.removeWhere(removed.contains);
        if (!_sources.contains(_selected)) {
          _selected = _sources.where((s) => s.supported).firstOrNull;
        }
        try {
          await _save();
        } catch (_) {
          _sources
            ..clear()
            ..addAll(before);
          _selected = selectedBefore;
          await _save();
          rethrow;
        }
      }
      if (!mounted) return;
      setState(() => _busy = false);
      _message('检测完毕');
      if (mounted && selectedBefore != _selected && _selected != null) {
        await _load();
      }
    } catch (e) {
      _message('检测清理失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restoreCleanup() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('cozytv.cleanupBackup');
      if (raw == null) {
        _message('没有可恢复的清理记录');
        return;
      }
      final backup = jsonDecode(raw) as Map<String, dynamic>;
      final restored = (backup['sources'] as List)
          .cast<Map<String, dynamic>>()
          .map(CozySource.fromJson)
          .toList();
      // Merge so sources added after cleanup are never lost.
      for (final source in restored) {
        if (!_sources.any((s) => s.id == source.id)) _sources.add(source);
      }
      _selected ??= _sources
          .where((s) => s.supported && s.id == backup['selected'])
          .firstOrNull;
      _selected ??= _sources.where((s) => s.supported).firstOrNull;
      await _save();
      await prefs.remove('cozytv.cleanupBackup');
      await _forgetBlocked(restored.map(cozySourceIdentity).toSet());
      if (!mounted) return;
      setState(() => _hasCleanupBackup = false);
      _message('已恢复上次清理的源');
      if (_selected != null) await _load();
    } catch (e) {
      _message('恢复失败，备份仍保留：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _editRepositories() async {
    if (_busy) return;
    final custom = await showDialog<List<String>>(
      context: context,
      builder: (_) => RepositoryConfigDialog(
        initial: _repositories.skip(cozyBuiltInRepositories.length).toList(),
      ),
    );
    if (!mounted || custom == null) return;
    final next = cozyRepositories(custom);
    setState(() => _busy = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setStringList('cozytv.repositories', next)) {
        throw StateError('仓库清单保存失败');
      }
      if (!mounted) return;
      _repositories = next;
      _message('已保存，共 ${next.length} 个仓库。点击「发现并导入可用源」可立即检查。');
    } catch (e) {
      _message('保存仓库失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _discover() async {
    if (_busy) return;
    setState(() => _busy = true);
    final before = List<CozySource>.of(_sources);
    final selectedBefore = _selected;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      final repositories = _repositories.map(cozyRepositoryUri).toList();
      await NetworkPath.shared.refresh(force: true);
      if (!mounted) return;
      final discovery =
          widget.discoveryFactory?.call() ??
          CozySourceDiscovery(catalog: widget.cloudCatalog);
      final report = await showDialog<CozyDiscoveryReport>(
        context: context,
        barrierDismissible: false,
        builder: (_) => SourceDiscoveryDialog(
          discovery: discovery,
          repositories: repositories,
          blockedIdentities: _blocked,
        ),
      );
      if (!mounted) return;
      if (report == null || report.cancelled) {
        _message('发现已取消，未导入任何源');
        return;
      }
      // Only persist the upgraded snapshot after the user accepts this run.
      // Both paths also resolve missing built-ins on read.
      if (!await prefs.setStringList('cozytv.repositories', _repositories)) {
        _message('未能保存仓库清单，本次仍按完整清单导入');
      }
      if (!mounted) return;
      final countBefore = _configured.length;
      final merged = mergeDiscoveredSources(before, report.localAccepted);
      if (report.localAccepted.isNotEmpty) {
        if (!await prefs.setString(
          'cozytv.discoveryBackup',
          jsonEncode({
            'sources': before.map((s) => s.toJson()).toList(),
            'selected': selectedBefore?.id,
          }),
        )) {
          throw StateError('备份失败，未导入源');
        }
        if (!mounted) return;
        _sources
          ..clear()
          ..addAll(merged);
        _selected = selectedBefore == null
            ? _sources.where((s) => s.supported).firstOrNull
            : _sources.where((s) => s.id == selectedBefore.id).firstOrNull;
        try {
          await _save();
        } catch (_) {
          _sources
            ..clear()
            ..addAll(before);
          _selected = selectedBefore;
          await _save();
          rethrow;
        }
      }
      final updates = report.applyUpdates();
      await _saveCatalog();
      final added = (_configured.length - countBefore).clamp(
        0,
        report.accepted.length,
      );
      final names = {
        for (final s in widget.cloudCatalog?.managedSources ?? <CozySource>[])
          s.id: s.name,
      };
      final record = {
        'time': DateTime.now().toUtc().toIso8601String(),
        'summary':
            '候选 ${report.candidates} · 通过 ${report.accepted.length} · 新增 $added · 重复 ${report.duplicates} · 跳过 ${report.skipped + report.blocked}',
        'repositorySites': report.repositorySites,
        'offlineCandidates': report.offlineCandidates,
        'repositoriesRead': report.repositoriesRead,
        'repositoriesTotal': repositories.length,
        'adapterVersion': 'unified-1',
        'notAdapted': report.notAdapted,
        'networkIssues': report.networkIssues.toList(),
        'messages': [
          for (final update in updates)
            if (const {
              '已更新目录地址',
              '已恢复搜索',
              '已暂停，后续继续检测',
            }.contains(update.status))
              '${names[update.source]}：${update.status}',
          ...report.messages.where((m) => m.contains('：通过')),
          ...report.messages.where(
            (m) => !m.contains('：通过') && !m.contains('：待适配'),
          ),
          ...report.messages.where((m) => m.contains('：待适配')),
        ],
      };
      if (!await prefs.setString(
        'cozytv.discoveryReport',
        jsonEncode(record),
      )) {
        _message('源已处理，但发现报告保存失败');
      }
      if (!mounted) return;
      setState(() {
        _busy = false;
        _hasDiscoveryReport = prefs.containsKey('cozytv.discoveryReport');
      });
      await _showDiscoveryRecord(record);
      if (mounted && selectedBefore == null && _selected != null) await _load();
    } catch (e) {
      _message('发现导入失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _showDiscoveryRecord(Map<String, dynamic> record) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('公开源发现报告'),
        scrollable: true,
        content: SizedBox(
          width: 560,
          height: 380,
          child: ListView(
            padding: EdgeInsets.zero,
            children: [
              for (final issue
                  in (record['networkIssues'] as List? ?? const []))
                Text(
                  '$issue',
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (record['repositoriesTotal'] != null)
                Text(
                  '仓库读取成功 ${record['repositoriesRead']} / ${record['repositoriesTotal']}',
                ),
              if (record['offlineCandidates'] case final int n when n > 0)
                Text('已启用离线清单 · $n 个候选地址，仍需联网检测'),
              Text('${record['summary']}'),
              Text(
                record['time'] == null
                    ? '检测时间未记录'
                    : '检测时间：${DateTime.tryParse(record['time'].toString())?.toLocal() ?? record['time']}',
              ),
              const SizedBox(height: 8),
              if (record['repositorySites'] case final Map sites
                  when sites.isNotEmpty)
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: const Text('查看仓库明细'),
                  children: [
                    for (final item in sites.entries)
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text('${item.key}'.split('/').take(2).join('/')),
                        subtitle: Text(
                          '${item.key}'.split('/').skip(2).join('/'),
                        ),
                        trailing: Text('${item.value} 条候选'),
                      ),
                  ],
                ),
              for (final message in record['messages'] as List)
                ListTile(title: Text('$message')),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('完成'),
          ),
        ],
      ),
    );
  }

  Future<void> _lastDiscoveryReport() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('cozytv.discoveryReport');
      if (raw != null && mounted) {
        await _showDiscoveryRecord(jsonDecode(raw) as Map<String, dynamic>);
      }
    } catch (e) {
      _message('报告读取失败：$e');
    }
  }

  Future<void> _remove(CozySource source) async {
    final before = List<CozySource>.of(_sources);
    final selected = _selected;
    setState(() => _busy = true);
    try {
      _sources.remove(source);
      if (_selected == source) {
        _selected = _sources.where((s) => s.supported).firstOrNull;
      }
      await _save();
    } catch (error) {
      _sources
        ..clear()
        ..addAll(before);
      _selected = selected;
      _message('删除失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    if (widget.engine == null) _engine.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final catalog = widget.cloudCatalog;
    final configured = _configured;
    final active = configured
        .where(
          (s) =>
              s.supported &&
              (catalog == null ||
                  (catalog.enabled(s) &&
                      catalog.failures(s) < CozyCloudCatalog.pauseAfter)),
        )
        .length;
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('源管理'),
          actions: [
            IconButton(
              tooltip: '网络诊断',
              icon: const Icon(Icons.network_check),
              onPressed: () {
                final report = NetworkStats.report();
                showDialog<void>(
                  context: context,
                  builder: (context) => AlertDialog(
                    title: const Text('网络诊断'),
                    content: SizedBox(
                      width: 520,
                      child: SingleChildScrollView(
                        reverse: true,
                        child: SelectableText(report),
                      ),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(context),
                        child: const Text('关闭'),
                      ),
                      FilledButton(
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(text: report));
                          if (context.mounted) Navigator.pop(context);
                        },
                        child: const Text('复制记录'),
                      ),
                    ],
                  ),
                );
              },
            ),
            if (widget.openCloudShares != null)
              TextButton.icon(
                onPressed: _busy ? null : widget.openCloudShares,
                icon: const Icon(Icons.cloud_outlined),
                label: const Text('网盘账号'),
              ),
          ],
        ),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1000),
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: ListView(
                children: [
                  Text(
                    '内容源配置',
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 16),
                  Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: _busy ? null : _discover,
                        icon: const Icon(Icons.travel_explore),
                        label: const Text('发现并导入可用源'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _busy ? null : _add,
                        icon: const Icon(Icons.add),
                        label: const Text('添加内容源'),
                      ),
                      OutlinedButton.icon(
                        onPressed:
                            _busy ||
                                configured.every(
                                  (s) => !(catalog?.enabled(s) ?? true),
                                )
                            ? null
                            : _checkSources,
                        icon: const Icon(Icons.fact_check_outlined),
                        label: const Text('检测并清理'),
                      ),
                      TextButton(
                        onPressed: _busy ? null : _editRepositories,
                        child: const Text('高级设置'),
                      ),
                      if (_hasCleanupBackup)
                        TextButton(
                          onPressed: _busy ? null : _restoreCleanup,
                          child: const Text('恢复上次清理'),
                        ),
                      if (_hasDiscoveryReport)
                        TextButton(
                          onPressed: _busy ? null : _lastDiscoveryReport,
                          child: const Text('最近发现报告'),
                        ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  if (catalog != null)
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('自动检查并添加可用源'),
                      subtitle: catalog.checkedAt == null
                          ? null
                          : Text(
                              '最近检查 ${MaterialLocalizations.of(context).formatShortDate(catalog.checkedAt!.toLocal())} ${TimeOfDay.fromDateTime(catalog.checkedAt!.toLocal()).format(context)}',
                            ),
                      value: catalog.automatic,
                      onChanged: _busy ? null : (value) => _toggle(value),
                    ),
                  Text('已配置 ${configured.length} 个源 · 参与搜索 $active 个'),
                  if (_busy) const LinearProgressIndicator(),
                  const SizedBox(height: 8),
                  if (configured.isEmpty) const Center(child: Text('还没有配置内容源')),
                  for (final source in configured)
                    Card(
                      child: ListTile(
                        title: Text(source.name),
                        subtitle: Text(
                          !source.supported
                              ? source.unsupportedReason
                              : catalog != null && !catalog.enabled(source)
                              ? '已关闭'
                              : catalog != null &&
                                    catalog.failures(source) >=
                                        CozyCloudCatalog.pauseAfter
                              ? '已暂停，等待复检'
                              : (catalog?.addressFor(source) ?? source.api)
                                    .host,
                        ),
                        leading: catalog != null && source.supported
                            ? Switch(
                                value: catalog.enabled(source),
                                onChanged: _busy
                                    ? null
                                    : (value) => _toggle(value, source),
                              )
                            : Icon(
                                source.supported
                                    ? Icons.check_circle_outline
                                    : Icons.info_outline,
                              ),
                        trailing: !_sources.contains(source)
                            ? null
                            : IconButton(
                                tooltip: '删除 ${source.name}',
                                onPressed: _busy ? null : () => _remove(source),
                                icon: const Icon(Icons.delete_outline),
                              ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

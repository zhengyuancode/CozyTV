import 'package:material_ui/material_ui.dart';

import '../engine/source_discovery.dart';
import 'repository_settings.dart';

class SourceDiscoveryDialog extends StatefulWidget {
  const SourceDiscoveryDialog({
    super.key,
    required this.discovery,
    required this.repositories,
  });
  final CozySourceDiscovery discovery;
  final List<Uri> repositories;
  @override
  State<SourceDiscoveryDialog> createState() => _SourceDiscoveryDialogState();
}

class _SourceDiscoveryDialogState extends State<SourceDiscoveryDialog> {
  String _message = '准备获取 GitHub 配置…';
  double? _progress;
  bool _cancelled = false;
  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    try {
      final report = await widget.discovery.discover(
        widget.repositories,
        onProgress: (message, completed, total) {
          if (mounted && !_cancelled) {
            setState(() {
              _message = message;
              _progress = total == 0 ? null : completed / total;
            });
          }
        },
      );
      if (mounted && !_cancelled) Navigator.pop(context, report);
    } catch (e) {
      if (mounted && !_cancelled) {
        setState(() {
          _message = '发现失败，未导入任何源：$e';
          _progress = 0;
        });
      }
    }
  }

  @override
  void dispose() {
    _cancelled = true;
    widget.discovery.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: AlertDialog(
      title: const Text('发现并导入可用源'),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            LinearProgressIndicator(value: _progress),
            const SizedBox(height: 16),
            Text(_message),
            const SizedBox(height: 16),
            const Text('通过抽样检测的源才会导入。取消不导入；原有源不会被清空。检测可访问不代表已经解码播放。'),
          ],
        ),
      ),
      actions: [
        if (widget.discovery.passed > 0)
          FilledButton(
            onPressed: widget.discovery.finishEarly,
            child: Text('先导入已通过的 ${widget.discovery.passed} 个源'),
          ),
        TextButton(
          onPressed: () {
            _cancelled = true;
            widget.discovery.close();
            Navigator.pop(context);
          },
          child: const Text('取消发现'),
        ),
      ],
    ),
  );
}

class RepositoryConfigDialog extends StatefulWidget {
  const RepositoryConfigDialog({
    super.key,
    required this.initial,
    this.edit = false,
  });
  final bool edit;
  final RepositorySettings initial;

  @override
  State<RepositoryConfigDialog> createState() => _RepositoryConfigDialogState();
}

class _RepositoryConfigDialogState extends State<RepositoryConfigDialog> {
  late final _input = TextEditingController(
    text: widget.initial.custom.join('\n'),
  );
  late final _disabled = {...widget.initial.disabled};
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _submit() {
    try {
      final custom = <String>{};
      for (final line in _input.text.split('\n')) {
        if (line.trim().isEmpty) continue;
        final uri = cozyRepositoryUri(line);
        if (RepositorySettings.builtIns.containsValue(uri)) {
          throw const FormatException('该地址已在内置仓库中，请使用上方开关');
        }
        custom.add(uri.toString());
      }
      if (custom.length > cozyCustomRepositoryLimit) {
        throw const FormatException('最多添加 10 个自定义仓库');
      }
      final settings = RepositorySettings(
        disabled: _disabled,
        custom: custom.toList(),
        confirmed: true,
      );
      if (!widget.edit && settings.active.isEmpty) {
        throw const FormatException('请启用至少一个仓库，或添加自定义仓库');
      }
      Navigator.pop(context, settings);
    } on FormatException catch (e) {
      setState(() => _error = e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final entries = RepositorySettings.builtIns.entries;
    final count = entries.where((e) => !_disabled.contains(e.key)).length;
    return AlertDialog(
      title: const Text('GitHub 公开源配置'),
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      content: SizedBox(
        width: 500,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '内置仓库 · 已启用 $count/${entries.length}',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              for (final entry in entries)
                SwitchListTile(
                  key: ValueKey('repo-${entry.key}'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text(entry.value.pathSegments.take(2).join('/')),
                  subtitle: Text(entry.value.pathSegments.skip(2).join('/')),
                  value: !_disabled.contains(entry.key),
                  onChanged: (value) => setState(() {
                    if (value) {
                      _disabled.remove(entry.key);
                    } else {
                      _disabled.add(entry.key);
                    }
                    _error = null;
                  }),
                ),
              TextButton.icon(
                icon: const Icon(Icons.restore),
                label: const Text('恢复默认仓库'),
                onPressed: count == entries.length
                    ? null
                    : () => setState(() {
                        _disabled.clear();
                        _error = null;
                      }),
              ),
              const Text('内置仓库随版本更新。停用不删除已导入的源，恢复默认会保留自定义仓库。'),
              const SizedBox(height: 18),
              TextField(
                controller: _input,
                minLines: 2,
                maxLines: 6,
                autocorrect: false,
                keyboardType: TextInputType.multiline,
                decoration: InputDecoration(
                  labelText: '自定义仓库',
                  hintText: '每行一个 GitHub 文件地址，最多 10 个',
                  errorText: _error,
                  errorMaxLines: 3,
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              const Text('发现和后台维护使用同一清单。部分规则会运行脚本，请只启用可信仓库。'),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(widget.edit ? '保存配置' : '开始发现'),
        ),
      ],
    );
  }
}

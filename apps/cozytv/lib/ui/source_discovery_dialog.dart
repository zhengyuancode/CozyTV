import 'package:material_ui/material_ui.dart';

import '../engine/source_discovery.dart';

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
      scrollable: true,
      title: const Text('发现并导入可用源'),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            LinearProgressIndicator(value: _progress),
            const SizedBox(height: 16),
            Text(_message),
            for (final issue in widget.discovery.networkIssues)
              Text(
                issue,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            Text('本次检查 ${widget.repositories.length} 个仓库及已有目录'),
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
  const RepositoryConfigDialog({super.key, required this.initial});
  final List<String> initial;
  @override
  State<RepositoryConfigDialog> createState() => _RepositoryConfigDialogState();
}

class _RepositoryConfigDialogState extends State<RepositoryConfigDialog> {
  late final TextEditingController _input;
  String? _error;
  @override
  void initState() {
    super.initState();
    _input = TextEditingController(text: widget.initial.join('\n'));
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _submit() {
    try {
      final lines = _input.text
          .split('\n')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      final custom =
          lines.map((line) => cozyRepositoryUri(line).toString()).toSet()
            ..removeAll(cozyBuiltInRepositories);
      if (custom.length > cozyCustomRepositoryLimit) {
        throw const FormatException('最多添加 $cozyCustomRepositoryLimit 个自定义仓库文件');
      }
      Navigator.pop(context, custom.toList());
    } catch (e) {
      setState(() => _error = e is FormatException ? e.message : '地址无效');
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('高级设置'),
    content: SizedBox(
      width: 560,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text('内置仓库（${cozyBuiltInRepositories.length}）'),
              subtitle: const Text('始终参与手动发现和自动维护'),
              children: [
                for (final url in cozyBuiltInRepositories)
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(Uri.parse(url).pathSegments.take(2).join('/')),
                    subtitle: SelectableText(
                      Uri.parse(url).pathSegments.skip(2).join('/'),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            const Text(
              '可额外添加 $cozyCustomRepositoryLimit 个 GitHub 配置文件，每行一个。仅添加可信地址，手动发现时部分规则会运行脚本。留空保存即可恢复为仅使用内置仓库。',
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _input,
              minLines: 3,
              maxLines: 6,
              decoration: InputDecoration(
                labelText: '自定义仓库（可选）',
                errorMaxLines: 3,
                errorText: _error,
                border: const OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _submit, child: const Text('保存配置')),
    ],
  );
}

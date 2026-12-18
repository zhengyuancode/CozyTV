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
      if (lines.isEmpty || lines.length > 10) {
        throw const FormatException('请填写 1～10 个配置文件地址');
      }
      Navigator.pop(context, lines.map(cozyRepositoryUri).toSet().toList());
    } catch (e) {
      setState(() => _error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('GitHub 公开源配置'),
    content: SizedBox(
      width: 560,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('一起检查已有目录和仓库中的内容源，更新可用地址并导入新源。仅使用你信任的仓库，部分规则会运行脚本。'),
            const SizedBox(height: 16),
            TextField(
              controller: _input,
              minLines: 3,
              maxLines: 6,
              decoration: InputDecoration(
                labelText: '配置文件地址',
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
      FilledButton(
        onPressed: _submit,
        child: Text(widget.edit ? '保存配置' : '开始发现'),
      ),
    ],
  );
}

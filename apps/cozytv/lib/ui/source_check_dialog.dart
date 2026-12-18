import 'package:material_ui/material_ui.dart';

import '../engine/cozy_engine.dart';
import '../engine/cloud_catalog.dart';
import '../engine/models.dart';
import '../engine/source_checker.dart';

class SourceCheckDialog extends StatefulWidget {
  const SourceCheckDialog({
    super.key,
    required this.engine,
    required this.sources,
    this.catalog,
    this.plan,
  });
  final CozyEngine engine;
  final CozyCloudCatalog? catalog;
  final CozyCatalogPlan? plan;
  final List<CozySource> sources;
  @override
  State<SourceCheckDialog> createState() => _SourceCheckDialogState();
}

class _SourceCheckDialogState extends State<SourceCheckDialog> {
  late final CozySourceChecker _checker;
  int _completed = 0;
  bool _cancelled = false;
  String _last = '正在检查第一个源…';
  @override
  void initState() {
    super.initState();
    _checker = CozySourceChecker(
      engine: widget.engine,
      catalog: widget.catalog,
    );
    _run();
  }

  Future<void> _run() async {
    try {
      final results = await _checker.checkAll(
        widget.sources,
        isCancelled: () => _cancelled,
        probe: (source) => widget.plan?.manages(source) == true
            ? widget.plan!.check(source, () => _cancelled)
            : _checker.check(source),
        onStart: (source, index, total) {
          if (mounted && !_cancelled) {
            setState(() => _last = '正在检测 $index / $total：${source.name}');
          }
        },
        onProgress: (result, completed, total) {
          if (mounted && !_cancelled) {
            setState(() {
              _completed = completed;
              _last = '${result.source.name}：${result.message}';
            });
          }
        },
      );
      if (mounted && !_cancelled) Navigator.pop(context, results);
    } catch (e) {
      if (mounted && !_cancelled) {
        setState(() => _last = '检测中断，未清理源：$e');
      }
    }
  }

  @override
  void dispose() {
    _cancelled = true;
    _checker.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: AlertDialog(
      title: const Text('检测源可用性'),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            LinearProgressIndicator(
              value: widget.sources.isEmpty
                  ? 1
                  : _completed / widget.sources.length,
            ),
            const SizedBox(height: 16),
            Text('已完成 $_completed / ${widget.sources.length}'),
            const SizedBox(height: 12),
            Text(_last, maxLines: 4, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 12),
            const Text(
              '完成后自动移除地址无效或连续两次返回 404/410 的源。超时、空内容、暂不支持的源会保留。取消不会清理任何源。',
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            _cancelled = true;
            Navigator.pop(context);
          },
          child: const Text('取消检测'),
        ),
      ],
    ),
  );
}

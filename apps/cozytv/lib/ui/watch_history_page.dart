import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../engine/watch_history.dart';

class WatchHistoryPage extends StatefulWidget {
  const WatchHistoryPage(this.prefs, {super.key});
  final SharedPreferences prefs;
  @override
  State<WatchHistoryPage> createState() => _HistoryState();
}

class _HistoryState extends State<WatchHistoryPage> {
  String clock(Duration time) => time.toString().split('.').first;
  Future<void> remove([WatchEntry? item]) async {
    if (item == null &&
        await showDialog<bool>(
              context: context,
              builder: (c) => AlertDialog(
                title: const Text('清空观看历史？'),
                content: const Text('只清空本机观看进度和对应的弹幕记录，搜索历史不受影响。'),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(c),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(c, true),
                    child: const Text('清空'),
                  ),
                ],
              ),
            ) !=
            true) {
      return;
    }
    try {
      if (!await WatchHistory.change(remove: item?.key)) {
        throw StateError('写入失败');
      }
      if (mounted) setState(() {});
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('未能更新观看历史')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final entries = WatchHistory.read(widget.prefs);
    return Scaffold(
      appBar: AppBar(
        title: const Text('观看历史'),
        actions: [
          if (entries.isNotEmpty)
            TextButton(onPressed: () => remove(), child: const Text('清空')),
        ],
      ),
      body: entries.isEmpty
          ? const Center(child: Text('暂无观看历史'))
          : ListView.separated(
              itemCount: entries.length,
              separatorBuilder: (_, _) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final entry = entries[index];
                final date = DateTime.parse(entry.data['date'])
                    .toLocal()
                    .toString()
                    .split('.')
                    .first;
                return ListTile(
                  key: ValueKey(entry.key),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 6,
                  ),
                  title: Text(
                    entry.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        entry.label,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        '${entry.finished ? '已看完 · 重新播放' : '继续 ${clock(entry.position)} / ${clock(entry.duration)}'}  ·  ${date.substring(0, 16)}',
                      ),
                      const SizedBox(height: 6),
                      if (entry.duration > Duration.zero)
                        LinearProgressIndicator(
                          value: entry.finished
                              ? 1
                              : (entry.position.inMilliseconds /
                                        entry.duration.inMilliseconds)
                                    .clamp(0.0, 1.0),
                        ),
                    ],
                  ),
                  onTap: () => Navigator.pop(context, entry),
                  trailing: IconButton(
                    tooltip: '删除此记录',
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => remove(entry),
                  ),
                );
              },
            ),
    );
  }
}

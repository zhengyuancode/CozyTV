import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../engine/title_match.dart';

class CozySearchSuggestions extends StatefulWidget {
  const CozySearchSuggestions({
    super.key,
    required this.query,
    required this.history,
    required this.local,
    required this.suggest,
    required this.select,
    required this.online,
    required this.toggleOnline,
    required this.removeHistory,
    required this.clearHistory,
  });

  final String query;
  final List<String> history;
  final Iterable<String> local;
  final Future<List<String>> Function(String query) suggest;
  final ValueChanged<String> select;
  final bool online;
  final ValueChanged<bool> toggleOnline;
  final ValueChanged<String> removeHistory;
  final VoidCallback clearHistory;

  @override
  State<CozySearchSuggestions> createState() => _CozySearchSuggestionsState();
}

class _CozySearchSuggestionsState extends State<CozySearchSuggestions> {
  Timer? _timer;
  List<String> _remote = const [];
  bool _waiting = false;

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  @override
  void didUpdateWidget(CozySearchSuggestions oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.query != oldWidget.query || widget.online != oldWidget.online) {
      _schedule();
    }
  }

  void _schedule() {
    _timer?.cancel();
    _timer = null;
    _remote = const [];
    _waiting = widget.online && widget.query.isNotEmpty;
    if (!_waiting) return;
    _timer = Timer(const Duration(milliseconds: 320), () async {
      final request = _timer;
      final titles = await widget.suggest(widget.query);
      if (!mounted || request != _timer || !widget.online) return;
      setState(() {
        _remote = titles;
        _waiting = false;
      });
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Widget _historyChip(ThemeData theme, String name) => Material(
      color: theme.colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            onTap: () => widget.select(name),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 7, 6, 7),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.history, size: 16),
                  const SizedBox(width: 6),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 175),
                    child: Text(name, overflow: TextOverflow.ellipsis),
                  ),
                ],
              ),
            ),
          ),
          Tooltip(
            message: '删除 $name',
            child: InkWell(
              onTap: () => widget.removeHistory(name),
              child: const Padding(
                padding: EdgeInsets.fromLTRB(4, 7, 8, 7),
                child: Icon(Icons.close, size: 16),
              ),
            ),
          ),
        ],
      ),
    );

  @override
  Widget build(BuildContext context) {
    final query = widget.query;
    final history = widget.history
        .where((s) => s.toLowerCase().startsWith(query.toLowerCase()))
        .toList();
    final prefix = cozyTitleKey(query);
    final seen = history.map(cozyTitleKey).toSet();
    final starts = <String>[], contains = <String>[], related = <String>[];
    for (final name in [..._remote, ...widget.local]) {
      final key = cozyTitleKey(name);
      if (key.isEmpty || !seen.add(key)) continue;
      if (key.startsWith(prefix)) {
        starts.add(name);
      } else if (key.contains(prefix)) {
        contains.add(name);
      } else if (_remote.contains(name) || cozySimilarTitle(query, name)) {
        // The catalog can also match a translated title or alias.
        related.add(name);
      }
    }
    final guesses = starts.followedBy(contains).followedBy(related).take(8);
    final theme = Theme.of(context);
    return TextFieldTapRegion(
      child: Card(
        margin: const EdgeInsets.only(top: 4),
        elevation: 6,
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 342),
          child: ListView(
            key: ValueKey(query),
            primary: false,
            shrinkWrap: true,
            padding: const EdgeInsets.symmetric(vertical: 6),
            children: [
              if (history.isNotEmpty) ...[
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    children: [
                      for (final name in history)
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: _historyChip(theme, name),
                        ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 0, 8, 2),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton.icon(
                        onPressed: widget.clearHistory,
                        icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                        label: const Text('删除全部搜索历史'),
                      ),
                    ],
                  ),
                ),
              ],
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: [
                    Expanded(
                      child: Text('猜你想搜', style: theme.textTheme.titleSmall),
                    ),
                    Tooltip(
                      message: '开启后将输入的片名发给豆瓣获取联想建议',
                      child: TextButton.icon(
                        onPressed: () => widget.toggleOnline(!widget.online),
                        icon: Icon(
                          widget.online
                              ? Icons.cloud_done_outlined
                              : Icons.cloud_off_outlined,
                          size: 16,
                        ),
                        label: Text(widget.online ? '豆瓣联想已开' : '豆瓣联想已关'),
                      ),
                    ),
                  ],
                ),
              ),
              for (final title in guesses)
                ListTile(
                  dense: true,
                  leading: Icon(
                    query.isEmpty
                        ? Icons.local_fire_department_outlined
                        : Icons.search,
                    color: theme.colorScheme.primary,
                    size: 20,
                  ),
                  title: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () => widget.select(title),
                ),
              if (guesses.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                  child: Text(
                    _waiting ? '正在查找片名…' : '暂无更多推荐，可直接搜索',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

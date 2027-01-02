import 'dart:async';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import '../engine/tv_titles.dart';

class TvSearch extends StatefulWidget {
  const TvSearch({
    super.key,
    required this.local,
    required this.online,
    required this.toggleOnline,
    required this.systemKeyboard,
  });

  final Iterable<String> local;
  final bool online;
  final ValueChanged<bool> toggleOnline;
  final Future<String?> Function(String query) systemKeyboard;

  @override
  State<TvSearch> createState() => _TvSearchState();
}

class _TvSearchState extends State<TvSearch> {
  static const keys = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890';
  final client = http.Client();
  final first = FocusNode();
  late bool online = widget.online;
  String query = '';
  String status = '';
  Timer? timer;
  late List<String> titles = tvTitles('', widget.local, []);

  @override
  void dispose() {
    timer?.cancel();
    client.close();
    first.dispose();
    super.dispose();
  }

  void edit(String value) {
    timer?.cancel();
    if (value.length > 32) return;
    final fetch = online && value.length >= 2;
    setState(() {
      query = value;
      titles = tvTitles(value, widget.local, []);
      status = fetch ? '联想中…' : '';
    });
    if (!fetch) return;
    timer = Timer(const Duration(milliseconds: 350), () async {
      final token = timer;
      try {
        final results = await suggestTvTitles(client, value);
        if (!mounted || token != timer) return;
        setState(() {
          titles = tvTitles(value, widget.local, results);
          status = '';
        });
      } catch (_) {
        if (!mounted || token != timer) return;
        setState(() => status = '联网失败，显示本地结果');
      }
    });
  }

  Future<void> system() async {
    final title = await widget.systemKeyboard(query);
    if (mounted && title != null) Navigator.pop(context, title);
  }

  Widget button(
    String label,
    VoidCallback press, {
    bool autofocus = false,
    bool candidate = false,
    FocusNode? node,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(4),
      child: TextButton(
        focusNode: node,
        autofocus: autofocus,
        style: TextButton.styleFrom(
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          alignment: candidate ? Alignment.centerLeft : Alignment.center,
          padding: EdgeInsets.symmetric(horizontal: candidate ? 12 : 2),
          backgroundColor: colors.surfaceContainerHighest,
          foregroundColor: candidate ? colors.onSurface : colors.primary,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
        onPressed: press,
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 17),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final actions = <String, VoidCallback>{
      '退格': () {
        if (query.isNotEmpty) edit(query.substring(0, query.length - 1));
      },
      '清空': () => edit(''),
      '系统键盘': system,
    };
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 960, maxHeight: 570),
        padding: const EdgeInsets.all(14),
        child: Column(
          children: [
            Row(
              children: [
                Icon(Icons.search, color: colors.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    query.isEmpty ? '输入拼音首字母，如 流浪地球 → LLDQ' : query,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: Row(
                children: [
                  Expanded(
                    flex: 6,
                    child: Column(
                      children: [
                        for (var i = 0; i < keys.length; i += 6)
                          Expanded(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (final letter
                                    in keys.substring(i, i + 6).split(''))
                                  Expanded(
                                    child: Focus(
                                      canRequestFocus: false,
                                      onKeyEvent: (_, event) {
                                        if (letter == keys[i + 5] &&
                                            event.logicalKey ==
                                                LogicalKeyboardKey.arrowRight &&
                                            event is KeyDownEvent) {
                                          first.requestFocus();
                                          return KeyEventResult.handled;
                                        }
                                        return KeyEventResult.ignored;
                                      },
                                      child: button(
                                        letter,
                                        () => edit(query + letter),
                                        autofocus: letter == 'A',
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        Expanded(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final entry in actions.entries)
                                Expanded(child: button(entry.key, entry.value)),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    flex: 5,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          status.isNotEmpty
                              ? status
                              : query.isEmpty
                              ? '搜索历史与推荐'
                              : titles.isEmpty
                              ? '暂无匹配，试试系统键盘'
                              : '选择片名搜索',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: colors.primary),
                        ),
                        Expanded(
                          child: SingleChildScrollView(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (final title in titles)
                                  SizedBox(
                                    height: 48,
                                    child: button(
                                      title,
                                      () => Navigator.pop(context, title),
                                      candidate: true,
                                      node: title == titles.first
                                          ? first
                                          : null,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        if (query.isNotEmpty)
                          SizedBox(
                            height: 44,
                            child: button(
                              '直接搜索 $query',
                              () => Navigator.pop(context, query),
                              node: titles.isEmpty ? first : null,
                            ),
                          ),
                        TextButton(
                          onPressed: () {
                            online = !online;
                            widget.toggleOnline(online);
                            edit(query);
                          },
                          focusNode: titles.isEmpty && query.isEmpty
                              ? first
                              : null,
                          child: Text(online ? '爱奇艺首字母联想 · 开' : '爱奇艺首字母联想 · 关'),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

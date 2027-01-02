import 'package:material_ui/material_ui.dart';

import '../engine/models.dart';

/// Keep the focus tree small even when a provider returns thousands of episodes.
class TvEpisodes extends StatefulWidget {
  const TvEpisodes({super.key, required this.lines, required this.selected});
  final List<CozyLine> lines;
  final CozyEpisode? selected;
  @override
  State<TvEpisodes> createState() => _TvEpisodesState();
}

class _TvEpisodesState extends State<TvEpisodes> {
  static const pageSize = 12;
  late final lines = widget.lines
      .where((line) => line.episodes.isNotEmpty)
      .toList();
  late int line = lines
      .indexWhere((item) => item.episodes.contains(widget.selected))
      .clamp(0, lines.length - 1);
  late int page =
      lines[line].episodes.indexWhere((item) => item == widget.selected) ~/
      pageSize;

  @override
  Widget build(BuildContext context) {
    if (lines.isEmpty) return const Text('暂无剧集');
    final episodes = lines[line].episodes;
    final count = (episodes.length + pageSize - 1) ~/ pageSize;
    final items = episodes.skip(page * pageSize).take(pageSize);
    final initial = items.contains(widget.selected)
        ? widget.selected
        : items.first;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (lines.length > 1)
          DropdownButton<int>(
            value: line,
            isExpanded: true,
            items: [
              for (final (i, item) in lines.indexed)
                DropdownMenuItem(
                  value: i,
                  child: Text(
                    item.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (value) {
              if (value != null) {
                setState(() {
                  line = value;
                  page = 0;
                });
              }
            },
          )
        else
          Text(lines.first.name),
        if (count > 1)
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              TextButton(
                onPressed: () =>
                    setState(() => page = (page + count - 1) % count),
                child: const Text('上一页'),
              ),
              Text('${page + 1} / $count'),
              TextButton(
                onPressed: () => setState(() => page = (page + 1) % count),
                child: const Text('下一页'),
              ),
            ],
          ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final ep in items)
              ChoiceChip(
                autofocus: ep == initial,
                showCheckmark: false,
                selected: widget.selected == ep,
                label: Text(
                  ep.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                onSelected: (_) => Navigator.pop(context, ep),
              ),
          ],
        ),
      ],
    );
  }
}

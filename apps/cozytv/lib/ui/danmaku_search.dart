import 'package:material_ui/material_ui.dart';

import '../engine/danmaku.dart';
import 'tv_navigation.dart';

typedef DanmakuSelection = ({
  String title,
  String filter,
  DanmakuEpisode episode,
  DanmakuTrack track,
  bool merge,
});

class DanmakuSearchDialog extends StatefulWidget {
  const DanmakuSearchDialog({
    super.key,
    required this.client,
    required this.title,
    required this.filter,
    required this.positionMs,
    required this.allPlatforms,
    required this.canMerge,
    this.current,
  });

  final CozyDanmakuClient client;
  final String title, filter;
  final int Function() positionMs;
  final bool allPlatforms, canMerge;
  final DanmakuEpisode? current;

  @override
  State<DanmakuSearchDialog> createState() => _DanmakuSearchState();
}

class _DanmakuSearchState extends State<DanmakuSearchDialog> {
  late final _title = TextEditingController(text: widget.title);
  late final _filter = TextEditingController(text: widget.filter);
  late bool _useFilter = widget.filter.isNotEmpty;
  List<DanmakuShow> _shows = const [];
  DanmakuShow? _selected;
  List<DanmakuEpisode> _episodes = const [];
  String? _message;
  bool _busy = false;
  DanmakuEpisode? _pending;

  bool _isSelected(DanmakuEpisode episode) {
    final selected = _pending ?? widget.current;
    return selected != null &&
        selected.platform == episode.platform &&
        selected.album == episode.album &&
        selected.cid == episode.cid;
  }

  bool _merge = false;
  late DanmakuPlatform? _platform =
      widget.current?.platform ??
      (widget.allPlatforms ? null : DanmakuPlatform.bili);
  String _description(DanmakuShow show) => [
    DanmakuPlatform.forShow(show.id).label,
    if (show.description.isNotEmpty) show.description,
  ].join(' · ');
  int _request = 0;

  bool _current(int request) =>
      request == _request && ModalRoute.of(context)?.isCurrent == true;

  String get filter => _useFilter ? _filter.text.trim() : '';

  @override
  void dispose() {
    _title.dispose();
    _filter.dispose();
    super.dispose();
  }

  void _clear({bool keepShows = false}) {
    _request++;
    _pending = null;
    _busy = false;
    _message = null;
    _episodes = const [];
    _selected = null;
    if (!keepShows) _shows = const [];
  }

  Future<void> _search() async {
    if (!isTv(context)) FocusScope.of(context).unfocus();
    final title = _title.text.trim();
    setState(() {
      _clear();
      if (!CozyDanmakuClient.validTitle(title)) {
        _message = '请填写片名，勿填写链接或文件路径';
      } else {
        _busy = true;
      }
    });
    if (!_busy) return;
    final request = _request;
    try {
      final rows = await widget.client.catalog(
        title,
        _platform == null ? DanmakuPlatform.values.toSet() : {_platform!},
      );
      if (!mounted || !_current(request)) return;
      setState(() {
        _busy = false;
        _shows = rows;
        if (rows.isEmpty) _message = '没有找到作品，试试简称或其他译名';
      });
      if (rows.length == 1) await _open(rows.single);
    } catch (_) {
      if (!mounted || !_current(request)) return;
      setState(() {
        _busy = false;
        _message = '搜索暂不可用，请稍后重试';
      });
    }
  }

  Future<void> _open(DanmakuShow show) async {
    setState(() {
      _clear(keepShows: true);
      _selected = show;
      _busy = true;
    });
    final request = _request;
    try {
      final rows = await widget.client.episodes(show.id);
      if (!mounted || !_current(request)) return;
      setState(() {
        _episodes = {for (final e in rows) (e.platform, e.album, e.cid): e}
            .values
            .toList();
        _busy = false;
        if (rows.isEmpty) _message = '这个版本没有可选的剧集，请换个版本';
      });
    } catch (_) {
      if (!mounted || !_current(request)) return;
      setState(() {
        _busy = false;
        _message = '剧集加载失败，请重新选择作品';
      });
    }
  }

  Future<void> _choose(DanmakuEpisode episode) async {
    if (!isTv(context)) FocusScope.of(context).unfocus();
    // A second tap supersedes a slow earlier download. Only the latest
    // request can dismiss the sheet or change its status.
    if (_busy && (_pending == null || _pending == episode)) return;
    final request = ++_request;
    _pending = episode;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final track = await widget.client.track(episode, widget.positionMs());
      if (!mounted || !_current(request)) return;
      if (track.episode.cid != episode.cid ||
          track.episode.platform != episode.platform ||
          track.episode.album != episode.album ||
          episode.conflictingNumber) {
        throw const FormatException('弹幕与选集不符');
      }
      if (track.comments.isNotEmpty) {
        Navigator.pop<DanmakuSelection>(context, (
          title: _title.text.trim(),
          filter: filter.isEmpty
              ? ''
              : (episode.title.isEmpty ? filter : episode.title),
          episode: episode,
          track: track,
          merge: _merge,
        ));
        return;
      }
      _message = '这一集暂无弹幕或当前时段为空，请换一集或其他版本';
    } catch (_) {
      if (!mounted || !_current(request)) return;
      _message = '弹幕加载失败，请重试';
    }
    setState(() {
      _pending = null;
      _busy = false;
    });
  }

  // Traversing past an editable field must not open the system keyboard.
  Widget _tvField(String label, TextEditingController controller) =>
      OutlinedButton.icon(
        icon: const Icon(Icons.edit_outlined),
        label: Text(
          '$label  ${controller.text}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        onPressed: _busy
            ? null
            : () async {
                var draft = controller.text;
                final result = await showDialog<String>(
                  context: context,
                  builder: (dialog) => AlertDialog(
                    scrollable: true,
                    content: TextFormField(
                      initialValue: draft,
                      autofocus: true,
                      decoration: InputDecoration(labelText: label),
                      onChanged: (text) => draft = text,
                      onFieldSubmitted: (text) => Navigator.pop(dialog, text),
                    ),
                    actions: [
                      FilledButton(
                        onPressed: () => Navigator.pop(dialog, draft),
                        child: const Text('确定'),
                      ),
                    ],
                  ),
                );
                if (!mounted || result == null || result == controller.text) {
                  return;
                }
                setState(() {
                  controller.text = result;
                  if (controller == _title) {
                    _clear();
                  } else if (_episodes.isNotEmpty) {
                    _message = null;
                  }
                });
              },
      );

  @override
  Widget build(BuildContext context) {
    final query = filter;
    final matches = query.isEmpty
        ? _episodes
        : _episodes.where((e) => e.matches(query)).toList();
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480, maxHeight: 590),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '自定义弹幕搜索',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            DropdownButton<DanmakuPlatform?>(
              autofocus: isTv(context),
              value: _platform,
              isExpanded: true,
              hint: const Text('全部平台'),
              items: [
                const DropdownMenuItem(value: null, child: Text('全部平台')),
                for (final p in DanmakuPlatform.values)
                  DropdownMenuItem(value: p, child: Text(p.label)),
              ],
              onChanged: (value) => setState(() {
                _platform = value;
                _clear();
              }),
            ),
            Text(switch (_platform) {
              null => '片名发给哔哩哔哩、爱奇艺、优酷、巴哈姆特动画疯、搜狐视频、爱壹帆、弹弹play、韩剧TV、人人视频和 AcFun，腾讯视频、芒果TV 的作品由优酷检索。集数仅在本机筛选。',
              DanmakuPlatform.qq ||
              DanmakuPlatform.mango => '通过优酷搜索片名，从${_platform!.label}加载分集和弹幕。',
              _ => '用片名搜索${_platform!.label}，集数仅在本机筛选。',
            }, style: Theme.of(context).textTheme.bodySmall),
            if (widget.canMerge)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('与当前弹幕合并'),
                value: _merge,
                onChanged: _busy ? null : (v) => setState(() => _merge = v),
              ),

            const SizedBox(height: 16),
            if (isTv(context))
              _tvField('片名', _title)
            else
              TextField(
                controller: _title,
                decoration: const InputDecoration(
                  labelText: '片名',
                  border: OutlineInputBorder(),
                ),
                textInputAction: TextInputAction.search,
                onChanged: (_) => setState(() => _clear()),
                onSubmitted: (_) => _search(),
              ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('按集数或集名筛选'),
              value: _useFilter,
              onChanged: _busy
                  ? null
                  : (value) => setState(() => _useFilter = value),
            ),
            if (_useFilter) ...[
              if (isTv(context))
                _tvField('集数或集名', _filter)
              else
                TextField(
                  controller: _filter,
                  enabled: !_busy,
                  decoration: const InputDecoration(
                    labelText: '集数或集名',
                    hintText: '如 03、第3集、番外或集名',
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (_) => setState(() {
                    if (_episodes.isNotEmpty) _message = null;
                  }),
                  onSubmitted: (_) {
                    if (_shows.isEmpty) _search();
                  },
                ),
              const SizedBox(height: 10),
            ],
            FilledButton.icon(
              onPressed: _busy ? (isTv(context) ? () {} : null) : _search,
              icon: const Icon(Icons.search),
              label: const Text('搜索弹幕'),
            ),
            // Keep row positions stable while fetching the chosen track.
            SizedBox(
              height: 4,
              child: _busy ? const LinearProgressIndicator() : null,
            ),
            if (_selected case final show?)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(show.title),
                subtitle: Text(_description(show)),
                trailing: _shows.length > 1
                    ? TextButton(
                        onPressed: () =>
                            setState(() => _clear(keepShows: true)),
                        child: const Text('换作品'),
                      )
                    : null,
              ),
            if (_message != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(_message!),
              ),
            if (_selected == null)
              for (final show in _shows)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  autofocus: isTv(context) && show == _shows.first,
                  title: Text(show.title),
                  subtitle: Text(_description(show)),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _open(show),
                ),
            if (_episodes.isNotEmpty && matches.isEmpty)
              TextButton(
                onPressed: () => setState(() => _useFilter = false),
                child: const Text('没有匹配的剧集，显示全部'),
              ),
            for (final item in matches)
              ListTile(
                contentPadding: EdgeInsets.zero,
                autofocus: isTv(context) && item == matches.first,
                key: ValueKey((item.platform, item.album, item.cid)),
                title: Text(item.label),
                selected: _isSelected(item),
                trailing: Icon(
                  _isSelected(item) ? Icons.check : Icons.chat_bubble_outline,
                ),
                onTap: () => _choose(item),
              ),
          ],
        ),
      ),
    );
  }
}

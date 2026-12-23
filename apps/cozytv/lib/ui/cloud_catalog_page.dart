import 'package:material_ui/material_ui.dart';

import '../engine/ali_share.dart';
import '../engine/cloud_catalog.dart';
import '../engine/cloud_index.dart';
import '../engine/models.dart';
import 'cloud_title.dart';

class CozyCatalogTitle extends StatefulWidget {
  const CozyCatalogTitle({
    super.key,
    required this.catalog,
    required this.video,
    required this.drive,
    this.sourceAction,
  });

  final CozyCloudCatalog catalog;
  final CozyVideo video;
  final CozyAliShareClient drive;
  final Widget? sourceAction;

  @override
  State<CozyCatalogTitle> createState() => _CozyCatalogTitleState();
}

class _CozyCatalogTitleState extends State<CozyCatalogTitle> {
  late Future<List<CozyCloudShare>> _shares = widget.catalog.shares(
    widget.video,
  );
  final _unavailable = <Uri>{};

  Widget _title(
    CozyCloudShare share, {
    Widget? sourceAction,
    List<CozyCloudShare> alternatives = const [],
  }) => CozyCloudTitle(
    key: ObjectKey(share.url),
    video: widget.video,
    share: share,
    alternatives: alternatives,
    ali: widget.drive,
    sourceAction: sourceAction,
  );

  Future<void> _open(
    CozyCloudShare share,
    Iterable<CozyCloudShare> available,
  ) async {
    final others = available
        .where((s) => s.provider == share.provider && s.url != share.url)
        .take(4)
        .toList();
    final unavailable = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => _title(share, alternatives: others)),
    );
    if (mounted && unavailable == true) {
      setState(() => _unavailable.add(share.url));
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<CozyCloudShare>>(
    future: _shares,
    builder: (context, snapshot) {
      final shares = snapshot.data ?? const [];
      if (shares.length == 1) {
        return _title(shares.single, sourceAction: widget.sourceAction);
      }
      final available = shares.where(
        (share) => !_unavailable.contains(share.url),
      );
      return Scaffold(
        appBar: AppBar(
          title: Text(widget.video.title),
          actions: [if (widget.sourceAction case final action?) action],
        ),
        body: switch (snapshot.connectionState) {
          ConnectionState.waiting => const Center(
            child: CircularProgressIndicator(),
          ),
          _ when snapshot.hasError => Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('暂时无法读取影片目录'),
                TextButton(
                  onPressed: () => setState(
                    () => _shares = widget.catalog.shares(widget.video),
                  ),
                  child: const Text('重试'),
                ),
              ],
            ),
          ),
          _ when available.isEmpty => const Center(
            child: Text('没有可打开的网盘分享，可返回搜索结果换源'),
          ),
          _ => ListView(
            children: [
              for (final (index, share) in shares.indexed)
                if (!_unavailable.contains(share.url))
                  ListTile(
                    leading: Icon(switch (share.provider) {
                      CozyCloudProvider.baidu => Icons.folder_outlined,
                      CozyCloudProvider.uc => Icons.cloud_outlined,
                      _ => Icons.play_circle_outline,
                    }),
                    title: Text('${share.provider.label} · 线路 ${index + 1}'),
                    subtitle: Text(switch (share.provider) {
                      CozyCloudProvider.uc => '分享预览 · 登录后可尝试转存',
                      CozyCloudProvider.baidu => '浏览目录 · 登录后可尝试转存',
                      _ => 'CozyTV 播放',
                    }),
                    onTap: () => _open(share, available),
                  ),
            ],
          ),
        },
      );
    },
  );
}

import 'dart:collection';

import 'models.dart';

typedef CloudFolderEntry<T> = ({String id, String name, bool folder, T file});

typedef CloudFolderPage<T> = ({List<CloudFolderEntry<T>> entries, String next});

/// Maps share folders onto the same lines and episodes as collection sources.
class CozyCloudEpisodes<T> {
  CozyCloudEpisodes({
    required this.root,
    required this.label,
    required this.read,
  });

  final String root;
  final String label;
  final Future<CloudFolderPage<T>> Function(String folder, String cursor) read;
  final _files = <String, T>{};

  Future<CozyVideo> detail(CozyVideo video, {bool Function()? active}) async {
    final folders = Queue.of([(id: root, name: label, path: '', cursor: '')]);
    final visited = <(String, String)>{};
    final found = <String, T>{};
    final lines =
        <String, ({String name, String path, List<CozyEpisode> episodes})>{};
    final deadline = DateTime.now().add(const Duration(seconds: 16));
    Object? folderError;
    // Large collections remain accessible through the provider's file browser.
    while (folders.isNotEmpty && visited.length < 18 && found.length < 360) {
      if (active?.call() == false) throw StateError('已关闭网盘详情');
      final folder = folders.removeFirst();
      if (!visited.add((folder.id, folder.cursor))) continue;
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero && found.isNotEmpty) break;
      final CloudFolderPage<T> page;
      try {
        page = await read(folder.id, folder.cursor).timeout(remaining);
      } catch (error) {
        if (folder.id == root && folder.cursor.isEmpty) rethrow;
        folderError ??= error;
        continue;
      }
      if (active?.call() == false) throw StateError('已关闭网盘详情');
      if (page.next.isNotEmpty) {
        folders.addLast((
          id: folder.id,
          name: folder.name,
          path: folder.path,
          cursor: page.next,
        ));
      }
      for (final entry in page.entries) {
        if (entry.folder) {
          folders.addLast((
            id: entry.id,
            name: entry.name,
            path: '${folder.path}/${entry.name}',
            cursor: '',
          ));
        } else if (!found.containsKey(entry.id) && found.length < 360) {
          found[entry.id] = entry.file;
          lines
              .putIfAbsent(
                folder.id,
                () => (name: folder.name, path: folder.path, episodes: []),
              )
              .episodes
              .add(
                CozyEpisode(
                  entry.name,
                  Uri(
                    scheme: 'cozycloud',
                    host: 'episode',
                    pathSegments: [entry.id],
                  ),
                  playId: entry.id,
                ),
              );
        }
      }
    }

    if (found.isEmpty && folderError != null) throw folderError;
    _files
      ..clear()
      ..addAll(found);
    final number = RegExp(r'[0-9]+');
    String sortKey(String name) => name.toLowerCase().replaceAllMapped(
      number,
      (match) => match.group(0)!.padLeft(12, '0'),
    );
    return CozyVideo(
      id: video.id,
      title: video.title,
      poster: video.poster,
      year: video.year,
      description: video.description,
      lines: [
        for (final line in lines.values)
          CozyLine(
            lines.length == 1 ? label : line.name,
            line.episodes
              ..sort((a, b) => sortKey(a.name).compareTo(sortKey(b.name))),
            folder: line.path,
          ),
      ],
    );
  }

  T fileFor(CozyEpisode episode) {
    final file = _files[episode.playId];
    if (file == null) throw StateError('该集已不在分享目录里，请重新打开影片');
    return file;
  }
}

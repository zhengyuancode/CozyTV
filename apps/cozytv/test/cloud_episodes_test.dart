import 'package:cozytv/engine/cloud_episodes.dart';
import 'package:cozytv/engine/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'shared folders and pages become standard ordered playback episodes',
    () async {
      final reads = <(String, String)>[];
      CloudFolderEntry<String> file(String id, {bool folder = false}) =>
          (id: id, name: id, folder: folder, file: 'ref-$id');
      final episodes = CozyCloudEpisodes<String>(
        root: 'root',
        label: '网盘',
        read: (folder, cursor) async {
          reads.add((folder, cursor));
          return switch ((folder, cursor)) {
            ('root', '') => (entries: [file('第一季', folder: true)], next: ''),
            ('第一季', '') => (
              entries: [file('第10集'), file('第2集')],
              next: 'page2',
            ),
            ('第一季', 'page2') => (entries: [file('第2集'), file('第1集')], next: ''),
            _ => throw StateError('Unexpected folder'),
          };
        },
      );
      const title = CozyVideo(id: 'share', title: '影片', year: '2026');
      final detail = await episodes.detail(title);
      expect(reads, [('root', ''), ('第一季', ''), ('第一季', 'page2')]);
      expect(detail.year, '2026');
      final line = detail.lines.single;
      expect(line.episodeContext, contains('第一季'));
      expect(line.episodes.map((item) => item.name), ['第1集', '第2集', '第10集']);
      expect(episodes.fileFor(line.episodes.last), 'ref-第10集');
    },
  );
}

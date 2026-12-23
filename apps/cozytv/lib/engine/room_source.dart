import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'cozy_engine.dart';
import 'cloud_media.dart';

import 'models.dart';

// A cloud catalog may return an ordinary stream or a loopback proxy.
// Only ordinary sources are eligible, regardless of how the stream looks.
bool allowsRoomEpisode(CozySource? source, CozyEpisode episode) {
  if (source == null || source.isCloudCatalog || isCloudUrl(source.api)) {
    return false;
  }
  // Script sources may mix drive links and regular lines in one title.
  return !isCloudLineName(episode.flag) && !isCloudUrl(episode.url);
}

bool allowsRoomMedia(CozyPlayback playback) =>
    playback.kind == CozyPlaybackKind.stream && !isCloudUrl(playback.url);

const roomMismatch = '片源不匹配，请告诉对方';
typedef RoomTarget = ({String source, String video, String episode});
typedef RoomSelection = ({
  CozySource source,
  CozyVideo video,
  CozyVideo detail,
  CozyEpisode episode,
});

// Match against the guest's own catalog. Never transmit a playable URL,
// a rule, a raw video ID (which may itself be a URL), or request headers.
String _key(List<Object> parts) =>
    sha256.convert(utf8.encode(jsonEncode(parts))).toString();
String _sourceKey(CozySource source) =>
    _key([source.type, source.api.toString(), source.ext]);
String _videoKey(CozyVideo video) => _key([video.id, video.title.trim()]);
String _episodeKey(CozyLine line, CozyEpisode episode) =>
    _key([line.name, line.episodeContext, episode.flag, episode.name.trim()]);

RoomTarget? roomTarget(
  CozySource source,
  CozyVideo video,
  CozyLine line,
  CozyEpisode episode,
) {
  if (!allowsRoomEpisode(source, episode) || isCloudLineName(line.name)) {
    return null;
  }
  return (
    source: _sourceKey(source),
    video: _videoKey(video),
    episode: _episodeKey(line, episode),
  );
}

CozyEpisode? roomEpisode(
  CozySource source,
  CozyVideo video,
  CozyVideo detail,
  RoomTarget target,
) {
  if (_sourceKey(source) != target.source || _videoKey(video) != target.video) {
    return null;
  }
  CozyEpisode? found;
  for (final line in detail.lines) {
    if (isCloudLineName(line.name)) continue;
    for (final ep in line.episodes) {
      if (!allowsRoomEpisode(source, ep) ||
          _episodeKey(line, ep) != target.episode) {
        continue;
      }
      if (found != null) return null;
      found = ep;
    }
  }
  return found;
}

Future<RoomSelection?> findRoomSelection({
  required Iterable<CozySource> sources,
  required CozyEngine Function(CozySource) engineFor,
  required String title,
  required RoomTarget target,
  required bool Function() active,
}) async {
  final source = sources
      .where(
        (s) =>
            s.supported &&
            !s.isCloudCatalog &&
            !isCloudUrl(s.api) &&
            _sourceKey(s) == target.source,
      )
      .firstOrNull;
  if (source == null || !active()) return null;
  final engine = engineFor(source);
  for (var page = 1; page <= 3 && active(); page++) {
    final results = await engine.browse(source, query: title, page: page);
    if (!active()) return null;
    for (final video in results.videos) {
      if (video.title.trim() != title || _videoKey(video) != target.video) {
        continue;
      }
      final detail = await engine.detail(source, video.id);
      if (!active()) return null;
      final episode = roomEpisode(source, video, detail, target);
      if (episode == null) return null;
      return (source: source, video: video, detail: detail, episode: episode);
    }
    if (page >= results.pages || results.videos.isEmpty) break;
  }
  return null;
}

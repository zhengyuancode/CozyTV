import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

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

// Sources that can participate in a watch room and in the shared-source
// search. Cloud catalogs and drive-only sources stay private.
bool allowsRoomSource(CozySource? source) =>
    source != null &&
    source.supported &&
    !source.isCloudCatalog &&
    !isCloudUrl(source.api);

const roomMismatch = '片源不匹配，请告诉对方';
// Matches the time a slow script or collection API can take to search and
// load detail. A short fixed timeout made slow script sources look broken.
const roomLookupTimeout = Duration(seconds: 120);
const _roomHttpTimeout = Duration(seconds: 25);
const _roomScriptTimeout = Duration(seconds: 60);

bool _transientRoomFailure(Object error) =>
    error is TimeoutException ||
    error is IOException ||
    error is http.ClientException ||
    (error is CozyHttpException &&
        (error.statusCode == 429 || error.statusCode >= 500));

Future<T> _roomCall<T>(CozySource source, Future<T> Function() call) async {
  final script = source.isScript && !source.isNetease;
  final limit = script ? _roomScriptTimeout : _roomHttpTimeout;
  Future<T> attempt() => call().timeout(limit);
  try {
    return await attempt();
  } catch (error) {
    if (!_transientRoomFailure(error)) rethrow;
    await Future<void>.delayed(const Duration(milliseconds: 400));
    return attempt();
  }
}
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
String roomSourceKey(CozySource source) =>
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
    source: roomSourceKey(source),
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
  if (roomSourceKey(source) != target.source ||
      _videoKey(video) != target.video) {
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
        (s) => allowsRoomSource(s) && roomSourceKey(s) == target.source,
      )
      .firstOrNull;
  if (source == null || !active()) return null;
  final engine = engineFor(source);
  for (var page = 1; page <= 3 && active(); page++) {
    final results = await _roomCall(
      source,
      () => engine.browse(source, query: title, page: page),
    );
    if (!active()) return null;
    for (final video in results.videos) {
      if (video.title.trim() != title || _videoKey(video) != target.video) {
        continue;
      }
      final detail = await _roomCall(
        source,
        () => engine.detail(source, video.id),
      );
      if (!active()) return null;
      final episode = roomEpisode(source, video, detail, target);
      if (episode == null) return null;
      return (source: source, video: video, detail: detail, episode: episode);
    }
    if (page >= results.pages || results.videos.isEmpty) break;
  }
  return null;
}

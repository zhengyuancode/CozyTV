import 'dart:convert';

import 'package:cozytv/engine/cloud_index.dart';
import 'package:cozytv/engine/cloud_web_media.dart';
import 'package:cozytv/engine/media_probe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'only authorized-site clear media can be handed to the native player',
    () {
      String video(String url, {bool encrypted = false}) => jsonEncode({
        'width': 3840,
        'height': 2160,
        'position': 12.5,
        'url': url,
        'encrypted': encrypted,
      });
      final direct = parseCloudWebVideo(
        CozyCloudProvider.quark,
        jsonEncode(
          video('https://media.pds.quark.cn/movie.mp4?signature=fixture'),
        ),
      )!;
      expect(direct.height, 2160);
      expect(direct.position, const Duration(milliseconds: 12500));
      expect(direct.playback?.headers, {'Referer': 'https://pan.quark.cn/'});
      for (final input in [
        video('blob:https://pan.quark.cn/opaque'),
        video('https://media.pds.quark.cn.other.test/movie.mp4'),
        video('https://cdn.baidupcs.com/movie.mp4'),
        video('https://media.pds.quark.cn/movie.mp4', encrypted: true),
      ]) {
        final webOnly = parseCloudWebVideo(CozyCloudProvider.quark, input)!;
        expect(webOnly.height, 2160);
        expect(webOnly.playback, isNull);
      }
    },
  );

  test('a provider media redirect cannot extend the allowed hosts', () async {
    var requests = 0;
    final probe = CozyMediaProbe(
      client: MockClient((request) async {
        requests++;
        expect(request.headers['cookie'], isNull);
        return http.Response(
          '',
          302,
          headers: {'location': 'https://elsewhere.test/video.mp4'},
        );
      }),
    );
    addTearDown(probe.close);
    final video = parseCloudWebVideo(
      CozyCloudProvider.baidu,
      '{"width":3840,"height":2160,"position":0,"encrypted":false,'
      '"url":"https://video.baidupcs.com/movie.mp4"}',
    )!;
    await expectLater(
      probe.check(
        video.playback!,
        allowsAddress: (uri) => allowsCloudMedia(CozyCloudProvider.baidu, uri),
      ),
      throwsFormatException,
    );
    expect(requests, 1);
  });
}

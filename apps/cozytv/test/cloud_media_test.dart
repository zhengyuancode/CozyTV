import 'package:cozytv/engine/models.dart';

import 'package:cozytv/engine/cloud_index.dart';
import 'package:cozytv/engine/cloud_media.dart';
import 'package:cozytv/engine/media_probe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('provider CDN addresses must match the selected drive', () {
    for (final (provider, host) in [
      (CozyCloudProvider.uc, 'dl-c-sz-cf.pds.yun.cn'),
      (CozyCloudProvider.baidu, 'video.baidupcs.com'),
      (CozyCloudProvider.quark, 'media.pds.quark.cn'),
    ]) {
      expect(allowsCloudMedia(provider, Uri.https(host, '/a')), isTrue);
      for (final other in CozyCloudProvider.values.where(
        (p) => p != provider,
      )) {
        expect(allowsCloudMedia(other, Uri.https(host, '/a')), isFalse);
      }
      for (final bad in [
        'http://$host/a',
        'https://$host.attacker.test/a',
        'https://user@$host/a',
        'https://$host:8000/a',
      ]) {
        expect(allowsCloudMedia(provider, Uri.parse(bad)), isFalse);
      }
    }
  });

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
    final video = CozyPlayback(Uri.https('video.baidupcs.com', '/movie.mp4'));
    await expectLater(
      probe.check(
        video,
        allowsAddress: (uri) => allowsCloudMedia(CozyCloudProvider.baidu, uri),
      ),
      throwsFormatException,
    );
    expect(requests, 1);
  });
}

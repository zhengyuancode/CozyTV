import 'dart:convert';

import 'cloud_index.dart';
import 'models.dart';

typedef CloudWebVideo = ({
  int width,
  int height,
  Duration position,
  CozyPlayback? playback,
});

bool allowsCloudMedia(CozyCloudProvider provider, Uri uri) {
  if (uri.scheme != 'https' || uri.hasPort || uri.userInfo.isNotEmpty) {
    return false;
  }
  return switch (provider) {
    CozyCloudProvider.quark =>
      uri.host == 'pan.quark.cn' ||
          uri.host.endsWith('.pds.quark.cn') ||
          (uri.host.startsWith('video-play-') &&
              uri.host.endsWith('.drive.quark.cn')),
    CozyCloudProvider.baidu =>
      uri.host == 'pan.baidu.com' ||
          uri.host == 'baidupcs.com' ||
          uri.host.endsWith('.baidupcs.com'),
    CozyCloudProvider.alipan => false,
  };
}

/// The website reports its current HTML video only. Browser-only and
/// encrypted videos can still report their dimensions for troubleshooting.
CloudWebVideo? parseCloudWebVideo(CozyCloudProvider provider, Object result) {
  try {
    final data = jsonDecode(result.toString());
    final video = data is String ? jsonDecode(data) : data;
    if (video is! Map || video['width'] is! int || video['height'] is! int) {
      return null;
    }
    final width = video['width'] as int;
    final height = video['height'] as int;
    final seconds = video['position'];
    final url = Uri.tryParse('${video['url'] ?? ''}');
    if (width <= 0 ||
        height <= 0 ||
        seconds is! num ||
        !seconds.isFinite ||
        seconds < 0 ||
        seconds > 86400) {
      return null;
    }
    return (
      width: width,
      height: height,
      position: Duration(milliseconds: (seconds * 1000).round()),
      playback:
          video['encrypted'] == false &&
              url != null &&
              allowsCloudMedia(provider, url)
          ? CozyPlayback(
              url.removeFragment(),
              headers: {'Referer': 'https://${provider.host}/'},
            )
          : null,
    );
  } on FormatException {
    return null;
  }
}

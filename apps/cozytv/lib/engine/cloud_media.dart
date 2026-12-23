import 'cloud_index.dart';

bool allowsCloudMedia(CozyCloudProvider provider, Uri uri) {
  if (uri.scheme != 'https' || uri.hasPort || uri.userInfo.isNotEmpty) {
    return false;
  }
  return switch (provider) {
    CozyCloudProvider.quark =>
      uri.host == 'pan.quark.cn' ||
          RegExp(r'^dl-[a-z0-9-]+\.drive\.quark\.cn$').hasMatch(uri.host) ||
          uri.host.endsWith('.pds.quark.cn') ||
          (uri.host.startsWith('video-play-') &&
              uri.host.endsWith('.drive.quark.cn')),
    CozyCloudProvider.baidu =>
      uri.host == 'pan.baidu.com' ||
          uri.host == 'baidupcs.com' ||
          uri.host.endsWith('.pcs.baidu.com') ||
          uri.host.endsWith('.baidupcs.com'),
    CozyCloudProvider.uc =>
      uri.host.endsWith('.pds.yun.cn') ||
          uri.host.endsWith('.pds.uc.cn') ||
          RegExp(r'^(dl|video-play)-[a-z0-9-]+\.drive\.uc\.cn$')
              .hasMatch(uri.host),
    CozyCloudProvider.alipan => false,
  };
}

// Classification only. Playback requests still require allowsCloudMedia.
bool isCloudLineName(String name) => _driveLine.hasMatch(name);

final _driveLine = RegExp(
  r'网盘|云盘|夸克|阿里盘|百度盘|(?:^|[^a-z])(?:quark|quarkpan|uc|ucpan|alipan|aliyunpan|aliyundrive|baidupan|baiduyun)(?![a-z])',
  caseSensitive: false,
);

bool isCloudUrl(Uri uri) {
  if (uri.scheme == 'cozycloud') return true;
  final host = uri.host.replaceFirst(RegExp(r'\.$'), '');
  if (CozyCloudProvider.values.any((p) => p.shareHosts.contains(host))) {
    return true;
  }
  return const [
    'drive.quark.cn',
    'pds.quark.cn',
    'drive.uc.cn',
    'pds.uc.cn',
    'pds.yun.cn',
    'baidupcs.com',
    'pcs.baidu.com',
    'alipan.com',
    'aliyundrive.com',
    'alicloudccp.com',
  ].any((domain) => host == domain || host.endsWith('.$domain'));
}

const cozyCheckedRepository =
    'https://raw.githubusercontent.com/WDXwang/maccms-source-checker/main/output/tvbox.json';

const cozyApiRepository =
    'https://raw.githubusercontent.com/vodtv/api/main/jingjian.json';

const cozyDefaultRepository =
    'https://raw.githubusercontent.com/qist/tvbox/master/jsm.json';

const cozyCatalogRepository =
    'https://github.com/ggllq656819/tvbox_source/blob/master/dianshi.json';

// Stable keys survive repository moves. Keep this snapshot for users who
// edited a flat list before per-repository switches existed.
const legacyRepositoriesV4 = {
  'checker': cozyCheckedRepository,
  'vodtv': cozyApiRepository,
  'qist': cozyDefaultRepository,
  'tvbox_source': cozyCatalogRepository,
  'xs': 'https://github.com/cyao2q/files/blob/master/xs.json',
};

const cozyBuiltInRepositories = {...legacyRepositoriesV4};
const cozyCustomRepositoryLimit = 10;
final cozyCatalogRepositories = cozyBuiltInRepositories.values.toList(
  growable: false,
);
final cozyRepositoryLimit =
    cozyBuiltInRepositories.length + cozyCustomRepositoryLimit;

Uri cozyRepositoryUri(String input) {
  final uri = Uri.parse(input.trim());
  if (uri.scheme != 'https' || uri.userInfo.isNotEmpty || uri.hasPort) {
    throw const FormatException('请填写 GitHub 公开配置文件的 HTTPS 地址');
  }
  if (uri.host == 'raw.githubusercontent.com' && uri.pathSegments.length >= 4) {
    return Uri(scheme: 'https', host: uri.host, pathSegments: uri.pathSegments);
  }
  final parts = uri.pathSegments;
  if (uri.host == 'github.com' && parts.length >= 5 && parts[2] == 'blob') {
    return Uri.https(
      'raw.githubusercontent.com',
      [parts[0], parts[1], ...parts.skip(3)].join('/'),
    );
  }
  throw const FormatException(
    '请使用 GitHub 文件页面或 raw.githubusercontent.com 文件地址',
  );
}

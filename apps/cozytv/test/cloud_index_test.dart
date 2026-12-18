import 'package:cozytv/engine/cloud_index.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('catalog links retain provider identity and extraction codes', () {
    final ali = parseCozyCloudShare(
      'https://www.aliyundrive.com/s/exact?pwd=abc1',
    )!;
    expect(ali.provider, CozyCloudProvider.alipan);
    expect(ali.code, 'abc1');
    final quark = parseCozyCloudShare(
      'https://pan.quark.cn/s/quark-123',
      code: 'Cd34',
    )!;
    expect(quark.provider, CozyCloudProvider.quark);
    expect(quark.url.queryParameters['pwd'], 'Cd34');
    expect(
      parseCozyCloudShare('https://pan.baidu.com.example/s/1fake'),
      isNull,
    );
  });

  test('navigation rejects misleading domains and unrelated targets', () {
    expect(
      parseCozyCloudShare('https://pan.quark.cn@other.test/s/fake'),
      isNull,
    );
    expect(parseCozyCloudShare('https://pan.baidu.com/disk/main'), isNull);
    expect(
      CozyCloudProvider.baidu.allowsWebNavigation(
        Uri.parse('https://passport.baidu.com/v2/'),
      ),
      isTrue,
    );
    expect(
      CozyCloudProvider.baidu.allowsWebNavigation(
        Uri.parse('https://pan.baidu.com.example/'),
      ),
      isFalse,
    );
    expect(
      CozyCloudProvider.quark.allowsWebNavigation(
        Uri.parse('http://pan.quark.cn/'),
      ),
      isFalse,
    );
  });
}

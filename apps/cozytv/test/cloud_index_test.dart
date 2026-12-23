import 'package:cozytv/engine/cloud_index.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('UC and Baidu retain share codes and reject unrelated hosts', () {
    final uc = parseCozyCloudShare('https://drive.uc.cn/s/abc123/?pwd=uC34')!;
    final bd = parseCozyCloudShare(
      'https://pan.baidu.com/share/init?surl=xyz&pwd=Bd56',
    )!;
    expect(uc.provider, CozyCloudProvider.uc);
    expect(uc.code, 'uC34');
    expect(bd.url.toString(), 'https://pan.baidu.com/s/1xyz?pwd=Bd56');
    expect(bd.provider, CozyCloudProvider.baidu);
    expect(
      parseCozyCloudShare('https://drive.uc.cn.attacker.test/s/abc'),
      isNull,
    );
    expect(parseCozyCloudShare('https://user@drive.uc.cn/s/abc'), isNull);
    expect(parseCozyCloudShare('https://drive.uc.cn/s/abc/external'), isNull);
    expect(
      parseCozyCloudShare('https://drive.uc.cn/s/abc?pwd=bad!')!.code,
      isEmpty,
    );
  });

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

  test('share parsing rejects misleading domains and unrelated targets', () {
    expect(
      parseCozyCloudShare('https://pan.quark.cn@other.test/s/fake'),
      isNull,
    );
    expect(parseCozyCloudShare('https://pan.baidu.com/disk/main'), isNull);
    expect(parseCozyCloudShare('http://pan.quark.cn/s/abc'), isNull);
  });
}

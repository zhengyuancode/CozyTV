import 'package:cozytv/engine/local_data.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('only keys owned by CozyTV are treated as app secrets', () {
    expect(isCozySecretKey('cozytv.quark.session'), isTrue);
    expect(isCozySecretKey('cozytv.alipan.refresh'), isTrue);
    expect(isCozySecretKey('cozytv.drive.uc.abc.mount'), isTrue);
    expect(isCozySecretKey('other.session'), isFalse);
    expect(isCozySecretKey(''), isFalse);
  });

  test('clears preferences and app-owned secure storage entries', () async {
    SharedPreferences.setMockInitialValues({
      'cozytv.sources': '[]',
      'cozytv.watch.v1': '{}',
      'unrelated': 'value',
    });
    final deleted = <String>[];
    await clearCozyLocalData(
      readSecrets: () async => {
        'cozytv.quark.session': 'token',
        'cozytv.drive.uc.abc.mount': 'config',
        'other.session': 'keep',
      },
      deleteSecret: (key) async => deleted.add(key),
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), isEmpty);
    expect(deleted, ['cozytv.quark.session', 'cozytv.drive.uc.abc.mount']);
  });

  test('failed secret deletion keeps preferences intact', () async {
    SharedPreferences.setMockInitialValues({'cozytv.sources': '[]'});
    await expectLater(
      clearCozyLocalData(
        readSecrets: () async => {'cozytv.quark.session': 'token'},
        deleteSecret: (_) async => throw StateError('keychain failed'),
      ),
      throwsStateError,
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('cozytv.sources'), '[]');
  });
}

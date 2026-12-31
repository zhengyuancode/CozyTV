import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 本机安全存储中的键都由应用以 cozytv. 开头命名。
const cozySecretKeyPrefix = 'cozytv.';

bool get cozyClearLocalDataAvailable =>
    Platform.isMacOS || Platform.isIOS || Platform.isAndroid;

bool isCozySecretKey(String key) => key.startsWith(cozySecretKeyPrefix);

const _macOptions = MacOsOptions(usesDataProtectionKeychain: false);
const _storage = FlutterSecureStorage(mOptions: _macOptions);
const _localData = MethodChannel('cozytv/local_data');

/// macOS 旧钥匙串不支持带 kSecReturnData 的 kSecMatchLimitAll 查询
/// （flutter_secure_storage 的 readAll 会返回 errSecParam），改为原生只读
/// 账号属性列表，再由插件逐个删除。
Future<Map<String, String>> _readMacSecretKeys() async {
  final keys = await _localData.invokeListMethod<String>('listSecretKeys');
  return {for (final key in keys ?? const <String>[]) key: ''};
}

/// 清除本机设置、历史、源配置与网盘令牌。
///
/// 清除完成后调用方应退出应用，避免内存中的状态再次写回磁盘。
Future<void> clearCozyLocalData({
  Future<SharedPreferences> Function()? preferences,
  Future<Map<String, String>> Function()? readSecrets,
  Future<void> Function(String key)? deleteSecret,
}) async {
  if (Platform.isAndroid && preferences == null) {
    // Android also clears WebView profiles, caches and the Keystore, then stops the process.
    await _localData.invokeMethod<void>('clear');
    return;
  }
  final read =
      readSecrets ??
      () => Platform.isMacOS
          ? _readMacSecretKeys()
          : _storage.readAll(mOptions: _macOptions);
  final delete =
      deleteSecret ?? (key) => _storage.delete(key: key, mOptions: _macOptions);
  final secrets = await read();
  for (final key in secrets.keys.where(isCozySecretKey)) {
    await delete(key);
  }
  final prefs = await (preferences ?? SharedPreferences.getInstance)();
  await prefs.clear();
}

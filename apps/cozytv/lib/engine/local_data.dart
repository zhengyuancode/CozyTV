import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 本机安全存储中的键都由应用以 cozytv. 开头命名。
const cozySecretKeyPrefix = 'cozytv.';

/// 只有 macOS 和 iOS 在应用内提供清除本机数据入口。
bool get cozyClearLocalDataAvailable => Platform.isMacOS || Platform.isIOS;

bool isCozySecretKey(String key) => key.startsWith(cozySecretKeyPrefix);

const _macOptions = MacOsOptions(usesDataProtectionKeychain: false);
const _storage = FlutterSecureStorage(mOptions: _macOptions);

/// 清除本机设置、历史、源配置与网盘令牌。
///
/// 清除完成后调用方应退出应用，避免内存中的状态再次写回磁盘。
Future<void> clearCozyLocalData({
  Future<SharedPreferences> Function()? preferences,
  Future<Map<String, String>> Function()? readSecrets,
  Future<void> Function(String key)? deleteSecret,
}) async {
  final prefs = await (preferences ?? SharedPreferences.getInstance)();
  await prefs.clear();
  final read = readSecrets ?? () => _storage.readAll(mOptions: _macOptions);
  final delete =
      deleteSecret ?? (key) => _storage.delete(key: key, mOptions: _macOptions);
  final secrets = await read();
  for (final key in secrets.keys.where(isCozySecretKey)) {
    await delete(key);
  }
}

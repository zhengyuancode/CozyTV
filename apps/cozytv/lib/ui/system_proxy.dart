import 'dart:io';

import 'package:flutter/services.dart';

import '../engine/network_path.dart';

Future<ProxySettings> readSystemProxy() async {
  if (!Platform.isMacOS &&
      !Platform.isWindows &&
      !Platform.isIOS &&
      !Platform.isAndroid) {
    return const ProxySettings();
  }
  final value = await const MethodChannel('cozytv/network')
      .invokeMapMethod<String, String>('proxySettings');
  return ProxySettings(value?['server'] ?? '', value?['bypass'] ?? '');
}

// Preserve the existing login route. Search proxy settings should not
// silently change the transport used for account authorization.
Future<String?> cozyCatalogProxy() async {
  if (!Platform.isMacOS) return null;
  try {
    return (await readSystemProxy()).https;
  } on PlatformException {
    return null;
  } on MissingPluginException {
    return null;
  }
}

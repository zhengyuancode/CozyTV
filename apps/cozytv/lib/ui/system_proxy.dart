import 'dart:io';

import 'package:flutter/services.dart';

Future<String?> cozyCatalogProxy() async {
  if (!Platform.isMacOS) return null;
  try {
    return await const MethodChannel('cozytv/network')
        .invokeMethod<String>('httpsProxy');
  } on PlatformException {
    return null;
  } on MissingPluginException {
    return null;
  }
}

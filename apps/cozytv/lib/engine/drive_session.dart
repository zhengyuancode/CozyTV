import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'cloud_index.dart';

String driveHash(String value) => sha256.convert(utf8.encode(value)).toString();

class DriveProblem implements Exception {
  const DriveProblem(this.message);
  final String message;
  @override
  String toString() => message;
}

abstract interface class DriveSession {
  CozyCloudProvider get provider;
  String get scope;
  Future<Map> call(
    String op, {
    Map<String, String> query,
    Map<String, Object>? body,
  });
  Future<void> close();
}

class NativeDriveSession implements DriveSession {
  NativeDriveSession._(this.provider, this._handle);
  static const _channel = MethodChannel('cozytv/drive');
  @override
  final CozyCloudProvider provider;
  final String _handle;
  bool get uc => provider == CozyCloudProvider.uc;
  @override
  late final String scope;
  String _token = '';
  static Future<bool> authorize(
    CozyCloudProvider p, {
    bool logout = false,
  }) async =>
      await _channel.invokeMethod<bool>(logout ? 'logout' : 'login', {
        'provider': p.name,
      }) ==
      true;

  static Future<NativeDriveSession?> connect(CozyCloudProvider p) async {
    String? handle;
    try {
      handle = await _channel.invokeMethod<String>('connect', {
        'provider': p.name,
      });
    } on PlatformException catch (e) {
      if (e.code == 'webview') {
        throw const DriveProblem('请更新 Android 系统 WebView 后再登录网盘');
      }
      rethrow;
    }
    if (handle == null) return null;
    final session = NativeDriveSession._(p, handle);
    try {
      final data = await session.call(
        'account',
        query: session.uc
            ? {'fr': 'pc', 'platform': 'pc'}
            : {
                'fields': jsonEncode(['uk', 'bdstoken']),
              },
      );
      // UC returns HTTP 200 and code OK even for a signed-out visitor.
      // Confirm a drive-only request succeeds before binding transfer consent.
      final member = session.uc ? await session.call('member') : const {};
      final info = session.uc ? data['data'] ?? data : data['result'];
      if (info is! Map ||
          data['success'] == false ||
          {'false', '0'}.contains('${info["is_login"]}')) {
        throw const DriveProblem('尚未登录');
      }
      final uid = session.uc
          ? info['uid'] ??
                info['user_id'] ??
                info['userId'] ??
                info['uc_id'] ??
                member['uid'] ??
                member['user_id']
          : info['uk'];
      if ((uid is! String && uid is! int) ||
          !RegExp(r'^[0-9a-zA-Z_-]{1,128}$').hasMatch('$uid') ||
          {'0', '-1', 'null'}.contains('$uid')) {
        throw const DriveProblem('无法核实网盘账号，请重新登录');
      }
      if (!session.uc) {
        final t = info['bdstoken'];
        if (t is! String || t.isEmpty) {
          throw const DriveProblem('百度未授予转存权限，请重新登录');
        }
        session._token = t;
      }
      session.scope = 'cozytv.drive.${p.name}.${driveHash("$uid")}';
      return session;
    } catch (_) {
      await session.close();
      rethrow;
    }
  }

  @override
  Future<Map> call(
    String op, {
    Map<String, String> query = const {},
    Map<String, Object>? body,
  }) async {
    final params = uc
        ? {'pr': 'UCBrowser', 'fr': 'pc', ...query}
        : {
            'web': '1',
            'channel': 'chunlei',
            'clienttype': '0',
            if (_token.isNotEmpty) 'bdstoken': _token,
            ...query,
          };
    final raw = await _channel.invokeMapMethod<String, dynamic>('request', {
      'provider': provider.name,
      'handle': _handle,
      'op': op,
      'query': params,
      if (body != null)
        'body': uc
            ? jsonEncode(body)
            : Uri(queryParameters: body.map((k, v) => MapEntry(k, '$v'))).query,
    });
    if (raw == null) throw const DriveProblem('请求中断，请检查网络或重新登录网盘');
    final status = raw['status'];
    Map? result;
    try {
      final data = jsonDecode(utf8.decode(raw['data'] as Uint8List));
      if (data is Map) result = data;
    } on FormatException {
      /* Login redirects and HTML are not API responses. */
    }
    final code = int.tryParse('${result?[uc ? "code" : "errno"]}');
    if (status != 200 ||
        result == null ||
        result['success'] == false ||
        (code != 0 &&
            !(uc &&
                op == 'account' &&
                (result['code'] == 'OK' || result['code'] == null)))) {
      if (status == 401 || [-6, -9, 31001].contains(code)) {
        throw DriveProblem('${provider.label}登录已失效，请重新登录');
      }
      final action = switch (op) {
        'account' => '验证账号',
        'create' => '创建临时目录',
        'save' => '转存',
        'verify' => '验证提取码',
        'original' => '获取原画',
        'play' => '获取转码',
        'delete' => '清理临时文件',
        _ => '读取网盘',
      };
      throw DriveProblem(
        '${provider.label}$action失败（${code ?? status ?? "请求异常"}）',
      );
    }
    if (uc && op != 'account') {
      final data = result['data'];
      if (data is List) return {'list': data};
      if (data is Map) return data;
      if (op != 'delete') throw const DriveProblem('UC 返回的数据不完整');
    }
    return result;
  }

  @override
  Future<void> close() async {
    await _channel.invokeMethod('close', {
      'provider': provider.name,
      'handle': _handle,
    });
  }
}

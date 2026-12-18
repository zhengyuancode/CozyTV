import 'dart:convert';

import 'package:cozytv/engine/cloud_catalog.dart';
import 'package:cozytv/engine/source_discovery.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'discovery validates supported cloud directories without loading plugins',
    () async {
      final catalog = CozyCloudCatalog(
        client: MockClient((request) async {
          expect(request.url.host, 'catalog.example');
          final detail = request.url.path.endsWith('/1.html');
          return http.Response(
            detail
                ? '<a href="https://pan.quark.cn/s/fixture">夸克</a>'
                : '<a href="/voddetail/1.html" title="奥本海默">奥本海默</a>',
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }),
      );
      addTearDown(catalog.close);
      final discovery = CozySourceDiscovery(
        catalog: catalog,
        client: MockClient(
          (request) async => http.Response(
            jsonEncode({
              'sites': [
                {
                  'name': '目录',
                  'type': 3,
                  'api': 'csp_PanWebShare',
                  'ext': {
                    'site': ['https://catalog.example'],
                  },
                  'jar': 'https://unused.example/spider.jar',
                },
                {'name': '其他爬虫', 'type': 3, 'api': 'csp_Other'},
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
      );
      addTearDown(discovery.close);
      final report = await discovery.discover([
        Uri.parse(cozyDefaultRepository),
      ]);
      expect(report.accepted, hasLength(1), reason: report.messages.join("\n"));
      expect(report.accepted.single.isCloudCatalog, isTrue);
      expect(report.accepted.single.api.host, 'catalog.example');
      expect(report.notAdapted, 1);
    },
  );
}

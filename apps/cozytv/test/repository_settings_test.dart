import 'package:cozytv/engine/source_discovery.dart';
import 'package:cozytv/ui/repository_settings.dart';
import 'package:cozytv/ui/source_discovery_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const custom = 'https://raw.githubusercontent.com/user/repo/main/custom.json';
  final defaults = RepositorySettings.builtIns.values.toList();

  test(
    'legacy single qist, four defaults and extra custom feeds migrate once',
    () async {
      expect(defaults, hasLength(5));
      for (final urls in [
        [cozyDefaultRepository],
        defaults.take(4).map((url) => url.toString()).toList(),
        [cozyDefaultRepository, custom],
      ]) {
        SharedPreferences.setMockInitialValues({
          'cozytv.repositories': urls,
          'cozytv.sources': 'keep',
        });
        final prefs = await SharedPreferences.getInstance();
        await RepositorySettings.migrate(prefs);
        final settings = RepositorySettings.read(prefs);
        expect(settings.active, [
          ...defaults,
          if (urls.contains(custom)) Uri.parse(custom),
        ]);
        expect(settings.confirmed, isFalse);
        expect(prefs.getString('cozytv.sources'), 'keep');
        await const RepositorySettings(
          disabled: {'qist'},
          confirmed: true,
        ).save(prefs);
        await RepositorySettings.migrate(prefs);
        expect(
          RepositorySettings.read(prefs).active,
          isNot(contains(Uri.parse(cozyDefaultRepository))),
        );
      }
    },
  );

  test(
    'confirmed V4 omissions remain disabled and custom aliases deduplicate',
    () async {
      SharedPreferences.setMockInitialValues({
        'cozytv.repositories': [
          ...defaults.take(4).map((url) => url.toString()),
          custom,
          'https://github.com/user/repo/blob/main/custom.json',
        ],
        'cozytv.repositoryV4': true,
      });
      final prefs = await SharedPreferences.getInstance();
      await RepositorySettings.migrate(prefs);
      final settings = RepositorySettings.read(prefs);
      expect(settings.disabled, {'xs'});
      expect(settings.confirmed, isTrue);
      expect(settings.active, [...defaults.take(4), Uri.parse(custom)]);
      expect(settings.custom, [custom]);
    },
  );

  test(
    'discovery reads all ten custom feeds in addition to built-ins',
    () async {
      final settings = RepositorySettings(
        custom: [
          for (int i = 0; i < 10; i++)
            'https://raw.githubusercontent.com/user/repo/main/$i.json',
        ],
      );
      final seen = <Uri>{};
      final discovery = CozySourceDiscovery(
        client: MockClient((request) async {
          seen.add(request.url);
          return http.Response('{"sites":[]}', 200);
        }),
      );
      addTearDown(discovery.close);
      final report = await discovery.discover(settings.active);
      expect(report.repositories, defaults.length + 10);
      expect(seen, containsAll(settings.active));
    },
  );

  testWidgets(
    'repository switches and restore keep custom addresses on a narrow phone',
    (tester) async {
      tester.view.physicalSize = const Size(375, 667);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      RepositorySettings? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  result = await showDialog<RepositorySettings>(
                    context: context,
                    builder: (_) => RepositoryConfigDialog(
                      edit: true,
                      initial:
                          result ?? const RepositorySettings(custom: [custom]),
                    ),
                  );
                },
                child: const Text('仓库配置'),
              ),
            ),
          ),
        ),
      );
      Future<void> tap(String label) async {
        await tester.ensureVisible(find.text(label));
        await tester.pumpAndSettle();
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }

      await tap('仓库配置');
      expect(find.byType(SwitchListTile), findsNWidgets(5));
      await tap('qist/tvbox');
      await tap('保存配置');
      expect(result!.disabled, {'qist'});
      expect(result!.custom, [custom]);
      await tap('仓库配置');
      await tap('恢复默认仓库');
      await tap('保存配置');
      expect(result!.active, [...defaults, Uri.parse(custom)]);
      expect(tester.takeException(), isNull);
    },
  );
}

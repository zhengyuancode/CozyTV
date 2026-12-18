import 'package:cozytv/ui/danmaku.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  for (final online in [false, true]) {
    testWidgets(
      'only the old online switch controls matching (online=$online)',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'cozytv.onlineComments': online,
          'cozytv.platformComments': !online,
        });
        final danmaku = CozyDanmaku();
        addTearDown(danmaku.dispose);
        // A private title cannot trigger live HTTP in a widget test.
        danmaku.reset('private.mp4', '01');
        await danmaku.load();
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  danmaku.button(active: true, inSettings: true),
                  danmaku.onlineSwitch(),
                ],
              ),
            ),
          ),
        );
        final toggle = find.byType(SwitchListTile);
        expect(toggle, findsOneWidget);
        expect(find.text('联网匹配弹幕'), findsOneWidget);
        expect(tester.widget<SwitchListTile>(toggle).value, online);
        expect(find.text('重试弹幕'), online ? findsOneWidget : findsNothing);
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(toggle, findsOneWidget);
        expect(tester.widget<SwitchListTile>(toggle).value, !online);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getBool('cozytv.onlineComments'), !online);
        await danmaku.load(inline: '<i><d p="2,1">自带弹幕</d></i>');
        await tester.pump();
        expect(find.text('片源弹幕 · 1'), findsOneWidget);
      },
    );
  }

  testWidgets('player shortcut enables matching once then offers just retry', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final danmaku = CozyDanmaku();
    addTearDown(danmaku.dispose);
    danmaku.reset('private.mp4', '01');
    await danmaku.load();
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: danmaku.button(active: true))),
    );
    await tester.tap(find.text('联网匹配弹幕'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开启'));
    await tester.pumpAndSettle();
    expect(find.text('重试弹幕'), findsOneWidget);
    expect(find.byType(TextButton), findsOneWidget);
    expect(
      (await SharedPreferences.getInstance()).getBool('cozytv.onlineComments'),
      isTrue,
    );
  });
}

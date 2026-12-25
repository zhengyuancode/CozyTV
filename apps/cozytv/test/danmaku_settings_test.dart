import 'package:cozytv/ui/danmaku.dart';
import 'package:cozytv/ui/comment_overlay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('busy lanes never resurrect old comments in mid-screen', (
    tester,
  ) async {
    final flow = CozyCommentFlow();
    addTearDown(flow.clear);
    const comments = [
      (milliseconds: 0, text: 'first'),
      (milliseconds: 1, text: 'dropped'),
      (milliseconds: 2000, text: 'next'),
    ];
    void tick(int ms) =>
        flow.advance(comments, ms, const Size(800, 68), defaultCommentStyle);
    tick(0);
    expect(flow.leftEdges, [800.0]);
    tick(100);
    tick(1000);
    expect(flow.leftEdges, hasLength(1));
    expect(flow.leftEdges.first, lessThan(800));
    tick(2000);
    expect(flow.leftEdges.last, 800);
    expect(flow.leftEdges, hasLength(2));
    tick(6200);
    expect(flow.leftEdges, isEmpty);
    tick(2000);
    expect(flow.leftEdges, [800.0]);
  });

  testWidgets(
    'settings persist locally and reset leaves online consent unchanged',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(700, 330);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      Future<void> mount() async {
        final danmaku = CozyDanmaku();
        addTearDown(danmaku.dispose);
        await tester.pumpWidget(
          MaterialApp(home: Scaffold(body: danmaku.settingsButton())),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('弹幕设置'));
        await tester.pumpAndSettle();
      }

      await mount();
      await tester.tap(find.text('显示弹幕'));
      await tester.pumpAndSettle();
      await tester.tapAt(tester.getCenter(find.byType(Slider).first));
      await tester.pumpAndSettle();
      expect(find.text('24'), findsOneWidget);
      await tester.tap(find.byTooltip('关闭弹幕设置'));
      await tester.pumpAndSettle();
      await mount();
      expect(find.text('24'), findsOneWidget);
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile).first).value,
        isFalse,
      );
      await tester.drag(find.byType(ListView), const Offset(0, -210));
      await tester.pumpAndSettle();
      await tester.tap(find.text('恢复默认样式'));
      await tester.pumpAndSettle();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('cozytv.commentStyle.v1')?.take(2), [
        'false',
        '18.0',
      ]);
      expect(prefs.getBool('cozytv.onlineComments'), isNull);
      expect(tester.takeException(), isNull);
    },
  );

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

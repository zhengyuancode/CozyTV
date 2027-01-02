import 'dart:convert';

import 'package:cozytv/engine/tv_titles.dart';
import 'package:cozytv/ui/tv_navigation.dart';
import 'package:cozytv/ui/tv_search.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('initials rank exact titles before sequels and retain numbers', () {
    expect(tvTitles('lldq', ['流浪地球2', '流浪地球'], ['流浪地球', '流浪地球3']), [
      '流浪地球',
      '流浪地球2',
      '流浪地球3',
    ]);
    expect(tvTitles('LLDQ2', ['流浪地球２', '流浪地球'], []), ['流浪地球２']);
    expect(tvTitles('QYN', ['庆余年', '西游记'], []), ['庆余年']);
  });

  test('only keyboard initials go to the suggestion service', () async {
    final client = MockClient((request) async {
      expect(request.url.queryParameters['key'], 'zhz');
      return http.Response.bytes(
        utf8.encode('{"data":[{"name":"甄嬛传"},{"name":1}]}'),
        200,
      );
    });
    expect(await suggestTvTitles(client, '甄嬛传'), isEmpty);
    expect(await suggestTvTitles(client, 'ZHZ'), ['甄嬛传']);
  });

  testWidgets('D-pad selects Chinese title offline without opening IME', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(640, 320);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    String? result;
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => TvNavigation(child: child!),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await showDialog<String>(
                  context: context,
                  builder: (_) => TvSearch(
                    local: const ['流浪地球2', '流浪地球'],
                    online: false,
                    toggleOnline: (_) {},
                    systemKeyboard: (_) async => null,
                  ),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    for (final key in 'drrrrrooullod dro'.replaceAll(' ', '').split('')) {
      await tester.sendKeyEvent(
        {
          'd': LogicalKeyboardKey.arrowDown,
          'u': LogicalKeyboardKey.arrowUp,
          'r': LogicalKeyboardKey.arrowRight,
          'l': LogicalKeyboardKey.arrowLeft,
          'o': LogicalKeyboardKey.select,
        }[key]!,
      );
      await tester.pumpAndSettle();
    }
    expect(find.text('LLDQ'), findsOneWidget);
    expect(tester.testTextInput.isVisible, isFalse);
    for (final key in [
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.select,
    ]) {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }
    expect(result, '流浪地球');
  });
}

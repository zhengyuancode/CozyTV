import 'package:cozytv/ui/playback_levels.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('cozytv/playback_levels');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  setUp(() {
    calls.clear();
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'read') return {'volume': 0.2, 'brightness': 0.7};
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('fullscreen starts at device levels and sends bounded changes', (
    tester,
  ) async {
    final levels = CozyPlaybackLevels();
    await tester.pumpWidget(
      CozySystemControls(levels: levels, builder: (_) => const SizedBox()),
    );
    await tester.pump();
    expect(levels.volume.value, 0.2);
    expect(levels.brightness.value, 0.7);
    await levels.setLevel(sound: true, value: 1.5);
    await levels.setLevel(sound: false, value: -0.2);
    expect(calls.map((c) => c.method), ['read', 'volume', 'brightness']);
    expect(calls[1].arguments, 1.0);
    expect(calls[2].arguments, 0.0);
    await tester.pumpWidget(const SizedBox());
    levels.dispose();
    expect(calls.last.method, 'release');
    debugDefaultTargetPlatformOverride = null;
  });
  test('desktop brightness remains local', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final levels = CozyPlaybackLevels();
    await levels.read();
    await levels.setLevel(sound: false, value: 0.4);
    expect(levels.brightness.value, 0.4);
    levels.dispose();
    expect(calls, isEmpty);
  });
  test('unavailable audio routes show device controls advice', () async {
    final levels = CozyPlaybackLevels();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'volume') throw PlatformException(code: 'unavailable');
      return null;
    });
    await levels.setLevel(sound: true, value: 0.1);
    expect(levels.error.value, contains('音量键'));
    levels.dispose();
  });
}

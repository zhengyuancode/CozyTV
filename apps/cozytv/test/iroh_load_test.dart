import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:iroh_quic/iroh_quic.dart' as quic;

void main() {
  const path = String.fromEnvironment('COZYTV_TEST_IROH');
  test('bundled iroh native library loads with the expected ABI', () async {
    if (path.isEmpty) return;
    expect(File(path).existsSync(), isTrue);
    await quic.Iroh.init(libraryPath: path);
    expect(quic.Iroh.isInitialised, isTrue);
    expect(quic.Iroh.abiVersion, 7);
    expect(quic.Iroh.irohVersion, isNotEmpty);
  });
}

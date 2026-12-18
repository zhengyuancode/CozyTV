import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_toolchain_cmake/native_toolchain_cmake.dart';
import 'package:logging/logging.dart';

Uri _findBuiltLibrary(Uri outputDirectory, String fileName) {
  final root = Directory.fromUri(outputDirectory);
  final matches = root
      .listSync(recursive: true)
      .whereType<File>()
      .where((file) => file.uri.pathSegments.isNotEmpty)
      .where((file) => file.uri.pathSegments.last == fileName)
      .toList();
  if (matches.isEmpty) {
    throw Exception(
      'Failed to locate built library $fileName under ${root.path}',
    );
  }
  matches.sort((left, right) => left.path.length.compareTo(right.path.length));
  return matches.first.uri;
}

void main(List<String> args) async {
  await build(args, (input, output) async {
    hierarchicalLoggingEnabled = true;

    final logger = Logger('dart_qjs')
      ..level = Level.ALL
      ..onRecord.listen((record) {
        print('${record.level.name}: ${record.time}: ${record.message}');
      });

    if (!input.config.buildCodeAssets) {
      logger.info(
        'Skipping native build because code assets are not requested for this hook invocation.',
      );
      return;
    }

    final sourceDir = Directory(
      await getPackagePath('cozy_js_runtime'),
    ).uri.resolve('src');
    final sdkDefines = <String, String>{};
    if (input.config.code.targetOS == OS.macOS) {
      final sdk = await Process.run('xcrun', [
        '--sdk',
        'macosx',
        '--show-sdk-path',
      ]);
      if (sdk.exitCode != 0)
        throw StateError('Xcode macOS SDK unavailable: ${sdk.stderr}');
      sdkDefines['CMAKE_OSX_SYSROOT'] = (sdk.stdout as String).trim();
      sdkDefines['CMAKE_OSX_SYSROOT_INT'] = (sdk.stdout as String).trim();
    }
    final builder = CMakeBuilder.create(
      name: 'flutter_qjs_plugin',
      sourceDir: sourceDir,
      defines: {
        ...sdkDefines,
        'CMAKE_BUILD_TYPE': 'Release',
        'QJS_SOURCE_DIR_CMAKE': sourceDir.toFilePath(),
        'CMAKE_INSTALL_PREFIX': '${input.outputDirectory.toFilePath()}/install',
      },
      logger: logger,
    );

    await builder.run(input: input, output: output);
    final dylibName = input.config.code.targetOS.dylibFileName(
      'flutter_qjs_plugin',
    );
    final libraryUri = _findBuiltLibrary(input.outputDirectory, dylibName);
    output.assets.code.add(
      CodeAsset(
        package: input.packageName,
        name: 'flutter_qjs_plugin',
        linkMode: DynamicLoadingBundled(),
        file: libraryUri,
      ),
    );
    final buildJson = input.config.json;
    logger.info('Build output: $buildJson');
  });
}

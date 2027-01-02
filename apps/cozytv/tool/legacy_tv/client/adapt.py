"""Build API 22 sources from the current app. Stop on incompatible edits."""
from pathlib import Path
import re
from shutil import copytree

project = Path('build/legacy-tv/client')
lib = project / 'lib'
ui = lib / 'ui'
ui.mkdir(exist_ok=True)
material = 'package:flutter/material.dart'
# Flutter 3.32 predates native asset hooks. Bind the same CMake library explicitly.
package = project / 'cozy_js_runtime'
copytree('packages/cozy_js_runtime/lib', package / 'lib', dirs_exist_ok=True)
(package / 'pubspec.yaml').write_text("""name: cozy_js_runtime
environment:
  sdk: ^3.8.0
dependencies:
  ffi: 2.1.4
""")
ffi = package / 'lib/src/ffi.dart'
bindings = ffi.read_text().replace("import 'dart:ffi';", "import 'dart:ffi';\nimport 'dart:io';")
bindings = re.sub(r'const _qjsAssetId = .*?;', """final _qjs = DynamicLibrary.open(Platform.isAndroid
  ? 'libflutter_qjs_plugin.so' : Platform.environment['COZY_QJS_LIBRARY']!);""", bindings)

def lookup(match):
    native, symbol, result, name, args = match.groups()
    types = ', '.join(a.strip().rsplit(' ', 1)[0] for a in args.split(',') if a.strip())
    return f"final {name} = _qjs.lookupFunction<{native}, {result} Function({types})>('{symbol}');"

bindings = re.sub(r"@Native<(.+?)>\(\s*assetId: _qjsAssetId,\s*symbol: '([^']+)',?\s*\)\s*external (\S+) (\w+)\((.*?)\);", lookup, bindings, flags=re.S)
if '@Native' in bindings or '_qjsAssetId' in bindings:
    raise ValueError('Unrecognized QuickJS binding')
ffi.write_text(bindings)

# Only the package SDK bounds and workspace declaration need adapting for Dart 3.8.
import json
from urllib.parse import urljoin, urlparse, unquote
config = Path('.dart_tool/package_config.json').resolve()
packages = json.loads(config.read_text())['packages']
for name in ('iroh_quic', 'flutter_rust_bridge'):
    spec = next(item for item in packages if item['name'] == name)
    source = Path(unquote(urlparse(urljoin(config.as_uri(), spec['rootUri'])).path))
    dest = project / name
    copytree(source / 'lib', dest / 'lib', dirs_exist_ok=True)
    pub = (source / 'pubspec.yaml').read_text().split('dev_dependencies:')[0]
    pub = re.sub(r'^  sdk: .*', '  sdk: ^3.8.0', pub, flags=re.M)
    pub = pub.replace('resolution: workspace', '')
    pub = re.sub('  flutter_rust_bridge: .*', '  flutter_rust_bridge:\n    path: ../flutter_rust_bridge', pub)
    (dest / 'pubspec.yaml').write_text(pub)
    if (source / 'LICENSE').exists():
        (dest / 'LICENSE').write_bytes((source / 'LICENSE').read_bytes())

for source in Path('lib').rglob('*.dart'):
    target = lib / source.relative_to('lib')
    target.parent.mkdir(exist_ok=True, parents=True)
    target.write_text(source.read_text().replace('package:material_ui/material_ui.dart', material))

def patch(path, old, new):
    source = path.read_text()
    if source.count(old) != 1:
        raise ValueError(f'Expected one {old!r} in {path}')
    path.write_text(source.replace(old, new))

# Preserve the main app's pages and business logic. Only adapt SDK APIs.
for path in lib.rglob('*.dart'):
    data = path.read_text()
    new = re.sub(r'MacOsOptions\(\s*usesDataProtectionKeychain: false,?\s*(?:authenticationUIBehavior: .*?,\s*)?\)', 'MacOsOptions()', data)
    new = new.replace('package:media_kit_video/media_kit_video.dart', 'vlc_player.dart')
    if data != new:
        path.write_text(new)
# Only the Android 5.1 target ships an offline list for manual discovery.
offline = json.loads(Path('tool/legacy_tv/client/offline_sites.json').read_text())
(ui / 'offline_sites.dart').write_text('const offlineSites = <String,List<Map<String,dynamic>>>' +
    json.dumps(offline, ensure_ascii=False).replace('$', r'\$') + ';\n')
patch(ui / 'source_manager.dart', "import 'dart:convert';", "import 'dart:convert';\nimport 'offline_sites.dart';")
patch(ui / 'source_manager.dart', 'CozySourceDiscovery(catalog: widget.cloudCatalog)',
      'CozySourceDiscovery(catalog: widget.cloudCatalog, offlineSites: offlineSites, timeout: const Duration(seconds: 5))')
patch(ui / 'seek_bar.dart', 'ShowValueIndicator.onDrag', 'ShowValueIndicator.always')
patch(lib / 'engine/quark_mount.dart', 'this._password =', 'String password =')
patch(lib / 'engine/quark_mount.dart', '_root = Uri.parse(root.trim()),', '_password = password, _root = Uri.parse(root.trim()),')
patch(ui / 'home.dart', '.then((_) async {\n          final prefs = await _historyReady;', '.then<void>((_) async {\n          final prefs = await _historyReady;')
patch(ui / 'home.dart', "import 'dart:async';", "import 'dart:async';\nimport 'package:flutter/services.dart' show rootBundle;")
patch(ui / 'home.dart', '_catalogReady = SharedPreferences.getInstance().then((prefs) {',
      """_catalogReady = SharedPreferences.getInstance().then((prefs) async {
      final initial = await rootBundle.loadString('assets/initial_catalog.json');""")
patch(ui / 'home.dart', '_catalog.restore(prefs.getString(_catalogKey));',
      '''_catalog.restore(initial);
        _catalog.restore(prefs.getString(_catalogKey));
        if (_catalog.due) unawaited(_checkCatalogSilently());''')
patch(lib / 'main.dart', "import 'dart:async';", "import 'dart:async';\nimport 'dart:convert';")
patch(lib / 'main.dart', 'void main([List<String> args = const []]) {', 'Future<void> main([List<String> args = const []]) async {')
patch(lib / 'main.dart', '''  MediaKit.ensureInitialized();
  final tv = Platform.isAndroid && args.contains('cozy-tv');''', '''  final prefs = await SharedPreferences.getInstance();
  final previous = prefs.getStringList('sources');
  if (previous != null && !prefs.containsKey('cozytv.sources')) {
    await prefs.setString('cozytv.sources',jsonEncode(previous.map(jsonDecode).toList()));
  }
  final tv = Platform.isAndroid;''')
patch(ui / 'cozy_player.dart', "import 'dart:async';", "import 'dart:async';\nimport 'vlc_player.dart';")
patch(ui / 'cozy_player.dart', 'super.platformPlayer}) {', 'PlatformPlayer? platformPlayer}) : super(platformPlayer: platformPlayer ?? VlcPlayer()) {')
(ui / 'vlc_player.dart').write_text(Path('tool/legacy_tv/client/vlc_player.dart').read_text())
# The touch/desktop controls depend on media_kit_video's mpv renderer.
path = ui / 'danmaku.dart'
s = path.read_text()
s = s[:s.index('    final top = <Widget>[')] + '    return const SizedBox.shrink();\n  }\n' + s[s.index('  Widget button({required bool active})'):]
s = s[:s.index('class _ControlsFlag')]
s = s[:s.index('  final _controlsVisible')] + s[s.index('  List<CozyLine> lines'):]
path.write_text(s.replace("import 'seek_bar.dart';", ''))

java = project / 'android/app/src/main/java/app/cozytv/legacy'
for name in ('MainActivity.java', 'DriveAccess.java'):
    data = (Path('android/app/src/main/java/app/cozytv/cozytv') / name).read_text()
    (java / name).write_text(data.replace('package app.cozytv.cozytv;', 'package app.cozytv.legacy;'))
activity = java / 'MainActivity.java'
patch(activity, 'getSystemService(UiModeManager.class)', '((UiModeManager)getSystemService(UI_MODE_SERVICE))')
patch(activity, 'getSystemService(ActivityManager.class)', '((ActivityManager)getSystemService(ACTIVITY_SERVICE))')
patch(activity, 'getSystemService(ConnectivityManager.class).getDefaultProxy()', 'android.os.Build.VERSION.SDK_INT >= 23 ? ((ConnectivityManager)getSystemService(CONNECTIVITY_SERVICE)).getDefaultProxy() : null')
patch(activity, 'private DriveAccess drive;', 'private DriveAccess drive;\n    private VlcBridge video;')
patch(activity, 'IrohFlutterPlugin.initialize(this);', '''try { IrohFlutterPlugin.initialize(this); }
        catch (UnsatisfiedLinkError e) { android.util.Log.w("CozyTV","Automatic relay unavailable",e); }
        video = new VlcBridge(this, engine);''')
patch(activity, 'if (drive != null) drive.close();', 'if (video != null) video.close();\n        if (drive != null) drive.close();')
patch(activity, '    private boolean isTv()', '''    @Override protected void onPause() {
        if (video != null) video.pause();
        super.onPause();
    }

    private boolean isTv()''')

# Use the application version and build number for every Android target.
spec = project / 'pubspec.yaml'
version = re.search(r'^version: .+$', Path('pubspec.yaml').read_text(), re.M).group()
spec.write_text(re.sub(r'^version: .+$', version, spec.read_text(), flags=re.M))

# The older widget harness checks timers before addTearDown. Release each
# player at the end of the test body, preserving the original assertions.
tests = project / 'test/platform'
tests.mkdir(exist_ok=True)
for pattern in ('ali_share', 'cloud*', 'danmaku*', 'drive_transfer', 'iqiyi_danmaku',
                'quark*', 'room_source', 'seek_bar', 'tv_controls', 'tv_search', 'watch_history', 'watch_room'):
    for test in Path('test').glob(pattern + '_test.dart'):
        text = test.read_text().replace('package:material_ui/material_ui.dart', material)
        if test.name == 'seek_bar_test.dart':
            def cleanup(match):
                body, end = match.groups()
                if 'addTearDown(player.dispose);' in body:
                    body = body.replace('addTearDown(player.dispose);', '')
                    body += '    await tester.runAsync(player.dispose);\n'
                return body + end
            text = re.sub(r'(^  testWidgets\(.*?)(^  \}\);|^    \},\n  \);)', cleanup, text, flags=re.M|re.S)
        (tests / test.name).write_text(text)
room_test = tests / 'watch_room_test.dart'
room = room_test.read_text()
start = room.index("  testWidgets('only a complete pasted")
end = room.index("    'host sees a prompt",start)
room_test.write_text(room[:start] + room[start:end].replace(
    'await tester.pumpWidget(const SizedBox());',
    'await tester.pumpWidget(const SizedBox());\n        playback.dispose();') + room[end:])

for name in ('direct_watch.dart', 'watch.dart'):
    page = ui / name
    patch(page, '  Widget build(BuildContext context) => Scaffold(', '''  Widget build(BuildContext context) => VideoPage(
      controller: _controller,
      controls: (state) => _danmaku.controls(state, _player),
      child: _page(context),
    );

  Widget _page(BuildContext context) => Scaffold(''')
    patch(page, 'Video(\n                        controller: _controller,', 'Video(\n                        key: _controller.key,\n                        controller: _controller,')

# Do not activate hybrid composition behind the initial episode picker.
patch(ui / 'watch.dart', '                      Video(\n                        key: _controller.key,',
      '                      if (_currentEpisode != null) Video(\n                        key: _controller.key,')

patch(ui / 'watch.dart', """                        ColoredBox(
                          color: const Color(0xff000000),
                          child: Center(""", """                        VlcOpeningMask(
                          controller: _controller,
                          opening: _opening && _error == null && !_preparingFull,
                          child: Center(""")

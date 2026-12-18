import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import 'ui/home.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  runApp(const CozyTVApp());
}

class CozyTVApp extends StatelessWidget {
  const CozyTVApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'CozyTV',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      brightness: Brightness.dark,
      colorSchemeSeed: const Color(0xffb6e681),
      scaffoldBackgroundColor: const Color(0xff111714),
      useMaterial3: true,
    ),
    home: const CozyHome(),
  );
}

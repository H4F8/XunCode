import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xuncode/models/open_file.dart';
import 'package:xuncode/models/settings_model.dart';
import 'package:xuncode/models/update_model.dart';
import 'package:xuncode/screens/editor_screen.dart';
import 'package:xuncode/services/language_service.dart';
import 'package:xuncode/services/settings_service.dart';
import 'package:xuncode/widgets/activity_bar.dart';
import 'package:xuncode/widgets/status_bar.dart';
import 'package:xuncode/widgets/tab_bar.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final settings = SettingsService.instance;
  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'editor.recentFiles': '[{"name":"example.dart","path":"/example.dart"}]',
    });
    await settings.init();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.xunkal1.xuncode/storage'),
      (call) async => call.method == 'ensureLayout' ? null : '/mock',
    );
  });

  Widget app(Widget child, double scale) => MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => LanguageService(settings)),
          ChangeNotifierProvider(create: (_) => OpenFilesModel()),
          ChangeNotifierProvider(create: (_) => SettingsModel(settings)),
          ChangeNotifierProvider(create: (_) => UpdateModel()),
        ],
        child: MaterialApp(
          theme: ThemeData(splashFactory: InkRipple.splashFactory),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: child,
        ),
      );

  test('closing an earlier tab preserves the active file', () {
    final model = OpenFilesModel();
    for (final name in ['a', 'b', 'c']) {
      model.open(OpenFile(uri: name, name: name, content: ''));
    }
    model.setActive(1);
    model.close(0);
    expect(model.active?.name, 'b');
  });

  for (final size in const [
    Size(320, 568),
    Size(390, 844),
    Size(599, 360),
    Size(600, 960),
    Size(740, 180),
    Size(840, 1180),
    Size(1280, 800),
  ]) {
    testWidgets('Editor with keyboard at $size', (tester) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final inset = size.height * .4;
      tester.view.viewInsets =
          FakeViewPadding(bottom: inset * tester.view.devicePixelRatio);
      addTearDown(tester.view.resetViewInsets);
      const canvas = ValueKey('editor');
      await tester.pumpWidget(app(
        EditorScreen(editorBuilder: (_) => const SizedBox.expand(key: canvas)),
        1.4,
      ));
      final files =
          tester.element(find.byType(EditorScreen)).read<OpenFilesModel>();
      files.open(OpenFile(uri: '/main.dart', name: 'main.dart', content: ''));
      await tester.pump();
      await tester.pump();
      expect(tester.getSize(find.byKey(canvas)).height, greaterThan(0));
      expect(find.byType(BottomNavigationBar), findsNothing);
      expect(find.byType(FloatingActionButton), findsNothing);
      expect(find.byIcon(Icons.save_outlined), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Home navigation at $size', (tester) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(app(const EditorScreen(), 1.4));
      await tester.pump();
      expect(find.text('XunCode'), findsOneWidget);
      expect(
        find.byType(ActivityBar),
        size.width >= 600 ? findsOneWidget : findsNothing,
      );
      expect(
        find.byType(BottomNavigationBar),
        size.width < 600 ? findsOneWidget : findsNothing,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('Tab and status at $size with large text', (tester) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final model = OpenFilesModel()
        ..open(
          OpenFile(
            uri: '/a',
            name: 'long-file-name-for-small-devices.dart',
            content: '',
            isDirty: true,
          ),
        );
      var tapped = false;
      await tester.pumpWidget(
        app(
          Scaffold(
            body: Column(
              children: [
                EditorTabBar(model: model),
                VscodeStatusBar(
                  fileName: model.active!.name,
                  language: 'typescript',
                  line: 123456,
                  col: 12345,
                  engineLabel: 'Monaco',
                  onLangTap: () => tapped = true,
                ),
              ],
            ),
          ),
          1.8,
        ),
      );
      await tester.tap(find.text('typescript'));
      expect(tapped, isTrue);
      expect(tester.takeException(), isNull);
    });
  }
}

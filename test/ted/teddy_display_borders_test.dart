import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/focus/input_mode_tracker.dart';
import 'package:plezy/mpv/player/platform/player_linux.dart';
import 'package:plezy/mpv/video.dart';
import 'package:plezy/services/settings_export_service.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/ted/teddy_display_borders.dart';
import 'package:plezy/ted/teddy_settings_actions.dart';
import 'package:plezy/ted/teddy_ui_scale.dart';
import 'package:plezy/theme/mono_theme.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:shared_preferences_platform_interface/types.dart';
import '../test_helpers/mock_player_channels.dart';
import '../test_helpers/prefs.dart';

final class BorderPreferences extends InMemorySharedPreferencesAsync {
  BorderPreferences() : super.empty();
  bool refuse = false;
  @override
  Future<bool> setInt(String key, int value, SharedPreferencesOptions options) {
    if (refuse && key == SettingsService.teddyDisplayBorderPermille.key) throw StateError('write refused');
    return super.setInt(key, value, options);
  }
}

void main() {
  late BorderPreferences storage;
  setUp(() async {
    resetSharedPreferencesForTest();
    storage = BorderPreferences();
    SharedPreferencesAsyncPlatform.instance = storage;
    await SettingsService.getInstance();
  });
  Future<void> mount(WidgetTester tester, {Widget? home}) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      InputModeTracker(
        child: MaterialApp(
          theme: monoTheme(dark: true),
          builder: (context, child) => TeddyDisplayBorders(child: TeddyUiScale(child: child!)),
          home:
              home ??
              Scaffold(
                body: Builder(
                  builder: (context) => Center(
                    child: FilledButton(
                      onPressed: () => showTeddyDisplayBorders(context),
                      child: const Text('Calibrate'),
                    ),
                  ),
                ),
              ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  final safeArea = find.byKey(const ValueKey('display-safe-area'));
  testWidgets('calibration previews the entire navigator, Cancel restores it, Save persists across remounts', (
    tester,
  ) async {
    await mount(tester);
    await tester.tap(find.text('Calibrate'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Increase margin'));
    await tester.pumpAndSettle();
    expect(tester.getRect(safeArea), const Rect.fromLTWH(3.6, 3.6, 1272.8, 712.8));
    expect(SettingsService.instance.read(SettingsService.teddyDisplayBorderPermille), 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.getRect(safeArea), const Rect.fromLTWH(0, 0, 1280, 720));
    await tester.tap(find.text('Calibrate'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Increase margin'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(SettingsService.instance.read(SettingsService.teddyDisplayBorderPermille), 5);
    await tester.pumpWidget(const SizedBox());
    await mount(tester);
    expect(tester.getTopLeft(safeArea).dx, closeTo(3.6, .001));
    final portable = SettingsExportService.buildExportMap(SettingsService.instance.prefs, currentUserUuid: 'teddy');
    expect((portable['prefs'] as Map).containsKey(SettingsService.teddyDisplayBorderPermille.key), false);
    await resetTeddySettings(SettingsService.instance);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(safeArea), Offset.zero);
  });
  testWidgets('a failed save stays in calibration and Cancel restores confirmed storage', (tester) async {
    await mount(tester);
    await tester.tap(find.text('Calibrate'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Increase margin'));
    await tester.pumpAndSettle();
    storage.refuse = true;
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Could not save display borders. Please try again.'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(SettingsService.instance.read(SettingsService.teddyDisplayBorderPermille), 0);
    expect(tester.getTopLeft(safeArea), Offset.zero);
  });
  testWidgets('native video bounds follow uniform borders independently of UI scale', (tester) async {
    final calls = <MethodCall>[];
    final player = PlayerLinux();
    await withMockPlayerChannels(
      methodChannelName: 'com.plezy/mpv_player',
      eventChannelName: 'com.plezy/mpv_player/events',
      methodHandler: (call) async {
        calls.add(call);
        return call.method == 'initialize' ? true : null;
      },
      testBody: () async {
        await mount(tester, home: Video(player: player));
        await SettingsService.instance.write(SettingsService.teddyDisplayBorderPermille, 50);
        for (final scale in [100, 75, 150]) {
          await SettingsService.instance.write(SettingsService.teddyUiScalePercent, scale);
          await tester.pumpAndSettle();
          final rect = calls.lastWhere((c) => c.method == 'setVideoRect').arguments as Map;
          expect(rect, containsPair('left', 36));
          expect(rect, containsPair('top', 36));
          expect(rect, containsPair('right', 1244));
          expect(rect, containsPair('bottom', 684));
          final context = tester.element(find.byType(Video));
          expect(MediaQuery.sizeOf(context).width * scale / 100, closeTo(1208, .01));
        }
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(player.dispose);
      },
    );
    expect(tester.takeException(), isNull);
  });
}

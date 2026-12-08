import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:plezy/mpv/video.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/ted/ted_player_screen.dart';
import 'package:plezy/ted/ted_player_loading.dart';
import 'package:plezy/focus/transport_keys.dart';
import 'package:plezy/ted/ted_client.dart';
import 'package:plezy/ted/ted_models.dart';
import 'package:plezy/ted/ted_episode_navigation.dart';
import 'package:plezy/ted/ted_app_shutdown.dart';
import 'package:plezy/ted/ted_focus_recovery.dart';
import 'package:plezy/ted/teddy_display_borders.dart';
import 'package:plezy/ted/teddy_ui_scale.dart';
import 'package:plezy/widgets/overlay_sheet.dart';
import 'package:plezy/widgets/focusable_list_tile.dart';
import 'package:plezy/theme/mono_theme.dart';
import 'package:plezy/utils/platform_detector.dart';
import 'package:plezy/widgets/video_controls/widgets/video_controls_header.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/widgets/video_controls/video_control_button.dart';
import 'package:plezy/widgets/video_controls/video_controls.dart';
import 'package:plezy/widgets/video_controls/widgets/timeline_slider.dart';
import '../test_helpers/mock_player_channels.dart';
import '../test_helpers/prefs.dart';
import '../test_helpers/subtitle_fonts.dart';
import 'ted_playback_test.dart' show ControlFixture, sessionId, mediaPath;

void main() {
  setUpAll(prepareSubtitleFonts);
  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    await initializeDateFormatting('en');
    PlatformDetector.debugSetIsDesktopOSOverride(true);
    addTearDown(() => PlatformDetector.debugSetIsDesktopOSOverride(null));
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in ['window_manager', 'com.plezy/macos_window', 'com.plezy/window_utils']) {
      final channel = MethodChannel(name);
      messenger.setMockMethodCallHandler(channel, (call) async => false);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }
    LocaleSettings.setLocaleSync(AppLocale.en);
  });
  for (final sample in [(border: 0, scale: 100), (border: 50, scale: 75), (border: 100, scale: 150)]) {
    testWidgets('calibrated app leaves native video visible with border ${sample.border} and scale ${sample.scale}', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final settings = await SettingsService.getInstance();
      await settings.write(SettingsService.teddyDisplayBorderPermille, sample.border);
      await settings.write(SettingsService.teddyUiScalePercent, sample.scale);
      final f = ControlFixture();
      final boundary = GlobalKey();
      await withMockPlayerChannels(
        methodChannelName: 'com.plezy/mpv_player',
        eventChannelName: 'com.plezy/mpv_player/events',
        methodHandler: f.method,
        testBody: () async {
          try {
            await f.auth.login('https://ted.example', 'fixture', '', 'Video composition fixture');
            await tester.pumpWidget(
              RepaintBoundary(
                key: boundary,
                child: MaterialApp(
                  theme: monoTheme(dark: true),
                  builder: (_, child) => TeddyDisplayBorders(child: TeddyUiScale(child: child!)),
                  home: TeddyPlayer(
                    client: TedClient(f.auth),
                    player: f.player,
                    title: 'Fixture video',
                    session: const TedPlaybackSession(
                      sessionId,
                      TedMediaIdentity('movie', 'tt1234567'),
                      mediaPath,
                      100000,
                      0,
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));
            Future<Color?> pixel(Offset point) => tester.runAsync(() async {
              final image = await (boundary.currentContext!.findRenderObject() as RenderRepaintBoundary).toImage();
              final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
              final offset = (point.dy.floor() * image.width + point.dx.floor()) * 4;
              final value = Color.fromARGB(
                bytes!.getUint8(offset + 3),
                bytes.getUint8(offset),
                bytes.getUint8(offset + 1),
                bytes.getUint8(offset + 2),
              );
              image.dispose();
              return value;
            });

            final viewport = tester.getCenter(find.byType(Video)) + const Offset(140, 0);
            expect((await pixel(viewport))!.a, 1);
            f.player.handlePlayerEvent('start-file', null);
            f.player.handlePlayerEvent('file-loaded', null);
            f.player.handlePlayerEvent('playback-restart', null);
            await settlePlayer(tester);
            expect(
              (await pixel(tester.getTopLeft(find.byType(VideoControlsHeader)) + const Offset(22, 22)))!.a,
              greaterThan(0),
            );
            // On a short viewport at large UI scale the visible header/footer
            // gradients overlap. Use the real chrome hide path before checking
            // that the app leaves the native video plane completely clear.
            tester.widget<PlexVideoControls>(find.byType(PlexVideoControls)).chromeController.hide(ignoreHolds: true);
            await settlePlayer(tester);
            expect(
              (await pixel(viewport))!.a,
              0,
              reason: 'The app wrapper must leave native video and subtitles visible',
            );
            if (sample.border > 0) {
              for (final edge in [
                const Offset(1, 360),
                const Offset(1278, 360),
                const Offset(640, 1),
                const Offset(640, 718),
              ]) {
                expect(await pixel(edge), Colors.black, reason: 'Only the outer calibrated margins paint black');
              }
            }
          } finally {
            await tester.pumpWidget(const SizedBox());
            await settlePlayer(tester);
            await tester.runAsync(() async {
              await f.player.dispose();
            });
            f.auth.close();
          }
        },
      );
    });
  }

  TedPlayerExit? lastExit;
  Future<void> mount(
    WidgetTester tester,
    ControlFixture f, {
    TedEpisodeTargets? targets,
    Future<void> Function(TedTitle)? onTransition,
    void Function(TedTitle)? onPrefetch,
    Future<TedEpisodeTargets>? delayedTargets,
    String? sourceType,
    String? bingeKey,
  }) async {
    await f.auth.login('https://ted.example', 'fixture', '', 'Full controls fixture');
    final routes = TedFocusRoutes();
    await tester.pumpWidget(
      MaterialApp(
        theme: monoTheme(dark: true),
        navigatorObservers: [routes],
        builder: (_, child) => TedFocusRecovery(routes: routes, child: child!),
        home: Builder(
          builder: (context) => Scaffold(
            body: FilledButton(
              onPressed: () => Navigator.of(context)
                  .push<TedPlayerExit>(
                    MaterialPageRoute(
                      builder: (_) => TeddyPlayer(
                        client: TedClient(f.auth),
                        player: f.player,
                        title: 'Fixture video',
                        episodeTargets: delayedTargets ?? (targets == null ? null : Future.value(targets)),
                        onEpisodeTransition: onTransition,
                        onPrefetchNext: onPrefetch,
                        session: TedPlaybackSession(
                          sessionId,
                          targets == null
                              ? const TedMediaIdentity('movie', 'tt1234567')
                              : const TedMediaIdentity('episode', 'tt1234567:1:2'),
                          mediaPath,
                          100000,
                          0,
                          source: sourceType ?? (onPrefetch == null ? 'mapped_rd' : 'addon'),
                          addonId: onPrefetch == null ? '' : 'a' * 64,
                          bingeKey: bingeKey ?? (onPrefetch == null ? '' : 'b' * 64),
                        ),
                      ),
                    ),
                  )
                  .then((value) => lastExit = value),
              child: const Text('Start fixture'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Start fixture'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    f.player.handlePlayerEvent('start-file', null);
    f.player.handlePlayerEvent('file-loaded', null);
    f.player.handlePropertyChange('track-list', [
      {'type': 'audio', 'id': 1, 'lang': 'eng', 'selected': true},
      {'type': 'audio', 'id': 2, 'lang': 'por', 'title': 'Portuguese audio'},
      {'type': 'sub', 'id': 3, 'lang': 'eng', 'title': 'English captions'},
      {'type': 'sub', 'id': 4, 'lang': 'spa', 'title': 'Spanish captions'},
    ]);
    f.player.handlePropertyChange('pause', false);
    f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 0.0});
    await tester.pump();
    f.player.handlePropertyChange('time-pos', 17.0);
    f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 17.0});
    await settlePlayer(tester);
  }

  Future<void> playerTest(WidgetTester tester, ControlFixture f, Future<void> Function() body) =>
      withMockPlayerChannels(
        methodChannelName: 'com.plezy/mpv_player',
        eventChannelName: 'com.plezy/mpv_player/events',
        methodHandler: f.method,
        testBody: () async {
          try {
            await body();
          } finally {
            if (f.releaseRefresh != null && !f.releaseRefresh!.isCompleted) f.releaseRefresh!.complete();
            if (f.releaseDispose != null && !f.releaseDispose!.isCompleted) f.releaseDispose!.complete();
            await tester.pumpWidget(const SizedBox());
            await settlePlayer(tester);
            await tester.runAsync(() => f.player.dispose());
            f.auth.close();
          }
        },
      );

  testWidgets('an inconsistent EOF stays on the player and only a decoded genuine end returns to details', (
    tester,
  ) async {
    final f = ControlFixture();
    lastExit = null;
    await playerTest(tester, f, () async {
      await mount(tester, f);
      f.nativePosition = 100;
      f.nativeEof = true;
      f.player.handlePropertyChange('eof-reached', true);
      // Observe the held replacement before supplying its decoded frame.
      // pumpAndSettle would advance the pulsing loader through its watchdogs.
      for (var i = 0; i < 20; i++) {
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
      expect(find.byType(TeddyPlayer), findsOneWidget);
      expect(lastExit, isNull);
      final loads = f.calls.where(
        (call) => call.method == 'command' && (call.arguments as Map)['args'][0] == 'loadfile',
      );
      expect(loads, hasLength(2));
      expect(f.reports.where((report) => report['natural_eof'] == true), isEmpty);

      f.nativePosition = null;
      f.nativeEof = false;
      await f.loaded();
      await settlePlayer(tester);
      f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 100.0});
      f.nativeEof = true;
      f.player.handlePropertyChange('eof-reached', true);
      await settlePlayer(tester);
      expect(find.byType(TeddyPlayer), findsNothing);
      expect(lastExit?.action, TedPlayerAction.back);
      expect(f.reports.last['natural_eof'], true);
    });
  });

  for (final autoplay in [false, true]) {
    testWidgets(
      'natural completion ${autoplay ? 'advances' : 'returns to the current episode'} according to Settings',
      (tester) async {
        await (await SettingsService.getInstance()).write(SettingsService.teddyAutoPlayNextEpisode, autoplay);
        final f = ControlFixture();
        await playerTest(tester, f, () async {
          final next = TedTitle(const TedMediaIdentity('episode', 'tt1234567:1:3'), 'Next', '', false, 0, 0, false);
          await mount(tester, f, targets: TedEpisodeTargets(next: next));
          f.player.handlePropertyChange('duration', 100.0);
          f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 99.5});
          f.player.handlePropertyChange('time-pos', 99.5);
          f.nativeEof = true;
          f.player.handlePropertyChange('eof-reached', true);
          await settlePlayer(tester);
          expect(find.byType(TeddyPlayer), findsNothing);
          expect(lastExit!.target?.media, autoplay ? next.media : null);
          expect(f.reports.last['natural_eof'], true);
        });
      },
    );
  }

  testWidgets('the exit lifecycle stops the scoped player at its offset before storage closes', (tester) async {
    final f = ControlFixture();
    List<Map> saved = [];
    var disposedBeforeStorage = false;
    final shutdown =
        TedAppShutdown(
            closeStorage: () async {
              disposedBeforeStorage = f.calls.any((call) => call.method == 'dispose');
              saved = f.reports;
            },
          )
          ..stopServices = () async {
            f.auth.close();
          };
    final listener = AppLifecycleListener(onExitRequested: shutdown.requestExit);
    addTearDown(listener.dispose);
    await playerTest(tester, f, () async {
      await f.auth.login('https://ted.example', 'fixture', '', 'Quit fixture');
      await tester.pumpWidget(
        TedAppShutdownScope(
          shutdown: shutdown,
          child: MaterialApp(
            theme: monoTheme(dark: true),
            home: TeddyPlayer(
              client: TedClient(f.auth),
              player: f.player,
              title: 'Quit fixture',
              session: const TedPlaybackSession(
                sessionId,
                TedMediaIdentity('movie', 'tt1234567'),
                mediaPath,
                100000,
                0,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      f.player.handlePlayerEvent('start-file', null);
      f.player.handlePlayerEvent('file-loaded', null);
      f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 0.0});
      await tester.pump();
      f.player.handlePropertyChange('time-pos', 17.0);
      f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 17.0});
      await settlePlayer(tester);
      ui.AppExitResponse? response;
      final exit = tester.binding.handleRequestAppExit().then((value) => response = value);
      // Native stream cancellation can finish on the real event loop while
      // widget callbacks use the simulated clock. Drive both without extending
      // the production deadline or unmounting the player to release teardown.
      for (var i = 0; i < 20 && response == null; i++) {
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
      expect(response, ui.AppExitResponse.exit);
      await exit;
      expect(disposedBeforeStorage, true);
      expect(saved.map((report) => report['kind']), ['start', 'stop']);
      expect(saved.last['position_ms'], 17000);
      expect(saved.last['natural_eof'], false);
      await tester.pumpWidget(const SizedBox.shrink());
      await settlePlayer(tester);
      expect(tester.takeException(), isNull);
    });
  });
  for (final audio in [true, false]) {
    testWidgets(
      'the actual ${audio ? 'audio' : 'subtitle'} picker changes native tracks without reopening after token expiry',
      (tester) async {
        final f = ControlFixture();
        await playerTest(tester, f, () async {
          await mount(tester, f);
          await tester.tap(find.byTooltip(t.videoControls.tracksButton));
          await settlePlayer(tester);
          f.now = f.now.add(const Duration(minutes: 11));
          f.releaseRefresh = Completer();
          f.calls.clear();
          await tester.tap(find.textContaining(audio ? 'Portuguese audio' : 'Spanish captions'));
          await settlePlayer(tester);
          expect(f.refreshEntered.isCompleted, false);
          expect(f.rotations, 0);
          expect(
            f.calls.where((call) => call.method == 'command' && (call.arguments as Map)['args'][0] == 'loadfile'),
            isEmpty,
          );
          final property = audio ? 'aid' : 'sid';
          Iterable selections() =>
              f.calls.where((c) => c.method == 'setProperty' && (c.arguments as Map)['name'] == property);
          expect(selections().length, 1);
          expect((selections().single.arguments as Map)['value'], audio ? '2' : '4');
          // The eventual stop report still needs a current API bearer; only
          // decoder controls must avoid rotating/reopening the media.
          f.releaseRefresh!.complete();
          await tester.binding.handlePopRoute();
          await settlePlayer(tester);
          expect(find.text('Start fixture'), findsOneWidget);
        });
      },
    );
  }
  testWidgets('TV auxiliary controls fit a narrow window and stay aligned with transport', (tester) async {
    TvDetectionService.debugSetAppleTVOverride(true);
    addTearDown(TvDetectionService.debugReset);
    tester.view.physicalSize = const Size(640, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final f = ControlFixture();
    await playerTest(tester, f, () async {
      await mount(tester, f);
      await tester.pump();
      expect(tester.takeException(), isNull);
      final play = find.byWidgetPredicate(
        (w) => w is VideoControlButton && w.semanticLabel == t.videoControls.pauseButton,
      );
      final full = find.byWidgetPredicate(
        (w) => w is VideoControlButton && w.semanticLabel == t.videoControls.fullscreenButton,
      );
      expect(tester.getCenter(play).dx, closeTo(320, 1));
      expect(tester.getCenter(full).dy, closeTo(tester.getCenter(play).dy, 1));
      expect(tester.getRect(full).right, lessThanOrEqualTo(640));
    });
  });

  testWidgets('TV timeline previews taps and held steps without seeking until Enter', (tester) async {
    (await TvDetectionService.getInstance()).setForceTv(true);
    addTearDown(TvDetectionService.debugReset);
    final f = ControlFixture();
    await playerTest(tester, f, () async {
      await mount(tester, f);
      var slider = tester.widget<TimelineSlider>(find.byType(TimelineSlider));
      slider.focusNode!.requestFocus();
      await tester.pump();
      final reports = f.reports.length;
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(seconds: 1));
      slider = tester.widget<TimelineSlider>(find.byType(TimelineSlider));
      expect(slider.position, const Duration(seconds: 52));
      expect(f.player.decodedPosition, const Duration(seconds: 17));
      Iterable<MethodCall> seeks() =>
          f.calls.where((c) => c.method == 'command' && (c.arguments as Map)['args'][0] == 'seek');
      expect(seeks(), isEmpty);
      expect(f.reports.length, reports);
      expect(find.byType(TedPlayerLoading), findsNothing);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 100));
      expect(seeks(), hasLength(1));
      expect((seeks().single.arguments as Map)['args'], ['seek', '52.0', 'absolute']);
      expect(find.byType(TedPlayerLoading), findsOneWidget);
      f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 52.0});
      await settlePlayer(tester);
      expect(find.byType(TedPlayerLoading), findsNothing);
    });
  });

  for (final cancellation in ['hide', 'timeout', 'paused timeout', 'focus', 'remote Back', 'system Back']) {
    testWidgets('TV seek preview cancels on $cancellation without changing playback', (tester) async {
      (await TvDetectionService.getInstance()).setForceTv(true);
      addTearDown(TvDetectionService.debugReset);
      final f = ControlFixture();
      await playerTest(tester, f, () async {
        await mount(tester, f);
        final controls = tester.widget<PlexVideoControls>(find.byType(PlexVideoControls));
        if (cancellation == 'paused timeout') {
          await controls.onPlayPauseRequested!(TransportCommand.pause);
          await settlePlayer(tester);
        }
        var slider = tester.widget<TimelineSlider>(find.byType(TimelineSlider));
        slider.focusNode!.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(tester.widget<TimelineSlider>(find.byType(TimelineSlider)).position, const Duration(seconds: 27));
        if (cancellation == 'hide') {
          controls.chromeController.hide();
        } else if (cancellation.endsWith('timeout')) {
          await tester.pump(const Duration(seconds: 5));
        } else if (cancellation == 'focus') {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        } else if (cancellation == 'remote Back') {
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        } else {
          await tester.binding.handlePopRoute();
        }
        await settlePlayer(tester);
        expect(find.byType(TeddyPlayer), findsOneWidget);
        expect(f.calls.where((c) => c.method == 'command' && (c.arguments as Map)['args'][0] == 'seek'), isEmpty);
        expect(f.player.decodedPosition, const Duration(seconds: 17));
        expect(f.reports.where((report) => report['kind'] == 'stop' || report['kind'] == 'complete'), isEmpty);
        controls.chromeController.show();
        await settlePlayer(tester);
        slider = tester.widget<TimelineSlider>(find.byType(TimelineSlider));
        expect(slider.position, const Duration(seconds: 17));
      });
    });
  }

  testWidgets('Back owns a pending TV seek even if the preview expires before key release', (tester) async {
    (await TvDetectionService.getInstance()).setForceTv(true);
    addTearDown(TvDetectionService.debugReset);
    final f = ControlFixture();
    await playerTest(tester, f, () async {
      await mount(tester, f);
      final slider = tester.widget<TimelineSlider>(find.byType(TimelineSlider));
      slider.focusNode!.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(seconds: 5));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
      await tester.binding.handlePopRoute();
      await settlePlayer(tester);
      expect(find.byType(TeddyPlayer), findsOneWidget);
      expect(f.calls.where((c) => c.method == 'command' && (c.arguments as Map)['args'][0] == 'seek'), isEmpty);
      expect(f.reports.where((report) => report['kind'] == 'stop' || report['kind'] == 'complete'), isEmpty);
    });
  });

  for (final input in ['hardware seek', 'transport button']) {
    testWidgets('TV $input previews on the timeline and waits for Enter', (tester) async {
      (await TvDetectionService.getInstance()).setForceTv(true);
      addTearDown(TvDetectionService.debugReset);
      final f = ControlFixture();
      await playerTest(tester, f, () async {
        await mount(tester, f);
        final controls = tester.widget<PlexVideoControls>(find.byType(PlexVideoControls));
        if (input == 'hardware seek') {
          controls.chromeController.hide();
          await settlePlayer(tester);
          await tester.sendKeyEvent(LogicalKeyboardKey.mediaFastForward);
        } else {
          final forward = find.byWidgetPredicate(
            (w) => w is VideoControlButton && w.semanticLabel == t.videoControls.seekForwardButton(seconds: 10),
          );
          tester.widget<VideoControlButton>(forward).focusNode!.requestFocus();
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        }
        await settlePlayer(tester);
        final slider = tester.widget<TimelineSlider>(find.byType(TimelineSlider));
        expect(slider.focusNode!.hasPrimaryFocus, true);
        expect(slider.position, const Duration(seconds: 27));
        final seeks = f.calls.where((c) => c.method == 'command' && (c.arguments as Map)['args'][0] == 'seek');
        expect(seeks, isEmpty);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump(const Duration(milliseconds: 100));
        expect(seeks, hasLength(1));
        expect((seeks.single.arguments as Map)['args'], ['seek', '27.0', 'absolute']);
        f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 27.0});
        await settlePlayer(tester);
      });
    });
  }

  testWidgets('TV transport is larger and centered; held timeline seeks keep focus and Down selects Pause', (
    tester,
  ) async {
    TvDetectionService.debugSetAppleTVOverride(true);
    addTearDown(TvDetectionService.debugReset);
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final f = ControlFixture();
    await playerTest(tester, f, () async {
      final next = TedTitle(const TedMediaIdentity('episode', 'tt1234567:1:3'), 'Next', '', false, 0, 0, false);
      await mount(tester, f, targets: TedEpisodeTargets(next: next));
      final play = find.byWidgetPredicate(
        (w) => w is VideoControlButton && w.semanticLabel == t.videoControls.pauseButton,
      );
      final button = tester.widget<VideoControlButton>(play);
      expect(tester.getSize(play).width, greaterThanOrEqualTo(60));
      final icon = tester.widget<IconButton>(find.descendant(of: play, matching: find.byType(IconButton)));
      expect(icon.iconSize, 48);
      expect(tester.getCenter(play).dx, closeTo(640, 1));
      for (final label in [
        t.videoControls.settingsButton,
        t.videoControls.tracksButton,
        t.videoControls.fullscreenButton,
      ]) {
        final control = find.byWidgetPredicate((w) => w is VideoControlButton && w.semanticLabel == label);
        expect(tester.getCenter(control).dy, closeTo(tester.getCenter(play).dy, 1));
      }
      expect(find.byTooltip(t.videoControls.aspectRatioButton), findsNothing);
      expect(
        find.byWidgetPredicate((w) => w is VideoControlButton && w.semanticLabel == t.videoControls.nextChapterButton),
        findsNothing,
      );
      final slider = tester.widget<TimelineSlider>(find.byType(TimelineSlider));
      slider.focusNode!.requestFocus();
      await settlePlayer(tester);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 300));
      expect(slider.focusNode!.hasPrimaryFocus, true);
      expect(find.byType(TedPlayerLoading), findsNothing);
      expect(f.calls.where((c) => c.method == 'command' && (c.arguments as Map)['args'][0] == 'seek'), isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(TedPlayerLoading), findsOneWidget);
      final lastSeek = f.calls.lastWhere((c) => c.method == 'command' && (c.arguments as Map)['args'][0] == 'seek');
      final target = double.parse((lastSeek.arguments as Map)['args'][1] as String);
      f.player.handlePlayerEvent('playback-restart', {'positionSeconds': target});
      await settlePlayer(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await settlePlayer(tester);
      expect(button.focusNode!.hasPrimaryFocus, true);
      await tester.tap(
        find.byWidgetPredicate((w) => w is VideoControlButton && w.semanticLabel == t.videoControls.nextButton),
      );
      await settlePlayer(tester);
      expect(lastExit!.action, TedPlayerAction.next);
      expect(lastExit!.target!.media, next.media);
      expect(f.reports.last['kind'], 'complete');
      expect(f.reports.last['position_ms'], lessThan(90000));
    });
  });

  testWidgets('buffering pulses the title without taking focus, and stops after decoding resumes', (tester) async {
    await SettingsService.getInstance();
    (await TvDetectionService.getInstance()).setForceTv(true);
    addTearDown(() => TvDetectionService.debugReset());
    final f = ControlFixture();
    await playerTest(tester, f, () async {
      await mount(tester, f);
      final slider = tester.widget<TimelineSlider>(find.byType(TimelineSlider));
      slider.focusNode!.requestFocus();
      await tester.pump();
      f.player.handlePropertyChange('paused-for-cache', true);
      await tester.pump();
      expect(find.byType(TedPlayerLoading), findsOneWidget);
      final fade = find.descendant(of: find.byType(TedPlayerLoading), matching: find.byType(FadeTransition));
      final scale = find.descendant(of: find.byType(TedPlayerLoading), matching: find.byType(ScaleTransition));
      final first = tester.widget<FadeTransition>(fade).opacity.value;
      await tester.pump(const Duration(milliseconds: 550));
      expect(tester.widget<FadeTransition>(fade).opacity.value, greaterThan(first));
      expect(tester.widget<FadeTransition>(fade).opacity.value, inInclusiveRange(.55, 1));
      expect(tester.widget<ScaleTransition>(scale).scale.value, inInclusiveRange(.94, 1.06));
      expect(slider.focusNode!.hasPrimaryFocus, true);
      f.player.handlePropertyChange('paused-for-cache', false);
      await settlePlayer(tester);
      expect(find.byType(TedPlayerLoading), findsNothing);
      expect(slider.focusNode!.hasPrimaryFocus, true);
    });
  });

  testWidgets('pending seek shows loading even without a buffering flag; paused playback does not', (tester) async {
    final f = ControlFixture();
    await playerTest(tester, f, () async {
      await mount(tester, f);
      final controls = tester.widget<PlexVideoControls>(find.byType(PlexVideoControls));
      await controls.onSeekRequested!(const Duration(seconds: 40));
      await tester.pump();
      expect(find.byType(TedPlayerLoading), findsOneWidget);
      f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 39.9});
      await settlePlayer(tester);
      expect(find.byType(TedPlayerLoading), findsNothing);
      await controls.onPlayPauseRequested!(TransportCommand.pause);
      await settlePlayer(tester);
      expect(find.byType(TedPlayerLoading), findsNothing);
    });
  });

  testWidgets('pointer reveals without changing focus; visible and hidden arrows preview before Enter seeks', (
    tester,
  ) async {
    TvDetectionService.debugSetAppleTVOverride(true);
    addTearDown(() => TvDetectionService.debugReset());
    final f = ControlFixture();
    await playerTest(tester, f, () async {
      await mount(tester, f);
      final controls = tester.widget<PlexVideoControls>(find.byType(PlexVideoControls));
      controls.chromeController.hide();
      await settlePlayer(tester);
      final surface = FocusManager.instance.primaryFocus;
      final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(20, 200));
      await mouse.moveTo(const Offset(50, 200));
      await settlePlayer(tester);
      var slider = tester.widget<TimelineSlider>(find.byType(TimelineSlider));
      expect(slider.focusNode!.hasPrimaryFocus, false);
      expect(FocusManager.instance.primaryFocus, same(surface));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await settlePlayer(tester);
      expect(slider.focusNode!.hasPrimaryFocus, true);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await settlePlayer(tester);
      final pause = tester.widget<VideoControlButton>(
        find.byWidgetPredicate((w) => w is VideoControlButton && w.semanticLabel == t.videoControls.pauseButton),
      );
      expect(pause.focusNode!.hasPrimaryFocus, true);
      controls.chromeController.hide();
      await settlePlayer(tester);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 30));
      slider = tester.widget<TimelineSlider>(find.byType(TimelineSlider));
      expect(slider.focusNode!.hasPrimaryFocus, true);
      await tester.pump(); // Render the feedback requested by the reveal frame.
      expect(find.text('+10 s'), findsOneWidget);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 250));
      final seeks = f.calls.where((c) => c.method == 'command' && (c.arguments as Map)['args'][0] == 'seek');
      expect(seeks, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 100));
      expect((seeks.last.arguments as Map)['args'], ['seek', '27.0', 'absolute']);
      f.player.handlePropertyChange('time-pos', 27.0);
      f.player.handlePlayerEvent('playback-restart', null);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump(const Duration(milliseconds: 250));
      expect(seeks, hasLength(1));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 100));
      expect((seeks.last.arguments as Map)['args'], ['seek', '17.0', 'absolute']);
      // A queued pre-seek frame and an unbuffered EOF must not navigate.
      f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 99.0});
      f.player.handlePropertyChange('eof-reached', true);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(TeddyPlayer), findsOneWidget);
      expect(f.calls.where((c) => c.method == 'command' && (c.arguments as Map)['args'][0] == 'loadfile').length, 1);
      f.player.handlePropertyChange('eof-reached', false);
      f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 16.9});
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 250));
      expect(seeks, hasLength(2));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 100));
      expect((seeks.last.arguments as Map)['args'], ['seek', '26.9', 'absolute']);
      await mouse.removePointer();
    });
  });

  testWidgets('episode target is installed while player still covers the prior page, before source loading', (
    tester,
  ) async {
    TvDetectionService.debugSetAppleTVOverride(true);
    addTearDown(TvDetectionService.debugReset);
    final f = ControlFixture()..releaseDispose = Completer<void>();
    final installed = Completer<void>(), release = Completer<void>();
    await playerTest(tester, f, () async {
      final next = TedTitle(const TedMediaIdentity('episode', 'tt1234567:1:3'), 'Next', '', false, 0, 0, false);
      await mount(
        tester,
        f,
        targets: TedEpisodeTargets(next: next),
        onTransition: (target) async {
          expect(target.media, next.media);
          expect(find.byType(TeddyPlayer), findsOneWidget);
          expect(f.calls.where((call) => call.method == 'dispose'), isEmpty);
          expect(f.reports.last['kind'], 'complete');
          expect(f.reports.last['position_ms'], 17000);
          installed.complete();
          await release.future;
        },
      );
      await tester.tap(
        find.byWidgetPredicate((w) => w is VideoControlButton && w.semanticLabel == t.videoControls.nextButton),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await settlePlayer(tester);
      expect(installed.isCompleted, true);
      expect(find.byType(TeddyPlayer), findsOneWidget);
      release.complete();
      await settlePlayer(tester);
      expect(lastExit!.target!.media, next.media);
      expect(find.byType(TeddyPlayer), findsNothing);
      expect(f.calls.where((call) => call.method == 'dispose'), hasLength(1));
      expect(f.releaseDispose!.isCompleted, false);
      f.releaseDispose!.complete();
      await settlePlayer(tester);
      expect(lastExit!.target!.media, next.media);
      expect(f.reports.where((report) => report['kind'] == 'complete'), hasLength(1));
    });
  });

  testWidgets('TV track menus own pointer, arrows and focus recovery; Escape closes only the menu', (tester) async {
    TvDetectionService.debugSetAppleTVOverride(true);
    addTearDown(TvDetectionService.debugReset);
    final f = ControlFixture();
    await playerTest(tester, f, () async {
      await mount(tester, f);
      await tester.tap(find.byTooltip(t.videoControls.tracksButton));
      await settlePlayer(tester);
      final sheet = OverlaySheetController.of(tester.element(find.byType(FocusableListTile).first));
      expect(sheet.ownsFocus(FocusManager.instance.primaryFocus), true);
      FocusManager.instance.rootScope.requestFocus();
      await settlePlayer(tester);
      expect(sheet.ownsFocus(FocusManager.instance.primaryFocus), true);
      final audioTiles = find
          .byType(ListTile)
          .evaluate()
          .map((e) => e.widget as ListTile)
          .where((tile) => (tile.title as Text?)?.data?.contains('English') ?? false)
          .toList();
      audioTiles.first.focusNode!.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await settlePlayer(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await settlePlayer(tester);
      expect(
        f.calls
            .where((c) => c.method == 'setProperty' && (c.arguments as Map)['name'] == 'aid')
            .map((c) => (c.arguments as Map)['value']),
        contains('2'),
      );
      expect(sheet.isOpen, false);
      await tester.tap(find.byTooltip(t.videoControls.tracksButton));
      await settlePlayer(tester);
      await tester.tap(find.textContaining('Spanish captions'));
      await settlePlayer(tester);
      expect(
        f.calls
            .where((c) => c.method == 'setProperty' && (c.arguments as Map)['name'] == 'sid')
            .map((c) => (c.arguments as Map)['value']),
        contains('4'),
      );
      await tester.tap(find.byTooltip(t.videoControls.tracksButton));
      await settlePlayer(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settlePlayer(tester);
      expect(sheet.isOpen, false);
      expect(find.byType(TeddyPlayer), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settlePlayer(tester);
      expect(find.byType(TeddyPlayer), findsNothing);
    });
  });

  for (final hidden in [false, true]) {
    testWidgets('Escape exits ${hidden ? 'hidden' : 'visible'} player chrome even without child focus', (tester) async {
      final f = ControlFixture();
      await playerTest(tester, f, () async {
        await mount(tester, f);
        if (hidden) tester.widget<PlexVideoControls>(find.byType(PlexVideoControls)).chromeController.hide();
        await settlePlayer(tester);
        FocusManager.instance.rootScope.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settlePlayer(tester);
        expect(find.byType(TeddyPlayer), findsNothing);
        expect(lastExit!.action, TedPlayerAction.back);
        expect(f.reports.last['natural_eof'], false);
      });
    });
  }

  testWidgets('Escape still saves the stop and exits when the failed decoder rejects Pause', (tester) async {
    final f = ControlFixture();
    await playerTest(tester, f, () async {
      await mount(tester, f);
      f.rejectPause = true;
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settlePlayer(tester);
      expect(find.byType(TeddyPlayer), findsNothing);
      expect(f.reports.last['kind'], 'stop');
      expect(f.reports.last['position_ms'], 17000);
      expect(f.reports.last['natural_eof'], false);
    });
  });

  testWidgets('Back saves the stop and reveals the caller before native retirement finishes', (tester) async {
    final f = ControlFixture()..releaseDispose = Completer<void>();
    await playerTest(tester, f, () async {
      try {
        await mount(tester, f);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settlePlayer(tester);
        expect(f.calls.where((call) => call.method == 'dispose'), hasLength(1));
        expect(f.reports.last['kind'], 'stop');
        expect(f.reports.last['position_ms'], 17000);
        expect(find.byType(TeddyPlayer), findsNothing);
        expect(find.text('Start fixture'), findsOneWidget);
        expect(lastExit!.action, TedPlayerAction.back);
        final callerFocus = FocusManager.instance.primaryFocus;
        expect(callerFocus, isNotNull);
        f.releaseDispose!.complete();
        await settlePlayer(tester);
        expect(find.byType(TeddyPlayer), findsNothing);
        expect(FocusManager.instance.primaryFocus, same(callerFocus));
        expect(f.calls.where((call) => call.method == 'dispose'), hasLength(1));
        expect(f.reports.where((report) => report['kind'] == 'stop'), hasLength(1));
        expect(lastExit!.action, TedPlayerAction.back);
      } finally {
        if (!f.releaseDispose!.isCompleted) f.releaseDispose!.complete();
      }
    });
  });

  testWidgets('Back retains the player until stop is acknowledged and retry preserves the report identity', (
    tester,
  ) async {
    final f = ControlFixture();
    await playerTest(tester, f, () async {
      await mount(tester, f);
      f.rejectReports = true;
      await tester.binding.handlePopRoute();
      await settlePlayer(tester);
      expect(
        f.reports.where((e) => e['kind'] == 'stop'),
        isNotEmpty,
        reason: 'System Back must request a stop before deciding whether navigation is allowed',
      );
      expect(find.byType(TeddyPlayer), findsOneWidget);
      expect(find.text('Retry sync'), findsOneWidget);
      f.rejectReports = false;
      await tester.tap(find.text('Retry sync'));
      await settlePlayer(tester);
      await tester.binding.handlePopRoute();
      await settlePlayer(tester);
      expect(find.text('Start fixture'), findsOneWidget);
      final stops = f.reports.where((e) => e['kind'] == 'stop');
      expect(stops.map((e) => e['id']).toSet().length, 1);
    });
  });
  for (final source in ['mapped_rd', 'addon']) {
    testWidgets('halfway preparation supports $source without a binge group and late targets', (tester) async {
      final f = ControlFixture();
      final requested = <TedTitle>[];
      final targets = Completer<TedEpisodeTargets>();
      const next = TedTitle(TedMediaIdentity('episode', 'tt1234567:1:3'), 'Next', '', false, 0, 0, false);
      await playerTest(tester, f, () async {
        await mount(
          tester,
          f,
          targets: const TedEpisodeTargets(),
          delayedTargets: targets.future,
          onPrefetch: requested.add,
          sourceType: source,
          bingeKey: '',
        );
        f.player.handlePropertyChange('time-pos', 60.0);
        f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 60.0});
        await tester.pump();
        expect(requested, isEmpty);
        targets.complete(const TedEpisodeTargets(next: next));
        await tester.pump();
        expect(requested, [next]);
        f.player.handlePropertyChange('time-pos', 70.0);
        await tester.pump();
        expect(requested, [next]);
      });
    });
  }
  testWidgets('next episode prefetch triggers once at halfway and never before', (tester) async {
    final f = ControlFixture();
    final requested = <TedTitle>[];
    const next = TedTitle(TedMediaIdentity('episode', 'tt1234567:1:3'), 'Next', '', false, 0, 0, false);
    await playerTest(tester, f, () async {
      await mount(
        tester,
        f,
        targets: const TedEpisodeTargets(next: next),
        onPrefetch: requested.add,
      );
      f.player.handlePropertyChange('time-pos', 49.0);
      f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 49.0});
      await tester.pump();
      expect(requested, isEmpty);
      f.player.handlePropertyChange('time-pos', 50.0);
      f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 50.0});
      await tester.pump();
      expect(requested, [next]);
      f.player.handlePropertyChange('time-pos', 60.0);
      f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 60.0});
      await tester.pump();
      expect(requested, [next]);
    });
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/ted/ted_media_transport.dart';
import 'package:plezy/focus/transport_keys.dart';
import '../test_helpers/mock_player_channels.dart';
import '../test_helpers/prefs.dart';
import '../test_helpers/subtitle_fonts.dart';
import 'ted_playback_test.dart' show ControlFixture;

class ProgressTransport implements TedMediaTransport, TedMediaProgress {
  @override
  int deliveredBytes = 0;
  @override
  Future<Uri> open() async => Uri.parse('http://127.0.0.1:12345/media');
  @override
  void resume() {}
  @override
  Future<void> close() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(prepareSubtitleFonts);
  setUp(resetSharedPreferencesForTest);

  int loads(ControlFixture f) =>
      f.calls.where((c) => c.method == 'command' && (c.arguments as Map)['args'][0] == 'loadfile').length;

  Future<void> opening(ControlFixture f) async {
    await f.auth.login('https://ted.example', 'fixture', '', 'watchdog test');
    await f.playback.open();
  }

  testWidgets('slow bytes preserve the open past 15 seconds and a real landing cancels recovery', (tester) async {
    final progress = ProgressTransport();
    final f = ControlFixture(mediaTransport: progress);
    await withMockPlayerChannels(
      methodChannelName: 'com.plezy/mpv_player',
      eventChannelName: 'com.plezy/mpv_player/events',
      methodHandler: f.method,
      testBody: () async {
        try {
          await opening(f);
          for (var i = 0; i < 4; i++) {
            progress.deliveredBytes += 4096;
            await tester.pump(const Duration(seconds: 5));
          }
          expect(loads(f), 1);
          f.player.handlePlayerEvent('start-file', null);
          f.player.handlePropertyChange('duration', 100.0);
          f.player.handlePlayerEvent('file-loaded', null);
          f.player.handlePlayerEvent('playback-restart', {'positionSeconds': 10.0});
          await tester.pump();
          await f.playback.transport(TransportCommand.pause);
          await tester.pump(const Duration(seconds: 65));
          expect(loads(f), 1);
          expect(f.playback.loading, false);
          expect(f.playback.completedNaturally, false);
        } finally {
          await f.closeWithFrames(tester);
        }
      },
    );
  });

  testWidgets('an open with no byte or native progress still recovers after 15 seconds', (tester) async {
    final f = ControlFixture(mediaTransport: ProgressTransport());
    await withMockPlayerChannels(
      methodChannelName: 'com.plezy/mpv_player',
      eventChannelName: 'com.plezy/mpv_player/events',
      methodHandler: f.method,
      testBody: () async {
        try {
          await opening(f);
          await tester.pump(const Duration(seconds: 15));
          await tester.pump();
          expect(loads(f), 2);
          expect(f.playback.completedNaturally, false);
          expect(f.reports.every((r) => r['natural_eof'] == false), true);
        } finally {
          await f.closeWithFrames(tester);
        }
      },
    );
  });

  testWidgets('continuous byte progress cannot extend an unlanded open beyond 60 seconds', (tester) async {
    final actual = ProgressTransport();
    final f = ControlFixture(mediaTransport: actual);
    await withMockPlayerChannels(
      methodChannelName: 'com.plezy/mpv_player',
      eventChannelName: 'com.plezy/mpv_player/events',
      methodHandler: f.method,
      testBody: () async {
        try {
          await opening(f);
          for (var i = 0; i < 11; i++) {
            actual.deliveredBytes++;
            await tester.pump(const Duration(seconds: 5));
            expect(loads(f), 1);
          }
          actual.deliveredBytes++;
          await tester.pump(const Duration(seconds: 5));
          await tester.pump();
          expect(loads(f), 2);
          expect(f.playback.completedNaturally, false);
        } finally {
          await f.closeWithFrames(tester);
        }
      },
    );
  });
}

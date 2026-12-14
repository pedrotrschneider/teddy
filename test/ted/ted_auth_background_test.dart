import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:logger/logger.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/ted/ted_auth.dart';
import 'package:plezy/ted/ted_client.dart';
import 'package:plezy/ted/ted_local_store.dart';
import 'package:plezy/ted/ted_log_uploader.dart';
import 'package:plezy/ted/ted_models.dart';
import 'package:plezy/ted/ted_system_activity.dart';
import 'package:plezy/utils/app_logger.dart';

import '../test_helpers/prefs.dart';
import 'ted_auth_test.dart' show MemoryStore, pair, response, signInRequired;
import 'ted_offline_test.dart' show event, viewing;

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late TedSystemActivity activity;
  final deferred = throwsA(isA<TedFailure>().having((e) => e.code, 'code', 'unavailable'));

  void pause() {
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      binding.handleAppLifecycleStateChanged(state);
    }
  }

  void resume() {
    for (final state in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      binding.handleAppLifecycleStateChanged(state);
    }
  }

  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    activity = TedSystemActivity(nativeSleep: false, pauseBackgroundWork: true);
    await activity.start();
  });
  tearDown(() {
    activity.dispose();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  test('Android pause retains diagnostic batches and expired credentials until foreground replay', () async {
    var now = DateTime.utc(2026, 12, 8), rotations = 0, uploads = 0;
    final credentials = MemoryStore(), sent = <String>[];
    final auth = TedAuth(
      store: credentials,
      now: () => now,
      backgroundWorkAllowed: () => activity.backgroundWorkAllowed,
      client: MockClient((r) async {
        if (r.url.path.endsWith('/version')) return response({'version': '0.3.14'});
        if (r.url.path.endsWith('/login')) return response(pair(now));
        if (r.url.path.endsWith('/refresh')) {
          rotations++;
          return response(pair(now, suffix: 'b', familyExpiresAt: credentials.saved!.tokens.familyExpiresAt));
        }
        uploads++;
        final batch = jsonDecode(utf8.decode(gzip.decode(r.bodyBytes))) as Map;
        sent.add(batch['batch_id'] as String);
        return response({'accepted': true, 'batch_id': batch['batch_id']});
      }),
    );
    final store = TedLocalStore(AppDatabase.forTesting(NativeDatabase.memory()));
    final uploader = TedLogUploader(
      store: store,
      auth: () => auth,
      active: () => true,
      settings: await SettingsService.getInstance(),
      now: () => now,
      interval: const Duration(days: 1),
      networkAllowed: () => activity.backgroundWorkAllowed,
    );
    try {
      await auth.login('https://ted.example', 'fixture', '', 'Android background test');
      uploader.resume();
      pause();
      now = now.add(const Duration(minutes: 11));
      await expectLater(auth.profilePicture(), deferred);
      await expectLater(TedClient(auth).downloadWatches([viewing.media]), deferred);
      uploader.capture(LogEntry(timestamp: now, level: Level.warning, message: 'TED playback: phase=buffering'));
      await uploader.flush();
      final batch = await store.db.customSelect('SELECT id FROM ted_log_batches').getSingle();
      expect(activity.networkAllowed, true, reason: 'media/download transport stays admitted');
      expect(activity.backgroundWorkAllowed, false);
      expect(credentials.states, [false]);
      expect(auth.signedIn, true);
      expect(rotations, 0);
      expect(uploads, 0);
      resume();
      await uploader.flush();
      expect(rotations, 1);
      expect(sent, [batch.read<String>('id')]);
      expect((await store.db.customSelect('SELECT count(*) n FROM ted_log_batches').getSingle()).read<int>('n'), 0);
    } finally {
      await uploader.close();
      await store.close();
      auth.close();
    }
  });

  test('pause during queued refresh defers before the pending marker; media can still rotate', () async {
    var now = DateTime.utc(2026, 12, 8), rotations = 0;
    final credentials = MemoryStore(), entered = Completer<void>(), release = Completer<bool>();
    final auth = TedAuth(
      store: credentials,
      now: () => now,
      backgroundWorkAllowed: () => activity.backgroundWorkAllowed,
      beforeRefresh: () {
        if (!entered.isCompleted) entered.complete();
        return release.future;
      },
      client: MockClient((r) async {
        if (r.url.path.endsWith('/version')) return response({'version': '0.3.14'});
        if (r.url.path.endsWith('/refresh')) rotations++;
        return response(
          pair(now, suffix: rotations == 0 ? 'a' : 'b', familyExpiresAt: credentials.saved?.tokens.familyExpiresAt),
        );
      }),
    );
    addTearDown(auth.close);
    await auth.login('https://ted.example', 'fixture', '', 'Android queued test');
    now = now.add(const Duration(minutes: 11));
    final upload = expectLater(auth.uploadLogs({'batch_id': 'held'}), deferred);
    await entered.future;
    pause();
    release.complete(true);
    await upload;
    expect(credentials.states, [false]);
    expect(rotations, 0);
    expect(auth.signedIn, true);
    await auth.headers(); // the existing media/download entry uses this admission
    expect(rotations, 1);
    expect(credentials.states, [false, true, false]);
  });

  test('essential transfer joining a queued diagnostic rotation remains single-flight in background', () async {
    var now = DateTime.utc(2026, 12, 8), rotations = 0;
    final credentials = MemoryStore(), entered = Completer<void>(), release = Completer<bool>();
    final auth = TedAuth(
      store: credentials,
      now: () => now,
      backgroundWorkAllowed: () => activity.backgroundWorkAllowed,
      beforeRefresh: () {
        entered.complete();
        return release.future;
      },
      client: MockClient((r) async {
        if (r.url.path.endsWith('/version')) return response({'version': '0.3.14'});
        if (r.url.path.endsWith('/refresh')) rotations++;
        return response(
          pair(now, suffix: rotations == 0 ? 'a' : 'b', familyExpiresAt: credentials.saved?.tokens.familyExpiresAt),
        );
      }),
    );
    addTearDown(auth.close);
    await auth.login('https://ted.example', 'fixture', '', 'Android media test');
    now = now.add(const Duration(minutes: 11));
    final upload = expectLater(auth.uploadLogs({'batch_id': 'held'}), deferred);
    await entered.future;
    pause();
    final media = auth.headers();
    release.complete(true);
    await media;
    await upload;
    expect(rotations, 1);
    expect(credentials.states, [false, true, false]);
    expect(auth.signedIn, true);
  });

  test('an already sent background-interrupted refresh still requires sign-in if its response is lost', () async {
    var now = DateTime.utc(2026, 12, 8);
    final credentials = MemoryStore(), entered = Completer<void>(), release = Completer<void>();
    final auth = TedAuth(
      store: credentials,
      now: () => now,
      backgroundWorkAllowed: () => activity.backgroundWorkAllowed,
      client: MockClient((r) async {
        if (r.url.path.endsWith('/version')) return response({'version': '0.3.14'});
        if (r.url.path.endsWith('/login')) return response(pair(now));
        entered.complete();
        await release.future;
        throw const SocketException('Lost refresh response');
      }),
    );
    addTearDown(auth.close);
    await auth.login('https://ted.example', 'fixture', '', 'Android uncertainty test');
    now = now.add(const Duration(minutes: 11));
    final upload = expectLater(auth.uploadLogs({'batch_id': 'held'}), signInRequired);
    await entered.future;
    pause();
    release.complete();
    await upload;
    expect(credentials.saved!.refreshPending, true);
    expect(credentials.saved!.offlineAllowed, true);
    expect(auth.signedIn, false);
  });

  test('periodic history sync retains exact reports while paused and replays on resume', () async {
    final store = TedLocalStore(AppDatabase.forTesting(NativeDatabase.memory()));
    final credentials = MemoryStore(), sent = <String>[];
    final auth = TedAuth(
      store: credentials,
      backgroundWorkAllowed: () => activity.backgroundWorkAllowed,
      client: MockClient((r) async {
        if (r.url.path.endsWith('/login')) return response(pair(DateTime.now()));
        final body = jsonDecode(r.body) as Map;
        final events = (body['events'] as List).cast<Map>();
        sent.addAll(events.map((e) => e['id'] as String));
        return response({
          'events': [
            for (final e in events) {'id': e['id'], 'outcome': 'applied'},
          ],
        });
      }),
    );
    try {
      await auth.login('https://ted.example', 'fixture', '', 'Android history test');
      final scope = tedOfflineScope(auth)!;
      await store.record(scope, viewing, event(1), offline: true);
      pause();
      await expectLater(store.flush(TedClient(auth), scope, foregroundOnly: true), deferred);
      expect(await store.pending(scope), 1);
      expect(sent, isEmpty);
      expect(credentials.states, [false]);
      resume();
      await store.flush(TedClient(auth), scope, foregroundOnly: true);
      expect(sent, [event(1)['id']]);
      expect(await store.pending(scope), 0);
    } finally {
      await store.close();
      auth.close();
    }
  });
}

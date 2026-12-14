import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:plezy/ted/ted_auth.dart';
import 'package:plezy/ted/ted_models.dart';
import 'ted_auth_test.dart' show MemoryStore, pair, response, signInRequired;

void main() {
  test('a rotation waiting for native sleep preflight cannot write a pending marker', () async {
    final entered = Completer<void>(), reply = Completer<bool>(), store = MemoryStore();
    var now = DateTime.utc(2026, 12, 7), requests = 0;
    final auth = TedAuth(
      store: store,
      now: () => now,
      beforeRefresh: () {
        entered.complete();
        return reply.future;
      },
      client: MockClient((_) async {
        requests++;
        return response(pair(now));
      }),
    );
    addTearDown(auth.close);
    await auth.login('https://ted.example', 'fixture', '', 'preflight test');
    now = now.add(const Duration(minutes: 11));
    final pending = expectLater(
      auth.headers(),
      throwsA(isA<TedFailure>().having((e) => e.code, 'code', 'unavailable')),
    );
    await entered.future;
    expect(store.states, [false]);
    reply.complete(false);
    await pending;
    expect(requests, 1);
    expect(store.states, [false]);
    expect(auth.signedIn, true);
  });
  test('maintenance wake defers expired credentials before the pending marker and rotates once after wake', () async {
    var awake = true, now = DateTime.utc(2026, 12, 7);
    var rotations = 0;
    final store = MemoryStore();
    final auth = TedAuth(
      store: store,
      now: () => now,
      networkAllowed: () => awake,
      client: MockClient((r) async {
        if (r.url.path.endsWith('/version')) return response({'version': '0.3.14'});
        if (r.url.path.endsWith('/refresh')) rotations++;
        return response(
          pair(now, suffix: rotations == 0 ? 'a' : 'b', familyExpiresAt: store.saved?.tokens.familyExpiresAt),
        );
      }),
    );
    addTearDown(auth.close);
    await auth.login('https://ted.example', 'fixture', '', 'sleep test');
    final original = store.saved;
    now = now.add(const Duration(minutes: 11));
    awake = false;
    for (var i = 0; i < 3; i++) {
      await expectLater(auth.headers(), throwsA(isA<TedFailure>().having((e) => e.code, 'code', 'unavailable')));
    }
    expect(identical(store.saved, original), true);
    expect(store.states, [false]);
    expect(auth.signedIn, true);
    expect(rotations, 0);
    awake = true;
    final headers = await Future.wait([auth.headers(), auth.headers()]);
    expect(headers[0], headers[1]);
    expect(rotations, 1);
    expect(store.states, [false, true, false]);
  });

  for (final lost in [false, true]) {
    test(
      'sleep during an already sent rotation preserves ${lost ? 'uncertain-rotation protection' : 'a valid replacement'}',
      () async {
        var awake = true, now = DateTime.utc(2026, 12, 7);
        final entered = Completer<void>(), release = Completer<void>(), store = MemoryStore();
        final auth = TedAuth(
          store: store,
          now: () => now,
          networkAllowed: () => awake,
          client: MockClient((r) async {
            if (r.url.path.endsWith('/version')) return response({'version': '0.3.14'});
            if (r.url.path.endsWith('/login')) return response(pair(now));
            entered.complete();
            await release.future;
            if (lost) throw const TedFailure('unavailable');
            return response(pair(now, suffix: 'b', familyExpiresAt: store.saved!.tokens.familyExpiresAt));
          }),
        );
        addTearDown(auth.close);
        await auth.login('https://ted.example', 'fixture', '', 'sleep test');
        now = now.add(const Duration(minutes: 11));
        final pending = auth.refresh();
        final observed = lost ? expectLater(pending, signInRequired) : pending;
        await entered.future;
        awake = false;
        release.complete();
        await observed;
        expect(auth.signedIn, !lost);
        expect(store.saved!.refreshPending, lost);
        expect(store.saved!.offlineAllowed, true);
      },
    );
  }
}

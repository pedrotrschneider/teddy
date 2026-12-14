import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/ted/ted_auth.dart';
import 'package:plezy/ted/ted_models.dart';
import 'ted_auth_test.dart' show MemoryStore, pair, response, family;

void main() {
  final unavailable = throwsA(isA<TedFailure>().having((e) => e.code, 'code', 'unavailable'));
  for (final expired in [false, true]) {
    test(
      'outage with ${expired ? "expired" : "valid"} access retains the session through restart and reconnect',
      () async {
        final store = MemoryStore();
        final issued = DateTime.utc(2026, 12, 12);
        var now = issued, reachable = false, rotations = 0, validations = 0;
        final offline = Completer<void>();
        TedAuth create() => TedAuth(
          store: store,
          now: () => now,
          client: MockClient((request) async {
            switch (request.url.path.split('/').last) {
              case 'login':
                return response(pair(now));
              case 'version':
                expect(request.method, 'GET');
                expect(request.headers.containsKey('Authorization'), false);
                expect(request.body, isEmpty);
                if (!reachable) throw http.ClientException('offline');
                return response({'version': '0.3.14'});
              case 'refresh':
                rotations++;
                expect(store.saved!.refreshPending, true);
                return response(pair(now, suffix: 'b', familyExpiresAt: issued.add(const Duration(days: 90))));
              case 'me':
                validations++;
                return response({
                  'user': {'id': 1},
                  'device_id': store.saved!.deviceId,
                  'family_id': family,
                });
              default:
                throw http.ClientException('offline');
            }
          }),
        );
        final auth = create();
        await auth.login('https://ted.example', 'fixture', '', 'Offline');
        auth.offline.addListener(() => offline.complete());
        if (expired) now = now.add(const Duration(hours: 18));
        await expectLater(auth.json('GET', '/api/client/v1/catalog'), unavailable);
        await offline.future;
        expect(auth.signedIn, true);
        expect(auth.offlineUserId, 1);
        expect(store.states, [false]);
        auth.close();

        final restored = create();
        addTearDown(restored.close);
        expect(await restored.restore(), true);
        expect(await restored.checkServer(), false);
        await expectLater(restored.headers(), unavailable);
        await restored.reconnect();
        expect(restored.offline.value, true);
        expect(rotations, 0);
        reachable = true;
        await Future.wait([restored.reconnect(), restored.reconnect()]);
        expect(restored.offline.value, false);
        expect(validations, 1);
        expect(rotations, expired ? 1 : 0);
        expect(store.states, expired ? [false, true, false] : [false]);
        expect(restored.signedIn, true);
      },
    );
  }

  test('a disconnect after preflight keeps downloads available without replaying the spent token', () async {
    final store = MemoryStore(), offline = Completer<void>();
    var online = true, rotations = 0;
    final auth = TedAuth(
      store: store,
      client: MockClient((r) async {
        if (r.url.path.endsWith('/login')) return response(pair(DateTime.now().toUtc()));
        if (r.url.path.endsWith('/refresh')) {
          rotations++;
          online = false;
        }
        if (!online) throw http.ClientException('lost response');
        return response({'version': '0.3.14'});
      }),
    );
    addTearDown(auth.close);
    await auth.login('https://ted.example', 'fixture', '', 'offline');
    auth.offline.addListener(() {
      if (auth.offline.value) offline.complete();
    });
    await expectLater(auth.refresh(), throwsA(isA<TedFailure>().having((e) => e.code, 'code', 'sign_in_required')));
    await offline.future;
    expect(auth.offlineUserId, 1);
    online = true;
    await auth.reconnect();
    expect(auth.signedIn, false);
    expect(store.saved!.refreshPending, true);
    expect(rotations, 1);
  });

  test('a gateway page cannot trigger refresh and a rejected family cannot resume browsing', () async {
    final store = MemoryStore();
    var online = false;
    final auth = TedAuth(
      store: store,
      client: MockClient((r) async {
        if (r.url.path.endsWith('/login')) return response(pair(DateTime.now().toUtc()));
        if (r.url.path.endsWith('/version')) {
          return online ? response({'version': '0.3.14'}) : http.Response('portal', 200);
        }
        return response({}, 401);
      }),
    );
    addTearDown(auth.close);
    await auth.login('https://ted.example', 'fixture', '', 'offline');
    await expectLater(auth.refresh(), unavailable);
    expect(store.states, [false]);
    online = true;
    await auth.reconnect();
    expect(auth.signedIn, false);
    expect(auth.offlineUserId, 1);
    expect(store.saved!.refreshPending, true);
  });
}

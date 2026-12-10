import 'dart:io';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/ted/ted_auth.dart';
import 'package:plezy/ted/ted_client.dart';
import 'package:plezy/ted/ted_models.dart';
import 'package:plezy/ted/ted_source_cache.dart';
import 'package:plezy/ted/ted_source_models.dart';
import 'ted_auth_test.dart' show MemoryStore, pair, response;
import 'ted_sources_test.dart' show sourcePage, media, sourceId;

Map<String, dynamic> favoritePage(TedMediaIdentity target, int handle, {bool grouped = true, bool favorite = false}) {
  final id = '00000000-0000-4000-8000-${handle.toString().padLeft(12, '0')}';
  return {
    ...sourcePage(),
    'media': target.toJson(),
    'issues': [],
    'auto_select': id,
    'sources': [
      {
        'id': id,
        'addon': 'SELection',
        'name': '1080p',
        'description': 'AIOStreams fixture',
        'favorite_key': 'b' * 64,
        'binge_key': grouped ? 'c' * 64 : '',
        'favorite': favorite,
      },
    ],
  };
}

void main() {
  test('staging cached results and changing a Favorite cannot restart the original source lifetime', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final fetchedAt = DateTime.utc(2026, 12, 8, 15, 49);
    var now = fetchedAt;
    final cache = TedSourceCache(db, now: () => now);
    final auth = TedAuth(store: MemoryStore(), now: () => now);
    addTearDown(auth.close);
    final client = TedClient(auth);
    final data = favoritePage(media, 1);
    final id = (data['sources'] as List).single['id'] as String;
    await cache.write('profile', media, data);
    now = now.add(const Duration(hours: 11));
    await cache.favorite('profile', id, 'b' * 64, true);
    final page = TedSourcePage.fromJson((await cache.read('profile', media))!, media);
    expect(page.fetchedAt, fetchedAt);
    expect(page.choices.single.favorite, isTrue);
    client.stagePreparedSources(media, page.withChoices(page.choices));
    now = fetchedAt.add(TedSourcePage.lifetime).subtract(const Duration(milliseconds: 1));
    expect(client.takePreparedSources(media), isNotNull);
    client.stagePreparedSources(media, page);
    now = fetchedAt.add(TedSourcePage.lifetime);
    expect(client.takePreparedSources(media), isNull);
    expect(await cache.read('profile', media), isNull);
  });

  test('Favorite cache changes stay within a series across episodes and profile contexts', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final cache = TedSourceCache(db);
    const targets = [
      TedMediaIdentity('episode', 'tt0903747:1:1'),
      TedMediaIdentity('episode', 'tt0903747:1:2'),
      TedMediaIdentity('episode', 'tt0944947:1:1'),
      TedMediaIdentity('movie', 'tt0133093'),
    ];
    for (var i = 0; i < targets.length; i++) {
      await cache.write('profile', targets[i], favoritePage(targets[i], i + 1));
    }
    await cache.write('other-profile', targets.first, favoritePage(targets.first, 1));
    final id = (favoritePage(targets.first, 1)['sources'] as List).single['id'] as String;
    await cache.favorite('profile', id, 'b' * 64, true);
    for (var i = 0; i < targets.length; i++) {
      final data = await cache.read('profile', targets[i]);
      expect((data!['sources'] as List).single['favorite'], i < 2);
      if (i >= 2) await cache.write('profile', targets[i], favoritePage(targets[i], i + 1, favorite: true));
    }
    expect(((await cache.read('other-profile', targets.first))!['sources'] as List).single['favorite'], isFalse);
    await cache.favorite('profile', id, 'b' * 64, false);
    for (var i = 0; i < targets.length; i++) {
      expect(((await cache.read('profile', targets[i]))!['sources'] as List).single['favorite'], i >= 2);
    }
  });

  test('Without a binge group a Favorite cache change stays within the exact episode', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final cache = TedSourceCache(db);
    const next = TedMediaIdentity('episode', 'tt1234567:1:3');
    final original = favoritePage(media, 1, grouped: false);
    await cache.write('profile', media, original);
    await cache.write('profile', next, favoritePage(next, 2, grouped: false));
    await cache.favorite('profile', (original['sources'] as List).single['id'] as String, 'b' * 64, true);
    expect(((await cache.read('profile', media))!['sources'] as List).single['favorite'], isTrue);
    expect(((await cache.read('profile', next))!['sources'] as List).single['favorite'], isFalse);
  });

  test('An uncached source handle cannot change cached titles through a shared Favorite key', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final cache = TedSourceCache(db);
    await cache.write('profile', media, favoritePage(media, 1));
    await cache.favorite('profile', '99999999-9999-4999-8999-999999999999', 'b' * 64, true);
    expect(((await cache.read('profile', media))!['sources'] as List).single['favorite'], isFalse);
  });

  test('v29 upgrade preserves owned downloads and pending reports', () async {
    final dir = await Directory.systemTemp.createTemp('ted-source-cache-upgrade');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/state.sqlite');
    var db = AppDatabase.forTesting(NativeDatabase(file));
    await db.customStatement("INSERT INTO ted_downloads VALUES('download','scope','media','owned-copy')");
    await db.customStatement("INSERT INTO ted_sessions(id,scope,media) VALUES('session','scope','media')");
    await db.customStatement("INSERT INTO ted_reports(id,session_id,envelope) VALUES('event','session','immutable')");
    await db.customStatement('DROP TABLE ted_source_cache');
    await db.customStatement('DROP TABLE ted_home_cache');
    await db.customStatement('ALTER TABLE ted_sessions DROP COLUMN qualified');
    await db.customStatement('DROP TABLE ted_profile_pictures');
    await db.customStatement('PRAGMA user_version=29');
    await db.close();
    db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(db.close);
    await TedSourceCache(db).write('scope', media, {...sourcePage(), 'issues': []});
    expect((await db.customSelect('SELECT value FROM ted_downloads').getSingle()).read<String>('value'), 'owned-copy');
    expect(
      (await db.customSelect('SELECT envelope FROM ted_reports').getSingle()).read<String>('envelope'),
      'immutable',
    );
  });

  test('persistent results survive a new client; explicit reload alone refetches within twelve hours', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    var now = DateTime.utc(2026, 10, 14);
    var lookups = 0;
    final auth = TedAuth(
      store: MemoryStore(),
      now: () => DateTime.utc(2026, 10, 14),
      client: MockClient((r) async {
        if (r.url.path.endsWith('/login') || r.url.path.endsWith('/refresh')) return response(pair(now));
        lookups++;
        return response({...sourcePage(), 'issues': []});
      }),
    );
    addTearDown(auth.close);
    await auth.login('https://ted.example', 'fixture', '', 'test');
    var client = TedClient(auth, sourceCache: TedSourceCache(db, now: () => now));
    await client.stremioSources(media);
    now = now.add(const Duration(hours: 11));
    client = TedClient(auth, sourceCache: TedSourceCache(db, now: () => now));
    expect((await client.stremioSources(media)).choices.single.id, sourceId);
    expect(lookups, 1);
    await client.stremioSources(media, forceRefresh: true);
    expect(lookups, 2);
  });

  test('cache expires at twelve hours and isolates account/server/device scopes', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    var now = DateTime.utc(2026, 10, 14);
    final cache = TedSourceCache(db, now: () => now);
    await cache.write('server/account/device', media, {...sourcePage(), 'issues': []});
    expect(await cache.read('other/account/device', media), isNull);
    now = now.add(const Duration(hours: 12));
    expect(await cache.read('server/account/device', media), isNull);
  });

  test('failed empty reload preserves previous results; usable partial results are cached', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final cache = TedSourceCache(db);
    await cache.write('scope', media, sourcePage());
    await cache.write('scope', media, {...sourcePage(), 'sources': [], 'auto_select': null});
    final data = await cache.read('scope', media);
    expect((data!['sources'] as List).length, 1);
    expect(data['_cached'], isTrue);
  });
}

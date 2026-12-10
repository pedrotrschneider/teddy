import 'dart:convert';
import 'package:drift/drift.dart';
import '../database/app_database.dart';
import 'ted_models.dart';
import 'ted_source_models.dart';
import '../utils/app_logger.dart';

/// Public picker results only. Authorization and private URLs stay on TED.
class TedSourceCache {
  final AppDatabase db;
  final DateTime Function() now;
  TedSourceCache(this.db, {DateTime Function()? now}) : now = now ?? DateTime.now;
  static const lifetime = TedSourcePage.lifetime;

  Future<Map<String, dynamic>?> read(String scope, TedMediaIdentity media) async {
    final row = await db
        .customSelect(
          'SELECT saved_at,value FROM ted_source_cache WHERE scope=? AND media=?',
          variables: [Variable(scope), Variable(jsonEncode(media.toJson()))],
        )
        .getSingleOrNull();
    if (row == null) {
      if (debugLoggingEnabled) appLogger.d('TED source cache: phase=miss kind=${media.kind}');
      return null;
    }
    final age = now().millisecondsSinceEpoch - row.read<int>('saved_at');
    if (age < 0 || age >= lifetime.inMilliseconds) {
      if (debugLoggingEnabled) appLogger.d('TED source cache: phase=expired kind=${media.kind} age_ms=$age');
      return null;
    }
    final data = Map<String, dynamic>.from(jsonDecode(row.read<String>('value')) as Map);
    TedSourcePage.fromJson(data, media);
    if (debugLoggingEnabled) appLogger.d('TED source cache: phase=hit kind=${media.kind} age_ms=$age');
    return {...data, '_cached': true, '_saved_at': row.read<int>('saved_at')};
  }

  Future<void> write(String scope, TedMediaIdentity media, Map<String, dynamic> data, {DateTime? fetchedAt}) async {
    final page = TedSourcePage.fromJson(data, media);
    // Partial success is useful, but a provider outage must not replace a good
    // result or become a twelve-hour cached failure.
    if (page.lookupUnavailable && (page.choices.isEmpty || await read(scope, media) != null)) return;
    await db.customStatement(
      'INSERT INTO ted_source_cache(scope,media,saved_at,value) VALUES(?,?,?,?) '
      'ON CONFLICT(scope,media) DO UPDATE SET saved_at=excluded.saved_at,value=excluded.value',
      [scope, jsonEncode(media.toJson()), (fetchedAt ?? now()).millisecondsSinceEpoch, jsonEncode(data)],
    );
    await db.customStatement('DELETE FROM ted_source_cache WHERE saved_at<?', [
      now().subtract(lifetime).millisecondsSinceEpoch,
    ]);
  }

  Future<void> favorite(String scope, String sourceId, String key, bool value) async {
    await db.transaction(() async {
      final rows = await db
          .customSelect('SELECT media,value FROM ted_source_cache WHERE scope=?', variables: [Variable(scope)])
          .get();
      final pages = rows
          .map(
            (row) => (
              media: TedMediaIdentity.fromJson(jsonDecode(row.read<String>('media')) as Map<String, dynamic>),
              mediaKey: row.read<String>('media'),
              data: jsonDecode(row.read<String>('value')) as Map<String, dynamic>,
            ),
          )
          .toList();
      String? preferenceScope;
      for (final page in pages) {
        for (final source in page.data['sources'] as List) {
          if (source['id'] != sourceId || source['favorite_key'] != key) continue;
          final candidate = _favoriteScope(page.media, source as Map<String, dynamic>);
          if (preferenceScope != null && preferenceScope != candidate) throw const TedFailure('invalid_response');
          preferenceScope = candidate;
        }
      }
      // An uncached handle supplies no media scope. Never guess from a key
      // shared by other titles; the visible picker still applies its response.
      if (preferenceScope == null) return;
      for (final page in pages) {
        final data = page.data;
        var changed = false;
        for (final source in data['sources'] as List) {
          if (source['favorite_key'] == key &&
              _favoriteScope(page.media, source as Map<String, dynamic>) == preferenceScope) {
            source['favorite'] = value;
            changed = true;
          }
        }
        if (changed) {
          final sources = data['sources'] as List;
          final recents = sources.where((s) => (s['recent_rank'] as int? ?? 0) > 0).toList()
            ..sort((a, b) => (a['recent_rank'] as int).compareTo(b['recent_rank'] as int));
          data['preferred_source'] =
              sources.where((s) => s['favorite'] == true).firstOrNull?['id'] ?? recents.firstOrNull?['id'];
          await db.customStatement('UPDATE ted_source_cache SET value=? WHERE scope=? AND media=?', [
            jsonEncode(data),
            scope,
            page.mediaKey,
          ]);
        }
      }
    });
  }

  static String _favoriteScope(TedMediaIdentity media, Map<String, dynamic> source) {
    if (media.kind == 'episode' && (source['binge_key'] as String? ?? '').isNotEmpty) {
      return 'series:${media.id.split(':').first}';
    }
    return '${media.kind}:${media.id}';
  }
}

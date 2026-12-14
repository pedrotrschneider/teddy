import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate, IOException, gzip;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';
import '../utils/app_logger.dart';
import 'ted_credential_store.dart';
import 'ted_compatibility.dart';
import 'ted_models.dart';
import 'ted_version.dart';
import 'ted_system_activity.dart';

/// Raised only before the pending marker, never after a token may be spent.
class _BackgroundRefreshDeferred implements Exception {
  const _BackgroundRefreshDeferred();
}

Duration? tedRetryAfter(String? value) {
  if (value == null) return null;
  final seconds = int.tryParse(value);
  if (seconds != null) return seconds > 0 && seconds <= 31536000 ? Duration(seconds: seconds) : null;
  try {
    final delay = HttpDate.parse(value).difference(DateTime.now().toUtc());
    return delay > Duration.zero ? delay : null;
  } catch (_) {
    return null;
  }
}

/// Exactly one owner per connection. Native player/download adapters ask this
/// owner for headers; they never load a family independently in another isolate.
class TedAuth {
  final TedCredentialStore store;
  final http.Client client;
  final DateTime Function() now;
  final Duration requestTimeout;
  final Duration playbackPreparationTimeout;
  final Duration sourceLookupTimeout;
  final bool Function() networkAllowed;
  final Future<bool> Function() beforeRefresh;
  final bool Function() backgroundWorkAllowed;
  TedCredentials? _credentials;
  Future<void> _tail = Future<void>.value();
  Future<void>? _refreshing;
  bool _refreshForegroundOnly = false;
  bool _closed = false;
  int _epoch = 0;
  String? _deviceId;
  final _compatibilityIssue = ValueNotifier<TedCompatibilityIssue?>(null);
  ValueListenable<TedCompatibilityIssue?> get compatibilityIssue => _compatibilityIssue;

  /// This identity permits access to already downloaded device files only.
  /// It is never a token or authorization for a TED request.
  TedCredentials? _offlineIdentity;
  TedAuth({
    required this.store,
    http.Client? client,
    DateTime Function()? now,
    this.requestTimeout = const Duration(seconds: 10),
    this.playbackPreparationTimeout = const Duration(seconds: 50),
    this.sourceLookupTimeout = const Duration(seconds: 30),
    String? deviceId,
    bool Function()? networkAllowed,
    Future<bool> Function()? beforeRefresh,
    bool Function()? backgroundWorkAllowed,
  }) : client = client ?? http.Client(),
       now = now ?? DateTime.now,
       networkAllowed = networkAllowed ?? (() => TedSystemActivity.instance.networkAllowed),
       beforeRefresh = beforeRefresh ?? (() => TedSystemActivity.instance.beforeRefresh()),
       backgroundWorkAllowed = backgroundWorkAllowed ?? (() => TedSystemActivity.instance.backgroundWorkAllowed),
       // A named private initializing formal would hide the bootstrap argument.
       // ignore: prefer_initializing_formals
       _deviceId = deviceId;

  Uri? get server => _credentials?.server;
  String? get displayName => _credentials?.tokens.displayName;
  String? get familyId => _credentials?.tokens.familyId;
  int? get userId => _credentials?.tokens.userId;
  DateTime? get accessExpiresAt => _credentials?.tokens.accessExpiresAt;
  bool get signedIn => _credentials != null && !_closed;
  Uri? get offlineServer => _offlineIdentity?.server;
  int? get offlineUserId => _offlineIdentity?.tokens.userId;
  String? get deviceId => _deviceId;

  Future<T> _exclusive<T>(Future<T> Function() work) {
    final result = _tail.then((_) {
      if (_closed) throw const TedFailure('sign_in_required');
      return work();
    });
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<bool> restore() => _exclusive(() async {
    _epoch++;
    _offline.value = false;
    _compatibilityIssue.value = null;
    _credentials = null;
    _offlineIdentity = null;
    final value = await store.read();
    if (value == null) return false;
    _deviceId = value.deviceId;
    if (value.offlineAllowed) _offlineIdentity = value;
    if (value.refreshPending ||
        !now().isBefore(value.tokens.refreshExpiresAt) ||
        !now().isBefore(value.tokens.familyExpiresAt)) {
      appLogger.w('TED auth: phase=restore_sign_in_required pending=${value.refreshPending}');
      throw const TedFailure('sign_in_required');
    }
    _credentials = value;
    _offlineIdentity = value;
    appLogger.i('TED auth: phase=restored');
    return true;
  });

  Future<void> login(String server, String username, String password, String deviceName) => _exclusive(() async {
    _epoch++;
    _offline.value = false;
    _compatibilityIssue.value = null;
    _credentials = null;
    _offlineIdentity = null;
    final base = tedServerUri(server);
    final device = _deviceId ??= const Uuid().v4();
    final response = await _send(
      base,
      'POST',
      '/api/client/v1/auth/login',
      body: {'username': username, 'password': password, 'device_id': device, 'device_name': deviceName},
    );
    if (response.statusCode == 401) throw const TedFailure('invalid_credentials');
    _requireSuccess(response, base);
    final value = TedCredentials(base, device, TedTokens.fromJson(_object(response)));
    try {
      await store.save(value);
    } catch (_) {
      await _invalidateStored(value);
      throw const TedFailure('storage_unavailable');
    }
    if (_closed) throw const TedFailure('sign_in_required');
    _credentials = value;
    _offlineIdentity = value;
    appLogger.i('TED auth: phase=signed_in');
  });

  final _offline = ValueNotifier(false);
  ValueListenable<bool> get offline => _offline;
  Future<bool>? _checking;
  Future<void>? _reconnecting;

  // A failed catalog, media or image request alone says nothing about TED.
  // Confirm against the same origin without sending either token.
  Future<bool> checkServer() {
    final base = offlineServer;
    if (_closed || base == null || !networkAllowed()) return Future.value(false);
    return _checking ??= _probe(base, _epoch).whenComplete(() => _checking = null);
  }

  Future<bool> _probe(Uri base, int epoch) async {
    try {
      final result = await _send(base, 'GET', '/api/client/v1/version', maxBytes: 4096);
      if (_closed || epoch != _epoch) return false;
      if (result.statusCode == 200 && result.headers.containsKey('x-ted-compatibility-version')) {
        _requireSuccess(result, base);
        return true;
      }
    } on TedFailure catch (error) {
      if (error.code == 'incompatible_version') return false;
    }
    if (!_closed && epoch == _epoch && networkAllowed() && !_offline.value) {
      appLogger.i('TED auth: phase=server_unreachable');
      _offline.value = true;
    }
    return false;
  }

  Future<void> reconnect() => _reconnecting ??= _reconnect().whenComplete(() => _reconnecting = null);

  Future<void> _reconnect() async {
    final epoch = _epoch;
    if (!_offline.value || !backgroundWorkAllowed() || !await checkServer()) return;
    if (_closed || epoch != _epoch || !backgroundWorkAllowed()) return;
    if (signedIn) {
      try {
        final me = _object(
          await _authenticated('GET', '/api/client/v1/auth/me', foregroundOnly: true, reconnecting: true),
        );
        final user = me['user'];
        if (user is! Map || user['id'] != userId || me['family_id'] != familyId || me['device_id'] != deviceId) return;
      } on TedFailure {
        if (signedIn) return;
      }
    }
    if (!_closed && epoch == _epoch) {
      appLogger.i('TED auth: phase=server_reachable signed_in=$signedIn');
      _offline.value = false;
    }
  }

  Future<void> _rotate() => _exclusive(() async {
    // Before the pending marker: a deferred rotation has no uncertain effects.
    _requireRotationAdmission();
    if (!await beforeRefresh()) throw const TedFailure('unavailable');
    _requireRotationAdmission();
    final old = _credentials;
    if (old == null || !now().isBefore(old.tokens.refreshExpiresAt) || !now().isBefore(old.tokens.familyExpiresAt)) {
      appLogger.w('TED auth: phase=refresh_sign_in_required credentials_present=${old != null}');
      _credentials = null;
      throw const TedFailure('sign_in_required');
    }
    if (!await checkServer()) throw const TedFailure('unavailable');
    _requireRotationAdmission();
    if (_closed || !identical(_credentials, old)) throw const TedFailure('sign_in_required');
    final timing = Stopwatch()..start();
    var stage = 'pending_save';
    try {
      await store.save(TedCredentials(old.server, old.deviceId, old.tokens, refreshPending: true));
      stage = 'refresh_request';
      final response = await _send(
        old.server,
        'POST',
        '/api/client/v1/auth/refresh',
        body: {'refresh_token': old.tokens.refresh},
      );
      _requireSuccess(response, old.server);
      stage = 'refresh_validate';
      final tokens = TedTokens.fromJson(_object(response));
      if (tokens.familyId != old.tokens.familyId ||
          tokens.userId != old.tokens.userId ||
          tokens.familyExpiresAt != old.tokens.familyExpiresAt ||
          tokens.refresh == old.tokens.refresh) {
        throw const TedFailure('invalid_response');
      }
      final replacement = TedCredentials(old.server, old.deviceId, tokens);
      stage = 'replacement_save';
      await store.save(replacement);
      if (_closed) throw const TedFailure('sign_in_required');
      _credentials = replacement;
      appLogger.i('TED auth: phase=refresh_saved');
    } catch (error) {
      appLogger.w(
        'TED auth: phase=refresh_uncertain_sign_in_required stage=$stage '
        'elapsed_ms=${timing.elapsedMilliseconds} network_allowed=${networkAllowed() ? 1 : 0} '
        'foreground_only=${_refreshForegroundOnly ? 1 : 0} background_work_allowed=${backgroundWorkAllowed() ? 1 : 0}',
      );
      // Never retry the old refresh token after uncertain commit/save. Pending
      // state is retained for crash recovery; a new login creates a new family.
      _credentials = null;
      await _invalidateStored(old);
      if (stage == 'refresh_request' && error is TedFailure && error.code == 'unavailable') {
        // The connection can drop after a successful preflight. Local playback
        // remains available even though this family cannot be retried.
        unawaited(checkServer());
      }
      throw const TedFailure('sign_in_required');
    }
  });

  void _requireRotationAdmission() {
    if (!networkAllowed()) throw const TedFailure('unavailable');
    if (_refreshForegroundOnly && !backgroundWorkAllowed()) throw const _BackgroundRefreshDeferred();
  }

  void _requireAdmission(bool foregroundOnly) {
    if (!networkAllowed() || foregroundOnly && !backgroundWorkAllowed()) throw const TedFailure('unavailable');
  }

  Future<void> _awaitRefresh(Future<void> operation, bool foregroundOnly) async {
    try {
      await operation;
    } on _BackgroundRefreshDeferred {
      // Only a pre-marker deferral may be retried. Actual rotation/save
      // uncertainty still clears credentials and requires sign-in above.
      if (foregroundOnly || _closed || _credentials == null) throw const TedFailure('unavailable');
      await refresh();
    }
  }

  /// Discretionary callers are checked again inside the serialized rotation.
  /// Media/download callers can promote that queued work before its marker.
  Future<void> refresh({bool foregroundOnly = false}) {
    if (foregroundOnly && !backgroundWorkAllowed()) return Future.error(const TedFailure('unavailable'));
    final active = _refreshing;
    if (active != null) {
      if (!foregroundOnly) _refreshForegroundOnly = false;
      return _awaitRefresh(active, foregroundOnly);
    }
    _refreshForegroundOnly = foregroundOnly;
    late final Future<void> operation;
    operation = _rotate().whenComplete(() {
      if (identical(_refreshing, operation)) _refreshing = null;
    });
    _refreshing = operation;
    return _awaitRefresh(operation, foregroundOnly);
  }

  Future<Map<String, String>> headers({bool foregroundOnly = false}) =>
      _headers(foregroundOnly: foregroundOnly, reconnecting: false);

  Future<Map<String, String>> _headers({required bool foregroundOnly, required bool reconnecting}) async {
    if (_offline.value && !reconnecting) throw const TedFailure('unavailable');
    if (_closed || _credentials == null) throw const TedFailure('sign_in_required');
    _requireAdmission(foregroundOnly);
    if (_refreshing != null) await refresh(foregroundOnly: foregroundOnly);
    _requireAdmission(foregroundOnly);
    final value = _credentials;
    if (value == null) throw const TedFailure('sign_in_required');
    // A one-second safety margin works with short development TTLs too.
    if (!now().add(const Duration(seconds: 1)).isBefore(value.tokens.accessExpiresAt)) {
      await refresh(foregroundOnly: foregroundOnly);
    }
    final token = _credentials?.tokens.access;
    if (_closed || token == null) throw const TedFailure('sign_in_required');
    _requireAdmission(foregroundOnly);
    return {
      'Authorization': 'Bearer $token',
      'X-Teddy-Compatibility-Version': teddyCompatibilityVersion,
      'X-Teddy-Compatibility-Major': teddyCompatibilityMajor,
    };
  }

  Future<Map<String, dynamic>> json(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Future<void>? abortTrigger,
    bool foregroundOnly = false,
  }) async {
    return _object(
      await _authenticated(method, path, body: body, abortTrigger: abortTrigger, foregroundOnly: foregroundOnly),
    );
  }

  Future<Map<String, dynamic>> uploadLogs(Map<String, dynamic> batch, {Future<void>? abortTrigger}) async => _object(
    await _authenticated(
      'POST',
      '/api/client/v1/diagnostics/batches',
      body: batch,
      compress: true,
      maxBytes: 16384,
      abortTrigger: abortTrigger,
      foregroundOnly: true,
    ),
  );

  /// Account pictures use the active rotating credential owner, never a public
  /// URL or an inactive profile's credentials.
  Future<http.Response> userPicture(int id) {
    if (id <= 0) throw const TedFailure('invalid_response');
    return _authenticated('GET', '/api/client/v1/accounts/$id/avatar', maxBytes: 512 << 10);
  }

  Future<http.Response> profilePicture() =>
      _authenticated('GET', '/api/client/v1/account/avatar', maxBytes: 512 << 10, foregroundOnly: true);

  /// Artwork uses the same rotating credential owner as API/player requests.
  /// Tokens never become image URLs or enter a global network-image cache.
  Future<http.Response> artwork(String id) {
    if (!tedUuid(id)) throw const TedFailure('invalid_response');
    return _authenticated('GET', '/api/client/v1/metadata/images/$id', maxBytes: 20 << 20);
  }

  /// Resolves an already-seeded person portrait without requesting biography
  /// or filmography enrichment. The route accepts only a TED entity UUID.
  Future<http.Response> personPortrait(String id) {
    if (!tedUuid(id)) throw const TedFailure('invalid_response');
    return _authenticated('GET', '/api/client/v1/metadata/items/$id/images/Primary', maxBytes: 20 << 20);
  }

  Future<http.Response> _authenticated(
    String method,
    String path, {
    Map<String, dynamic>? body,
    int maxBytes = 2 << 20,
    Future<void>? abortTrigger,
    bool compress = false,
    bool foregroundOnly = false,
    bool reconnecting = false,
  }) async {
    final epoch = _epoch;
    final first = await _headers(foregroundOnly: foregroundOnly, reconnecting: reconnecting);
    if (epoch != _epoch || !signedIn) throw const TedFailure('sign_in_required');
    final base = server!;
    var response = await _send(
      base,
      method,
      path,
      headers: first,
      body: body,
      maxBytes: maxBytes,
      abortTrigger: abortTrigger,
      compress: compress,
      foregroundOnly: foregroundOnly,
    );
    if (epoch != _epoch || _closed) throw const TedFailure('sign_in_required');
    if (response.statusCode == 401) {
      // Another waiting API request may already have rotated this credential.
      if (_credentials == null) throw const TedFailure('sign_in_required');
      if (first['Authorization'] == 'Bearer ${_credentials!.tokens.access}') {
        await refresh(foregroundOnly: foregroundOnly);
      }
      if (epoch != _epoch || _closed) throw const TedFailure('sign_in_required');
      final retry = await _headers(foregroundOnly: foregroundOnly, reconnecting: reconnecting);
      if (epoch != _epoch || !signedIn) throw const TedFailure('sign_in_required');
      response = await _send(
        base,
        method,
        path,
        headers: retry,
        body: body,
        maxBytes: maxBytes,
        abortTrigger: abortTrigger,
        compress: compress,
        foregroundOnly: foregroundOnly,
      );
      if (epoch != _epoch || _closed) throw const TedFailure('sign_in_required');
      if (response.statusCode == 401) {
        // An unrelated request can rotate again while this retry is in flight.
        // Fail the operation without clearing the new access token or resending.
        if (signedIn && retry['Authorization'] != 'Bearer ${_credentials!.tokens.access}') {
          appLogger.i('TED auth: phase=stale_retry_rejected');
          throw const TedFailure('unavailable');
        }
        appLogger.w('TED auth: phase=current_retry_rejected');
        _credentials = null;
        throw const TedFailure('sign_in_required');
      }
    }
    if (path == '/api/client/v1/diagnostics/batches') {
      if (response.statusCode == 404) throw const TedFailure('diagnostics_unsupported');
      if (const [400, 409, 413, 415].contains(response.statusCode)) throw const TedFailure('diagnostics_invalid');
      if (response.statusCode == 429) {
        throw TedFailure('diagnostics_limited', retryAfter: tedRetryAfter(response.headers['retry-after']));
      }
    }
    _requireSuccess(response, base);
    return response;
  }

  Future<void> logout({bool all = false}) => _exclusive(() async {
    _epoch++;
    _offline.value = false;
    _compatibilityIssue.value = null;
    final old = _credentials ?? _offlineIdentity;
    _credentials = null;
    _offlineIdentity = null;
    // A durable pending marker prevents resurrection if deletion fails/crashes.
    if (old != null) {
      await store.save(
        TedCredentials(old.server, old.deviceId, old.tokens, refreshPending: true, offlineAllowed: false),
      );
    }
    try {
      if (old != null) {
        final response = await _send(
          old.server,
          'POST',
          '/api/client/v1/auth/logout${all ? '-all' : ''}',
          headers: {'Authorization': 'Bearer ${old.tokens.access}'},
        );
        if (response.statusCode != 401) _requireSuccess(response, old.server, reportCompatibility: false);
      }
    } finally {
      await store.clear();
    }
  });

  Future<http.Response> _send(
    Uri base,
    String method,
    String path, {
    Map<String, String>? headers,
    Map<String, dynamic>? body,
    int maxBytes = 2 << 20,
    Future<void>? abortTrigger,
    bool compress = false,
    bool foregroundOnly = false,
  }) async {
    if (_closed || !path.startsWith('/api/client/v1/') || path.contains('://') || path.contains('#')) {
      throw const TedFailure('invalid_response');
    }
    if (path != '/api/client/v1/auth/refresh') _requireAdmission(foregroundOnly);
    final timing = Stopwatch()..start();
    final category = path.split('/').length > 4 ? path.split('/')[4].split('?').first : 'request';
    final abort = Completer<void>();
    // Source aggregation and selected-file preparation each have a bounded
    // network budget. Keep login/refresh/search on their ordinary deadline.
    final budget = path == '/api/client/v1/version' && requestTimeout > const Duration(seconds: 4)
        ? const Duration(seconds: 4)
        : method == 'POST' &&
              (path == '/api/client/v1/playback/preparations' ||
                  path == '/api/client/v1/playback/sessions' ||
                  RegExp(r'^/api/client/v1/playback/sessions/[a-f0-9-]+/cache-plan$').hasMatch(path) ||
                  path == '/api/client/v1/downloads/resolve')
        ? playbackPreparationTimeout
        : method == 'POST' && path == '/api/client/v1/playback/sources'
        ? sourceLookupTimeout
        : requestTimeout;
    var timedOut = false, cancelled = false;
    final timer = Timer(budget, () {
      timedOut = true;
      if (!abort.isCompleted) abort.complete();
    });
    unawaited(
      abortTrigger?.then((_) {
        cancelled = true;
        if (!abort.isCompleted) abort.complete();
      }),
    );
    final request = http.AbortableRequest(method, base.resolve(path), abortTrigger: abort.future)
      ..followRedirects = false
      ..headers.addAll({
        'Accept': 'application/json',
        ...?headers,
        'X-Teddy-Compatibility-Version': teddyCompatibilityVersion,
        'X-Teddy-Compatibility-Major': teddyCompatibilityMajor,
      });
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      if (compress) {
        request.headers['Content-Encoding'] = 'gzip';
        request.bodyBytes = gzip.encode(utf8.encode(jsonEncode(body)));
      } else {
        request.body = jsonEncode(body);
      }
    }
    try {
      final response = await client.send(request);
      final bytes = <int>[];
      await for (final part in response.stream) {
        if (bytes.length + part.length > maxBytes) throw const TedFailure('invalid_response');
        bytes.addAll(part);
      }
      if (path != '/api/client/v1/diagnostics/batches') {
        final message =
            'TED API: category=$category method=$method status=${response.statusCode} elapsed_ms=${timing.elapsedMilliseconds} response_bytes=${bytes.length}';
        if (response.statusCode >= 400) {
          appLogger.w(message);
        } else if (timing.elapsedMilliseconds >= 2000) {
          appLogger.i(message);
        } else if (debugLoggingEnabled) {
          appLogger.d(message);
        }
      }
      // Proxy login pages and gateway errors are not TED credential decisions.
      if (headers != null &&
          (response.statusCode == 401 || response.statusCode >= 500) &&
          !response.headers.containsKey('x-ted-compatibility-version')) {
        unawaited(checkServer());
        throw const TedFailure('unavailable');
      }
      return http.Response.bytes(bytes, response.statusCode, headers: response.headers);
    } on TedFailure catch (failure) {
      if (path != '/api/client/v1/diagnostics/batches') {
        appLogger.w('TED API: phase=response_rejected category=$category method=$method code=${failure.code}');
      }
      rethrow;
    } catch (error) {
      final transport = timedOut || error is http.ClientException || error is IOException || error is TimeoutException;
      if (transport && !cancelled && headers != null && !_offline.value && base == server) {
        unawaited(checkServer());
      }
      if (path == '/api/client/v1/playback/sessions' ||
          path == '/api/client/v1/playback/sources' ||
          path == '/api/client/v1/playback/preparations') {
        appLogger.w(
          'TED playback request failed: operation=${path.split("/").last} '
          'reason=${cancelled
              ? "cancelled"
              : timedOut
              ? "timeout"
              : "transport"}',
        );
      } else if (path != '/api/client/v1/diagnostics/batches') {
        final message =
            'TED API: phase=transport_failed category=$category method=$method '
            'reason=${cancelled
                ? "cancelled"
                : timedOut
                ? "timeout"
                : "transport"} elapsed_ms=${timing.elapsedMilliseconds}';
        if (cancelled) {
          if (debugLoggingEnabled) appLogger.d(message);
        } else {
          appLogger.w(message);
        }
      }
      throw const TedFailure('unavailable');
    } finally {
      timer.cancel();
    }
  }

  Map<String, dynamic> _object(http.Response response) {
    try {
      return jsonDecode(response.body) as Map<String, dynamic>;
    } catch (_) {
      throw const TedFailure('invalid_response');
    }
  }

  void _requireSuccess(http.Response response, Uri base, {bool reportCompatibility = true}) {
    if (_closed) throw const TedFailure('sign_in_required');
    final serverContract = response.headers['x-ted-compatibility-version'];
    if (serverContract != teddyCompatibilityVersion || response.statusCode == 426) {
      if (reportCompatibility) {
        _compatibilityIssue.value = TedCompatibilityIssue(base, TedCompatibility.parse(serverContract));
      }
      throw const TedFailure('incompatible_version');
    }
    if (reportCompatibility) _compatibilityIssue.value = null;
    if (response.statusCode >= 200 && response.statusCode < 300) return;
    if (response.statusCode == 401) throw const TedFailure('sign_in_required');
    String? code;
    try {
      code = _object(response)['code'] as String?;
    } catch (_) {
      /* fixed fallback */
    }
    throw TedFailure(switch (code) {
      'catalog_unavailable' ||
      'catalog_incomplete' ||
      'catalog_not_found' ||
      'catalog_invalid' ||
      'release_changed' ||
      'mapping_not_ready' ||
      'stremio_not_linked' ||
      'stremio_link_changed' ||
      'stremio_credentials_rejected' ||
      'source_selection_required' ||
      'source_unsupported' ||
      'source_preparation_unavailable' ||
      'source_placeholder' ||
      'source_archive' ||
      'source_unavailable' ||
      'rd_source_pending' ||
      'rd_infringing' ||
      'rd_rejected' ||
      'rd_not_configured' ||
      'rd_credentials' ||
      'rd_limited' ||
      'rd_unavailable' ||
      'addon_unavailable' => code!,
      _ => switch (response.statusCode) {
        409 => 'conflict',
        429 => 'rate_limited',
        _ => 'unavailable',
      },
    }, retryAfter: tedRetryAfter(response.headers['retry-after']));
  }

  Future<void> _invalidateStored(TedCredentials value) async {
    try {
      await store.save(
        TedCredentials(
          value.server,
          value.deviceId,
          value.tokens,
          refreshPending: true,
          offlineAllowed: value.offlineAllowed,
        ),
      );
    } catch (_) {
      /* storage failure remains visible; never reuse in memory */
    }
  }

  Future<void> suspend() async {
    close();
    await _tail;
  }

  void close() {
    if (_closed) return;
    _epoch++;
    _closed = true;
    _credentials = null;
    _compatibilityIssue.value = null;
    _compatibilityIssue.dispose();
    _offline.dispose();
    client.close();
  }
}

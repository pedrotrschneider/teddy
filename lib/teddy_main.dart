import 'ted/ted_profile_screen.dart';
import 'ted/ted_user_avatar.dart';
import 'ted/ted_profile_pictures.dart';
import 'ted/ted_secure_storage_recovery.dart';
import 'ted/ted_source_cache.dart';
import 'ted/ted_home_cache.dart';
import 'ted/ted_next_preparation.dart';
import 'ted/ted_next_device.dart';
import 'ted/ted_next_cache.dart';
import 'ted/ted_player_engine.dart';
import 'mpv/mpv.dart';
import 'ted/ted_preparing_player.dart';
import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse, PlatformDispatcher;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'database/app_database.dart';
import 'ted/ted_local_store.dart';
import 'ted/ted_downloads.dart';
import 'ted/ted_bulk_downloads.dart';
import 'ted/ted_downloads_screen.dart';

import 'package:flutter/material.dart';
import 'focus/input_mode_tracker.dart';
import 'focus/key_event_utils.dart';
import 'services/settings_service.dart' as prefs;
import 'theme/mono_theme.dart';
import 'utils/platform_detector.dart';
import 'utils/app_logger.dart';
import 'widgets/settings_builder.dart';
import 'ted/ted_auth.dart';
import 'ted/ted_system_activity.dart';
import 'ted/ted_compatibility_prompt.dart';
import 'ted/ted_back_scope.dart';
import 'focus/focusable_text_field.dart';
import 'ted/ted_client.dart';
import 'ted/ted_sources.dart';
import 'ted/ted_app_settings.dart';
import 'ted/teddy_logs.dart';
import 'ted/ted_log_uploader.dart';
import 'ted/ted_browse_screen.dart';
import 'ted/ted_presentation.dart';
import 'ted/ted_profiles.dart';
import 'ted/ted_models.dart';
import 'ted/ted_player_screen.dart';
import 'ted/ted_player_page.dart';
import 'ted/ted_app_bar.dart';
import 'ted/ted_app_shutdown.dart';
import 'ted/ted_focus_recovery.dart';
import 'ted/ted_episode_navigation.dart';
import 'ted/teddy_ui_scale.dart';
import 'ted/teddy_display_borders.dart';
import 'ted/teddy_update_cleanup.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final frameworkError = FlutterError.onError;
  FlutterError.onError = (details) {
    appLogger.e('Teddy app: phase=framework_failure', error: details.exception, stackTrace: details.stack);
    frameworkError?.call(details);
  };
  final asyncError = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (error, stack) {
    appLogger.e('Teddy app: phase=unhandled_failure', error: error, stackTrace: stack);
    return asyncError?.call(error, stack) ?? false;
  };
  runApp(const _TeddyStartup());
}

class _TeddyStartup extends StatefulWidget {
  const _TeddyStartup();
  @override
  State<_TeddyStartup> createState() => _TeddyStartupState();
}

class _TeddyStartupState extends State<_TeddyStartup> {
  bool _ready = false, _failed = false;
  bool _exiting = false, _exitFailed = false;
  TedLocalStore? _store;
  Directory? _downloadRoot;
  String? _deviceId;
  late final _shutdown = TedAppShutdown(closeStorage: () async => _store?.close());
  late final AppLifecycleListener _lifecycle;
  final _updateCleanup = TeddyUpdateCleanup();
  Future<void>? _startup;
  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onExitRequested: _requestExit,
      onResume: _updateCleanup.check,
      onStateChange: (state) => appLogger.i('Teddy app: phase=lifecycle state=${state.name}'),
    );
    unawaited(_startup = _start());
  }

  Future<AppExitResponse> _requestExit() async {
    appLogger.i('Teddy app: phase=exit_requested');
    _updateCleanup.stop();
    if (mounted) {
      setState(() {
        _exiting = true;
        _exitFailed = false;
      });
    }
    final result = await _shutdown.requestExit(startup: _startup);
    if (result == AppExitResponse.cancel) _updateCleanup.start();
    if (mounted && result == AppExitResponse.cancel) setState(() => _exitFailed = true);
    return result;
  }

  @override
  void dispose() {
    _updateCleanup.stop();
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    setState(() => _failed = false);
    try {
      final settings = await prefs.SettingsService.getInstance();
      final support = await getApplicationSupportDirectory();
      await TeddyLogs.initialize(support);
      await TedSystemActivity.instance.start();
      appLogger.i('Teddy app: phase=startup');
      await initializeTeddyPlatform(settings).timeout(const Duration(seconds: 20));
      if (mounted && !_exiting) _updateCleanup.start();
      appLogger.i(
        'TV mode: ${PlatformDetector.isTV()}; detection: ${TvDetectionService.tvDetectionReasonsSync().join(",")}',
      );
      _store ??= TedLocalStore(
        (await AppDatabase.open(databaseFile: File(p.join(support.path, 'ted-offline.sqlite')))).database,
      );
      await _store!.recoverInterrupted();
      _deviceId = await _store!.installationDevice();
      _downloadRoot = Directory(p.join(support.path, 'ted-downloads'));
      if (mounted && !_exiting) setState(() => _ready = true);
      appLogger.i('Teddy app: phase=ready');
      if (Platform.environment.containsKey('TEDDY_UPDATE_STAGE')) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          unawaited(
            Future<void>.delayed(const Duration(seconds: 5), () async {
              if (mounted && _ready && !_failed && !_exiting) await confirmTeddyLaunch();
            }),
          );
        });
      }
    } catch (error, stack) {
      appLogger.e('Teddy app: phase=startup_failed', error: error, stackTrace: stack);
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) => TedAppShutdownScope(
    shutdown: _shutdown,
    child: Stack(
      textDirection: TextDirection.ltr,
      children: [
        ExcludeFocus(
          excluding: _exiting,
          child: AbsorbPointer(
            absorbing: _exiting,
            child: _ready
                ? TeddyApp(store: _store!, downloadRoot: _downloadRoot!, deviceId: _deviceId!)
                : MaterialApp(
                    theme: monoTheme(dark: true),
                    home: Scaffold(
                      body: Center(
                        child: _failed
                            ? Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Text(
                                    'Teddy could not initialize settings, device storage or platform controls. Existing data has been preserved.',
                                  ),
                                  FilledButton(
                                    onPressed: () => unawaited(_startup = _start()),
                                    child: const Text('Retry'),
                                  ),
                                ],
                              )
                            : const CircularProgressIndicator(),
                      ),
                    ),
                  ),
          ),
        ),
        if (_exiting)
          Positioned.fill(
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: ColoredBox(
                color: const Color(0xff101010),
                child: Center(
                  child: _exitFailed
                      ? const Text(
                          'Shutdown has not finished. Press Quit again to retry.',
                          style: TextStyle(color: Colors.white, fontSize: 16),
                        )
                      : const CircularProgressIndicator(),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

class TeddyApp extends StatefulWidget {
  final TedLocalStore store;
  final Directory downloadRoot;
  final String deviceId;
  const TeddyApp({super.key, required this.store, required this.downloadRoot, required this.deviceId});
  @override
  State<TeddyApp> createState() => _TeddyAppState();
}

class _TeddyAppState extends State<TeddyApp> {
  final _focusRoutes = TedFocusRoutes();
  final _backKeys = BackKeySuppressorObserver();
  @override
  Widget build(BuildContext context) => SettingsBuilder(
    prefs: const [prefs.SettingsService.themeMode],
    builder: (context) {
      final mode = prefs.SettingsService.instance.read(prefs.SettingsService.themeMode);
      return InputModeTracker(
        child: MaterialApp(
          title: 'Teddy',
          navigatorObservers: [_focusRoutes, _backKeys],
          builder: (context, child) => TeddyDisplayBorders(
            child: TeddyUiScale(
              child: TedFocusRecovery(routes: _focusRoutes, child: child!),
            ),
          ),
          theme: monoTheme(dark: false),
          darkTheme: monoTheme(dark: true, oled: mode == prefs.ThemeMode.oled),
          themeMode: switch (mode) {
            prefs.ThemeMode.system => ThemeMode.system,
            prefs.ThemeMode.light => ThemeMode.light,
            _ => ThemeMode.dark,
          },
          home: TeddyHome(store: widget.store, downloadRoot: widget.downloadRoot, deviceId: widget.deviceId),
        ),
      );
    },
  );
}

class TeddyHome extends StatefulWidget {
  final TedLocalStore store;
  final Directory downloadRoot;
  final String deviceId;
  final TedProfiles? profiles;
  const TeddyHome({super.key, required this.store, required this.downloadRoot, required this.deviceId, this.profiles});
  @override
  State<TeddyHome> createState() => _TeddyHomeState();
}

class _TeddyHomeState extends State<TeddyHome> {
  var _browseKey = GlobalKey<TedBrowseScreenState>();
  late final _profiles = widget.profiles ?? TedProfiles();
  late TedAuth _auth = TedAuth(store: _profiles.connection(), deviceId: widget.deviceId);
  TedProfileSnapshot _savedProfiles = const TedProfileSnapshot(null, []);
  late final _pictures = TedProfilePictures(widget.store);
  bool _showProfiles = true, _serverReadOnly = false;
  String? _profileServer;
  final _server = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  late TedClient _client = TedClient(
    _auth,
    sourceCache: TedSourceCache(widget.store.db),
    homeCache: TedHomeCache(widget.store.db),
  );
  late TedDownloads _downloads = TedDownloads(_client, widget.store, widget.downloadRoot);
  TedPlayerEnginePool _engines = TedPlayerEnginePool();
  final _nextWork = <TedNextPreparation>{};
  final _nextDevices = <TedNextDevicePreparation>{};
  TedLogUploader? _logUploader;
  Future<void>? _logSetup;
  Future<void> _startLogUploader() async {
    final settings = await prefs.SettingsService.getInstance();
    if (!mounted || (_shutdown?.closing ?? false)) return;
    _logUploader = TedLogUploader(
      store: widget.store,
      auth: () => _auth,
      active: () => mounted && !_showProfiles && !(_shutdown?.closing ?? false),
      settings: settings,
    );
    _logUploader!.resume();
  }

  void _discardNextWork() {
    for (final work in _nextWork) {
      work.discard();
    }
    for (final device in _nextDevices) {
      device.discard();
    }
    _nextWork.clear();
    _nextDevices.clear();
  }

  Future<void> _cancelNextWork() async {
    await _engines.cancelReplacement();
    final work = _nextWork.toList();
    _discardNextWork();
    await Future.wait(work.map((work) => work.cancelEffects()));
  }

  void _discardNext(TedNextPreparation? work, TedNextDevicePreparation? device) {
    work?.discard();
    device?.discard();
    _nextWork.remove(work);
    _nextDevices.remove(device);
  }

  Timer? _sync;
  Future<void>? _restoration;
  TedAppShutdown? _shutdown;
  Future<void> _stopServices() async {
    _sync?.cancel();
    await _logSetup;
    await _logUploader?.close();
    await _cancelNextWork();
    await _engines.close();
    // Cancels network work without signing out or deleting saved credentials.
    _auth.close();
    await _restoration;
    await _downloads.shutdown();
    await TeddyLogs.close();
  }

  int _catalogEpoch = 0;
  bool _busy = true;
  String? _error;
  @override
  void initState() {
    super.initState();
    _auth.offline.addListener(_connectionChanged);
    _profiles.addListener(_storageChanged);
    TedSystemActivity.instance.addListener(_systemActivityChanged);
    unawaited(_logSetup = _startLogUploader());
    _pictures.addListener(_storageChanged);
    unawaited(_restoration = _restore());
    _sync = Timer.periodic(const Duration(seconds: 30), (_) => _syncHistory());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _shutdown = TedAppShutdownScope.maybeOf(context);
    _shutdown?.stopServices = _stopServices;
  }

  // Keep the originating Downloads widget alive through local episode changes,
  // even when TED disappears or reconnects underneath the player route.
  bool? _offlinePageDuringPlayback;

  void _connectionChanged() {
    if (!mounted || _showProfiles || (_shutdown?.closing ?? false)) return;
    setState(() {});
    if (!_auth.offline.value && _auth.signedIn && !_busy) {
      _syncHistory();
      unawaited(
        _resumeProfileDownloads().catchError((Object _) {
          appLogger.w('TED downloads: phase=profile_resume_failed');
        }),
      );
    }
  }

  void _syncHistory() {
    if (!TedSystemActivity.instance.backgroundWorkAllowed || _profiles.accessUnavailable || _showProfiles) return;
    if (_auth.offline.value) {
      unawaited(_auth.reconnect());
      return;
    }
    _logUploader?.resume();
    _downloads.pumpQueue();
    unawaited(_downloads.applyPolicies().catchError((Object _) {}));
    if (_shutdown?.closing ?? false) return;
    _refreshPicture();
    final scope = tedOfflineScope(_auth);
    if (scope != null && _auth.signedIn) {
      unawaited(widget.store.flush(_client, scope, foregroundOnly: true).catchError((Object _) {}));
    }
  }

  void _systemActivityChanged() {
    if (!mounted || !TedSystemActivity.instance.backgroundWorkAllowed || (_shutdown?.closing ?? false)) return;
    _syncHistory();
    unawaited(_logUploader?.flush());
  }

  void _storageChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _readProfiles() async {
    _savedProfiles = await _profiles.read();
    await _pictures.load(_savedProfiles.profiles.where((p) => !p.purging).map((p) => p.scope));
  }

  void _refreshPicture({bool force = false}) {
    if (!TedSystemActivity.instance.backgroundWorkAllowed) return;
    final auth = _auth;
    unawaited(
      _pictures.refresh(
        auth,
        force: force,
        current: () => mounted && identical(auth, _auth) && !_showProfiles && !(_shutdown?.closing ?? false),
      ),
    );
  }

  Future<void> _retrySecureStorage() {
    if (_busy) return Future.value();
    return _restoration = _work(() async {
      await _pauseProfile();
      await _profiles.retryAccess();
      _newConnection();
      _showProfiles = false;
      await _restoreState();
    });
  }

  Future<void> _restore() => _work(_restoreState);
  Future<void> _restoreState() async {
    await _downloads.recover();
    if ((await _profiles.read()).profiles.any((p) => p.purging)) {
      await _recoverProfilePurges();
      _newConnection();
      await _downloads.recover();
    }
    await _readProfiles();
    final active = _savedProfiles.profiles.where((p) => p.key == _savedProfiles.active && !p.purging).firstOrNull;
    _profileServer = active?.server ?? _savedProfiles.profiles.where((p) => !p.purging).firstOrNull?.server;
    // Restore credentials and start account work only after an explicit choice.
    // Keep the last active key solely to remember the selected server.
    _showProfiles = true;
    await widget.store.retainDevice(widget.deviceId);
  }

  Future<void> _work(Future<void> Function() work) async {
    if (!mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await work();
    } on TedFailure catch (error) {
      if (mounted) {
        setState(() {
          _error = error.message;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = const TedFailure('unavailable').message;
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _load() async {
    _refreshPicture(force: true);
    if (mounted) setState(() => _catalogEpoch++);
  }

  void _restartLayout() {
    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).popUntil((route) => route.isFirst);
    setState(() => _browseKey = GlobalKey<TedBrowseScreenState>());
  }

  void _openSettings() {
    final browse = _browseKey.currentState;
    if (browse != null) {
      browse.openSettings();
      return;
    }
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => TeddySettingsScreen(onLayoutRestart: _restartLayout, downloads: _downloads),
      ),
    );
  }

  Future<void> _login() => _work(() async {
    await _auth.login(_server.text, _username.text, _password.text, 'Teddy ${Platform.operatingSystem}');
    await _downloads.recover();
    _downloads.startPolicies();
    _password.clear();
    await _readProfiles();
    _profileServer = _auth.server.toString();
    _showProfiles = false;
    _browseKey = GlobalKey<TedBrowseScreenState>();
    await _load();
    _syncHistory();
  });
  Future<void> _recoverProfilePurges() async {
    final saved = await _profiles.read();
    for (final profile in saved.profiles.where((p) => p.purging)) {
      await _downloads.purgeProfile(profile.scope);
      await _profiles.finishPurge(profile.key);
    }
  }

  Future<void> _pauseProfile() async {
    appLogger.i('TED profile: phase=pausing');
    final logsPaused = _logUploader?.pause();
    Navigator.of(context, rootNavigator: true).popUntil((r) => r.isFirst);
    await logsPaused;
    await _logSetup;
    await _logUploader?.pause();
    await _cancelNextWork();
    await _engines.close();
    final scope = tedOfflineScope(_auth);
    final rows = scope == null ? <Map<String, dynamic>>[] : await widget.store.downloads(scope);
    final running = rows.where((r) => r['status'] == 'downloading').map((r) => r['id']).toSet();
    // Close the outgoing HTTP owner before constructing another authenticated
    // connection. Wait for refresh/storage and transfer checkpoints to settle.
    await _auth.suspend();
    await _downloads.shutdown();
    try {
      await widget.store.settle();
    } catch (_) {
      /* Reports remain durable. */
    }
    if (scope != null) {
      for (final row in await widget.store.downloads(scope)) {
        if (running.contains(row['id']) && row['status'] != 'complete') {
          row['profile_paused'] = true;
          await widget.store.saveDownload(scope, row);
        }
      }
    }
  }

  void _newConnection([String? key]) {
    appLogger.i('TED profile: phase=connection_replaced');
    _discardNextWork();
    unawaited(_engines.close());
    _engines = TedPlayerEnginePool();
    _auth.close();
    _downloads.dispose();
    _auth = TedAuth(store: _profiles.connection(key), deviceId: widget.deviceId);
    _auth.offline.addListener(_connectionChanged);
    _offlinePageDuringPlayback = null;
    _client = TedClient(_auth, sourceCache: TedSourceCache(widget.store.db), homeCache: TedHomeCache(widget.store.db));
    _downloads = TedDownloads(_client, widget.store, widget.downloadRoot);
    _browseKey = GlobalKey<TedBrowseScreenState>();
  }

  Future<void> _switchProfile({bool changeServer = false}) async {
    _profileServer = _auth.server?.toString() ?? _auth.offlineServer?.toString() ?? _profileServer;
    setState(() => _showProfiles = true);
    await _pauseProfile();
    await _profiles.activate(null);
    await _readProfiles();
    _newConnection();
    if (changeServer) {
      _serverReadOnly = false;
      _server.clear();
      _username.clear();
      _password.clear();
      _showProfiles = false;
    }
  }

  Future<void> _selectProfile(TedSavedProfile profile) => _work(() async {
    await _pauseProfile();
    await _profiles.activate(profile.key);
    _newConnection(profile.key);
    _profileServer = profile.server;
    _server.text = profile.server;
    _serverReadOnly = true;
    await _downloads.recover();
    try {
      await _auth.restore();
    } finally {
      // Even a pending/expired bundle may identify this profile's local files.
      if (_auth.offlineServer != null) await _auth.checkServer();
      _showProfiles = false;
      _logUploader?.resume();
      _downloads.startPolicies();
    }
    if (_auth.offline.value) return;
    await _load();
    _syncHistory();
    await _resumeProfileDownloads();
  });

  Future<void> _resumeProfileDownloads() async {
    final downloads = _downloads;
    final scope = tedOfflineScope(_auth);
    if (scope != null) {
      for (final row in await widget.store.downloads(scope)) {
        if (downloads != _downloads || _showProfiles || _auth.offline.value) return;
        if (row.remove('profile_paused') == true) {
          await widget.store.saveDownload(scope, row);
          unawaited(downloads.resume(row).catchError((Object _) {}));
        }
      }
    }
  }

  Future<void> _addProfile() => _work(() async {
    await _pauseProfile();
    await _profiles.activate(null);
    _newConnection();
    _server.text = _profileServer ?? '';
    _serverReadOnly = _profileServer != null;
    _username.clear();
    _password.clear();
    _showProfiles = false;
  });

  Future<void> _signOut() async {
    _profileServer = _auth.server?.toString() ?? _auth.offlineServer?.toString() ?? _profileServer;
    setState(() => _showProfiles = true);
    // Preserve the credential owner until logout records its secure tombstone.
    await _downloads.shutdown();
    try {
      await widget.store.settle();
    } catch (_) {}
    try {
      await _auth.logout();
    } catch (_) {
      // The verified purge marker is checked below. Remote failure must not
      // leave signed-out downloads accessible; storage failure stays visible.
    }
    await _auth.suspend();
    final pending = await _profiles.read();
    if (pending.active != null) throw const TedFailure('storage_unavailable');
    await _recoverProfilePurges();
    await _readProfiles();
    _newConnection();
    _username.clear();
    _password.clear();
  }

  Widget _profileChooser() => TedProfileScreen(
    snapshot: _savedProfiles,
    pictures: _pictures.images,
    server: _profileServer,
    busy: _busy,
    error: _error,
    onSelect: _selectProfile,
    onAdd: _addProfile,
    onServer: (server) => setState(() => _profileServer = server),
    onChangeServer: () => _work(() => _switchProfile(changeServer: true)),
  );

  Future<void> _download(TedTitle title) => _downloadWithSource(title);

  Future<void> _downloadSelected(TedTitle title, String? sourceId) => _downloadWithSource(title, sourceId: sourceId);

  Future<void> _downloadWithSource(TedTitle title, {String? sourceId}) async {
    String? source = sourceId;
    if (source == null && !title.ready) {
      final page = await _client.sources(title.media);
      if (!mounted) return;
      if (page.mapped) {
        if (!page.ready) throw const TedFailure('mapping_not_ready');
      } else {
        source = page.autoSelect ?? page.preferredSource ?? await chooseTedSource(context, page, client: _client);
        if (source == null || !mounted) return;
      }
    }
    final session = await _client.createSession(title.media, sourceId: source);
    await _downloads.add(title, session);
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Download added. Open Downloads to see progress.')));
    }
  }

  Future<void> _play(TedTitle title) => _playWithSource(title);

  Future<void> _playSelected(TedTitle title, String? sourceId, bool fromBeginning) =>
      _playWithSource(title, sourceId: sourceId, fromBeginning: fromBeginning, restoreSeasonSource: false);

  bool _playbackFlow = false;
  Future<void> _playWithSource(
    TedTitle title, {
    String? sourceId,
    bool fromBeginning = false,
    bool restoreSeasonSource = true,
  }) async {
    if (_playbackFlow) return;
    _playbackFlow = true;
    try {
      await _runPlayback(
        title,
        sourceId: sourceId,
        fromBeginning: fromBeginning,
        restoreSeasonSource: restoreSeasonSource,
      );
    } finally {
      _playbackFlow = false;
    }
  }

  Future<void> _runPlayback(
    TedTitle title, {
    String? sourceId,
    bool fromBeginning = false,
    bool restoreSeasonSource = true,
  }) async {
    if (_shutdown?.closing ?? false) return;
    appLogger.i('TED player flow: direct_replacement=${tedDirectNextReplacement && Platform.isMacOS}');
    var current = title;
    var continuing = false;
    TedNextPreparation? carried;
    TedNextDevicePreparation? carriedDevice;
    var replacementAllowed = true;
    final replacementOwner = Object();
    final flowEngines = _engines;
    final playerPage = TedPlayerPageController(Navigator.of(context));
    try {
      while (mounted && !playerPage.cancelled) {
        final isContinuation = continuing;
        String? source = sourceId;
        try {
          final scope = tedOfflineScope(_auth);
          final preference = continuing || !restoreSeasonSource || scope == null
              ? null
              : await widget.store.seasonSource(scope, current.media);
          if (!continuing && source == null && preference?.provider == 'stremio') {
            final page = await _client.stremioSources(current.media);
            source = page.preferredSource ?? preference!.match(page);
            if (!mounted) return;
            if (source == null && !current.ready) source = await chooseTedSource(context, page, client: _client);
            if (source == null && !current.ready) return;
          }
          if (!continuing && source == null && !current.ready) {
            final page = await _client.sources(current.media);
            if (!mounted) return;
            if (page.mapped) {
              if (!page.ready) throw const TedFailure('mapping_not_ready');
            } else {
              source = page.autoSelect ?? page.preferredSource ?? await chooseTedSource(context, page, client: _client);
              if (source == null || !mounted) return;
            }
          }
          if (continuing && _browseKey.currentState?.hasPlaybackEpisode(current.media) != true) return;
          final preparationAbort = Completer<void>();
          final client = _client, engines = _engines;
          final engineScope = tedOfflineScope(client.auth);
          if (engineScope == null) throw const TedFailure('sign_in_required');
          bool cancelled = false;
          unawaited(preparationAbort.future.then((_) => cancelled = true));
          Player? engine;
          var engineClaimed = false;
          Future<void> releaseUnusedEngine({bool retain = false}) async {
            if (!engineClaimed) return;
            engineClaimed = false;
            final unused = engine;
            if (unused != null) await engines.release(unused, retain: retain);
          }

          TedNextByteCache? cachedBytes;
          final sessionFuture = client
              .createSelectedSession(
                current.media,
                sourceId: source,
                fromBeginning: fromBeginning,
                abortTrigger: preparationAbort.future,
              )
              .then((session) async {
                if (cancelled ||
                    playerPage.cancelled ||
                    !replacementAllowed ||
                    !mounted ||
                    !identical(client, _client)) {
                  throw const TedFailure('sign_in_required');
                }
                final settings = prefs.SettingsService.instance;
                engine = await engines.acquire(
                  engineScope,
                  exo: settings.read(prefs.SettingsService.useExoPlayer),
                  hardware: settings.read(prefs.SettingsService.enableHardwareDecoding),
                );
                engineClaimed = true;
                if (cancelled ||
                    playerPage.cancelled ||
                    !replacementAllowed ||
                    !mounted ||
                    !identical(client, _client)) {
                  await releaseUnusedEngine();
                  throw const TedFailure('sign_in_required');
                }
                cachedBytes = carriedDevice?.take(session);
                _discardNext(carried, carriedDevice);
                carried = null;
                carriedDevice = null;
                return session;
              })
              .onError((Object error, StackTrace stack) async {
                replacementAllowed = false;
                if (isContinuation) playerPage.close();
                await engines.cancelReplacement(owner: replacementOwner);
                await releaseUnusedEngine(
                  retain:
                      isContinuation &&
                      mounted &&
                      identical(client, _client) &&
                      client.auth.signedIn &&
                      tedOfflineScope(client.auth) == engineScope,
                );
                Error.throwWithStackTrace(error, stack);
              });
          // Keep immediate authentication failures observed until the route's
          // FutureBuilder attaches, while still presenting that same error there.
          unawaited(sessionFuture.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
          if (!mounted ||
              playerPage.cancelled ||
              (_shutdown?.closing ?? false) ||
              continuing && _browseKey.currentState?.hasPlaybackEpisode(current.media) != true) {
            preparationAbort.complete();
            return;
          }
          final playingTitle = current;
          TedNextPreparation? nextPreparation;
          TedNextDevicePreparation? nextDevice;
          TedNextPreparation prepareNext(TedTitle target, TedPlaybackSession session) {
            _discardNext(nextPreparation, nextDevice);
            nextDevice = TedNextDevicePreparation(
              client,
              engines.cacheBudget,
              onEvicted: () => nextPreparation?.retryDeviceCache(),
            );
            final device = nextDevice!;
            nextPreparation = TedNextPreparation(
              client,
              target,
              session,
              strategy: prefs.SettingsService.instance.read(prefs.SettingsService.teddyNextEpisodeMatching),
              origin: client.sourceChoice(source),
              cache: device.preCache,
            );
            _nextWork.add(nextPreparation!);
            _nextDevices.add(device);
            return nextPreparation!;
          }

          bool preparedNext(TedTitle target) =>
              engine?.playerType == 'mpv' &&
              nextPreparation?.target.media == target.media &&
              nextPreparation?.serverReady == true;

          final result = await playerPage.show(
            isPrepared: preparedNext,
            builder: (_, pageEpisode) => TedPreparingPlayer(
              session: sessionFuture,
              metadata: TedPresentation(_client).item(playingTitle),
              onFailure: isContinuation ? pageEpisode.fail : null,
              player: (session) {
                engineClaimed = false;
                return TeddyPlayer(
                  client: client,
                  session: session,
                  player: engine,
                  nextCache: cachedBytes,
                  onExit: pageEpisode.exit,
                  onPlaybackFailure: isContinuation ? pageEpisode.fail : null,
                  releasePlayer: (player, retain) => engines.release(player, retain: retain),
                  canReplaceNext: tedDirectNextReplacement && Platform.isMacOS ? preparedNext : null,
                  retiringSourceId: engine == null ? null : engines.replacingSourceId(engine!),
                  releaseForReplacement: (player, sourceId) {
                    if (!replacementAllowed ||
                        !mounted ||
                        !identical(client, _client) ||
                        (_shutdown?.closing ?? false)) {
                      return engines.release(
                        player,
                        retain: mounted && identical(client, _client) && client.auth.signedIn,
                      );
                    }
                    return engines.releaseForReplacement(player, sourceId, owner: replacementOwner);
                  },
                  cancelReplacement: () => engines.cancelReplacement(owner: replacementOwner),
                  onPrefetchNext: (target) {
                    if (!identical(client, _client)) return;
                    if (nextPreparation?.target.media != target.media) prepareNext(target, session);
                  },
                  title: playingTitle.name,
                  metadata: TedPresentation(_client).item(playingTitle),
                  journal: widget.store,
                  episodeTargets: playingTitle.media.kind == 'episode'
                      ? client.adjacentEpisodes(playingTitle.media)
                      : null,
                  onEpisodeTransition: (target) async => _browseKey.currentState?.openPlaybackEpisode(target),
                );
              },
            ),
          );
          if (!mounted || result == null || result.action == TedPlayerAction.back || result.target == null) {
            preparationAbort.complete();
            unawaited(
              releaseUnusedEngine().catchError((Object _) {
                appLogger.w('TED player engine: phase=unused_retirement_failed');
              }),
            );
            _discardNext(nextPreparation, nextDevice);
            return;
          }
          final session = await sessionFuture;
          final work = nextPreparation?.target.media == result.target!.media
              ? nextPreparation!
              : prepareNext(result.target!, session);
          await work.serverPrepared;
          if (!mounted ||
              playerPage.cancelled ||
              _browseKey.currentState?.hasPlaybackEpisode(result.target!.media) != true) {
            _discardNext(nextPreparation, nextDevice);
            return;
          }
          if (!work.serverReady) {
            _discardNext(nextPreparation, nextDevice);
            return;
          }
          work.handoff();
          carried = work;
          carriedDevice = nextDevice;
          continuing = true;
          current = result.target!;
          sourceId = work.selected?.id;
          fromBeginning = false;
        } catch (_) {
          _discardNext(carried, carriedDevice);
          if (continuing && mounted) {
            return;
          }
          rethrow;
        }
      }
    } finally {
      replacementAllowed = false;
      playerPage.dispose();
      _discardNext(carried, carriedDevice);
      await flowEngines.cancelReplacement(owner: replacementOwner);
    }
  }

  @override
  void dispose() {
    if (_shutdown?.stopServices == _stopServices) _shutdown?.stopServices = null;
    unawaited(_logUploader?.close());
    _sync?.cancel();
    _discardNextWork();
    unawaited(_engines.close());
    _auth.close();
    _profiles.removeListener(_storageChanged);
    TedSystemActivity.instance.removeListener(_systemActivityChanged);
    _pictures.removeListener(_storageChanged);
    _pictures.dispose();
    _server.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  void _backToProfiles() {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _showProfiles = true);
  }

  @override
  Widget build(BuildContext context) {
    if (!_showProfiles && !_profiles.accessUnavailable && (_offlinePageDuringPlayback ?? _auth.offline.value)) {
      final owner = _auth;
      return TedCompatibilityPrompt(
        auth: owner,
        downloadRoot: widget.downloadRoot.path,
        child: TedBackScope(
          onBack: () {
            if (!_busy) unawaited(_work(() => _switchProfile()));
          },
          child: TedDownloadsScreen(
            downloads: _downloads,
            onProfiles: _busy ? null : () => _work(() => _switchProfile()),
            onLocalPlayback: (active) {
              if (mounted && identical(owner, _auth)) setState(() => _offlinePageDuringPlayback = active ? true : null);
            },
          ),
        ),
      );
    }
    Widget page = TedUserAvatarScope(client: _client, child: _buildPage(context));
    if (!_showProfiles && !_auth.signedIn) {
      page = TedBackScope(
        onBack: _backToProfiles,
        child: Focus(
          canRequestFocus: false,
          onKeyEvent: (_, event) => ModalRoute.of(context)?.isCurrent == true
              ? handleBackKeyAction(event, _backToProfiles)
              : KeyEventResult.ignored,
          child: page,
        ),
      );
    }
    return TedCompatibilityPrompt(auth: _auth, downloadRoot: widget.downloadRoot.path, child: page);
  }

  Widget _buildPage(BuildContext context) => Scaffold(
    appBar: _auth.signedIn && !_showProfiles
        ? null
        : TedAppBar(
            title: const Text('Teddy'),
            actions: [
              if (_auth.offlineServer != null)
                IconButton(
                  tooltip: 'Downloads',
                  icon: const Icon(Icons.download_outlined),
                  onPressed: () => Navigator.of(
                    context,
                  ).push<void>(MaterialPageRoute(builder: (_) => TedDownloadsScreen(downloads: _downloads))),
                ),
              if (_auth.offlineServer != null && !_auth.signedIn)
                TextButton(onPressed: _busy ? null : () => _work(_signOut), child: const Text('Sign out')),
              IconButton(tooltip: 'Settings', onPressed: _openSettings, icon: const Icon(Icons.settings_outlined)),
            ],
          ),
    body: _profiles.accessUnavailable
        ? TedSecureStorageRecovery(busy: _busy, onRetry: _retrySecureStorage)
        : _showProfiles
        ? _profileChooser()
        : _auth.signedIn
        ? Stack(
            children: [
              Positioned.fill(
                child: TedBrowseScreen(
                  key: _browseKey,
                  onLocalPlayback: (active) {
                    if (mounted) setState(() => _offlinePageDuringPlayback = active ? false : null);
                  },
                  refreshEpoch: _catalogEpoch,
                  client: _client,
                  downloads: _downloads,
                  onPlay: _play,
                  onDownload: _download,
                  onPlaySelection: _playSelected,
                  onDownloadSelection: _downloadSelected,
                  onDownloadSeries: (title) async {
                    final count = await chooseTedBulkDownloads(context, _downloads, show: title);
                    if (context.mounted && count != null && count > 0) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('$count episodes queued. Open Downloads to see progress.')),
                      );
                    }
                  },
                  onDownloadSeason: (title, season) async {
                    final count = await chooseTedBulkDownloads(context, _downloads, show: title, season: season);
                    if (context.mounted && count != null && count > 0) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('$count episodes queued. Open Downloads to see progress.')),
                      );
                    }
                  },
                  displayName: _auth.displayName ?? '',
                  profilePicture: _pictures[tedOfflineScope(_auth)],
                  onReload: () => _refreshPicture(force: true),
                  onSettings: _openSettings,
                  onLayoutRestart: _restartLayout,
                  onSwitchProfile: _busy ? null : () => _work(() => _switchProfile()),
                  onChangeServer: _busy ? null : () => _work(() => _switchProfile(changeServer: true)),
                  onSignOut: _busy ? null : () => _work(_signOut),
                ),
              ),
              if (_busy) const Positioned(top: 0, left: 0, right: 0, child: LinearProgressIndicator()),
              if (_error != null)
                Positioned(
                  bottom: 16,
                  left: 24,
                  right: 24,
                  child: Material(
                    color: Theme.of(context).colorScheme.errorContainer,
                    borderRadius: BorderRadius.circular(12),
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.onErrorContainer)),
                    ),
                  ),
                ),
            ],
          )
        : Column(
            children: [
              if (_busy) const LinearProgressIndicator(),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(24),
                  child: AutofillGroup(
                    child: Column(
                      children: [
                        FocusableTextField(
                          controller: _server,
                          enabled: !_serverReadOnly && !_busy,
                          autofocus: !_serverReadOnly,
                          tvTextInputAutoOpenBehavior: TvTextInputAutoOpenBehavior.never,
                          textInputAction: TextInputAction.next,
                          decoration: const InputDecoration(labelText: 'TED server', hintText: 'https://ted.example'),
                          keyboardType: TextInputType.url,
                          autocorrect: false,
                          enableSuggestions: false,
                        ),
                        const SizedBox(height: 16),
                        FocusableTextField(
                          controller: _username,
                          autofillHints: const [AutofillHints.username],
                          autofocus: _serverReadOnly,
                          tvTextInputAutoOpenBehavior: TvTextInputAutoOpenBehavior.never,
                          textInputAction: TextInputAction.next,
                          decoration: const InputDecoration(labelText: 'Username'),
                          autocorrect: false,
                        ),
                        const SizedBox(height: 16),
                        FocusableTextField(
                          controller: _password,
                          textInputAction: TextInputAction.done,
                          obscureText: true,
                          autocorrect: false,
                          enableSuggestions: false,
                          decoration: const InputDecoration(labelText: 'Password (if configured)'),
                          onSubmitted: (_) {
                            if (!_busy) unawaited(_login());
                          },
                        ),
                        const SizedBox(height: 24),
                        FilledButton(onPressed: _busy ? null : _login, child: const Text('Sign in')),
                        if (_savedProfiles.profiles.any((p) => !p.purging))
                          TextButton(onPressed: _busy ? null : _backToProfiles, child: const Text('Saved profiles')),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
  );
}

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import '../mpv/mpv.dart';
import '../mpv/player/player_native.dart';
import '../focus/transport_keys.dart';
import '../services/settings_service.dart';
import '../utils/app_logger.dart';
import 'ted_client.dart';
import 'ted_models.dart';
import 'ted_startup_trace.dart';
import 'ted_local_store.dart';
import 'ted_track_languages.dart';
import 'ted_media_transport.dart';
import 'ted_playback_diagnostics.dart';

/// Coordinates native controls, durable live/offline viewing and bounded
/// recovery of the same pinned playback session, without changing its source.
class TedPlayback extends ChangeNotifier {
  final TedClient client;
  final Player player;
  final TedPlaybackSession session;
  final Uri server;
  final int userId;
  final TedLocalStore? journal;
  final bool offline;
  final List<SubtitleTrack> localSubtitles;
  final TedMediaTransport? mediaTransport;
  final Future<void> Function(Player)? releasePlayer;
  final Future<void> Function(Player, int sourceId)? releaseForReplacement;
  final int? retiringSourceId;
  final String? scope;
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  final List<Map<String, dynamic>> _pending = [];
  Future<void> _reports = Future<void>.value();
  Future<void> _controls = Future<void>.value();
  Future<void>? _recovery;
  PlayerError? _recoveryError;
  bool _recoveringOpen = false;
  int _automaticRestarts = 0;
  Future<void>? _stop;
  Future<void>? _close;
  Future<void>? _transportClosing;
  Timer? _progress;
  Timer? _landingWatchdog;
  Timer? _pendingEnd;
  int _playheadGeneration = 0;
  int? _checkingEndGeneration;
  Duration _lastProgressPosition = Duration.zero;
  int _idleProgressTicks = 0;
  bool _closed = false;
  final Stopwatch _startup = Stopwatch();
  final Set<String> _startupPhases = {};
  int _landingMilestones = 0;
  final _nativeWarningCounts = <String, int>{};
  final Stopwatch _sinceAudioUnderrun = Stopwatch();
  final Stopwatch _bufferingWait = Stopwatch();
  bool? _lastBuffering;
  bool _detailedDiagnostics = tedStartupTraceEnabled;
  bool _startupReported = false;
  bool _ready = false;
  bool _nativeOpening = true, _queuedFileLoaded = false, _queuedRestart = false;
  int? _expectedNativeSource, _observedNativeSource;
  int? _replacementSource;
  bool _awaitingReplacementStart = false;
  bool _nativeStarted = false;
  int _pendingNativeDuration = 0;
  int? _pendingDurationSource;
  bool _stopping = false;
  bool _completionObserved = false;
  bool _stopRecorded = false;
  Duration _position = Duration.zero;
  // The timeline may show a requested seek before the decoder reaches it.
  // Durable viewing must retain the last confirmed position in that window.
  Duration _confirmedPosition = Duration.zero;
  Duration? _openingPosition;
  Duration? _seekTarget;
  final timelinePosition = ValueNotifier<Duration>(Duration.zero);
  int _sequence = 0;
  int _reconnectsWithoutFrame = 0;
  int _learnedDurationMs = 0;
  bool _startReported = false;
  bool _durationRejected = false;
  String? _trackSignature;
  late String _originalLanguage = session.originalLanguage;
  TedTrackLanguages _languages = const TedTrackLanguages();
  String? _audioId;
  String? _subtitleId;
  String? _secondarySubtitleId;
  double _rate = 1;
  bool _wantsToPlay = true;
  int _controlsPending = 0;
  int _pendingSeekRequests = 0;
  TedFailure? _playerFailure;
  TedFailure? _syncFailure;
  TedFailure? get failure => _syncFailure ?? (_recovery == null ? _playerFailure : null);

  /// Actual playback failures, independent of durable-report sync warnings.
  /// Recovery owns transient failures until its bounded attempts have ended.
  TedFailure? get playbackFailure => _recovery == null ? _playerFailure : null;
  bool get ready => _ready;
  bool get hasFirstFrame => _ready && _startupReported;
  bool get loading =>
      !_closed &&
      !_stopping &&
      _playerFailure == null &&
      (!_ready ||
          _pendingSeekRequests > 0 ||
          _openingPosition != null ||
          _seekTarget != null ||
          _recovery != null ||
          player.state.buffering);
  bool get controlsBusy => _controlsPending > 0 || _recovery != null;
  bool get wantsToPlay => _wantsToPlay;
  bool get completedNaturally => _completionObserved;
  int get positionMs => _position.inMilliseconds;
  int get durationMs => session.durationMs > 0 ? session.durationMs : _learnedDurationMs;
  List<SubtitleTrack> get sidecars => [
    for (final sub in session.subtitles)
      SubtitleTrack.uri(
        server.resolve(sub.path).toString(),
        title: sub.label.isEmpty ? sub.language : sub.label,
        language: sub.language,
        codec: sub.codec.isEmpty ? null : sub.codec,
      ),
  ];
  TedPlayback(
    this.client,
    this.player,
    this.session, {
    this.journal,
    this.offline = false,
    this.localSubtitles = const [],
    this.mediaTransport,
    this.releasePlayer,
    this.releaseForReplacement,
    this.retiringSourceId,
  }) : server = client.auth.offlineServer ?? client.auth.server!,
       userId = client.auth.offlineUserId ?? client.auth.userId!,
       scope = tedOfflineScope(client.auth);

  Future<void> open() async {
    if (_closed || _stopping) return;
    _awaitingReplacementStart = retiringSourceId != null;
    _subscriptions.add(
      player.streams.duration.listen((duration) {
        if (_stopping || _closed) return;
        if (!_ready || _nativeOpening) {
          if (_nativeStarted && duration > Duration.zero) {
            _pendingNativeDuration = duration.inMilliseconds.clamp(0, 604800000);
            _pendingDurationSource = _observedNativeSource;
          }
          return;
        }
        if (!_nativeMatches) return;
        if (_learnedDurationMs == 0 && duration.inMilliseconds > 0) {
          _learnedDurationMs = duration.inMilliseconds.clamp(0, 604800000);
        }
        _validateDuration();
        _reportStartWhenReady();
        if (!_closed) notifyListeners();
      }),
    );
    _subscriptions.add(
      player.streams.fileStarted.listen((_) {
        if (_closed || _stopping) return;
        _ready = false;
        _queuedFileLoaded = false;
        _queuedRestart = false;
        _observedNativeSource = null;
        _nativeStarted = true;
        _pendingNativeDuration = 0;
        _pendingDurationSource = null;
      }),
    );
    _subscriptions.add(
      player.streams.sourceStarted.listen((event) {
        _observedNativeSource = event.sourceId;
        if (event.sourceId != retiringSourceId) _awaitingReplacementStart = false;
      }),
    );
    _subscriptions.add(
      player.streams.position.listen((position) {
        if (!_ready || _stopping) return;
        // Reopening resets the native mirror before the requested start has
        // loaded. These transport zeros are not legitimate resume reports.
        // A time-pos notification can be an optimistic target or the last
        // demuxer timestamp at EOF. Only playback-restart confirms a landing.
        if (_pendingSeekRequests > 0 || _seekTarget != null || _openingPosition != null || player.state.completed) {
          return;
        }
        _position = position;
        _confirmedPosition = position;
        timelinePosition.value = position;
        notifyListeners();
      }),
    );
    _subscriptions.add(player.streams.fileLoaded.listen((_) => _nativeFileLoaded()));
    _subscriptions.add(
      player.streams.completed.listen((completed) {
        _pendingEnd?.cancel();
        if (completed && _ready && !_stopping && _recovery == null) {
          if (_seekTarget != null || _openingPosition != null) {
            // Give a transient seek EOF time to clear. If it persists, recover
            // the requested position instead of leaving a blank keep-open core.
            final generation = _playheadGeneration;
            _pendingEnd = Timer(const Duration(seconds: 1), () => unawaited(_checkEnd(generation)));
          } else {
            unawaited(_checkEnd(_playheadGeneration));
          }
        }
      }),
    );
    _subscriptions.add(
      player.streams.buffering.listen((buffering) {
        if (!_closed && !_stopping && buffering != _lastBuffering) {
          _lastBuffering = buffering;
          if (buffering) {
            _bufferingWait
              ..reset()
              ..start();
          }
          if (_detailedDiagnostics) {
            _diagnostic(buffering ? 'buffering_started' : 'buffering_ended');
          }
          if (!buffering) _bufferingWait.stop();
        }
        if (!_closed) notifyListeners();
      }),
    );
    _subscriptions.add(
      player.streams.playing.listen((_) {
        if (!_closed) notifyListeners();
      }),
    );
    _subscriptions.add(player.streams.playbackRestart.listen((_) => _nativeFrame()));
    _subscriptions.add(
      player.streams.tracks.listen((_) {
        if (!_closed && !_stopping) unawaited(_applyTracks());
        if (!_closed) notifyListeners();
      }),
    );
    _subscriptions.add(
      player.streams.log.listen((log) {
        if (_stopping || _closed || _awaitingReplacementStart) return;
        final warning = tedNativeWarning(log.prefix, log.text);
        if (warning != null) {
          final count = (_nativeWarningCounts[warning] ?? 0) + 1;
          _nativeWarningCounts[warning] = count;
          // First occurrence and logarithmic summaries retain burst size and
          // session identity without turning decoder failures into per-frame IO.
          if (count & (count - 1) == 0) _diagnostic('native_warning', code: warning, values: {'count': count});
          if (count == 1) unawaited(_nativeFailureSnapshot(warning));
        }
        // Log only the recognized MPV event with playback context. Native
        // messages can contain private URLs or headers.
        if (log.level == PlayerLogLevel.warn &&
            log.prefix == 'cplayer' &&
            log.text.trim() == 'Audio device underrun detected.' &&
            (!_sinceAudioUnderrun.isRunning || _sinceAudioUnderrun.elapsed >= const Duration(seconds: 30))) {
          _sinceAudioUnderrun
            ..reset()
            ..start();
          _diagnostic('audio_underrun', code: 'audio_device_underrun');
        }
        if (PlayerError.httpStatusFromLog(log.text) == 401 && _recovery == null) {
          _recoverInterrupted(refreshAccess: true, reason: 'http_401');
        }
      }),
    );
    _subscriptions.add(
      player.streams.error.listen((error) {
        if (_closed || _stopping || _awaitingReplacementStart) return;
        if (_recovery != null) {
          if (_recoveringOpen) _recoveryError = error;
          return;
        }
        _handlePlayerError(error);
      }),
    );
    _progress = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!_ready || _stopping || _closed || _playerFailure != null) return;
      _record('progress');
      if (!_wantsToPlay ||
          _controlsPending > 0 ||
          _pendingSeekRequests > 0 ||
          _seekTarget != null ||
          _openingPosition != null ||
          _recovery != null) {
        _idleProgressTicks = 0;
      } else if (_position != _lastProgressPosition) {
        _idleProgressTicks = 0;
      } else if (++_idleProgressTicks >= 2) {
        // A backend can leave a valid first frame and then stop producing any
        // progress without an error/EOF. Thirty seconds without movement while
        // playback is requested is a stalled session, never a completion.
        _recoverInterrupted();
      }
      _lastProgressPosition = _position;
    });
    try {
      // Upstream Android native players read settings during initialization.
      // The TED entry does not run Plezy's main/bootstrap, so own this prerequisite.
      _diagnostic('initializing');
      final settings = await SettingsService.getInstance();
      _detailedDiagnostics = tedStartupTraceEnabled || settings.read(SettingsService.enableDebugLogging);
      if (player.playerType == 'mpv' && _detailedDiagnostics) {
        appLogger.i('TED startup trace: enabled=true session=${session.id}');
        await player.setStartupTracing(true);
      }
      if (player.playerType == 'mpv') await player.configureSubtitleFonts();
      _diagnostic('configuring_decoder');
      final hardware = settings.read(SettingsService.enableHardwareDecoding);
      await player.setProperty(
        'hwdec',
        hardware
            ? switch (defaultTargetPlatform) {
                // auto-safe excludes direct MediaCodec and can pick the
                // copy-back decoder, defeating Android's native video plane.
                TargetPlatform.android => 'mediacodec',
                TargetPlatform.macOS => 'videotoolbox',
                _ => 'auto-safe',
              }
            : 'no',
      );
      if (player.playerType == 'mpv') {
        // Read-ahead capacity is independent of the threshold for resuming
        // after starvation. Keep the native cache budget and fill while playing.
        await player.setProperty('cache-pause-initial', 'no');
        await player.setProperty('cache-pause-wait', '0.5');
        if (!offline) {
          // The demuxer must keep filling its existing bounded cache even
          // when playback is paused, including immediately after startup.
          await player.setProperty('cache', 'yes');
          await player.setProperty('demuxer-hysteresis-secs', '0');
        }
      }
      if (journal != null && scope != null) _languages = await journal!.trackLanguages(scope!, session.media);
      if (_originalLanguage.isEmpty && !offline) unawaited(_loadOriginalLanguage());
      await _openAt(session.startPosition(rewindSeconds: settings.read(SettingsService.rewindOnResume)), play: true);
    } on TedFailure catch (error) {
      _playerFailure = error;
      _diagnostic('open_failed', code: error.code);
      if (_retryable(error)) _recoverInterrupted(reason: 'open_failed');
      if (!_closed) notifyListeners();
    } catch (_) {
      _playerFailure = const TedFailure('playback_failed');
      _diagnostic('open_failed', code: 'playback_failed');
      _recoverInterrupted(reason: 'open_failed');
      if (!_closed) notifyListeners();
    }
  }

  Future<void> _openAt(Duration position, {required bool play, bool seekRequested = false}) async {
    if (_closed || _stopping) return;
    _nativeOpening = true;
    _nativeStarted = false;
    _pendingNativeDuration = 0;
    _pendingDurationSource = null;
    _queuedFileLoaded = false;
    _queuedRestart = false;
    _seekTarget = seekRequested ? position : null;
    _openingPosition = position;
    _startup
      ..reset()
      ..start();
    _startupReported = false;
    _startupPhases.clear();
    _playheadGeneration++;
    _idleProgressTicks = 0;
    _pendingEnd?.cancel();
    _position = position;
    _diagnostic('open');
    timelinePosition.value = position;
    notifyListeners();
    if (offline) {
      if (journal == null || scope == null || tedOfflineScope(client.auth) != scope) {
        throw const TedFailure('sign_in_required');
      }
      _trackSignature = null;
      _startupPhase('load_dispatch');
      final source = await _replaceMedia(
        Media(session.mediaPath, start: position),
        play: play,
        externalSubtitles: localSubtitles,
      );
      _startupPhase('load_accepted', source: source);
      _watchLanding();
      _position = position;
      await player.setRate(_rate);
      _nativeOpened(source);
      return;
    }
    if (_closed || _stopping) return;
    if (client.auth.server != server || client.auth.userId != userId) {
      throw const TedFailure('sign_in_required');
    }
    final headers = await client.auth.headers();
    final uri = mediaTransport == null ? server.resolve(session.mediaPath) : await mediaTransport!.open();
    _startupPhase('transport_ready');
    if (_closed || _stopping) return;
    if (client.auth.server != server || client.auth.userId != userId) {
      throw const TedFailure('sign_in_required');
    }
    _trackSignature = null;
    _startupPhase('load_dispatch');
    final source = await _replaceMedia(
      Media(uri.toString(), headers: headers, start: position),
      play: play,
      externalSubtitles: sidecars,
    );
    _startupPhase('load_accepted', source: source);
    _watchLanding();
    _position = position;
    await player.setRate(_rate);
    _nativeOpened(source);
  }

  bool get _nativeMatches => _expectedNativeSource == null || _expectedNativeSource == _observedNativeSource;
  Future<int?> _replaceMedia(Media media, {required bool play, required List<SubtitleTrack> externalSubtitles}) async {
    final backend = player;
    final duration = session.durationMs > 0 ? Duration(milliseconds: session.durationMs) : null;
    if (backend is PlayerNative) {
      final container = session.containerTracks;
      final initial = container == null
          ? null
          : _languages.initialTracks(
              container,
              _originalLanguage,
              audioId: _audioId,
              subtitleId: _subtitleId,
              secondarySubtitleId: _secondarySubtitleId,
              externalSubtitles: externalSubtitles.isNotEmpty,
            );
      if (tedStartupTraceEnabled) {
        appLogger.i(
          'TED startup track: phase=initial_selection session=${session.id} '
          'metadata=${container != null} audio=${_safeCodec(initial?.audio?.id)} '
          'subtitle=${_safeCodec(initial?.subtitle?.id)} secondary=${_safeCodec(initial?.secondarySubtitle?.id)}',
        );
      }
      return backend.open(
        media,
        play: play,
        externalSubtitles: externalSubtitles,
        timelineDuration: duration,
        initialTracks: initial,
      );
    }
    await backend.open(media, play: play, externalSubtitles: externalSubtitles, timelineDuration: duration);
    return null;
  }

  void _nativeOpened(int? source) {
    _startupPhase('controls_ready', source: source);
    _expectedNativeSource = source;
    _nativeOpening = false;
    if (!_nativeMatches) return;
    if (_queuedFileLoaded) _nativeFileLoaded();
    if (_queuedRestart) _nativeFrame();
  }

  void _nativeFileLoaded() {
    if (_closed || _stopping) return;
    if (_nativeOpening) {
      _queuedFileLoaded = true;
      return;
    }
    if (!_nativeMatches) return;
    _queuedFileLoaded = false;
    _startupPhase('file_loaded', source: _observedNativeSource);
    if (!_ready) {
      _ready = true;
      if (_pendingNativeDuration > 0 &&
          (_expectedNativeSource == null || _pendingDurationSource == _expectedNativeSource)) {
        _learnedDurationMs = _pendingNativeDuration;
      } else if (session.durationMs > 0) {
        // A server-validated duration belongs to this session. The engine's
        // snapshot can still contain an outgoing file's duration here.
        _learnedDurationMs = session.durationMs;
      }
      _position = _openingPosition ?? Duration(milliseconds: session.resumeMs);
      _confirmedPosition = _position;
      _validateDuration();
      _reportStartWhenReady();
    }
    _playerFailure = _durationRejected ? const TedFailure('source_placeholder') : null;
    unawaited(_applyTracks());
    notifyListeners();
  }

  void _nativeFrame() {
    if (_closed || _stopping) return;
    if (_nativeOpening) {
      _queuedRestart = true;
      return;
    }
    if (!_nativeMatches || !_ready) return;
    _startupPhase('restart_received', source: _observedNativeSource);
    _queuedRestart = false;
    // A queued seek cannot be acknowledged by an outgoing frame.
    if (_pendingSeekRequests > 0 && _seekTarget == null && _openingPosition == null) return;
    _reconnectsWithoutFrame = 0;
    if (!_seekHasLanded()) return;
    final landedSeek = _seekTarget != null;
    if (!_startupReported && _startup.isRunning) {
      _startupReported = true;
      appLogger.i(
        'TED player ready: session=${session.id} offline=$offline elapsed_ms=${_startup.elapsedMilliseconds}',
      );
      _startup.stop();
    }
    _seekTarget = null;
    _openingPosition = null;
    _landingWatchdog?.cancel();
    _pendingEnd?.cancel();
    _capturePosition(decodedLanding: true);
    if (landedSeek) {
      _diagnostic('seek_landed');
      _record('progress');
    }
    _lastProgressPosition = _position;
    _idleProgressTicks = 0;
    if (_automaticRestarts > 0) _diagnostic('recovery_landed');
    if (!_closed) notifyListeners();
    if (player.state.completed) unawaited(_checkEnd(_playheadGeneration));
  }

  bool _capturePosition({bool decodedLanding = false}) {
    if (_seekTarget != null ||
        _openingPosition != null ||
        !decodedLanding && (_pendingSeekRequests > 0 || player.state.completed)) {
      return false;
    }
    final actual = player.decodedPosition;
    _position = actual;
    _confirmedPosition = actual;
    timelinePosition.value = actual;
    return true;
  }

  bool _seekHasLanded() {
    final target = _seekTarget ?? _openingPosition;
    return target == null || (player.decodedPosition - target).abs() <= const Duration(seconds: 2);
  }

  void _watchLanding() {
    _landingWatchdog?.cancel();
    if (_seekTarget == null && _openingPosition == null) return;
    final generation = _playheadGeneration;
    var lastBytes = _deliveredBytes;
    var lastMilestones = _landingMilestones;
    var lastDecoded = player.decodedPosition;
    var lastProgressTick = 0;
    // Keep the existing 15-second idle budget. Useful byte/native progress can
    // extend it, but a wrong landing or endlessly trickling source is bounded.
    _landingWatchdog = Timer.periodic(const Duration(seconds: 5), (timer) {
      if (_closed || _stopping || generation != _playheadGeneration || _recovery != null) {
        timer.cancel();
        return;
      }
      if (_seekTarget != null || _openingPosition != null) {
        final bytes = _deliveredBytes, milestones = _landingMilestones;
        final decoded = player.decodedPosition;
        final frameProgress =
            _nativeMatches &&
            !_nativeOpening &&
            player.state.hasRenderedFrame &&
            !player.state.completed &&
            decoded != lastDecoded;
        if (bytes > lastBytes || milestones != lastMilestones || frameProgress) lastProgressTick = timer.tick;
        lastBytes = bytes;
        lastMilestones = milestones;
        lastDecoded = decoded;
        final elapsedMs = timer.tick * 5000, idleMs = (timer.tick - lastProgressTick) * 5000;
        final timedOut = idleMs >= 15000 || elapsedMs >= 60000;
        _diagnostic(
          timedOut ? 'landing_timeout' : 'landing_wait',
          code: timedOut ? (elapsedMs >= 60000 ? 'landing_deadline' : 'landing_idle') : null,
          targetMs: (_seekTarget ?? _openingPosition)?.inMilliseconds,
          values: {
            'elapsed_ms': elapsedMs,
            'idle_ms': idleMs,
            'delivered_bytes': bytes,
            'native_milestones': milestones,
          },
        );
        if (timedOut) {
          timer.cancel();
          _recoverInterrupted();
        }
      } else {
        timer.cancel();
      }
    });
  }

  int get _deliveredBytes =>
      mediaTransport is TedMediaProgress ? (mediaTransport as TedMediaProgress).deliveredBytes : 0;

  bool _retryable(TedFailure failure) => const {
    'unavailable',
    'rd_unavailable',
    'source_unavailable',
    'source_preparation_unavailable',
    'playback_failed',
    'playback_interrupted',
  }.contains(failure.code);

  void _diagnostic(
    String phase, {
    String? code,
    int? httpStatus,
    int? targetMs,
    String? reason,
    Map<String, int> values = const {},
  }) {
    final message =
        'TED playback: phase=$phase backend=${player.playerType} media=${session.media.kind}/${session.media.id} '
        'session=${session.id} position_ms=$positionMs attempt=$_automaticRestarts '
        'code=${code ?? "none"} http_status=${httpStatus ?? 0} duration_ms=$durationMs queued_seeks=$_pendingSeekRequests '
        'confirmed_ms=${_confirmedPosition.inMilliseconds} decoded_ms=${player.decodedPosition.inMilliseconds} '
        'opening_ms=${_openingPosition?.inMilliseconds ?? -1} seek_ms=${_seekTarget?.inMilliseconds ?? -1} '
        'buffering=${player.state.buffering ? 1 : 0} buffering_ms=${_bufferingWait.elapsedMilliseconds} '
        'playing=${player.state.playing ? 1 : 0} ready=${_ready ? 1 : 0} native_opening=${_nativeOpening ? 1 : 0} '
        'expected_source=${_expectedNativeSource ?? -1} observed_source=${_observedNativeSource ?? -1} generation=$_playheadGeneration'
        '${targetMs == null ? "" : " target_ms=$targetMs"}'
        '${reason == null ? "" : " reason=$reason"}'
        '${values.entries.map((e) => " ${e.key}=${e.value}").join()}';
    if (code == null) {
      appLogger.i(message);
    } else {
      appLogger.w(message);
    }
  }

  // Fixed call-site phases, once per open and only until the first landed
  // frame. No native property queries or media/provider data in these logs.
  void _startupPhase(String phase, {int? source}) {
    if (!_startup.isRunning || _startupReported || _closed || _stopping || !_startupPhases.add(phase)) return;
    if (phase == 'file_loaded' || phase == 'restart_received') _landingMilestones++;
    appLogger.i(
      'TED startup: phase=$phase session=${session.id} backend=${player.playerType} '
      'elapsed_ms=${_startup.elapsedMilliseconds}${source == null ? "" : " source=$source"}',
    );
  }

  Future<void> _nativeFailureSnapshot(String code) async {
    final generation = _playheadGeneration, source = _observedNativeSource;
    final names = ['video-format', 'audio-codec-name', 'hwdec-current', 'audio-pts', 'demuxer-cache-duration'];
    final values = await Future.wait(
      names.map((name) async {
        try {
          return await player.getProperty(name).timeout(const Duration(seconds: 1));
        } catch (_) {
          return null;
        }
      }),
    );
    if (_closed || _stopping || generation != _playheadGeneration || source != _observedNativeSource) return;
    String known(String? value, Set<String> choices) => choices.contains(value) ? value! : 'unknown';
    final video = known(values[0], {'hevc', 'h264', 'av1', 'vp9', 'vp8', 'mpeg2video', 'mpeg4'});
    final audio = known(values[1], {
      'aac',
      'ac3',
      'eac3',
      'dts',
      'truehd',
      'flac',
      'opus',
      'vorbis',
      'mp3',
      'pcm_s16le',
    });
    final hwdec = known(values[2], {
      'no',
      'videotoolbox',
      'videotoolbox-copy',
      'mediacodec',
      'mediacodec-copy',
      'd3d11va',
      'd3d11va-copy',
      'dxva2',
      'vaapi',
      'nvdec',
      'vdpau',
    });
    int millis(String? value) {
      final number = double.tryParse(value ?? '');
      return number != null && number.isFinite && number >= 0 && number <= 604800 ? (number * 1000).round() : -1;
    }

    appLogger.w(
      'TED playback: phase=native_warning_state session=${session.id} code=$code backend=${player.playerType} '
      'generation=$generation source=${source ?? -1} position_ms=$positionMs '
      'video_codec=$video audio_codec=$audio hwdec=$hwdec audio_pts_ms=${millis(values[3])} '
      'cache_duration_ms=${millis(values[4])}',
    );
  }

  void _handlePlayerError(PlayerError error) {
    final status = PlayerError.httpStatusFromLog(error.message);
    _diagnostic('player_error', code: 'playback_failed', httpStatus: status);
    if (status == 409 || status == 422) {
      _pendingEnd?.cancel();
      _landingWatchdog?.cancel();
      _playerFailure = TedFailure(status == 409 ? 'source_selection_required' : 'source_unsupported');
      notifyListeners();
      return;
    }
    _recoverInterrupted(refreshAccess: status == 401, reason: status == 401 ? 'http_401' : 'player_error');
  }

  void _recoverInterrupted({bool refreshAccess = false, String reason = 'interrupted'}) {
    if (_closed || _stopping || _recovery != null) return;
    if (_playerFailure != null && !_retryable(_playerFailure!)) return;
    _pendingEnd?.cancel();
    _landingWatchdog?.cancel();
    if (!_durationRejected && _automaticRestarts < 3) {
      _automaticRestarts++;
      _diagnostic('recovery_started', code: reason);
      unawaited(reconnect(refreshAccess: refreshAccess).catchError((Object _) {}));
    } else {
      _playerFailure = _durationRejected
          ? const TedFailure('source_placeholder')
          : TedFailure(reason == 'interrupted' ? 'playback_interrupted' : 'playback_failed');
      _diagnostic('recovery_exhausted', code: _playerFailure!.code);
      notifyListeners();
    }
  }

  Future<void> _checkEnd(int generation) async {
    if (_checkingEndGeneration == generation ||
        _closed ||
        _stopping ||
        _playerFailure != null ||
        _durationRejected ||
        _recovery != null ||
        _pendingSeekRequests > 0 ||
        generation != _playheadGeneration) {
      return;
    }
    _checkingEndGeneration = generation;
    try {
      // Observer notifications can lag the actual decoder, particularly while
      // opening/seeking. Read current EOF/seeking rather than trusting a queued
      // flag. ExoPlayer exposes its terminal state through the same properties.
      final values = await Future.wait([
        player.getProperty('eof-reached'),
        player.getProperty('seeking'),
        player.getProperty('time-pos'),
        player.getProperty('duration'),
      ]);
      if (_closed || _stopping || _recovery != null || _pendingSeekRequests > 0 || generation != _playheadGeneration) {
        return;
      }
      int flag(String? value) => value == 'yes' || value == 'true'
          ? 1
          : value == 'no' || value == 'false'
          ? 0
          : -1;
      int milliseconds(String? value) {
        final parsed = double.tryParse(value ?? '');
        return parsed != null && parsed.isFinite && parsed >= 0 && parsed <= 604800 ? (parsed * 1000).round() : -1;
      }

      _diagnostic(
        'eof_state',
        values: {
          'native_eof': flag(values[0]),
          'native_seeking': flag(values[1]),
          'native_position_ms': milliseconds(values[2]),
          'native_duration_ms': milliseconds(values[3]),
          'expected_duration_ms': session.expectedDurationMs,
          'learned_duration_ms': _learnedDurationMs,
          'rendered': player.state.hasRenderedFrame ? 1 : 0,
        },
      );
      if (values[0] != 'yes' && values[0] != 'true' || values[1] == 'yes' || values[1] == 'true') return;
      if (_seekTarget != null || _openingPosition != null || !player.state.hasRenderedFrame) {
        _recoverInterrupted();
        return;
      }
      if (player.state.buffering) return;
      final nativePosition = double.tryParse(values[2] ?? '');
      if (nativePosition == null || !nativePosition.isFinite || nativePosition < 0 || nativePosition > 604800) return;
      final endPosition = Duration(milliseconds: (nativePosition * 1000).round());
      // A demuxer/HTTP failure may expose the end timestamp without decoding
      // there. It is not permission to replace retained viewing or pop the
      // route. Require the EOF read to agree with the observed playhead.
      if ((endPosition - _confirmedPosition).abs() > const Duration(seconds: 2)) {
        _position = _confirmedPosition;
        _diagnostic('eof_rejected', code: 'playhead_mismatch', targetMs: endPosition.inMilliseconds);
        _record('progress');
        _recoverInterrupted(reason: 'unexpected_eof');
        return;
      }
      _position = endPosition;
      final nativeDuration = double.tryParse(values[3] ?? '');
      if (durationMs == 0 && nativeDuration != null && nativeDuration.isFinite && nativeDuration > 0) {
        _learnedDurationMs = (nativeDuration * 1000).round().clamp(0, 604800000);
      }
      _validateDuration();
      if (_durationRejected || session.expectedDurationMs > 0 && _learnedDurationMs == 0) return;
      if (durationMs <= 0 && _position <= Duration.zero) return;
      if (durationMs > 0 && durationMs - _position.inMilliseconds > 2000) {
        _diagnostic(
          'eof_rejected',
          code: 'before_duration',
          values: {'remaining_ms': durationMs - _position.inMilliseconds},
        );
        _record('progress');
        _recoverInterrupted();
        return;
      }
      _diagnostic('eof_confirmed');
      _completionObserved = true;
      unawaited(stop(naturalEof: true).catchError((Object _) {}));
    } catch (_) {
      // An unreadable native state is not evidence of completion. A pending
      // load/seek still has its bounded landing watchdog.
      if (!_closed && !_stopping) _diagnostic('eof_state_failed', code: 'native_state_unavailable');
    } finally {
      if (_checkingEndGeneration == generation) _checkingEndGeneration = null;
    }
  }

  Future<void> _loadOriginalLanguage() async {
    try {
      final language = await client.originalLanguage(
        session.media,
        current: () => !_closed && !_stopping && tedOfflineScope(client.auth) == scope,
      );
      if (_closed || _stopping || tedOfflineScope(client.auth) != scope || language.isEmpty) return;
      _originalLanguage = language;
      _trackSignature = null;
      await _applyTracks();
    } catch (_) {
      /* Playback can use English/default while metadata is unavailable. */
    }
  }

  Future<void> _applyTracks() async {
    _startupPhase('tracks_queued');
    await _control(() async {
      await _applyCurrentTracks();
    });
  }

  Future<void> _applyCurrentTracks() async {
    final tracks = player.state.tracks;
    if (_closed || _stopping || tracks.audio.isEmpty && tracks.subtitle.isEmpty) return;
    final signature =
        '$_originalLanguage|${_languages.audio}|${_languages.subtitle}|${tracks.audio.map((t) => '${t.id}:${t.language}').join(',')}|${tracks.subtitle.map((t) => '${t.id}:${t.language}').join(',')}';
    if (_trackSignature == signature) return;
    _startupPhase('tracks_begin');
    final audio = _languages.audioTrack(tracks.audio, _originalLanguage, selectedId: _audioId);
    final subtitle = _languages.subtitleTrack(tracks.subtitle, selectedId: _subtitleId);
    appLogger.i(
      'TED subtitles: backend=${player.playerType} session=${session.id} '
      'available=${tracks.subtitle.length} selected=${_safeCodec(subtitle.id)} '
      'language=${tedLanguage(subtitle.language)} codec=${_safeCodec(subtitle.codec)}',
    );
    if (tedStartupTraceEnabled) {
      appLogger.i(
        'TED startup track: phase=audio_request session=${session.id} '
        'track=${_safeCodec(audio.id)} language=${tedLanguage(audio.language)} codec=${_safeCodec(audio.codec)}',
      );
    }
    await player.selectAudioTrack(audio);
    if (tedStartupTraceEnabled) {
      appLogger.i('TED startup track: phase=audio_accepted session=${session.id} track=${_safeCodec(audio.id)}');
    }
    _startupPhase('audio_selected');
    if (!_closed && !_stopping) await player.selectSubtitleTrack(subtitle);
    _startupPhase('subtitles_selected');
    if (!_closed && !_stopping && player.supportsSecondarySubtitles && _secondarySubtitleId != null) {
      final secondary = [SubtitleTrack.off, ...tracks.subtitle].where((t) => t.id == _secondarySubtitleId).firstOrNull;
      if (secondary != null) await player.selectSecondarySubtitleTrack(secondary);
    }
    _trackSignature = signature;
  }

  String _safeCodec(String? value) =>
      value != null && RegExp(r'^[a-zA-Z0-9_-]{1,32}$').hasMatch(value) ? value : 'unknown';

  // Native control requests may reopen the HTTP stream. Keep track switches,
  // seeks and access recovery ordered, and contain rejected native commands.
  Future<void> _control(
    Future<void> Function() work, {
    String failureCode = 'playback_failed',
    bool clearTrackFailure = false,
    bool recoverOnFailure = false,
  }) async {
    if (_closed || _stopping) return;
    _controlsPending++;
    notifyListeners();
    final operation = _controls.then((_) async {
      if (_closed || _stopping) return;
      final priorFailure = _playerFailure;
      try {
        await work();
        if (clearTrackFailure && priorFailure?.code == 'track_unavailable' && identical(_playerFailure, priorFailure)) {
          _playerFailure = null;
        }
      } on TedFailure catch (error) {
        _playerFailure = error;
        _diagnostic('control_failed', code: error.code);
        if (recoverOnFailure && _retryable(error)) _recoverInterrupted(reason: 'control_failed');
      } catch (_) {
        _playerFailure = TedFailure(failureCode);
        _diagnostic('control_failed', code: failureCode);
        if (recoverOnFailure && _retryable(_playerFailure!)) _recoverInterrupted(reason: 'control_failed');
      }
    });
    _controls = operation;
    try {
      await operation;
    } finally {
      _controlsPending--;
      if (!_closed) notifyListeners();
    }
  }

  Future<bool> _ensurePlaybackScope() async {
    if (offline) {
      if (tedOfflineScope(client.auth) != scope) throw const TedFailure('sign_in_required');
      return !_closed && !_stopping;
    }
    // The media transport owns rotating headers and byte-range recovery.
    // Native controls retain the decoder and its read-ahead cache.
    if (client.auth.server != server || client.auth.userId != userId || !client.auth.signedIn) {
      throw const TedFailure('sign_in_required');
    }
    return !_closed && !_stopping;
  }

  Future<void> selectAudioTrack(AudioTrack track) => _control(
    () async {
      if (![AudioTrack.auto, ...player.state.tracks.audio].any((candidate) => candidate.id == track.id)) {
        throw const TedFailure('track_unavailable');
      }
      _audioId = track.id;
      if (await _ensurePlaybackScope()) {
        await player.selectAudioTrack(track);
        await _rememberLanguage(track.language, audio: true);
      }
    },
    failureCode: 'track_unavailable',
    clearTrackFailure: true,
  );

  Future<void> selectSubtitleTrack(SubtitleTrack track) => _control(
    () async {
      if (![
        SubtitleTrack.off,
        SubtitleTrack.auto,
        ...player.state.tracks.subtitle,
      ].any((candidate) => candidate.id == track.id)) {
        throw const TedFailure('track_unavailable');
      }
      _subtitleId = track.id;
      appLogger.i(
        'TED subtitles selected: backend=${player.playerType} session=${session.id} '
        'selected=${_safeCodec(track.id)} language=${tedLanguage(track.language)} codec=${_safeCodec(track.codec)}',
      );
      if (await _ensurePlaybackScope()) {
        await player.selectSubtitleTrack(track);
        await _rememberLanguage(track.language, audio: false);
      }
    },
    failureCode: 'track_unavailable',
    clearTrackFailure: true,
  );

  Future<void> _rememberLanguage(String? language, {required bool audio}) async {
    final normalized = tedLanguage(language);
    if (normalized.isEmpty) return;
    _languages = TedTrackLanguages(
      audio: audio ? normalized : _languages.audio,
      subtitle: audio ? _languages.subtitle : normalized,
    );
    if (journal != null && scope != null && tedOfflineScope(client.auth) == scope) {
      await journal!.rememberTrackLanguage(scope!, session.media, normalized, audio: audio);
    }
  }

  Future<void> selectSecondarySubtitleTrack(SubtitleTrack track) => _control(
    () async {
      if (!player.supportsSecondarySubtitles ||
          ![SubtitleTrack.off, ...player.state.tracks.subtitle].any((t) => t.id == track.id)) {
        throw const TedFailure('track_unavailable');
      }
      _secondarySubtitleId = track.id;
      if (await _ensurePlaybackScope()) await player.selectSecondarySubtitleTrack(track);
    },
    failureCode: 'track_unavailable',
    clearTrackFailure: true,
  );

  Future<void> setRate(double rate) => _control(() async {
    if (!rate.isFinite || rate < 0.25 || rate > 4) throw const TedFailure('playback_failed');
    if (await _ensurePlaybackScope()) {
      await player.setRate(rate);
      _rate = rate;
    }
  });

  Future<void> playOrPause() => transport(TransportCommand.toggle);
  Future<void> transport(TransportCommand command) => _control(() async {
    final wasPlaying = _wantsToPlay;
    _wantsToPlay = switch (command) {
      TransportCommand.play => true,
      TransportCommand.pause => false,
      TransportCommand.toggle => !_wantsToPlay,
    };
    _idleProgressTicks = 0;
    _lastProgressPosition = _position;
    if (await _ensurePlaybackScope()) {
      if (_wantsToPlay) {
        if (!wasPlaying) mediaTransport?.resume();
        await player.play();
      } else {
        await player.pause();
      }
    }
  }, recoverOnFailure: true);

  Future<void> seek(Duration position) async {
    if (_closed || _stopping) return;
    _capturePosition();
    _pendingSeekRequests++;
    _playheadGeneration++;
    _pendingEnd?.cancel();
    try {
      await _control(() async {
        position = Duration(milliseconds: position.inMilliseconds.clamp(0, durationMs > 0 ? durationMs : 604800000));
        if (await _ensurePlaybackScope()) {
          // A native decoder crash cannot execute stop(). Commit the observed
          // offset before entering the seek, without waiting on network delivery.
          if (_ready) {
            _record('progress');
            if (journal != null) await flush();
          }
          if (!await _ensurePlaybackScope()) return;
          _diagnostic('seek_requested', targetMs: position.inMilliseconds);
          _position = position;
          _openingPosition = position;
          _seekTarget = position;
          _playheadGeneration++;
          _pendingEnd?.cancel();
          _watchLanding();
          timelinePosition.value = position;
          notifyListeners();
          try {
            await player.seek(position);
          } catch (_) {
            // A rejected command may leave a reset/transient native timestamp.
            // Keep the confirmed checkpoint and let a decoded landing or the
            // bounded recovery watchdog establish the playhead again.
            _diagnostic('seek_failed', code: 'playback_failed', targetMs: position.inMilliseconds);
            rethrow;
          }
        }
      }, recoverOnFailure: true);
    } finally {
      _pendingSeekRequests--;
      if (!_closed) notifyListeners();
      if (!_closed && !_stopping && _pendingSeekRequests == 0 && player.state.completed) {
        unawaited(_checkEnd(_playheadGeneration));
      }
    }
  }

  Future<void> reconnect({bool refreshAccess = false}) {
    if (_recovery != null) return _recovery!;
    if (_closed || _stopping) return Future<void>.value();
    if (_reconnectsWithoutFrame++ >= 3) {
      _playerFailure = const TedFailure('playback_failed');
      notifyListeners();
      return Future<void>.value();
    }
    _playerFailure = null;
    _recoveryError = null;
    late final Future<void> operation;
    operation =
        _control(() async {
          if (!offline) {
            if (refreshAccess) {
              await client.auth.refresh();
            } else {
              await client.auth.headers();
            }
          }
          if (!_closed && !_stopping) {
            if (player.currentPosition > Duration.zero || _position == Duration.zero) _capturePosition();
            final offset = _seekTarget ?? _openingPosition ?? _position;
            _recoveringOpen = true;
            await _openAt(offset, play: _wantsToPlay, seekRequested: _seekTarget != null);
          }
        }).whenComplete(() {
          _recoveringOpen = false;
          if (identical(_recovery, operation)) {
            _recovery = null;
            final error = _recoveryError;
            _recoveryError = null;
            if (!_closed && !_stopping) {
              if (error != null) {
                _handlePlayerError(error);
              } else if (_playerFailure != null && _retryable(_playerFailure!)) {
                _recoverInterrupted(reason: 'reopen_failed');
              }
            }
            if (!_closed) notifyListeners();
          }
        });
    _recovery = operation;
    return operation;
  }

  void _record(String kind, {bool naturalEof = false}) {
    _validateDuration();
    if (_durationRejected || session.expectedDurationMs > 0 && _learnedDurationMs == 0) return;
    if (kind != 'start' && !naturalEof) _capturePosition();
    if (journal == null && _pending.length >= 100) {
      _syncFailure = const TedFailure('unavailable');
      if (!_closed) notifyListeners();
      return;
    }
    final observed = _seekTarget != null || _openingPosition != null ? _confirmedPosition : _position;
    final position = observed.inMilliseconds.clamp(0, durationMs > 0 ? durationMs : 604800000);
    _pending.add({
      'id': const Uuid().v4(),
      'session_id': session.id,
      'sequence': ++_sequence,
      'media': session.media.toJson(),
      'kind': kind,
      'position_ms': position,
      'duration_ms': durationMs,
      'observed_at': DateTime.now().toUtc().toIso8601String(),
      'origin': offline ? 'offline' : 'live',
      'natural_eof': naturalEof,
    });
    unawaited(flush().catchError((Object _) {}));
  }

  void _validateDuration() {
    final actual = _learnedDurationMs;
    if (actual > 0 && session.expectedDurationMs > 0 && actual * 10 <= session.expectedDurationMs * 3) {
      _durationRejected = true;
      _completionObserved = false;
      _playerFailure = const TedFailure('source_placeholder');
    }
  }

  void _reportStartWhenReady() {
    if (!_ready ||
        _startReported ||
        _closed ||
        _stopping ||
        _durationRejected ||
        session.expectedDurationMs > 0 && _learnedDurationMs == 0) {
      return;
    }
    _startReported = true;
    _record('start');
  }

  Future<void> flush() {
    final next = _reports.then((_) async {
      while (_pending.isNotEmpty) {
        if (journal != null) {
          if (scope == null || tedOfflineScope(client.auth) != scope) throw const TedFailure('sign_in_required');
          await journal!.record(scope!, session, _pending.first, offline: offline);
          _pending.removeAt(0);
          continue;
        }
        if (client.auth.server != server || client.auth.userId != userId) {
          throw const TedFailure('sign_in_required');
        }
        final batch = _pending.take(20).toList();
        await client.events(batch);
        _pending.removeRange(0, batch.length);
      }
      _syncFailure = null;
      if (journal != null && scope != null && client.auth.signedIn && !client.auth.offline.value) {
        unawaited(
          journal!
              .flush(client, scope!, foregroundOnly: offline)
              .then(
                (_) {
                  _syncFailure = null;
                  if (!_closed) notifyListeners();
                },
                onError: (Object error) {
                  if (offline) return; // Already journaled. The Downloads page shows pending reports.
                  _syncFailure = const TedFailure('sync_pending');
                  if (!_closed) notifyListeners();
                },
              ),
        );
      }
      if (!_closed) notifyListeners();
    });
    _reports = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next.catchError((Object error) {
      final failure = error is TedFailure ? error : const TedFailure('unavailable');
      _syncFailure = failure;
      if (!_closed) notifyListeners();
      throw failure;
    });
  }

  bool armDirectReplacement() {
    if (releaseForReplacement == null ||
        player.playerType != 'mpv' ||
        offline ||
        _closed ||
        _stopping ||
        !hasFirstFrame ||
        _playerFailure != null ||
        _recovery != null ||
        _nativeOpening ||
        !_nativeMatches ||
        _expectedNativeSource == null) {
      return false;
    }
    _replacementSource = _expectedNativeSource;
    return true;
  }

  void cancelDirectReplacement() {
    _replacementSource = null;
    if (_stopping && _close == null) _closeTransport();
  }

  void _closeTransport() {
    _transportClosing ??= mediaTransport?.close().catchError((Object _) {
      _diagnostic('transport_close_failed', code: 'unavailable');
    });
  }

  Future<void> stop({bool naturalEof = false, bool markWatched = false}) {
    if (_stop != null) return _stop!;
    _progress?.cancel();
    _landingWatchdog?.cancel();
    _pendingEnd?.cancel();
    if (!_stopping) {
      _stopping = true;
      _wantsToPlay = false;
      if (_replacementSource == null) _closeTransport();
    }
    _stop =
        (() async {
          await _controls;
          if (_ready && !_stopRecorded) {
            _stopRecorded = true;
            _record(
              markWatched && session.media.playable ? 'complete' : 'stop',
              naturalEof: !markWatched && (naturalEof || _completionObserved),
            );
          }
          // Persist before any native pause/teardown that might fail or hang.
          await flush();
          _diagnostic('stop_saved');
          // A decoder that already failed can reject pause. The route may
          // still leave once its exact stop report is safely persisted/sent.
          try {
            await player.pause();
          } catch (_) {
            cancelDirectReplacement();
            /* disposal stops the failed core */
          }
        })().catchError((Object error) {
          _stop = null;
          throw error;
        });
    return _stop!;
  }

  Future<void> closePlayer() => _close ??= _closePlayer();

  Future<void> _closePlayer() async {
    // Also cover forced route removal; normal Back already saved the stop.
    try {
      await stop();
    } catch (_) {
      _diagnostic('stop_save_failed', code: 'sync_pending');
    }
    _closed = true;
    _diagnostic('disposing');
    _progress?.cancel();
    _landingWatchdog?.cancel();
    _pendingEnd?.cancel();
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    await _controls;
    final source = _replacementSource;
    if (source != null && releaseForReplacement != null) {
      _diagnostic('awaiting_replacement');
      try {
        await releaseForReplacement!(player, source);
      } finally {
        _closeTransport();
        await _transportClosing;
      }
    } else {
      _diagnostic('disposing_native');
      await Future.wait([releasePlayer == null ? player.dispose() : releasePlayer!(player), ?_transportClosing]);
    }
    _diagnostic('disposed');
    timelinePosition.dispose();
    dispose();
  }
}

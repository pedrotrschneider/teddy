import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../utils/app_logger.dart';
import 'ted_version.dart';

const teddyUpdateRetention = Duration(hours: 24);
const teddyUpdateCleanupInterval = Duration(hours: 6);
const _ownerFile = 'teddy-update.json';
const _lockFile = 'update.lock';
final _packageName = RegExp(
  r'^Teddy-\d+\.\d+\.\d+(?:-rc\d+)?-(?:android-universal\.apk|macos-universal\.zip|windows-x64\.zip|linux-(?:x64|arm64)\.tar\.gz)(?:\.tar)?$',
);

/// Both preparation and cleanup resolve the same platform-specific staging root.
Future<({Directory parent, String? target})?> teddyUpdateLocation() async {
  if (Platform.isAndroid) {
    return (parent: Directory(p.join((await getTemporaryDirectory()).path, 'teddy-updates')), target: null);
  }
  if (!Platform.isMacOS && !Platform.isWindows && !Platform.isLinux) return null;
  final executable = await File(Platform.resolvedExecutable).resolveSymbolicLinks();
  final target = Platform.isMacOS ? p.dirname(p.dirname(p.dirname(executable))) : p.dirname(executable);
  final valid = Platform.isMacOS
      ? p.basename(target).endsWith('.app') && p.basename(executable) == 'Teddy'
      : await File(p.join(target, Platform.isWindows ? 'Teddy.exe' : 'Teddy')).exists();
  if (!valid || p.dirname(target) == target) return null;
  return (parent: Directory(p.dirname(target)), target: target);
}

/// A held file lock fences other processes; the set also fences this process
/// because POSIX file locks are process-scoped, rather than handle-scoped.
class TeddyUpdateStage {
  static final _held = <String>{};
  final Directory directory;
  final RandomAccessFile _lock;
  Future<void>? _closing;
  TeddyUpdateStage._(this.directory, this._lock);

  static Future<TeddyUpdateStage> create(Directory parent, String archive) async {
    if (!_packageName.hasMatch(archive) || archive.endsWith('.tar')) {
      throw ArgumentError('Invalid update package name');
    }
    final directory = await parent.createTemp('.teddy-update-');
    TeddyUpdateStage? stage;
    try {
      stage = await acquire(directory);
      if (stage == null) throw const FileSystemException('Update stage is locked');
      await File(
        p.join(directory.path, _ownerFile),
      ).writeAsString(jsonEncode({'product': 'Teddy', 'format': 1, 'archive': archive}), flush: true);
      return stage;
    } catch (_) {
      await stage?.close();
      await directory.delete(recursive: true);
      rethrow;
    }
  }

  static Future<TeddyUpdateStage?> acquire(Directory directory) async {
    final canonical = await directory.resolveSymbolicLinks();
    if (!_held.add(canonical)) return null;
    RandomAccessFile? handle;
    var acquired = false;
    try {
      final lockPath = p.join(canonical, _lockFile);
      final type = await FileSystemEntity.type(lockPath, followLinks: false);
      if (type != FileSystemEntityType.notFound && type != FileSystemEntityType.file) return null;
      handle = await File(lockPath).open(mode: FileMode.append);
      try {
        await handle.lock(FileLock.exclusive, 0, 1);
      } on FileSystemException {
        return null; // Another Teddy process may be preparing this stage.
      }
      acquired = true;
      return TeddyUpdateStage._(Directory(canonical), handle);
    } finally {
      if (!acquired) {
        await handle?.close();
        _held.remove(canonical);
      }
    }
  }

  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    try {
      await _lock.close();
    } finally {
      _held.remove(directory.path);
    }
  }
}

/// Only the replacement launched by the installer may acknowledge this stage.
/// A same-directory rename prevents the helper from accepting a partial write.
Future<void> confirmTeddyLaunch() async {
  final path = Platform.environment['TEDDY_UPDATE_STAGE'];
  if (path == null) return;
  try {
    final location = await teddyUpdateLocation();
    final target = location?.target;
    if (target == null ||
        !p.equals(p.dirname(path), p.dirname(target)) ||
        !p.basename(path).startsWith('.teddy-update-') ||
        !await _directory(path)) {
      return;
    }
    final marker = await _record(path, _ownerFile);
    final archive = marker?['archive'];
    if (marker?['product'] != 'Teddy' ||
        marker?['format'] != 1 ||
        archive is! String ||
        !_packageName.hasMatch(archive) ||
        !archive.startsWith('Teddy-$teddyReleaseVersion-') ||
        !await _directory(p.join(path, 'previous')) ||
        !await _regular(p.join(path, 'ready'))) {
      return;
    }
    final temp = File(p.join(path, 'startup-$pid.tmp'));
    await temp.create(exclusive: true);
    await temp.writeAsString(jsonEncode({'target': target, 'archive': archive}), flush: true);
    await temp.rename(p.join(path, 'healthy.json'));
    await cleanupTeddyUpdates();
  } catch (error) {
    appLogger.w('Update startup confirmation failed: ${error.runtimeType}');
  }
}

Future<bool> _directory(String path) async =>
    await FileSystemEntity.type(path, followLinks: false) == FileSystemEntityType.directory;
Future<bool> _regular(String path) async =>
    await FileSystemEntity.type(path, followLinks: false) == FileSystemEntityType.file;
Future<Map<String, dynamic>?> _record(String stage, String name) async {
  final f = File(p.join(stage, name));
  if (!await _regular(f.path) || await f.length() > 16384) return null;
  try {
    final data = jsonDecode(await f.readAsString());
    return data is Map<String, dynamic> ? data : null;
  } on FormatException {
    return null;
  }
}

Future<DateTime?> _completed(String stage, String target) async {
  final proof = await _record(stage, 'healthy.json');
  if (proof == null || proof['target'] != target) return null;
  final owner = await _record(stage, _ownerFile);
  final archive = owner?['archive'];
  if (owner?['product'] != 'Teddy' ||
      owner?['format'] != 1 ||
      archive is! String ||
      !_packageName.hasMatch(archive) ||
      archive != proof['archive'] ||
      archive.endsWith('.apk') ||
      !await _regular(p.join(stage, 'ready')) ||
      !await _directory(p.join(stage, 'previous'))) {
    return null;
  }
  final previous = p.join(stage, 'previous');
  if (archive.endsWith('-macos-universal.zip')) {
    if (!await _directory(p.join(previous, 'Contents')) ||
        !await _directory(p.join(previous, 'Contents', 'MacOS')) ||
        !await _regular(p.join(previous, 'Contents', 'MacOS', 'Teddy'))) {
      return null;
    }
    await for (final item in Directory(previous).list(followLinks: false)) {
      if (!const {'Contents', '.DS_Store'}.contains(p.basename(item.path))) return null;
    }
  } else {
    final executable = archive.endsWith('-windows-x64.zip') ? 'Teddy.exe' : 'Teddy';
    if (!await _regular(p.join(previous, executable))) return null;
    final release = await _record(previous, 'teddy-release.json');
    if (release?['product'] != 'Teddy' || release?['entries'] is! List) return null;
    await for (final item in Directory(previous).list(followLinks: false)) {
      if (!(release!['entries'] as List).contains(p.basename(item.path)) && p.basename(item.path) != '.DS_Store') {
        return null;
      }
    }
  }
  return File(p.join(stage, 'healthy.json')).lastModified();
}

// Recheck ownership under the stage lock. Preserve ties, unknown files, logs,
// failed installs and the newest proven rollback for this exact installation.
Future<void> _retirePrevious(Directory root, String target, String running) async {
  final completed = <String, DateTime>{};
  await for (final entry in root.list(followLinks: false)) {
    if (entry is! Directory || !p.basename(entry.path).startsWith('.teddy-update-')) continue;
    final time = await _completed(entry.path, target);
    if (time != null) completed[entry.path] = time;
  }
  if (completed.length < 2) return;
  final newest = completed.values.reduce((a, b) => a.isAfter(b) ? a : b);
  for (final item in completed.entries) {
    if (!item.value.isBefore(newest) || p.isWithin(item.key, running)) continue;
    final stage = Directory(item.key);
    final lease = await TeddyUpdateStage.acquire(stage);
    if (lease == null) continue;
    try {
      if (await _completed(item.key, target) != item.value) continue;
      final children = await stage.list(followLinks: false).toList();
      if (children.any(
        (e) =>
            e is Link ||
            !const {
                  'previous',
                  'new',
                  'ready',
                  'install.log',
                  'install.ps1',
                  'install.sh',
                  'healthy.json',
                  _ownerFile,
                  _lockFile,
                }.contains(p.basename(e.path)) &&
                !_packageName.hasMatch(p.basename(e.path)),
      )) {
        continue;
      }
      final empty = Directory(p.join(item.key, 'new'));
      if (await empty.exists() && !await empty.list().isEmpty) continue;
      final backup = Directory(p.join(item.key, 'previous'));
      // A second desktop process can still have an old executable mapped.
      if (Platform.isWindows) {
        final system = Platform.environment['SystemRoot'];
        if (system == null) continue;
        final processes = await Process.run(p.join(system, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe'), [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          r'Get-Process | Where-Object { $_.ProcessName -eq "Teddy" } | ForEach-Object { $_.Id }',
        ]).timeout(const Duration(seconds: 10));
        final ids = const LineSplitter().convert(processes.stdout.toString());
        if (processes.exitCode != 0 || ids.any((id) => id.trim() != '$pid')) continue;
      } else {
        final processes = await Process.run('/bin/ps', [
          '-axww',
          '-o',
          Platform.isMacOS ? 'comm=' : 'command=',
        ]).timeout(const Duration(seconds: 5));
        if (processes.exitCode != 0 || processes.stdout.toString().contains(backup.path)) continue;
      }
      final log = File(p.join(item.key, 'install.log'));
      if (await log.exists()) {
        final logs = Directory(p.join((await getApplicationSupportDirectory()).path, 'logs'));
        await logs.create(recursive: true);
        final saved = await log.copy(p.join(logs.path, '${p.basename(item.key)}.log'));
        if (await saved.length() != await log.length()) continue;
      }
      await backup.delete(recursive: true);
      if (await empty.exists()) await empty.delete();
      // Keep the manifest and packages for the normal 24-hour grace period.
      for (final f in children.whereType<File>()) {
        final name = p.basename(f.path);
        if (name != _lockFile && name != _ownerFile && !_packageName.hasMatch(name)) await f.delete();
      }
    } finally {
      await lease.close();
    }
  }
}

Future<void> cleanupTeddyUpdates({Directory? root, DateTime? now, String? executable, String? target}) async {
  if (root == null) {
    final location = await teddyUpdateLocation();
    root = location?.parent;
    target = location?.target;
  }
  if (root == null || !await root.exists()) return;
  final cutoff = (now ?? DateTime.now()).subtract(teddyUpdateRetention);
  final running = await File(executable ?? Platform.resolvedExecutable).resolveSymbolicLinks();
  var removed = 0, failures = 0;
  if (target != null && p.equals(root.path, p.dirname(target)) && p.isWithin(target, running)) {
    try {
      await _retirePrevious(root, target, running);
    } catch (error) {
      appLogger.w('Update rollback cleanup deferred: ${error.runtimeType}');
    }
  }
  await for (final entry in root.list(followLinks: false)) {
    if (entry is! Directory || !p.basename(entry.path).startsWith('.teddy-update-')) continue;
    TeddyUpdateStage? lease;
    try {
      final stagePath = await entry.resolveSymbolicLinks();
      if (p.equals(stagePath, running) || p.isWithin(stagePath, running)) continue;
      final modified = (await entry.stat()).modified;
      final children = await entry.list(followLinks: false).toList();
      final packages = children.whereType<File>().where((file) => _packageName.hasMatch(p.basename(file.path)));
      final marker = File(p.join(stagePath, _ownerFile));
      var owned = false;
      if (await FileSystemEntity.type(marker.path, followLinks: false) == FileSystemEntityType.file &&
          await marker.length() <= 16384) {
        try {
          final data = jsonDecode(await marker.readAsString());
          owned =
              data is Map &&
              data['product'] == 'Teddy' &&
              data['format'] == 1 &&
              data['archive'] is String &&
              _packageName.hasMatch(data['archive'] as String);
        } on FormatException {
          // Malformed/foreign state cannot authorize recursive deletion.
        }
      }
      if (!owned && packages.isEmpty) continue;
      lease = await TeddyUpdateStage.acquire(entry);
      if (lease == null) continue;
      for (final package in packages) {
        if ((await package.stat()).modified.isAfter(cutoff)) continue;
        await package.delete();
        removed++;
      }
      // A helper may still be using new/, or need it to recover from failure.
      // Legacy stages have no ownership manifest, so only their known packages
      // are eligible; arbitrary directories are never removed by name alone.
      final recovery = [
        'ready',
        'previous',
        'install.log',
      ].any((name) => children.any((child) => p.basename(child.path) == name));
      if (owned && !recovery && !(await marker.stat()).modified.isAfter(cutoff)) {
        final payload = Directory(p.join(stagePath, 'new'));
        if (await FileSystemEntity.type(payload.path, followLinks: false) == FileSystemEntityType.directory &&
            !(await payload.stat()).modified.isAfter(cutoff)) {
          await payload.delete(recursive: true);
          removed++;
        }
      }
      final remaining = await entry.list(followLinks: false).toList();
      final stageOld = owned ? !(await marker.stat()).modified.isAfter(cutoff) : !modified.isAfter(cutoff);
      if (stageOld &&
          remaining.every(
            (child) => child is File && [_ownerFile, _lockFile, 'cancel'].contains(p.basename(child.path)),
          )) {
        // Windows cannot unlink our open lock. Release it before removing only
        // these small metadata files, then remove the directory nonrecursively.
        await lease.close();
        lease = null;
        for (final child in remaining) {
          await child.delete();
        }
        await entry.delete();
      }
    } on FileSystemException {
      failures++;
    } finally {
      await lease?.close();
    }
  }
  if (removed > 0) appLogger.i('Update cleanup removed $removed stale package/payload entries');
  if (failures > 0) appLogger.w('Update cleanup could not clean $failures stages; will retry later');
}

/// Nonblocking, single-flight maintenance independent of login or settings UI.
class TeddyUpdateCleanup {
  final Future<void> Function() _sweep;
  final DateTime Function() _now;
  Timer? _timer;
  Future<void>? _running;
  DateTime? _lastRun;
  TeddyUpdateCleanup({Future<void> Function()? sweep, DateTime Function()? now})
    : _sweep = sweep ?? cleanupTeddyUpdates,
      _now = now ?? DateTime.now;

  void start() {
    if (_timer != null) return;
    _timer = Timer.periodic(teddyUpdateCleanupInterval, (_) => check());
    check();
  }

  void check() {
    if (_timer == null || _running != null) return;
    final now = _now();
    if (_lastRun != null && now.difference(_lastRun!) < teddyUpdateCleanupInterval) return;
    _lastRun = now;
    _running = Future<void>.sync(_sweep)
        .catchError((Object error) {
          appLogger.w('Update cleanup failed (${error.runtimeType}); will retry later');
        })
        .whenComplete(() => _running = null);
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }
}

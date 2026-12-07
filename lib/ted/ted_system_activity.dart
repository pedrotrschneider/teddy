import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../utils/app_logger.dart';

/// System sleep is independent of window focus and Flutter's inactive state.
/// A maintenance wake must not start a single-use credential rotation.
class TedSystemActivity extends ChangeNotifier {
  static final instance = TedSystemActivity();
  final MethodChannel channel;
  final bool nativeSleep;
  bool _networkAllowed = true;
  int _sequence = -1;
  Future<void>? _starting;
  bool get networkAllowed => _networkAllowed;

  TedSystemActivity({MethodChannel? channel, bool? nativeSleep})
    : channel = channel ?? const MethodChannel('com.entertainmentdistrict.teddy/system_activity'),
      nativeSleep = nativeSleep ?? Platform.isMacOS;

  Future<void> start() => _starting ??= _start();

  /// Recheck on the native queue before starting a single-use rotation. A Dart
  /// timer can resume before a queued sleep notification has reached Dart.
  Future<bool> beforeRefresh() async {
    if (!_networkAllowed || !nativeSleep || _starting == null || _sequence < 0) return _networkAllowed;
    try {
      final snapshot = await channel.invokeMethod<Object?>('getSystemActivity').timeout(const Duration(seconds: 3));
      if (snapshot is! Map || snapshot['allowed'] is! bool || snapshot['sequence'] is! int) return false;
      if (snapshot['reason'] != 'snapshot' || (snapshot['sequence'] as int) < 0) return false;
      _receive(snapshot);
      return _networkAllowed;
    } catch (_) {
      appLogger.w('TED system: phase=refresh_preflight_unavailable');
      return false; // no pending marker or remote effect has happened
    }
  }

  Future<void> _start() async {
    if (!nativeSleep) return;
    _networkAllowed = false;
    channel.setMethodCallHandler((call) async {
      if (call.method == 'systemActivityChanged') _receive(call.arguments);
    });
    try {
      _receive(await channel.invokeMethod<Object?>('getSystemActivity').timeout(const Duration(seconds: 3)));
      if (_sequence < 0) throw const FormatException('Invalid system activity');
    } catch (_) {
      // A missing native bridge must not make an otherwise usable app offline.
      appLogger.w('TED system: phase=monitor_unavailable');
      if (_sequence < 0) {
        _networkAllowed = true;
        notifyListeners();
      }
    }
  }

  void _receive(Object? value) {
    if (value is! Map || value['allowed'] is! bool || value['sequence'] is! int) return;
    final sequence = value['sequence'] as int;
    if (sequence < 0 || sequence <= _sequence) return;
    final reason = value['reason'];
    if (!const {'snapshot', 'system_sleep', 'system_wake', 'display_sleep', 'display_wake'}.contains(reason)) return;
    _sequence = sequence;
    final changed = _networkAllowed != value['allowed'];
    _networkAllowed = value['allowed'] as bool;
    appLogger.i('TED system: phase=$reason network_allowed=${_networkAllowed ? 1 : 0} sequence=$sequence');
    if (changed) notifyListeners();
  }

  @override
  void dispose() {
    if (nativeSleep) channel.setMethodCallHandler(null);
    super.dispose();
  }
}

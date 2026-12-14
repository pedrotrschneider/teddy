import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../utils/app_logger.dart';

/// Outgoing and incoming episode widgets may overlap for a frame. Only the
/// final release may return the window to its ordinary browsing policy.
class TedPlayerDisplay with WidgetsBindingObserver {
  static const _channel = MethodChannel('teddy/player_display');
  static final instance = TedPlayerDisplay(_apply);
  final Future<void> Function(bool) _setActive;
  TedPlayerDisplay(this._setActive);
  int _owners = 0;
  Future<void> _pending = Future.value();

  static Future<void> _apply(bool active) async {
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('setActive', active);
    } else {
      await WakelockPlus.toggle(enable: active);
    }
  }

  void acquire() {
    if (++_owners != 1) return;
    WidgetsBinding.instance.addObserver(this);
    _update();
  }

  void release() {
    assert(_owners > 0);
    if (--_owners != 0) return;
    WidgetsBinding.instance.removeObserver(this);
    _update();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _owners > 0) _update();
  }

  void _update() {
    _pending = _pending.then((_) async {
      final active = _owners > 0;
      try {
        await _setActive(active);
      } catch (error) {
        appLogger.w('TED player display: active=$active failure=${error.runtimeType}');
      }
    });
  }
}

import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/ted/ted_system_activity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test.teddy.system_activity');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Future<void> event(int sequence, bool allowed, String reason) async {
    final done = Completer<void>();
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('systemActivityChanged', {'sequence': sequence, 'allowed': allowed, 'reason': reason}),
      ),
      (_) => done.complete(),
    );
    await done.future;
  }

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('Android startup snapshots paused state and foreground resume reopens discretionary work only', () async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      binding.handleAppLifecycleStateChanged(state);
    }
    final activity = TedSystemActivity(nativeSleep: false, pauseBackgroundWork: true);
    try {
      await activity.start();
      expect(activity.backgroundWorkAllowed, false);
      expect(activity.networkAllowed, true);
      var changes = 0;
      activity.addListener(() => changes++);
      for (final state in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        binding.handleAppLifecycleStateChanged(state);
      }
      expect(changes, 1);
      expect(activity.backgroundWorkAllowed, true);
      expect(activity.networkAllowed, true);
    } finally {
      activity.dispose();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
  });

  test('a delayed initial snapshot cannot undo a system sleep event', () async {
    final snapshot = Completer<Object?>(), entered = Completer<void>();
    messenger.setMockMethodCallHandler(channel, (_) {
      entered.complete();
      return snapshot.future;
    });
    final activity = TedSystemActivity(channel: channel, nativeSleep: true);
    addTearDown(activity.dispose);
    final starting = activity.start();
    await entered.future;
    await event(1, false, 'system_sleep');
    snapshot.complete({'sequence': 0, 'allowed': true, 'reason': 'snapshot'});
    await starting;
    expect(activity.networkAllowed, false);
    await event(2, false, 'system_wake');
    expect(activity.networkAllowed, false);
    await event(3, true, 'display_wake');
    expect(activity.networkAllowed, true);
    await event(2, false, 'system_sleep');
    expect(activity.networkAllowed, true);
  });

  test('missing bridge keeps the app usable and a later valid sleep event still gates work', () async {
    messenger.setMockMethodCallHandler(channel, (_) async => throw MissingPluginException());
    final activity = TedSystemActivity(channel: channel, nativeSleep: true);
    addTearDown(activity.dispose);
    await activity.start();
    expect(activity.networkAllowed, true);
    await event(1, false, 'system_sleep');
    expect(activity.networkAllowed, false);
  });

  test('native refresh preflight catches sleep before its event reaches Dart', () async {
    var snapshot = <String, Object>{'sequence': 0, 'allowed': true, 'reason': 'snapshot'};
    messenger.setMockMethodCallHandler(channel, (_) async => snapshot);
    final activity = TedSystemActivity(channel: channel, nativeSleep: true);
    addTearDown(activity.dispose);
    await activity.start();
    expect(activity.networkAllowed, true);
    snapshot = {'sequence': 1, 'allowed': false, 'reason': 'snapshot'};
    expect(await activity.beforeRefresh(), false);
    expect(activity.networkAllowed, false);
  });
}

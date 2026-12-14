import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/ted/ted_player_display.dart';

void main() {
  testWidgets('overlapping episode widgets hold the display until the last exit', (tester) async {
    final states = <bool>[];
    final display = TedPlayerDisplay((value) async => states.add(value));
    display.acquire();
    await tester.pump();
    display.acquire();
    display.release();
    await tester.pump();
    expect(states, [true]);
    display.release();
    await tester.pump();
    expect(states, [true, false]);
  });

  testWidgets('resume reapplies the policy and a delayed enable cannot outlive exit', (tester) async {
    final wait = Completer<void>();
    final states = <bool>[];
    final display = TedPlayerDisplay((value) async {
      states.add(value);
      if (states.length == 2) await wait.future;
    });
    display.acquire();
    await tester.pump();
    display.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    display.release();
    await tester.pump();
    expect(states, [true, true]);
    wait.complete();
    await tester.pump();
    expect(states, [true, true, false]);
  });
}

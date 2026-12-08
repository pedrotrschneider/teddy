import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/focus/input_mode_tracker.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/ted/ted_browse_screen.dart';
import 'package:plezy/ted/ted_client.dart';
import 'package:plezy/ted/ted_home_banner.dart';
import 'package:plezy/theme/mono_theme.dart';
import 'package:plezy/utils/platform_detector.dart';
import 'package:plezy/widgets/hub_section.dart';
import 'package:plezy/widgets/media_card.dart';
import 'package:plezy/widgets/navigation_rail_item.dart';
import '../test_helpers/prefs.dart';
import 'ted_search_browse_test.dart' show SearchFixture;
import 'ted_catalog_test.dart' show titleData;

Finder nav(String label) => find.byWidgetPredicate(
  (w) => w is NavigationRailItem && (w.label as Text).data == label || w is NavigationDestination && w.label == label,
);
String id(MediaCard card) => (card.item as MediaItem).id;
Finder poster(int index) => find.byWidgetPredicate((w) => w is MediaCard && id(w) == 'movie/tt${4000000 + index}');
Finder shelf(bool pinned) => find.byWidgetPredicate((w) => w is HubSection && (w.hub.id == 'pinned') == pinned);
List<String> grid(WidgetTester tester) => tester.widgetList<MediaCard>(find.byType(MediaCard)).map(id).toList();

class WatchListPinFixture extends SearchFixture {
  @override
  List<TedTitle> entries(String kind, int skip) => [
    for (final title in super.entries(kind, skip))
      TedTitle.fromJson({
        ...titleData(kind: kind, id: title.media.id, ready: false),
        'metadata': {'name': title.name},
        'watchlist': true,
      }),
  ];
}

void main() {
  setUp(() async {
    resetSharedPreferencesForTest();
    TvDetectionService.debugReset();
    PlatformDetector.debugSetIsDesktopOSOverride(true);
    await SettingsService.getInstance();
    addTearDown(() {
      TvDetectionService.debugReset();
      PlatformDetector.debugSetIsDesktopOSOverride(null);
    });
  });
  Future<void> mount(
    WidgetTester tester,
    SearchFixture client,
    ValueNotifier<int> epoch, {
    required bool tv,
    String section = 'Discover',
    Size size = const Size(1440, 900),
  }) async {
    await TvDetectionService.getInstance(forceTv: tv);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(client.auth.close);
    addTearDown(epoch.dispose);
    await tester.pumpWidget(
      InputModeTracker(
        child: MaterialApp(
          theme: monoTheme(dark: true),
          home: Scaffold(
            body: ValueListenableBuilder<int>(
              valueListenable: epoch,
              builder: (_, value, _) => TedBrowseScreen(client: client, refreshEpoch: value, onPlay: (_) async {}),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(nav(section));
    await tester.pumpAndSettle();
  }

  Future<void> menu(WidgetTester tester, int index, String action) async {
    await tester.ensureVisible(poster(index));
    await tester.pumpAndSettle();
    await tester.longPress(poster(index));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text(action));
    await tester.pumpAndSettle();
    await tester.tap(find.text(action));
    await tester.pumpAndSettle();
  }

  for (final tv in [false, true]) {
    testWidgets('pinned ${tv ? 'TV' : 'grid'} cards stack a white pin above Watch List and remove it on unpin', (
      tester,
    ) async {
      final client = WatchListPinFixture(), epoch = ValueNotifier(0);
      await mount(tester, client, epoch, tv: tv);
      Finder badge(String label) => find.descendant(of: poster(2), matching: find.byTooltip(label));
      expect(badge('Pinned'), findsNothing);
      expect(badge('In your Watch List'), findsOneWidget);
      await menu(tester, 2, 'Pin');
      final pin = badge('Pinned'), saved = badge('In your Watch List');
      expect(pin, findsOneWidget);
      expect(saved, findsOneWidget);
      for (final scale in [75, 200, 300]) {
        await SettingsService.instance.write(SettingsService.posterIndicatorScalePercent, scale);
        await tester.pumpAndSettle();
        final pinRect = tester.getRect(pin), savedRect = tester.getRect(saved);
        expect(pinRect.left, savedRect.left);
        expect(pinRect.size, savedRect.size);
        expect(pinRect.bottom, lessThan(savedRect.top));
        final background = tester.widget<Container>(find.descendant(of: pin, matching: find.byType(Container)));
        expect((background.decoration as BoxDecoration).color, Colors.white);
        expect(
          tester.widget<Icon>(find.descendant(of: pin, matching: find.byIcon(Icons.push_pin))).color,
          Colors.black,
        );
      }
      await menu(tester, 2, 'Unpin');
      expect(badge('Pinned'), findsNothing);
      expect(badge('In your Watch List'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('compact browse keeps Pin reachable in a short context menu and moves one card', (tester) async {
    final client = SearchFixture(), epoch = ValueNotifier(0);
    await mount(tester, client, epoch, tv: false, size: const Size(390, 390));
    await menu(tester, 2, 'Pin');
    expect(grid(tester).first, 'movie/tt4000002');
    expect(poster(2), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('pins survive details and clear on a new search', (tester) async {
    final client = SearchFixture(), epoch = ValueNotifier(0);
    await mount(tester, client, epoch, tv: false, section: 'Search', size: const Size(1440, 900));
    await menu(tester, 2, 'Pin');
    await tester.tap(poster(2));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(grid(tester).first, 'movie/tt4000002');
    await tester.enterText(find.byType(TextField), 'new results');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(grid(tester).first, 'movie/tt4000000');
    expect(tester.takeException(), isNull);
  });

  for (final section in ['Discover', 'Search']) {
    testWidgets('$section pins move to the grid front, preserve insertion order and unpin to the original order', (
      tester,
    ) async {
      final client = SearchFixture(), epoch = ValueNotifier(0);
      await mount(tester, client, epoch, tv: false, section: section);
      final original = grid(tester);
      await menu(tester, 2, 'Pin');
      await menu(tester, 4, 'Pin');
      expect(grid(tester), [
        original[2],
        original[4],
        ...original.where((item) => item != original[2] && item != original[4]),
      ]);
      expect(poster(2), findsOneWidget);
      await menu(tester, 2, 'Unpin');
      expect(grid(tester), [original[4], ...original.where((item) => item != original[4])]);
      expect(client.details, isEmpty, reason: 'Pin is a local browse action');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('independent page sessions survive sidebar trips and pagination, but refresh clears pins', (
    tester,
  ) async {
    final client = SearchFixture(), epoch = ValueNotifier(0);
    await mount(tester, client, epoch, tv: false);
    await menu(tester, 2, 'Pin');
    final discoverReads = client.calls.length;
    await tester.tap(nav('Home'));
    await tester.pumpAndSettle();
    await tester.tap(nav('Discover'));
    await tester.pumpAndSettle();
    expect(client.calls.length, discoverReads);
    expect(grid(tester).first, 'movie/tt4000002');
    await tester.tap(nav('Search'));
    await tester.pumpAndSettle();
    expect(grid(tester).first, 'movie/tt4000000');
    await menu(tester, 3, 'Pin');
    await tester.tap(nav('Discover'));
    await tester.pumpAndSettle();
    expect(grid(tester).first, 'movie/tt4000002');
    await tester.ensureVisible(find.text('Load more'));
    await tester.tap(find.text('Load more'));
    await tester.pumpAndSettle();
    expect(grid(tester).length, 20);
    expect(grid(tester).first, 'movie/tt4000002');
    epoch.value++;
    await tester.pumpAndSettle();
    expect(grid(tester).first, 'movie/tt4000000');
    expect(grid(tester).length, 10);
    await tester.tap(nav('Search'));
    await tester.pumpAndSettle();
    expect(grid(tester).first, 'movie/tt4000000', reason: 'App refresh invalidates inactive browse sessions too');
    expect(tester.takeException(), isNull);
  });

  for (final section in ['Discover', 'Search']) {
    testWidgets('TV $section moves pins to a second row and keeps the spotlight fixed while switching rows', (
      tester,
    ) async {
      final client = SearchFixture(), epoch = ValueNotifier(0);
      await mount(tester, client, epoch, tv: true, section: section, size: const Size(1280, 720));
      final row = tester.state<HubSectionState>(shelf(false));
      row.requestFocusAt(2);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 550));
      await tester.pumpAndSettle();
      for (var i = 0; i < 3; i++) {
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.select);
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Pin'), findsOneWidget);
        expect(client.details, isEmpty);
      }
      await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
      // Stay on the remote path: a pointer click intentionally changes input
      // mode and must not perform the keyboard-only focus handoff.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.byType(HubSection), findsNWidgets(2));
      expect(tester.widget<HubSection>(shelf(true)).hub.items.single.id, 'movie/tt4000003');
      expect(tester.widget<HubSection>(shelf(false)).hub.items.any((item) => item.id == 'movie/tt4000003'), false);
      final banner = find.byKey(const ValueKey('catalog-banner'));
      final bounds = tester.getRect(banner);
      expect(tester.widget<TedHomeBanner>(banner).entries.single.media.id, 'tt4000003');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(tester.state<HubSectionState>(shelf(false)).hasFocus, true);
      expect(tester.getRect(banner), bounds);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(tester.state<HubSectionState>(shelf(true)).hasFocus, true);
      expect(tester.widget<TedHomeBanner>(banner).entries.single.media.id, 'tt4000003');
      expect(tester.getRect(banner), bounds);
      expect(tester.takeException(), isNull);
    });
  }
}

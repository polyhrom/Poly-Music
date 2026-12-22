import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/main.dart' show TrackGroup, reorderTrackList;
import 'package:poly_music/src/rust/api/core.dart' show Track;

List<Track> _sampleTracks() => const [
      Track(
        source: 'youtube',
        id: 't0',
        title: 'Beautiful Life',
        artist: 'Xassa',
        url: 'https://example.test/0',
        durationSec: 175,
        artwork: null,
      ),
      Track(
        source: 'soundcloud',
        id: 't1',
        title: 'Грязь',
        artist: 'Press2p',
        url: 'https://example.test/1',
        durationSec: 162,
        artwork: null,
      ),
      Track(
        source: 'soundcloud',
        id: 't2',
        title: 'Playa',
        artist: 'MXPEX',
        url: 'https://example.test/2',
        durationSec: 190,
        artwork: null,
      ),
    ];

void main() {
  group('Ticket #38 — reorderTrackList bounds & index math', () {
    test('moves index 1 onto index 0 without RangeError', () {
      final tracks = _sampleTracks();
      final reordered = reorderTrackList(tracks, 1, 0);
      expect(reordered, isNotNull);
      expect(reordered!.map((t) => t.id).toList(), <String>['t1', 't0', 't2']);
    });

    test('moves index 2 onto index 0 and index 0 onto index 2 cleanly', () {
      final tracks = _sampleTracks();
      expect(
        reorderTrackList(tracks, 2, 0)!.map((t) => t.id).toList(),
        <String>['t2', 't0', 't1'],
      );
      expect(
        reorderTrackList(tracks, 0, 2)!.map((t) => t.id).toList(),
        <String>['t1', 't2', 't0'],
      );
    });

    test('returns null for out-of-bounds or no-op moves', () {
      final tracks = _sampleTracks();
      expect(reorderTrackList(tracks, -1, 0), isNull);
      expect(reorderTrackList(tracks, 0, -1), isNull);
      expect(reorderTrackList(tracks, 3, 0), isNull);
      expect(reorderTrackList(tracks, 0, 3), isNull);
      expect(reorderTrackList(tracks, 1, 1), isNull);
      expect(reorderTrackList(const [], 0, 0), isNull);
    });
  });

  group('Ticket #38 — Android TrackGroup reorder never freezes overlay on right side', () {
    testWidgets(
      'sliver TrackGroup: dragging track #1 onto #0 succeeds with centered proxy and zero stuck overlay',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        var tracks = _sampleTracks();
        List<Track>? reordered;

        await tester.pumpWidget(
          MaterialApp(
            home: StatefulBuilder(
              builder: (context, setState) => Scaffold(
                body: CustomScrollView(
                  slivers: [
                    SliverPadding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      sliver: TrackGroup(
                        sliver: true,
                        tracks: tracks,
                        onReorder: (next) {
                          reordered = next;
                          setState(() => tracks = next);
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final handles = find.byIcon(Icons.drag_handle_rounded);
        expect(handles, findsNWidgets(3));

        final handle1Center = tester.getCenter(handles.at(1));
        final row0Center = tester.getCenter(find.text('Beautiful Life'));

        // Start drag on track #1 ("Грязь") and drag upward across row #0 in steps.
        final gesture = await tester.startGesture(handle1Center);
        await tester.pump(const Duration(milliseconds: 20));
        await gesture.moveBy(const Offset(0, -18));
        await tester.pump(const Duration(milliseconds: 50));

        // While dragging, the overlay copy of "Грязь" must NOT hang off the right
        // edge of the 390px viewport (previously anchored at X ~290px).
        final draggedTitles = find.text('Грязь');
        expect(draggedTitles, findsAtLeastNWidgets(1));
        for (final element in draggedTitles.evaluate()) {
          final box = element.renderObject as RenderBox?;
          if (box != null && box.hasSize) {
            final topLeft = box.localToGlobal(Offset.zero);
            expect(
              topLeft.dx,
              lessThan(200),
              reason: 'Dragged track title must stay inside the row, not stuck on the right edge',
            );
          }
        }

        // Continue moving smoothly into the top half of row #0 so SliverReorderableList
        // updates _insertIndex to 0, then drop.
        final totalDy = row0Center.dy - handle1Center.dy;
        final remainingDy = totalDy + 18;
        const steps = 4;
        for (var s = 0; s < steps; s++) {
          await gesture.moveBy(Offset(0, remainingDy / steps));
          await tester.pump(const Duration(milliseconds: 40));
        }
        await gesture.up();
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(reordered, isNotNull);
        expect(reordered!.first.title, 'Грязь');
        // Exactly one instance of "Грязь" remains (no orphaned overlay copy).
        expect(find.text('Грязь'), findsOneWidget);
      },
    );

    testWidgets(
      'sliver TrackGroup: disabling TickerMode mid-drag cancels cleanly with zero stuck overlay',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final tracks = _sampleTracks();
        final tickersOn = ValueNotifier<bool>(true);
        addTearDown(tickersOn.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ValueListenableBuilder<bool>(
                valueListenable: tickersOn,
                builder: (_, enabled, _) => TickerMode(
                  enabled: enabled,
                  child: CustomScrollView(
                    slivers: [
                      TrackGroup(
                        sliver: true,
                        tracks: tracks,
                        onReorder: (_) {},
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final handle1 = tester.getCenter(find.byIcon(Icons.drag_handle_rounded).at(1));
        final gesture = await tester.startGesture(handle1);
        await tester.pump(const Duration(milliseconds: 20));
        await gesture.moveBy(const Offset(0, -24));
        await tester.pump(const Duration(milliseconds: 40));

        // Simulate tab switch disabling TickerMode during an active drag.
        tickersOn.value = false;
        await tester.pump();
        await gesture.up();
        await tester.pump();

        expect(tester.takeException(), isNull);
        // Only the original row exists — no frozen proxy overlay entry!
        expect(find.text('Грязь'), findsOneWidget);
      },
    );

    testWidgets(
      'sliver TrackGroup: popping page mid-drag leaves zero stuck overlay widgets',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final navKey = GlobalKey<NavigatorState>();
        final tracks = _sampleTracks();

        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: navKey,
            home: const Scaffold(body: Center(child: Text('HOME_TAB'))),
          ),
        );
        await tester.pumpAndSettle();

        navKey.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => Scaffold(
              body: CustomScrollView(
                slivers: [
                  TrackGroup(
                    sliver: true,
                    tracks: tracks,
                    onReorder: (_) {},
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final handle1 = tester.getCenter(find.byIcon(Icons.drag_handle_rounded).at(1));
        final gesture = await tester.startGesture(handle1);
        await tester.pump(const Duration(milliseconds: 20));
        await gesture.moveBy(const Offset(0, -24));
        await tester.pump(const Duration(milliseconds: 40));

        // Pop the route while drag is active.
        navKey.currentState!.pop();
        await tester.pumpAndSettle();
        await gesture.up();
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('HOME_TAB'), findsOneWidget);
        expect(find.text('Грязь'), findsNothing);
      },
    );

    testWidgets(
      'non-sliver TrackGroup: dropping track #1 onto #0 aligns feedback and removes overlay even if onReorder throws',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final tracks = _sampleTracks();
        List<Track>? reordered;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: TrackGroup(
                  sliver: false,
                  tracks: tracks,
                  onReorder: (next) {
                    reordered = next;
                    throw StateError('simulated callback failure');
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final handles = find.byIcon(Icons.drag_handle_rounded);
        final handle1Center = tester.getCenter(handles.at(1));
        final row0Center = tester.getCenter(find.text('Beautiful Life'));

        final gesture = await tester.startGesture(handle1Center);
        await tester.pump(const Duration(milliseconds: 20));
        await gesture.moveBy(const Offset(0, -20));
        await tester.pump(const Duration(milliseconds: 40));

        // Feedback card must NOT hang off the right edge of the viewport.
        for (final element in find.text('Грязь').evaluate()) {
          final box = element.renderObject as RenderBox?;
          if (box != null && box.hasSize) {
            expect(box.localToGlobal(Offset.zero).dx, lessThan(200));
          }
        }

        // Drop onto row #0; even though onReorder throws, the overlay entry
        // must still be removed cleanly (no RangeError, no orphaned overlay!).
        await gesture.moveTo(Offset(handle1Center.dx, row0Center.dy));
        await tester.pump(const Duration(milliseconds: 40));
        await gesture.up();
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(reordered, isNotNull);
        expect(reordered!.first.title, 'Грязь');
        expect(find.text('Грязь'), findsOneWidget);
      },
    );
  });
}

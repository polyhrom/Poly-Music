import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/desktop/desktop_motion.dart';
import 'package:poly_music/desktop/desktop_shell.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';

void main() {
  const shelf = Offset(400, 90);
  const page = Offset(400, 350);

  Future<void> swipe(WidgetTester tester, Offset start, Offset delta) async {
    final gesture = await tester.createGesture(
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomStart(start);
    for (var i = 1; i <= 5; i++) {
      await gesture.panZoomUpdate(
        start,
        pan: delta * (i / 5),
        timeStamp: Duration(milliseconds: 16 * i),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    await gesture.up(timeStamp: const Duration(milliseconds: 120));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'macOS carousel keeps trackpad, mouse drag and wheel input local',
    (tester) async {
      DesktopSmoothScrollWrapper.debugAllowInTests = true;
      addTearDown(() => DesktopSmoothScrollWrapper.debugAllowInTests = false);
      final nav = DesktopNavController();
      final horizontal = ScrollController();
      final vertical = ScrollController();
      addTearDown(nav.dispose);
      addTearDown(horizontal.dispose);
      addTearDown(vertical.dispose);

      await tester.pumpWidget(
        MaterialApp(
          scrollBehavior: const MaterialScrollBehavior().copyWith(
            scrollbars: false,
          ),
          home: DesktopSmoothScrollWrapper(
            child: DesktopPanelSwipe(
              nav: nav,
              child: ListView(
                controller: vertical,
                children: [
                  DesktopCarousel(
                    height: 200,
                    child: ListView.builder(
                      dragStartBehavior: DragStartBehavior.down,
                      controller: horizontal,
                      scrollDirection: Axis.horizontal,
                      itemExtent: 160,
                      itemCount: 30,
                      itemBuilder: (_, _) => const SizedBox.expand(),
                    ),
                  ),
                  const SizedBox(height: 1600),
                ],
              ),
            ),
          ),
        ),
      );
      await swipe(tester, shelf, const Offset(-140, -8));
      expect(horizontal.offset, greaterThan(100));
      expect(vertical.offset, 0);
      final before = horizontal.offset;
      await tester.dragFrom(
        shelf,
        const Offset(-100, 0),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(horizontal.offset, greaterThan(before));

      void wheel(Offset delta) => GestureBinding.instance.handlePointerEvent(
        PointerScrollEvent(position: shelf, scrollDelta: delta),
      );
      final afterDrag = horizontal.offset;
      wheel(const Offset(35, 2));
      await tester.pump();
      expect(horizontal.offset, closeTo(afterDrag + 35, .1));
      wheel(const Offset(2, 45));
      await tester.pumpAndSettle();
      expect(vertical.offset, closeTo(45, 1));
      expect(horizontal.offset, closeTo(afterDrag + 35, .1));
      await swipe(tester, shelf, const Offset(-6, -100));
      expect(vertical.offset, greaterThan(100));
      expect(nav.sideMode, DesktopSideMode.none);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets('left swipe opens the last panel once and respects settings', (
    tester,
  ) async {
    final nav = DesktopNavController()
      ..lastOpenSideMode = DesktopSideMode.lyrics;
    addTearDown(nav.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: DesktopPanelSwipe(nav: nav, child: const SizedBox.expand()),
      ),
    );
    await swipe(tester, page, const Offset(-35, 0));
    await swipe(tester, page, const Offset(120, 0));
    expect(nav.sideMode, DesktopSideMode.none);
    nav.rightSideEnabled = false;
    await swipe(tester, page, const Offset(-120, 0));
    expect(nav.sideMode, DesktopSideMode.none);
    nav.rightSideEnabled = true;
    await swipe(tester, page, const Offset(-120, 0));
    expect(nav.sideMode, DesktopSideMode.lyrics);
    await swipe(tester, page, const Offset(-120, 0));
    expect(nav.sideMode, DesktopSideMode.lyrics);
    nav.tab = DesktopNavTab.player;
    await swipe(tester, page, const Offset(-120, 0));
    expect(nav.playerSideOpen, isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}

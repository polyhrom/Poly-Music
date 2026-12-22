import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/desktop/desktop_settings_view.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';
import 'package:poly_music/profile_rhythm_widget.dart';

void main() {

  testWidgets('ProfileWeeklyRhythm adapts compactly on wide vs narrow widths', (
    tester,
  ) async {
    Future<Size> pumpAt(double width) async {
      await tester.binding.setSurfaceSize(Size(width + 40, 500));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: ProfileWeeklyRhythm(
                  days: const [1.3, 0.0, 0.0, 0.23, 2.03, 0.0, 1.05],
                  playsCount: 1204,
                  peakDayPart: 'День',
                  topArtistName: 'Lil Peep',
                  onTapWeek: () {},
                  onTapArtist: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      return tester.getSize(find.byType(ProfileWeeklyRhythm));
    }

    final wideSize = await pumpAt(620);
    expect(wideSize.width, 620);
    // Compact side-by-side layout stays well under the old ~360px vertical bloat.
    expect(wideSize.height, lessThan(280));
    expect(find.text('ПТ'), findsOneWidget);
    expect(find.text('2ч 2м'), findsOneWidget);

    final narrowSize = await pumpAt(320);
    expect(narrowSize.width, 320);
    expect(narrowSize.height, lessThan(310));
  });

  testWidgets('DesktopSettingsView stretches full-width across resolutions', (
    tester,
  ) async {
    final nav = DesktopNavController();
    addTearDown(nav.dispose);

    for (final w in [720.0, 1180.0, 1760.0]) {
      await tester.binding.setSurfaceSize(Size(w, 900));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopSettingsView(nav: nav),
          ),
        ),
      );
      await tester.pump();
      final colSize = tester.getSize(
        find.descendant(
          of: find.byType(DesktopSettingsView),
          matching: find.byType(Column).first,
        ),
      );
      // On 1760px viewport, content stretches well beyond the old 940px cap.
      if (w >= 1400) {
        expect(colSize.width, greaterThan(1500));
      }
      expect(tester.takeException(), isNull);
    }
    await tester.binding.setSurfaceSize(null);
  });
}

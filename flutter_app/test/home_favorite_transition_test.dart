import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/anim_settings.dart';
import 'package:poly_music/home_favorite_transition.dart';
import 'package:poly_music/src/rust/api/core.dart';

void main() {
  Widget slot(String id, String label) => Directionality(
    textDirection: TextDirection.ltr,
    child: HomeFavoriteTransition(
      track: Track(
        source: 'local',
        id: id,
        title: label,
        artist: '',
        durationSec: 0,
        url: id,
      ),
      child: Text(label),
    ),
  );

  testWidgets('only a new track triggers a switch, even on rapid likes', (
    tester,
  ) async {
    await tester.pumpWidget(slot('1', 'A'));
    await tester.pumpWidget(slot('1', 'B'));
    expect(find.text('A'), findsNothing);
    await tester.pumpWidget(slot('2', 'C'));
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.text('B'), findsOneWidget);
    expect(find.text('C'), findsOneWidget);
    await tester.pumpWidget(slot('3', 'D'));
    await tester.pumpAndSettle();
    expect(find.byType(Text), findsOneWidget);
    expect(find.text('D'), findsOneWidget);
  });

  testWidgets('reduced mode fades only, off replaces immediately', (
    tester,
  ) async {
    final original = animQuality.value;
    addTearDown(() => animQuality.value = original);
    animQuality.value = AnimationQuality.reduced;
    await tester.pumpWidget(slot('1', 'A'));
    await tester.pumpWidget(slot('2', 'B'));
    expect(find.byType(SlideTransition), findsNothing);
    expect(find.byType(FadeTransition), findsNWidgets(2));
    animQuality.value = AnimationQuality.off;
    await tester.pumpWidget(slot('3', 'C'));
    expect(find.byType(Text), findsOneWidget);
    expect(find.byType(FadeTransition), findsNothing);
  });
}

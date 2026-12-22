import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/liquid_ink_chips.dart';
import 'package:poly_music/theme.dart';

void main() {
  tearDown(() {
    themePreset.value = defaultThemePresetId;
  });

  testWidgets('LiquidInkFilterBar fuses selected chip and detaches on re-tap', (
    tester,
  ) async {
    themePreset.value = lavaGlassPresetId;
    String? selected;

    await tester.pumpWidget(
      MaterialApp(
        theme: buildPresetTheme(presetById(lavaGlassPresetId)!),
        home: Scaffold(
          backgroundColor: const Color(0xFF020304),
          body: Center(
            child: StatefulBuilder(
              builder: (context, setState) => LiquidInkFilterBar(
                anchorCount: selected == null ? 24 : 16,
                anchorLabel: 'результатов',
                selectedId: selected,
                onSelect: (id) => setState(() => selected = id),
                items: const [
                  LiquidInkChipItem(id: 'soundcloud', label: 'SoundCloud'),
                  LiquidInkChipItem(id: 'youtube', label: 'YouTube'),
                  LiquidInkChipItem(id: 'bandcamp', label: 'Bandcamp'),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('24'), findsOneWidget);
    expect(find.text('SoundCloud'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('liquid_chip_youtube')));
    await tester.pump(const Duration(milliseconds: 180));
    await tester.pumpAndSettle();

    expect(selected, 'youtube');
    expect(find.text('16'), findsOneWidget);

    // Re-tap active chip to detach back to all
    await tester.tap(find.byKey(const ValueKey('liquid_chip_youtube')));
    await tester.pumpAndSettle();

    expect(selected, isNull);
    expect(find.text('24'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

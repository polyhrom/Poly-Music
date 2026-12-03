// Every stats tile in every size: no overflow anywhere, and a golden to eyeball.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/profile_model.dart';
import 'package:poly_music/stats_tiles.dart';
import 'package:poly_music/theme.dart';

Future<void> _loadFonts() async {
  Future<void> load(String family, String path) async {
    final f = File(path);
    if (!f.existsSync()) return;
    await (FontLoader(family)..addFont(Future.value(ByteData.sublistView(f.readAsBytesSync())))).load();
  }

  await load('Onest', 'assets/fonts/Onest.ttf');
  final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '';
  await load('MaterialIcons', '$home/dev/flutter/bin/cache/artifacts/material_fonts/materialicons-regular.otf');
}

void main() {
  setUpAll(_loadFonts);

  testWidgets('all tiles, all sizes', (tester) async {
    tester.view.physicalSize = const Size(412 * 2, 2600 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final stats = Profile.demo().stats!;
    StatsLayout all(TileSize s) => StatsLayout(StatsLayout.ids, {for (final id in StatsLayout.ids) id: s});
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: polyTheme(),
      home: Scaffold(
        body: ListView(padding: const EdgeInsets.all(16), children: [
          for (final s in TileSize.values) ...[
            Text(s.name, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            StatsSection(stats: stats, layout: all(s), playlists: 12, likes: 326),
            const SizedBox(height: 20),
          ],
        ]),
      ),
    ));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/stats_all_sizes.png'));
  });
}

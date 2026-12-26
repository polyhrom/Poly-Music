import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/artist_avatars.dart'
    show
        artistAvatarVersion,
        clearArtistAvatarsCache,
        isPlaceholderArtistAvatarUrl,
        lookupArtistAvatar,
        peekCachedArtistAvatar,
        rememberArtistAvatar;
import 'package:poly_music/poly_settings_controls.dart'
    show PolyDropdownOption, PolySettingsDropdown;
import 'package:poly_music/search_source_preset.dart'
    show debugLocalArtistOverride;
import 'package:poly_music/search_source_wheel.dart'
    show SearchSourceWheelPicker;
import 'package:poly_music/src/rust/api/core.dart' show Artist, Track;

void main() {
  tearDown(() {
    debugLocalArtistOverride = null;
    clearArtistAvatarsCache();
  });

  testWidgets('PolySettingsDropdown dismisses automatically on parent ListView scroll',
      (tester) async {
    final ctrl = ScrollController();
    String current = 'all';

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: ListView(
            controller: ctrl,
            children: [
              const SizedBox(height: 160),
              Center(
                child: StatefulBuilder(
                  builder: (context, setState) => PolySettingsDropdown<String>(
                    value: current,
                    options: const [
                      PolyDropdownOption(value: 'all', label: 'Все'),
                      PolyDropdownOption(value: 'min', label: 'Минимум'),
                      PolyDropdownOption(value: 'off', label: 'Выкл'),
                    ],
                    onChanged: (v) => setState(() => current = v),
                  ),
                ),
              ),
              const SizedBox(height: 1400),
            ],
          ),
        ),
      ),
    );

    // Open dropdown
    await tester.tap(find.text('Все'));
    await tester.pumpAndSettle();
    expect(find.text('Минимум'), findsOneWidget);
    expect(find.text('Выкл'), findsOneWidget);

    // Scroll ancestor ListView -> dropdown must auto-close instead of floating detached
    ctrl.jumpTo(120);
    await tester.pumpAndSettle();
    expect(find.text('Минимум'), findsNothing);
    expect(find.text('Выкл'), findsNothing);
    ctrl.dispose();
  });

  testWidgets('SearchSourceWheelPicker dismisses automatically on parent scroll',
      (tester) async {
    final ctrl = ScrollController();
    String selected = 'all';

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: ListView(
            controller: ctrl,
            children: [
              const SizedBox(height: 120),
              Center(
                child: StatefulBuilder(
                  builder: (context, setState) => SearchSourceWheelPicker(
                    selectedId: selected,
                    onSelected: (v) => setState(() => selected = v),
                  ),
                ),
              ),
              const SizedBox(height: 1400),
            ],
          ),
        ),
      ),
    );

    await tester.tap(find.text('Все источники'));
    for (var i = 0; i < 16; i++) {
      await tester.pump(const Duration(milliseconds: 25));
    }
    expect(find.text('SoundCloud'), findsOneWidget);

    ctrl.jumpTo(120);
    await tester.pump();
    expect(find.text('SoundCloud'), findsNothing);
    ctrl.dispose();
  });

  test('isPlaceholderArtistAvatarUrl rejects SoundCloud/generic silhouettes and accepts real photos',
      () {
    expect(isPlaceholderArtistAvatarUrl(null), isTrue);
    expect(isPlaceholderArtistAvatarUrl(''), isTrue);
    expect(
      isPlaceholderArtistAvatarUrl('https://a1.sndcdn.com/images/default_avatar_large.png'),
      isTrue,
    );
    expect(
      isPlaceholderArtistAvatarUrl(
        'https://cdn-images.dzcdn.net/images/artist/d41d8cd98f00b204e9800998ecf8427e/250x250.jpg',
      ),
      isTrue,
    );
    expect(
      isPlaceholderArtistAvatarUrl(
        'https://yt3.googleusercontent.com/real-ink-street-101-avatar=s800',
      ),
      isFalse,
    );
    expect(
      isPlaceholderArtistAvatarUrl(
        'https://avatars.yandex.net/get-music-content/12345/abc/400x400',
      ),
      isFalse,
    );
  });

  test('lookupArtistAvatar rejects SoundCloud default placeholder and falls back to YouTube real photo',
      () async {
    clearArtistAvatarsCache();
    final calledSources = <String>[];
    debugLocalArtistOverride = ({
      required String source,
      required String name,
      String? seedId,
    }) async {
      calledSources.add('$source:${seedId ?? ''}');
      if (source == 'soundcloud') {
        return Artist(
          name: name,
          avatar: 'https://a1.sndcdn.com/images/default_avatar_large.png',
          tracks: const <Track>[],
        );
      }
      if (source == 'youtube') {
        return Artist(
          name: name,
          avatar: 'https://yt3.googleusercontent.com/ink-street-101=s544',
          tracks: const <Track>[],
        );
      }
      return Artist(name: name, tracks: const <Track>[]);
    };

    // Even when primary source is soundcloud and returns default_avatar_large.png,
    // lookupArtistAvatar rejects it and resolves the real YouTube photo!
    final url = await lookupArtistAvatar('ink street 101', source: 'soundcloud');
    expect(url, 'https://yt3.googleusercontent.com/ink-street-101=s544');
    expect(calledSources.first, 'soundcloud:');
    expect(calledSources.contains('youtube:'), isTrue);
    expect(
      peekCachedArtistAvatar('INK STREET 101'),
      'https://yt3.googleusercontent.com/ink-street-101=s544',
    );

    // rememberArtistAvatar immediately updates memory cache and bumps artistAvatarVersion.
    final beforeVer = artistAvatarVersion.value;
    await rememberArtistAvatar(
      'New Artist',
      'https://yt3.googleusercontent.com/new-artist=s544',
    );
    expect(artistAvatarVersion.value, greaterThan(beforeVer));
    expect(
      peekCachedArtistAvatar('new artist'),
      'https://yt3.googleusercontent.com/new-artist=s544',
    );
  });
}

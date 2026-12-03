// Profile: privacy filtering (unit) and full-page renders of the design (golden PNGs
// in test/goldens/, regenerate with `flutter test test/profile_test.dart --update-goldens`).
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/profile_model.dart';
import 'package:poly_music/profile_view.dart';
import 'package:poly_music/theme.dart';

Future<void> _loadFonts() async {
  Future<void> load(String family, String path) async {
    final f = File(path);
    if (!f.existsSync()) return;
    final loader = FontLoader(family)..addFont(Future.value(ByteData.sublistView(f.readAsBytesSync())));
    await loader.load();
  }

  await load('Onest', 'assets/fonts/Onest.ttf');
  final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '';
  await load('MaterialIcons', '$home/dev/flutter/bin/cache/artifacts/material_fonts/materialicons-regular.otf');
}

Future<void> _render(WidgetTester tester, Widget view, String name, {Finder? tap}) async {
  tester.view.physicalSize = const Size(412 * 2, 2300 * 2);
  tester.view.devicePixelRatio = 2;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: polyTheme(),
    home: Scaffold(body: view),
  ));
  await tester.pump();
  if (tap != null) {
    await tester.tap(tap);
    await tester.pumpAndSettle();
  }
  await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/$name.png'));
}

void main() {
  profileClock = () => DateTime(2026, 10, 11, 20, 0);
  setUpAll(_loadFonts);

  group('asSeenBy', () {
    final own = Profile.demo(images: false);

    test('everyone: a stranger sees it all, cannot delete comments', () {
      final v = asSeenBy(own, const ProfilePrivacy(), isFriend: false);
      expect(v.activity, isNotNull);
      expect(v.stats, isNotNull);
      expect(v.showcase, isNotEmpty);
      expect(v.playlists, isNotEmpty);
      expect(v.friends, isNotEmpty);
      expect(v.friendsCount, isNotNull);
      expect(v.joinedAt, isNotNull);
      expect(v.commentsClosed, isFalse);
      expect(v.comments!.every((c) => !c.canDelete), isTrue);
    });

    test('friends-only sections: hidden from strangers, shown to friends', () {
      const p = ProfilePrivacy(activity: Vis.friends, stats: Vis.friends, social: Vis.friends, comments: Vis.friends);
      final stranger = asSeenBy(own, p, isFriend: false);
      expect(stranger.activity, isNull);
      expect(stranger.stats, isNull);
      expect(stranger.friends, isNull);
      expect(stranger.friendsCount, isNull);
      expect(stranger.followersCount, isNull);
      expect(stranger.comments, isNull);
      expect(stranger.commentsClosed, isTrue);
      expect(stranger.showcase, isNotEmpty);
      final friend = asSeenBy(own, p, isFriend: true);
      expect(friend.activity, isNotNull);
      expect(friend.stats, isNotNull);
      expect(friend.comments, isNotNull);
      expect(friend.friendState, FriendState.friends);
    });

    test('nobody: hidden even from friends; name and bio always stay', () {
      const p = ProfilePrivacy(
          activity: Vis.nobody, stats: Vis.nobody, showcase: Vis.nobody, playlists: Vis.nobody,
          social: Vis.nobody, comments: Vis.nobody, joined: Vis.nobody);
      final v = asSeenBy(own, p, isFriend: true);
      expect([v.activity, v.stats, v.showcase, v.playlists, v.friends, v.comments, v.joinedAt], everyElement(isNull));
      expect(v.commentsClosed, isTrue);
      expect(v.name, own.name);
      expect(v.bio, own.bio);
    });

    test('privacy json round-trip, unknown keys -> defaults', () {
      const p = ProfilePrivacy(stats: Vis.nobody, comments: Vis.friends);
      final back = ProfilePrivacy.fromJson(p.toJson());
      expect(back.stats, Vis.nobody);
      expect(back.comments, Vis.friends);
      expect(back.activity, Vis.everyone);
      expect(ProfilePrivacy.fromJson({'stats': 'weird'}).stats, Vis.everyone);
      expect(ProfilePrivacy.fromJson(null).joined, Vis.everyone);
    });

    test('fromJson: only id and name', () {
      final p = Profile.fromJson({'id': 7, 'name': 'Bob'});
      expect(p.username, isNull);
      expect(p.showcase, isNull);
      expect(p.commentsClosed, isFalse);
    });

    test('pluralRu', () {
      expect(pluralRu(1, 'друг', 'друга', 'друзей'), 'друг');
      expect(pluralRu(3, 'друг', 'друга', 'друзей'), 'друга');
      expect(pluralRu(11, 'друг', 'друга', 'друзей'), 'друзей');
      expect(pluralRu(21, 'друг', 'друга', 'друзей'), 'друг');
      expect(pluralRu(25, 'друг', 'друга', 'друзей'), 'друзей');
    });
  });

  group('render', () {
    final demo = Profile.demo(images: false);
    final fresh = Profile(
      id: 1, name: 'Ильназ', username: 'ilnaz',
      showcase: const [], playlists: const [], friends: const [], comments: const [],
      stats: const ProfileStats(hours: 0, plays: 0, topArtists: []),
      friendsCount: 0, followersCount: 0, followingCount: 0,
      joinedAt: DateTime(2026, 10, 11),
    );

    testWidgets('own, view', (t) async {
      await _render(t, ProfileView(profile: demo, own: true, editing: false), 'p1_own_view');
    });
    testWidgets('own, editing', (t) async {
      await _render(t, ProfileView(profile: demo, own: true, editing: true), 'p2_own_editing');
    });
    testWidgets('visitor, full', (t) async {
      await _render(t, ProfileView(profile: asSeenBy(demo, const ProfilePrivacy(), isFriend: false), own: false, editing: false),
          'p3_visitor_full');
    });
    testWidgets('visitor, almost everything private', (t) async {
      const p = ProfilePrivacy(
          activity: Vis.nobody, stats: Vis.nobody, showcase: Vis.nobody, playlists: Vis.friends,
          social: Vis.friends, comments: Vis.nobody, joined: Vis.everyone);
      await _render(t, ProfileView(profile: asSeenBy(demo, p, isFriend: false), own: false, editing: false),
          'p4_visitor_private');
    });
    testWidgets('own new account, view', (t) async {
      await _render(t, ProfileView(profile: fresh, own: true, editing: false), 'p5_new_view');
    });
    testWidgets('own new account, editing', (t) async {
      await _render(t, ProfileView(profile: fresh, own: true, editing: true), 'p6_new_editing');
    });
    testWidgets('friends sheet', (t) async {
      await _render(
          t,
          Builder(builder: (ctx) => Center(child: FilledButton(
              onPressed: () => showPeopleSheet(ctx, title: 'Друзья', people: demo.friends!), child: const Text('open')))),
          'p7_friends_sheet',
          tap: find.text('open'));
    });
    testWidgets('privacy settings', (t) async {
      await _render(t, PrivacySettingsPage(initial: const ProfilePrivacy(stats: Vis.friends, comments: Vis.nobody), onChanged: (_) {}),
          'p8_privacy');
    });
  });
}

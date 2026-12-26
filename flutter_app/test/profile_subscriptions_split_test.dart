import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/desktop/desktop_motion.dart';
import 'package:poly_music/desktop/desktop_profile_view.dart';
import 'package:poly_music/i18n.dart';
import 'package:poly_music/profile_model.dart';
import 'package:poly_music/profile_view.dart';

void main() {
  setUp(() {
    appLang.value = 'ru';
  });

  test('Profile.fromJson parses followers, following_users, and followed_artists with privacy', () {
    final p = Profile.fromJson({
      'id': 7,
      'name': 'Alex',
      'username': 'alex',
      'friends_count': 2,
      'followers_count': 1,
      'following_count': 1,
      'followers': [
        {'id': 11, 'name': 'Max', 'username': 'max'},
      ],
      'following_users': [
        {'id': 12, 'name': 'Kate', 'username': 'kate'},
      ],
      'followed_artists': [
        {'source': 'soundcloud', 'name': 'Lil Peep', 'avatar': ''},
        {'source': 'youtube', 'name': 'Nirvana', 'avatar': ''},
      ],
    });

    expect(p.followers?.length, 1);
    expect(p.followers?.first.username, 'max');
    expect(p.followingUsers?.length, 1);
    expect(p.followingUsers?.first.username, 'kate');
    expect(p.followedArtists?.length, 2);

    final hiddenSocial = asSeenBy(
      p,
      const ProfilePrivacy(social: Vis.nobody, follows: Vis.everyone),
      isFriend: false,
    );
    expect(hiddenSocial.followingUsers, isNull);
    expect(hiddenSocial.followers, isNull);
    expect(hiddenSocial.followedArtists?.length, 2);
  });

  testWidgets('ProfileView sums user subscriptions and followed artists in counter', (tester) async {
    final p = Profile(
      id: 1,
      name: 'Polyhrom',
      username: 'polyhrom',
      friendsCount: 3,
      followersCount: 2,
      followingCount: 1,
      followedArtists: const [
        ProfileArtist(source: 'soundcloud', name: 'Lil Peep'),
        ProfileArtist(source: 'youtube', name: 'FACE'),
      ],
    );

    var openedFollowing = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ProfileView(
            profile: p,
            own: true,
            onOpenFollowing: () => openedFollowing = true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1 outgoing user + 2 followed artists = 3 подписки
    expect(find.text('3'), findsAtLeastNWidgets(2));
    expect(find.text('подписки'), findsOneWidget);

    await tester.tap(find.text('3').last);
    await tester.pump();
    expect(openedFollowing, isTrue);
  });

  testWidgets('showSubscriptionsSheet splits into Друзья and Исполнители pills and toggles cleanly', (tester) async {
    final toggled = <(String, bool)>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () => showSubscriptionsSheet(
                ctx,
                people: const [
                  ProfileUser(id: 10, name: 'Dima', username: 'dima'),
                ],
                artists: const [
                  ProfileArtist(source: 'soundcloud', name: 'Lil Peep'),
                  ProfileArtist(source: 'youtube', name: 'Nirvana'),
                ],
                own: true,
                onToggleArtistFollow: (a, follow) async {
                  toggled.add((a.name, follow));
                },
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    expect(find.text('Подписки'), findsOneWidget);
    expect(find.text('Друзья'), findsOneWidget);
    expect(find.text('Исполнители'), findsOneWidget);
    // Default section is Друзья since people is non-empty.
    expect(find.text('Dima'), findsOneWidget);
    expect(find.text('Lil Peep'), findsNothing);

    // Switch to Исполнители pill.
    await tester.tap(find.text('Исполнители'));
    await tester.pumpAndSettle();
    expect(find.text('Lil Peep'), findsOneWidget);
    expect(find.text('Nirvana'), findsOneWidget);
    expect(find.text('Dima'), findsNothing);

    // Toggle artist follow button.
    await tester.tap(find.text('В подписках').first);
    await tester.pumpAndSettle();
    expect(toggled, [('Lil Peep', false)]);
    expect(find.text('Подписаться'), findsOneWidget);
  });

  testWidgets('showSubscriptionsSheet auto-selects Исполнители when user subscriptions list is empty', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () => showSubscriptionsSheet(
                ctx,
                people: const [],
                artists: const [
                  ProfileArtist(source: 'soundcloud', name: 'Killstation'),
                ],
                own: false,
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    expect(find.text('Killstation'), findsOneWidget);
    await tester.tap(find.text('Друзья'));
    await tester.pumpAndSettle();
    expect(find.text('Нет подписок на друзей'), findsOneWidget);
  });

  testWidgets('DesktopEqualHeightPair rescales immediately when left child grows past right and shrinks back', (tester) async {
    var leftItems = 2;
    late StateSetter setOuter;
    const leftKey = Key('left_card');
    const rightKey = Key('right_card');

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: StatefulBuilder(
              builder: (context, setState) {
                setOuter = setState;
                return DesktopEqualHeightPair(
                  gap: 16,
                  leftWidth: 320,
                  rightWidth: 260,
                  left: Container(
                    key: leftKey,
                    color: Colors.purple,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (var i = 0; i < leftItems; i++)
                          SizedBox(height: 80, child: Text('Track $i')),
                      ],
                    ),
                  ),
                  right: Container(
                    key: rightKey,
                    color: Colors.blue,
                    child: const SizedBox(height: 300),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Initially left natural height is 160, right is 300 -> both stretch to 300.
    expect(tester.getSize(find.byKey(leftKey)).height, 300.0);
    expect(tester.getSize(find.byKey(rightKey)).height, 300.0);

    // Grow left to 5 items (400px > 300px) WITHOUT unmounting -> both must immediately grow to 400 with 0 overflow!
    setOuter(() => leftItems = 5);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byKey(leftKey)).height, 400.0);
    expect(tester.getSize(find.byKey(rightKey)).height, 400.0);

    // Shrink left back to 1 item (80px < 300px) -> both immediately shrink back to 300!
    setOuter(() => leftItems = 1);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byKey(leftKey)).height, 300.0);
    expect(tester.getSize(find.byKey(rightKey)).height, 300.0);
  });

  testWidgets('DesktopHorizontalTabTransition uses Clip.none when settled so borders/shadows never clip', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: DesktopHorizontalTabTransition(
            tabIndex: 0,
            child: SizedBox(width: 400, height: 100),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final clip = tester.widget<ClipRect>(find.byType(ClipRect));
    expect(clip.clipBehavior, Clip.none);
  });
}

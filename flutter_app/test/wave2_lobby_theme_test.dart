import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/app_gradient.dart';
import 'package:poly_music/notifications.dart';
import 'package:poly_music/profile_model.dart';
import 'package:poly_music/profile_view.dart';
import 'package:poly_music/social.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/together.dart';

void main() {
  group('Wave 2 models & Visitor theme contracts', () {
    test('AppGradient parses and serializes accent hex alongside mode/color/art', () {
      final parsed = AppGradient.fromJson({
        'mode': 'color',
        'color': '#2ec4b6',
        'accent': '#f59e0b',
      });
      expect(parsed.mode, 'color');
      expect(parsed.on, isTrue);
      expect(parsed.color, const Color(0xFF2EC4B6));
      expect(parsed.accent, const Color(0xFFF59E0B));

      final json = parsed.toJson();
      expect(json['mode'], 'color');
      expect(json['color'], '#2ec4b6');
      expect(json['accent'], '#f59e0b');

      final offWithAccent = AppGradient.fromJson({
        'mode': 'off',
        'accent': '#3fbf7f',
      });
      expect(offWithAccent.on, isFalse);
      expect(offWithAccent.accent, const Color(0xFF3FBF7F));
      expect(offWithAccent.toJson()['accent'], '#3fbf7f');
    });

    test('NotifyPrefs & InviteExceptions round-trip and ApiException translates invite_disabled', () {
      final prefs = NotifyPrefs.fromJson({
        'friends': false,
        'lobby_invite_notify': true,
        'lobby_invite_privacy': 'exceptions',
        'lobby_invite_exceptions': {
          'mode': 'allow',
          'user_ids': [42, 7, 42, -1],
        },
      });
      expect(prefs.friends, isFalse);
      expect(prefs.lobbyInviteNotify, isTrue);
      expect(prefs.lobbyInvitePrivacy, 'exceptions');
      expect(prefs.lobbyInviteExceptions.mode, 'allow');
      expect(prefs.lobbyInviteExceptions.userIds, [42, 7]);
      expect(lobbyInvitePrivacySubtitle(prefs), contains('Только выбранные'));

      final back = NotifyPrefs.fromJson(prefs.toJson());
      expect(back.lobbyInvitePrivacy, 'exceptions');
      expect(back.lobbyInviteExceptions.mode, 'allow');
      expect(back.lobbyInviteExceptions.userIds, [42, 7]);

      expect(
        ApiException('invite_disabled').message,
        'Пользователь ограничил приглашения в лобби',
      );
    });

    test('RoomChatMessage parses sender metadata and timestamps', () {
      final msg = RoomChatMessage.fromJson({
        'id': 9,
        'user_id': 15,
        'username': 'mira',
        'name': 'Мира',
        'avatar_url': '/avatars/15.webp',
        'text': 'Ставь следующий трек!',
        'created_at': 1763220000,
      });
      expect(msg.id, 9);
      expect(msg.userId, 15);
      expect(msg.handle, 'mira');
      expect(msg.name, 'Мира');
      expect(msg.avatarUrl, '$apiBase/avatars/15.webp');
      expect(msg.text, 'Ставь следующий трек!');
      expect(msg.createdAt.millisecondsSinceEpoch, 1763220000 * 1000);
    });
  });

  testWidgets('VisitorProfileThemeScope isolates visitor palette/glass from viewer and reverts on pop', (tester) async {
    const viewerCrimson = Color(0xFFEF4444);
    const visitorAmber = Color(0xFFF59E0B);
    const visitorTeal = Color(0xFF2EC4B6);
    const visitorGreen = Color(0xFF3FBF7F);

    final viewerTheme = glassTheme(polyTheme(viewerCrimson));
    ThemeData? capturedHome;
    ThemeData? capturedVisitorA;
    ThemeData? capturedVisitorB;
    ThemeData? capturedVisitorDefault;

    await tester.pumpWidget(
      MaterialApp(
        theme: viewerTheme,
        home: Builder(
          builder: (homeCtx) {
            capturedHome = Theme.of(homeCtx);
            return Scaffold(
              body: Column(
                children: [
                  ElevatedButton(
                    onPressed: () {
                      Navigator.of(homeCtx).push(MaterialPageRoute<void>(
                        builder: (_) => VisitorProfileThemeScope(
                          visitorTheme: const AppGradient(
                            mode: 'color',
                            color: visitorTeal,
                            accent: visitorAmber,
                          ),
                          builder: (ctx, hasGrad) {
                            capturedVisitorA = Theme.of(ctx);
                            return Scaffold(
                              backgroundColor: hasGrad ? Colors.transparent : null,
                              body: Center(
                                child: ElevatedButton(
                                  onPressed: () => Navigator.of(ctx).pop(),
                                  child: const Text('PopA'),
                                ),
                              ),
                            );
                          },
                        ),
                      ));
                    },
                    child: const Text('OpenVisitorA'),
                  ),
                  ElevatedButton(
                    onPressed: () {
                      Navigator.of(homeCtx).push(MaterialPageRoute<void>(
                        builder: (_) => VisitorProfileThemeScope(
                          visitorTheme: const AppGradient(
                            mode: 'off',
                            accent: visitorGreen,
                          ),
                          builder: (ctx, _) {
                            capturedVisitorB = Theme.of(ctx);
                            return Scaffold(
                              body: Center(
                                child: ElevatedButton(
                                  onPressed: () => Navigator.of(ctx).pop(),
                                  child: const Text('PopB'),
                                ),
                              ),
                            );
                          },
                        ),
                      ));
                    },
                    child: const Text('OpenVisitorB'),
                  ),
                  ElevatedButton(
                    onPressed: () {
                      Navigator.of(homeCtx).push(MaterialPageRoute<void>(
                        builder: (_) => VisitorProfileThemeScope(
                          visitorTheme: null,
                          builder: (ctx, _) {
                            capturedVisitorDefault = Theme.of(ctx);
                            return Scaffold(
                              body: Center(
                                child: ElevatedButton(
                                  onPressed: () => Navigator.of(ctx).pop(),
                                  child: const Text('PopDefault'),
                                ),
                              ),
                            );
                          },
                        ),
                      ));
                    },
                    child: const Text('OpenVisitorDefault'),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );

    expect(capturedHome!.colorScheme.primary, polyTheme(viewerCrimson).colorScheme.primary);
    expect(capturedHome!.scaffoldBackgroundColor, Colors.transparent);

    // Visit User A (color gradient + amber accent -> glass ON with amber seed, 0.72/0.75 chip alphas)
    await tester.tap(find.text('OpenVisitorA'));
    await tester.pumpAndSettle();

    expect(capturedVisitorA!.colorScheme.primary, polyTheme(visitorAmber).colorScheme.primary);
    expect(capturedVisitorA!.scaffoldBackgroundColor, Colors.transparent);
    expect(capturedVisitorA!.colorScheme.secondaryContainer.a, closeTo(0.72, 0.01));
    expect(capturedVisitorA!.colorScheme.tertiaryContainer.a, closeTo(0.75, 0.01));
    expect(capturedVisitorA!.bottomSheetTheme.modalBackgroundColor!.a, closeTo(1.0, 0.001));

    await tester.tap(find.text('PopA'));
    await tester.pumpAndSettle();

    // Visit User B (mode: 'off', green accent -> solid opaque surfaces, NO glass leak from viewer!)
    await tester.tap(find.text('OpenVisitorB'));
    await tester.pumpAndSettle();

    expect(capturedVisitorB!.colorScheme.primary, polyTheme(visitorGreen).colorScheme.primary);
    expect(capturedVisitorB!.scaffoldBackgroundColor, isNot(Colors.transparent));
    expect(capturedVisitorB!.colorScheme.surfaceContainer.a, closeTo(1.0, 0.001));

    await tester.tap(find.text('PopB'));
    await tester.pumpAndSettle();

    // Visit User Default (null theme -> neutral violet seed, opaque surfaces)
    await tester.tap(find.text('OpenVisitorDefault'));
    await tester.pumpAndSettle();

    expect(capturedVisitorDefault!.colorScheme.primary, polyTheme(seed).colorScheme.primary);
    expect(capturedVisitorDefault!.scaffoldBackgroundColor, isNot(Colors.transparent));

    await tester.tap(find.text('PopDefault'));
    await tester.pumpAndSettle();

    // Viewer's own theme remains intact
    expect(capturedHome!.colorScheme.primary, polyTheme(viewerCrimson).colorScheme.primary);
    expect(capturedHome!.scaffoldBackgroundColor, Colors.transparent);
  });

  testWidgets('ProfileView renders compact friend headphones button with room badge and showcase track menu', (tester) async {
    tester.view.physicalSize = const Size(360 * 2, 1600 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);

    var listenTapped = 0;
    ProfileTrack? menuTrack;
    final friendProfile = Profile.demo(images: false).copyWith(friendState: FriendState.friends);

    await tester.pumpWidget(
      MaterialApp(
        theme: polyTheme(),
        home: Scaffold(
          body: ProfileView(
            profile: friendProfile,
            own: false,
            friendInRoom: true,
            onFriendAction: () {},
            onListenTogether: () => listenTapped++,
            onShare: () {},
            onTrackMenu: (t) => menuTrack = t,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull);
    final togetherBtn = find.widgetWithIcon(IconButton, Icons.headphones_rounded);
    expect(togetherBtn, findsOneWidget);
    expect(find.byType(Badge), findsWidgets);

    await tester.tap(togetherBtn);
    await tester.pump();
    expect(listenTapped, 1);

    final moreButtons = find.byIcon(Icons.more_vert_rounded);
    expect(moreButtons, findsWidgets);
    await tester.tap(moreButtons.first);
    await tester.pump();
    expect(menuTrack?.id, friendProfile.showcase!.first.id);
  });

  testWidgets('PrivacySettingsPage scrolls to lobby invite row and opens privacy picker sheet', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: polyTheme(),
        home: PrivacySettingsPage(
          initial: const ProfilePrivacy(),
          onChanged: (_) {},
          showLobbyPrivacy: true,
        ),
      ),
    );
    await tester.pump();

    await tester.scrollUntilVisible(
      find.text('Кто может звать в лобби'),
      180,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(find.text('Кто может звать в лобби'));
    await tester.pumpAndSettle();

    expect(find.text('Кто может звать в лобби'), findsOneWidget);
    await tester.tap(find.text('Кто может звать в лобби'));
    await tester.pumpAndSettle();

    expect(find.text('Войди в аккаунт, чтобы настроить приватность лобби'), findsOneWidget);
  });
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/auth_page.dart';
import 'package:poly_music/auth_swipe_intro.dart';

void main() {
  testWidgets('AuthSwipeIntro renders curtain and implodes on upward swipe',
      (tester) async {
    var signInTapped = false;
    var signUpTapped = false;

    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: AuthSwipeIntro(
          onChooseSignIn: () => signInTapped = true,
          onChooseSignUp: () => signUpTapped = true,
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('auth_swipe_intro_cta')), findsOneWidget);
    expect(find.text('Свайпни вверх, чтобы начать'), findsOneWidget);

    // Swipe upward to trigger the liquid-drop implosion
    await tester.drag(find.byType(AuthSwipeIntro), const Offset(0, -280));
    await tester.pumpAndSettle(const Duration(milliseconds: 1200));

    // Phase 1 swipe curtain is dismissed and welcome stage CTAs are live
    expect(find.byKey(const ValueKey('auth_swipe_intro_cta')), findsNothing);
    expect(find.byKey(const ValueKey('auth_intro_sign_in_btn')), findsOneWidget);
    expect(find.byKey(const ValueKey('auth_intro_sign_up_btn')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('auth_intro_sign_in_btn')));
    await tester.pump();
    expect(signInTapped, isTrue);

    await tester.tap(find.byKey(const ValueKey('auth_intro_sign_up_btn')));
    await tester.pump();
    expect(signUpTapped, isTrue);
  });

  testWidgets(
    'AuthPage on Android shows swipe intro and opens Register tab',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: const AuthPage(),
      ),
    );
    await tester.pump();

    // Mobile starts on the liquid-drop onboarding curtain
    expect(find.byKey(const ValueKey('auth_mobile_intro')), findsOneWidget);

    // Tap chevron CTA to implode curtain -> welcome stage
    await tester.tap(find.byKey(const ValueKey('auth_swipe_intro_cta')));
    await tester.pumpAndSettle(const Duration(milliseconds: 1200));

    // Choose "Создать аккаунт" -> lands directly on Registration tab
    await tester.tap(find.byKey(const ValueKey('auth_intro_sign_up_btn')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('auth_mobile_form')), findsOneWidget);
    expect(find.text('Повторить пароль'), findsOneWidget);
    expect(find.byKey(const ValueKey('auth_back_to_intro_btn')), findsOneWidget);

    // Stepping back returns to the welcome drop stage
    await tester.tap(find.byKey(const ValueKey('auth_back_to_intro_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('auth_mobile_intro')), findsOneWidget);
  });

  testWidgets('AuthSwipeIntro renders cleanly on compact 360x640 phone',
      (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: AuthSwipeIntro(
          onChooseSignIn: () {},
          onChooseSignUp: () {},
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('auth_swipe_intro_cta')));
    await tester.pumpAndSettle(const Duration(milliseconds: 1200));

    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('auth_intro_sign_in_btn')), findsOneWidget);
    expect(find.byKey(const ValueKey('auth_intro_sign_up_btn')), findsOneWidget);
  });

  testWidgets(
    'AuthPage on Windows skips mobile swipe intro',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: const AuthPage(),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('auth_mobile_intro')), findsNothing);
    expect(find.text('Poly Music'), findsOneWidget);
  });
}

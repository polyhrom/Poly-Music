import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/confirm_dialog.dart';
import 'package:poly_music/i18n.dart';
import 'package:poly_music/theme.dart';

void main() {
  tearDown(() {
    appLang.value = 'ru';
  });

  testWidgets('showPolyConfirmDialog renders title, message, Да/Нет and returns false on Нет', (tester) async {
    bool? result;
    final theme = polyTheme();

    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                result = await showPolyConfirmDialog(
                  context,
                  title: 'Удалить плейлист?',
                  message: 'Плейлист будет удалён безвозвратно.',
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    expect(find.text('Удалить плейлист?'), findsOneWidget);
    expect(find.text('Плейлист будет удалён безвозвратно.'), findsOneWidget);
    expect(find.text('Нет'), findsOneWidget);
    expect(find.text('Да'), findsOneWidget);

    final yesBtn = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Да'),
    );
    final bgColor = yesBtn.style?.backgroundColor?.resolve(const <WidgetState>{});
    expect(bgColor, equals(theme.colorScheme.error));

    await tester.tap(find.text('Нет'));
    await tester.pumpAndSettle();

    expect(result, isFalse);
    expect(find.text('Удалить плейлист?'), findsNothing);
  });

  testWidgets('showPolyConfirmDialog returns true on Да', (tester) async {
    bool? result;

    await tester.pumpWidget(
      MaterialApp(
        theme: polyTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                result = await showPolyConfirmDialog(
                  context,
                  title: 'Выйти из аккаунта?',
                  message: 'Данные останутся на телефоне, но синхронизация остановится.',
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    expect(find.text('Выйти из аккаунта?'), findsOneWidget);
    expect(find.text('Данные останутся на телефоне, но синхронизация остановится.'), findsOneWidget);
    expect(find.text('Нет'), findsOneWidget);
    expect(find.text('Да'), findsOneWidget);

    await tester.tap(find.text('Да'));
    await tester.pumpAndSettle();

    expect(result, isTrue);
    expect(find.text('Выйти из аккаунта?'), findsNothing);
  });

  testWidgets('showPolyConfirmDialog supports non-danger accent, English labels, and 280dp Fold cover width', (tester) async {
    tester.view.physicalSize = const Size(280 * 2, 650 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    appLang.value = 'en';

    bool? result;
    final theme = polyTheme();

    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                result = await showPolyConfirmDialog(
                  context,
                  title: tr('Сбросить эквалайзер?'),
                  message: tr('Все полосы эквалайзера вернутся к 0 дБ.'),
                  isDanger: false,
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('Reset equalizer?'), findsOneWidget);
    expect(find.text('All equalizer bands will return to 0 dB.'), findsOneWidget);
    expect(find.text('No'), findsOneWidget);
    expect(find.text('Yes'), findsOneWidget);

    final yesBtn = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Yes'),
    );
    final bgColor = yesBtn.style?.backgroundColor?.resolve(const <WidgetState>{});
    expect(bgColor, equals(theme.colorScheme.primary));

    await tester.tap(find.text('Yes'));
    await tester.pumpAndSettle();

    expect(result, isTrue);
  });
}

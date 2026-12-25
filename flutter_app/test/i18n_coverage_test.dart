import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/i18n.dart';
import 'package:poly_music/poly_settings_controls.dart';

String _stripDartComments(String src) {
  final out = StringBuffer();
  var i = 0;
  final n = src.length;
  while (i < n) {
    final c = src[i];
    if (c == '/' && i + 1 < n && src[i + 1] == '/') {
      final nl = src.indexOf('\n', i + 2);
      if (nl == -1) break;
      out.write('\n');
      i = nl + 1;
    } else if (c == '/' && i + 1 < n && src[i + 1] == '*') {
      final end = src.indexOf('*/', i + 2);
      if (end == -1) break;
      out.write(' ');
      i = end + 2;
    } else if (c == "'" || c == '"') {
      if (i + 2 < n && src.substring(i, i + 3) == '$c$c$c') {
        final end = src.indexOf('$c$c$c', i + 3);
        if (end == -1) {
          out.write(src.substring(i));
          break;
        }
        out.write(src.substring(i, end + 3));
        i = end + 3;
      } else {
        var j = i + 1;
        while (j < n) {
          if (src[j] == r'\') {
            j += 2;
          } else if (src[j] == c) {
            j += 1;
            break;
          } else {
            j += 1;
          }
        }
        out.write(src.substring(i, j));
        i = j;
      }
    } else {
      out.write(c);
      i += 1;
    }
  }
  return out.toString();
}

String _unescapeDartLiteral(String raw) {
  final out = StringBuffer();
  var i = 0;
  while (i < raw.length) {
    if (raw[i] == r'\' && i + 1 < raw.length) {
      final nxt = raw[i + 1];
      switch (nxt) {
        case 'n':
          out.write('\n');
          i += 2;
        case 'r':
          out.write('\r');
          i += 2;
        case 't':
          out.write('\t');
          i += 2;
        case r'\':
          out.write(r'\');
          i += 2;
        case "'":
          out.write("'");
          i += 2;
        case '"':
          out.write('"');
          i += 2;
        case r'$':
          out.write(r'$');
          i += 2;
        default:
          out.write(nxt);
          i += 2;
      }
    } else {
      out.write(raw[i]);
      i += 1;
    }
  }
  return out.toString();
}

/// Scans all `lib/**/*.dart` files (excluding `i18n*.dart` and `src/rust/**`)
/// and extracts every static `tr('...')` / `tr("...")` key.
Map<String, List<String>> _extractStaticTrKeys() {
  final libDir = Directory('lib');
  expect(libDir.existsSync(), isTrue);

  final trCallRe = RegExp(
    r"""(?<![A-Za-z0-9_.])tr\(\s*((?:(['"])(?:\\.|(?!\2).)*\2\s*)+),?\s*\)""",
    dotAll: true,
  );
  final strLitRe = RegExp(r"""(['"])((?:\\.|(?!\1).)*)\1""");

  final keys = <String, List<String>>{};
  for (final entity in libDir.listSync(recursive: true)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    final norm = entity.path.replaceAll('\\', '/');
    if (norm.contains('/src/rust/') ||
        norm.endsWith('/i18n.dart') ||
        norm.endsWith('/i18n_es.dart') ||
        norm.endsWith('/i18n_pt_br.dart') ||
        norm.endsWith('/i18n_pt_pt.dart')) {
      continue;
    }
    final text = _stripDartComments(entity.readAsStringSync());
    for (final m in trCallRe.allMatches(text)) {
      final parts = <String>[];
      var hasUnescapedInterp = false;
      for (final sm in strLitRe.allMatches(m.group(1)!)) {
        final raw = sm.group(2)!;
        if (RegExp(r'(?<!\\)\$').hasMatch(raw)) {
          hasUnescapedInterp = true;
          break;
        }
        parts.add(_unescapeDartLiteral(raw));
      }
      if (hasUnescapedInterp) continue;
      final key = parts.join();
      keys.putIfAbsent(key, () => <String>[]).add(norm);
    }
  }
  return keys;
}

List<String> _placeholders(String s) {
  final matches = RegExp(r'\{[a-zA-Z0-9_]+\}').allMatches(s);
  final list = matches.map((m) => m.group(0)!).toList()..sort();
  return list;
}

void main() {
  tearDown(() {
    appLang.value = 'ru';
  });

  group('Language normalization & supported metadata', () {
    test('normalizeLang maps all 5 supported locales & legacy variants', () {
      expect(normalizeLang('ru'), 'ru');
      expect(normalizeLang('ru-RU'), 'ru');
      expect(normalizeLang('en'), 'en');
      expect(normalizeLang('EN'), 'en');
      expect(normalizeLang('en-US'), 'en');
      expect(normalizeLang('es'), 'es');
      expect(normalizeLang('es-ES'), 'es');
      expect(normalizeLang('es_MX'), 'es');
      expect(normalizeLang('pt'), 'pt_BR');
      expect(normalizeLang('pt_BR'), 'pt_BR');
      expect(normalizeLang('pt-BR'), 'pt_BR');
      expect(normalizeLang('pt-br'), 'pt_BR');
      expect(normalizeLang('pt_PT'), 'pt_PT');
      expect(normalizeLang('pt-PT'), 'pt_PT');
      expect(normalizeLang('pt-pt'), 'pt_PT');
      expect(normalizeLang(null), 'ru');
      expect(normalizeLang(''), 'ru');
      expect(normalizeLang('fr'), 'ru');
    });

    test('kSupportedLanguages exposes all 5 languages with native labels', () {
      expect(kSupportedLanguages.map((e) => e.code).toList(), [
        'ru',
        'en',
        'es',
        'pt_BR',
        'pt_PT',
      ]);
      expect(kSupportedLanguages.map((e) => e.nativeLabel).toList(), [
        'Русский',
        'English',
        'Español',
        'Português (Brasil)',
        'Português (Portugal)',
      ]);
      expect(kSupportedLanguages.map((e) => e.shortBadge).toList(), [
        'RU',
        'EN',
        'ES',
        'PT-BR',
        'PT-PT',
      ]);
      expect(languageOptionFor('pt-pt').code, 'pt_PT');
    });
  });

  group('Localization helpers across all 5 languages', () {
    test('isRussianLang and trLang resolve properly with fallbacks', () {
      appLang.value = 'ru';
      expect(isRussianLang, isTrue);
      expect(
        trLang(ru: 'Привет', en: 'Hello', es: 'Hola', ptBr: 'Oi', ptPt: 'Olá'),
        'Привет',
      );

      appLang.value = 'en';
      expect(isRussianLang, isFalse);
      expect(
        trLang(ru: 'Привет', en: 'Hello', es: 'Hola', ptBr: 'Oi', ptPt: 'Olá'),
        'Hello',
      );

      appLang.value = 'es';
      expect(
        trLang(ru: 'Привет', en: 'Hello', es: 'Hola', ptBr: 'Oi', ptPt: 'Olá'),
        'Hola',
      );

      appLang.value = 'pt_BR';
      expect(
        trLang(ru: 'Привет', en: 'Hello', es: 'Hola', ptBr: 'Oi', ptPt: 'Olá'),
        'Oi',
      );

      appLang.value = 'pt_PT';
      expect(
        trLang(ru: 'Привет', en: 'Hello', es: 'Hola', ptBr: 'Oi', ptPt: 'Olá'),
        'Olá',
      );
      expect(trLang(ru: 'Привет', en: 'Hello', ptBr: 'Oi'), 'Oi');
    });

    test('decimal & formatDecimal use dot for EN and comma for RU/ES/PT', () {
      for (final lang in ['ru', 'es', 'pt_BR', 'pt_PT']) {
        appLang.value = lang;
        expect(decimal(5.5, 1), '5,5');
        expect(formatDecimal(12.34, 2), '12,34');
      }
      appLang.value = 'en';
      expect(decimal(5.5, 1), '5.5');
      expect(formatDecimal(12.34, 2), '12.34');
    });

    test('plural supports all 5 languages, casing, and pt_BR vs pt_PT nouns', () {
      appLang.value = 'ru';
      expect(plural(1, 'трек', 'трека', 'треков', 'track', 'tracks'), 'трек');
      expect(plural(2, 'трек', 'трека', 'треков', 'track', 'tracks'), 'трека');
      expect(plural(5, 'трек', 'трека', 'треков', 'track', 'tracks'), 'треков');
      expect(plural(21, 'трек', 'трека', 'треков', 'track', 'tracks'), 'трек');

      appLang.value = 'en';
      expect(plural(1, 'трек', 'трека', 'треков', 'track', 'tracks'), 'track');
      expect(plural(3, 'трек', 'трека', 'треков', 'track', 'tracks'), 'tracks');

      appLang.value = 'es';
      expect(plural(1, 'трек', 'трека', 'треков', 'track', 'tracks'), 'pista');
      expect(plural(3, 'трек', 'трека', 'треков', 'track', 'tracks'), 'pistas');
      expect(plural(2, 'ТРЕК', 'ТРЕКА', 'ТРЕКОВ', 'TRACK', 'TRACKS'), 'PISTAS');

      appLang.value = 'pt_BR';
      expect(plural(1, 'лайк', 'лайка', 'лайков', 'like', 'likes'), 'curtida');
      expect(plural(4, 'лайк', 'лайка', 'лайков', 'like', 'likes'), 'curtidas');
      expect(plural(2, 'файл', 'файла', 'файлов', 'file', 'files'), 'arquivos');

      appLang.value = 'pt_PT';
      expect(plural(1, 'лайк', 'лайка', 'лайков', 'like', 'likes'), 'gosto');
      expect(plural(4, 'лайк', 'лайка', 'лайков', 'like', 'likes'), 'gostos');
      expect(plural(2, 'файл', 'файла', 'файлов', 'file', 'files'), 'ficheiros');
    });

    test('localized weekday & month helpers work for all 5 languages', () {
      expect(localizedWeekdayShort(0, lang: 'ru'), 'ПН');
      expect(localizedWeekdayShort(6, lang: 'ru'), 'ВС');
      expect(localizedWeekdayShort(0, lang: 'en'), 'MO');
      expect(localizedWeekdayShort(6, lang: 'en'), 'SU');
      expect(localizedWeekdayShort(0, lang: 'es'), 'LU');
      expect(localizedWeekdayShort(6, lang: 'es'), 'DO');
      expect(localizedWeekdayShort(0, lang: 'pt_BR'), 'SEG');
      expect(localizedWeekdayShort(6, lang: 'pt_BR'), 'DOM');
      expect(localizedWeekdayShort(0, lang: 'pt_PT'), 'SEG');
      expect(localizedWeekdayShort(6, lang: 'pt_PT'), 'DOM');

      expect(localizedMonthShort(1, lang: 'ru'), 'янв');
      expect(localizedMonthShort(1, lang: 'en'), 'Jan');
      expect(localizedMonthShort(1, lang: 'es'), 'ene');
      expect(localizedMonthShort(1, lang: 'pt_BR'), 'jan');
      expect(localizedMonthShort(1, lang: 'pt_PT'), 'jan');

      expect(localizedMonthGenitive(3, lang: 'ru'), 'марта');
      expect(localizedMonthGenitive(3, lang: 'en'), 'March');
      expect(localizedMonthGenitive(3, lang: 'es'), 'marzo');
      expect(localizedMonthGenitive(3, lang: 'pt_BR'), 'março');
      expect(localizedMonthGenitive(3, lang: 'pt_PT'), 'março');

      final dt = DateTime(2026, 3, 5);
      expect(formatLocalizedDayMonth(dt, lang: 'ru'), '5 марта');
      expect(formatLocalizedDayMonth(dt, lang: 'en'), 'March 5');
      expect(formatLocalizedDayMonth(dt, lang: 'es'), '5 de marzo');
      expect(formatLocalizedDayMonth(dt, lang: 'pt_BR'), '5 de março');
      expect(formatLocalizedMonthYear(dt, lang: 'pt_PT'), 'março de 2026');
    });

    test('authentic pt_BR vs pt_PT vocabulary distinctions are preserved', () {
      expect(trForLang('Скачать', 'pt_BR').toLowerCase(), contains('baixar'));
      expect(
        trForLang('Скачать', 'pt_PT').toLowerCase(),
        contains('transferir'),
      );
      expect(trForLang('Настройки', 'pt_BR').toLowerCase(), contains('configura'));
      expect(trForLang('Настройки', 'pt_PT').toLowerCase(), contains('defini'));
      expect(trForLang('Поделиться', 'pt_BR').toLowerCase(), contains('compartilh'));
      expect(trForLang('Поделиться', 'pt_PT').toLowerCase(), contains('partilh'));
      expect(trForLang('Пароль', 'pt_BR').toLowerCase(), contains('senha'));
      expect(trForLang('Пароль', 'pt_PT').toLowerCase(), contains('palavra-passe'));
      expect(
        trForLang('Слушать вместе', 'pt_BR').toLowerCase(),
        contains('ouvir juntos'),
      );
      expect(
        trForLang('Слушать вместе', 'pt_PT').toLowerCase(),
        contains('ouvir em conjunto'),
      );
    });
  });

  group('100% i18n coverage & placeholder integrity across lib/', () {
    final dicts = <String, Map<String, String>>{
      'en': i18nEnMap,
      'es': i18nEsMap,
      'pt_BR': i18nPtBrMap,
      'pt_PT': i18nPtPtMap,
    };

    test('every static tr(...) call in lib/**/*.dart exists in en, es, pt_BR, pt_PT', () {
      final usedKeys = _extractStaticTrKeys();
      expect(usedKeys.length, greaterThan(1000));

      final failures = <String>[];
      for (final entry in dicts.entries) {
        final lang = entry.key;
        final map = entry.value;
        final missing = usedKeys.keys.where((k) => !map.containsKey(k)).toList()
          ..sort();
        if (missing.isNotEmpty) {
          failures.add(
            '$lang missing ${missing.length} used keys (first 20):\n'
            '${missing.take(20).map((k) => '  - "$k" (${usedKeys[k]!.first})').join('\n')}',
          );
        }
      }
      expect(failures, isEmpty, reason: failures.join('\n\n'));
    });

    test('all 4 target dictionaries have 100% key parity with _en and zero Cyrillic leaks', () {
      final enKeys = i18nEnMap.keys.toSet();
      final cyrRe = RegExp(r'[А-Яа-яЁё]');

      for (final entry in dicts.entries) {
        final lang = entry.key;
        final map = entry.value;

        final missingFromEn = enKeys.difference(map.keys.toSet()).toList()
          ..sort();
        expect(
          missingFromEn,
          isEmpty,
          reason:
              '$lang missing ${missingFromEn.length} keys from _en:\n'
              '${missingFromEn.take(20).join('\n')}',
        );

        final emptyVals = <String>[];
        final cyrLeaks = <String>[];
        for (final kv in map.entries) {
          if (kv.value.trim().isEmpty) {
            emptyVals.add(kv.key);
          }
          if (cyrRe.hasMatch(kv.value)) {
            cyrLeaks.add('${kv.key} -> ${kv.value}');
          }
        }
        expect(
          emptyVals,
          isEmpty,
          reason: '$lang has empty values: ${emptyVals.take(10)}',
        );
        expect(
          cyrLeaks,
          isEmpty,
          reason: '$lang has Cyrillic leaks:\n${cyrLeaks.take(20).join('\n')}',
        );
      }
    });

    test('every {placeholder} in Russian keys is preserved verbatim in en, es, pt_BR, pt_PT', () {
      final mismatches = <String>[];
      for (final entry in dicts.entries) {
        final lang = entry.key;
        for (final kv in entry.value.entries) {
          final srcPh = _placeholders(kv.key);
          final dstPh = _placeholders(kv.value);
          if (srcPh.length != dstPh.length ||
              !List.generate(srcPh.length, (i) => srcPh[i] == dstPh[i])
                  .every((ok) => ok)) {
            mismatches.add(
              '[$lang] "${kv.key}" ($srcPh) -> "${kv.value}" ($dstPh)',
            );
          }
        }
      }
      expect(
        mismatches,
        isEmpty,
        reason:
            'Placeholder mismatches (${mismatches.length}):\n'
            '${mismatches.take(20).join('\n')}',
      );
    });
  });

  group('5-language Flow selector dropdown widget', () {
    testWidgets(
      'renders all 5 languages with native labels and badges in dark & light Flow themes without overflow',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        for (final brightness in [Brightness.dark, Brightness.light]) {
          appLang.value = 'ru';
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(brightness: brightness),
              home: Scaffold(
                body: Center(
                  child: ValueListenableBuilder<String>(
                    valueListenable: appLang,
                    builder: (_, lang, _) => ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 2,
                      ),
                      leading: const Icon(Icons.translate_rounded),
                      title: Text(
                        tr('Язык / Language'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        tr('Язык интерфейса приложения'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: PolySettingsDropdown<String>(
                        key: const ValueKey('test_lang_dropdown'),
                        value: normalizeLang(lang),
                        minMenuWidth: 230,
                        options: [
                          for (final opt in kSupportedLanguages)
                            PolyDropdownOption<String>(
                              value: opt.code,
                              label: opt.nativeLabel,
                              subtitle: opt.shortBadge,
                            ),
                        ],
                        onChanged: (code) => appLang.value = normalizeLang(code),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );

          expect(find.text('Русский'), findsOneWidget);
          await tester.tap(find.byKey(const ValueKey('test_lang_dropdown')));
          await tester.pumpAndSettle();

          for (final opt in kSupportedLanguages) {
            expect(find.text(opt.nativeLabel), findsWidgets);
          }
          expect(find.text('PT-BR'), findsOneWidget);
          expect(find.text('PT-PT'), findsOneWidget);

          await tester.tap(find.text('Português (Portugal)'));
          await tester.pumpAndSettle();
          expect(appLang.value, 'pt_PT');
          expect(find.text('Português (Portugal)'), findsOneWidget);
        }
      },
    );
  });
}

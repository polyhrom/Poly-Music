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
        norm.endsWith('/i18n_pt_pt.dart') ||
        norm.endsWith('/i18n_fr.dart') ||
        norm.endsWith('/i18n_de.dart')) {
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

List<String> _findDuplicateMapKeysInSource(String path, String marker) {
  final src = File(path).readAsStringSync();
  final idx = src.indexOf(marker);
  expect(idx, isNonNegative, reason: 'Marker "$marker" not found in $path');
  final endIdx = src.indexOf('\n};', idx);
  expect(endIdx, isNonNegative, reason: 'Closing "};" not found in $path');
  final body = src.substring(idx, endIdx);
  final keyLineRe = RegExp(
    r"""^\s*(['"])((?:\\.|(?!\1).)*)\1\s*:""",
    multiLine: true,
  );
  final seen = <String>{};
  final dups = <String>[];
  for (final m in keyLineRe.allMatches(body)) {
    final k = _unescapeDartLiteral(m.group(2)!);
    if (!seen.add(k)) dups.add(k);
  }
  return dups;
}

void main() {
  tearDown(() {
    appLang.value = 'ru';
  });

  group('Language normalization & supported metadata', () {
    test('normalizeLang maps all 7 supported locales & legacy variants', () {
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
      expect(normalizeLang('fr'), 'fr');
      expect(normalizeLang('FR'), 'fr');
      expect(normalizeLang('fr_fr'), 'fr');
      expect(normalizeLang('fr-fr'), 'fr');
      expect(normalizeLang('fr_ca'), 'fr');
      expect(normalizeLang('fr-BE'), 'fr');
      expect(normalizeLang('de'), 'de');
      expect(normalizeLang('DE'), 'de');
      expect(normalizeLang('de_de'), 'de');
      expect(normalizeLang('de-de'), 'de');
      expect(normalizeLang('de_at'), 'de');
      expect(normalizeLang('de_ch'), 'de');
      expect(normalizeLang('de-LI'), 'de');
      expect(normalizeLang(null), 'ru');
      expect(normalizeLang(''), 'ru');
      expect(normalizeLang('ja'), 'ru');
    });

    test('kSupportedLanguages exposes all 7 languages with native labels', () {
      expect(kSupportedLanguages.map((e) => e.code).toList(), [
        'ru',
        'en',
        'es',
        'pt_BR',
        'pt_PT',
        'fr',
        'de',
      ]);
      expect(kSupportedLanguages.map((e) => e.nativeLabel).toList(), [
        'Русский',
        'English',
        'Español',
        'Português (Brasil)',
        'Português (Portugal)',
        'Français',
        'Deutsch',
      ]);
      expect(kSupportedLanguages.map((e) => e.shortBadge).toList(), [
        'RU',
        'EN',
        'ES',
        'PT-BR',
        'PT-PT',
        'FR',
        'DE',
      ]);
      expect(languageOptionFor('pt-pt').code, 'pt_PT');
      expect(languageOptionFor('fr-CA').code, 'fr');
      expect(languageOptionFor('de-CH').code, 'de');
    });
  });

  group('Localization helpers across all 7 languages', () {
    test('isRussianLang and trLang resolve properly with fallbacks', () {
      appLang.value = 'ru';
      expect(isRussianLang, isTrue);
      expect(
        trLang(
          ru: 'Привет',
          en: 'Hello',
          es: 'Hola',
          ptBr: 'Oi',
          ptPt: 'Olá',
          fr: 'Salut',
          de: 'Hallo',
        ),
        'Привет',
      );

      appLang.value = 'en';
      expect(isRussianLang, isFalse);
      expect(
        trLang(
          ru: 'Привет',
          en: 'Hello',
          es: 'Hola',
          ptBr: 'Oi',
          ptPt: 'Olá',
          fr: 'Salut',
          de: 'Hallo',
        ),
        'Hello',
      );

      appLang.value = 'es';
      expect(
        trLang(
          ru: 'Привет',
          en: 'Hello',
          es: 'Hola',
          ptBr: 'Oi',
          ptPt: 'Olá',
          fr: 'Salut',
          de: 'Hallo',
        ),
        'Hola',
      );

      appLang.value = 'pt_BR';
      expect(
        trLang(
          ru: 'Привет',
          en: 'Hello',
          es: 'Hola',
          ptBr: 'Oi',
          ptPt: 'Olá',
          fr: 'Salut',
          de: 'Hallo',
        ),
        'Oi',
      );

      appLang.value = 'pt_PT';
      expect(
        trLang(
          ru: 'Привет',
          en: 'Hello',
          es: 'Hola',
          ptBr: 'Oi',
          ptPt: 'Olá',
          fr: 'Salut',
          de: 'Hallo',
        ),
        'Olá',
      );
      expect(trLang(ru: 'Привет', en: 'Hello', ptBr: 'Oi'), 'Oi');

      appLang.value = 'fr';
      expect(isRussianLang, isFalse);
      expect(
        trLang(
          ru: 'Привет',
          en: 'Hello',
          es: 'Hola',
          ptBr: 'Oi',
          ptPt: 'Olá',
          fr: 'Salut',
          de: 'Hallo',
        ),
        'Salut',
      );
      expect(trLang(ru: 'Привет', en: 'Hello'), 'Hello');

      appLang.value = 'de';
      expect(isRussianLang, isFalse);
      expect(
        trLang(
          ru: 'Привет',
          en: 'Hello',
          es: 'Hola',
          ptBr: 'Oi',
          ptPt: 'Olá',
          fr: 'Salut',
          de: 'Hallo',
        ),
        'Hallo',
      );
      expect(trLang(ru: 'Привет', en: 'Hello'), 'Hello');
    });

    test('decimal & formatDecimal use dot for EN and comma for RU/ES/PT/FR/DE', () {
      for (final lang in ['ru', 'es', 'pt_BR', 'pt_PT', 'fr', 'de']) {
        appLang.value = lang;
        expect(decimal(5.5, 1), '5,5');
        expect(formatDecimal(12.34, 2), '12,34');
      }
      appLang.value = 'en';
      expect(decimal(5.5, 1), '5.5');
      expect(formatDecimal(12.34, 2), '12.34');
    });

    test('plural supports all 7 languages, FR 0/1 singular, DE capitalization, and casing', () {
      appLang.value = 'ru';
      expect(plural(1, 'трек', 'трека', 'треков', 'track', 'tracks'), 'трек');
      expect(plural(2, 'трек', 'трека', 'треков', 'track', 'tracks'), 'трека');
      expect(plural(5, 'трек', 'трека', 'треков', 'track', 'tracks'), 'треков');
      expect(plural(21, 'трек', 'трека', 'треков', 'track', 'tracks'), 'трек');

      appLang.value = 'en';
      expect(plural(0, 'трек', 'трека', 'треков', 'track', 'tracks'), 'tracks');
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

      appLang.value = 'fr';
      expect(plural(0, 'трек', 'трека', 'треков', 'track', 'tracks'), 'piste');
      expect(plural(1, 'трек', 'трека', 'треков', 'track', 'tracks'), 'piste');
      expect(plural(2, 'трек', 'трека', 'треков', 'track', 'tracks'), 'pistes');
      expect(plural(2, 'ТРЕК', 'ТРЕКА', 'ТРЕКОВ', 'TRACK', 'TRACKS'), 'PISTES');
      expect(plural(0, 'файл', 'файла', 'файлов', 'file', 'files'), 'fichier');
      expect(plural(3, 'файл', 'файла', 'файлов', 'file', 'files'), 'fichiers');
      expect(plural(1, 'друг', 'друга', 'друзей', 'friend', 'friends'), 'ami');
      expect(plural(5, 'друг', 'друга', 'друзей', 'friend', 'friends'), 'amis');

      appLang.value = 'de';
      expect(plural(0, 'лайк', 'лайка', 'лайков', 'like', 'likes'), 'Likes');
      expect(plural(1, 'лайк', 'лайка', 'лайков', 'like', 'likes'), 'Like');
      expect(plural(4, 'лайк', 'лайка', 'лайков', 'like', 'likes'), 'Likes');
      expect(plural(1, 'файл', 'файла', 'файлов', 'file', 'files'), 'Datei');
      expect(plural(2, 'файл', 'файла', 'файлов', 'file', 'files'), 'Dateien');
      expect(plural(1, 'трек', 'трека', 'треков', 'track', 'tracks'), 'Titel');
      expect(plural(5, 'трек', 'трека', 'треков', 'track', 'tracks'), 'Titel');
      expect(plural(2, 'ТРЕК', 'ТРЕКА', 'ТРЕКОВ', 'TRACK', 'TRACKS'), 'TITEL');
      expect(plural(1, 'друг', 'друга', 'друзей', 'friend', 'friends'), 'Freund');
      expect(plural(3, 'друг', 'друга', 'друзей', 'friend', 'friends'), 'Freunde');
    });

    test('localized weekday, month & date helpers work for all 7 languages', () {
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
      expect(localizedWeekdayShort(0, lang: 'fr'), 'LU');
      expect(localizedWeekdayShort(6, lang: 'fr'), 'DI');
      expect(localizedWeekdayShort(0, lang: 'de'), 'MO');
      expect(localizedWeekdayShort(6, lang: 'de'), 'SO');

      expect(localizedWeekdayMedium(0, lang: 'fr'), 'Lun');
      expect(localizedWeekdayMedium(6, lang: 'fr'), 'Dim');
      expect(localizedWeekdayMedium(0, lang: 'de'), 'Mo');
      expect(localizedWeekdayMedium(6, lang: 'de'), 'So');

      expect(localizedMonthShort(1, lang: 'ru'), 'янв');
      expect(localizedMonthShort(1, lang: 'en'), 'Jan');
      expect(localizedMonthShort(1, lang: 'es'), 'ene');
      expect(localizedMonthShort(1, lang: 'pt_BR'), 'jan');
      expect(localizedMonthShort(1, lang: 'pt_PT'), 'jan');
      expect(localizedMonthShort(1, lang: 'fr'), 'janv.');
      expect(localizedMonthShort(3, lang: 'de'), 'Mär');

      expect(localizedMonthGenitive(3, lang: 'ru'), 'марта');
      expect(localizedMonthGenitive(3, lang: 'en'), 'March');
      expect(localizedMonthGenitive(3, lang: 'es'), 'marzo');
      expect(localizedMonthGenitive(3, lang: 'pt_BR'), 'março');
      expect(localizedMonthGenitive(3, lang: 'pt_PT'), 'março');
      expect(localizedMonthGenitive(3, lang: 'fr'), 'mars');
      expect(localizedMonthGenitive(3, lang: 'de'), 'März');

      expect(localizedMonthFull(2, lang: 'fr'), 'Février');
      expect(localizedMonthFull(3, lang: 'de'), 'März');

      final dt = DateTime(2026, 3, 5);
      expect(formatLocalizedDayMonth(dt, lang: 'ru'), '5 марта');
      expect(formatLocalizedDayMonth(dt, lang: 'en'), 'March 5');
      expect(formatLocalizedDayMonth(dt, lang: 'es'), '5 de marzo');
      expect(formatLocalizedDayMonth(dt, lang: 'pt_BR'), '5 de março');
      expect(formatLocalizedDayMonth(dt, lang: 'fr'), '5 mars');
      expect(formatLocalizedDayMonth(DateTime(2026, 1, 1), lang: 'fr'), '1er janvier');
      expect(formatLocalizedDayMonth(dt, lang: 'de'), '5. März');
      expect(formatLocalizedDayMonth(dt, lang: 'de', includeYear: true), '5. März 2026');

      expect(formatLocalizedMonthYear(dt, lang: 'pt_PT'), 'março de 2026');
      expect(formatLocalizedMonthYear(dt, lang: 'fr'), 'mars 2026');
      expect(formatLocalizedMonthYear(dt, lang: 'de'), 'März 2026');

      expect(formatLocalizedWeekdayDate(dt, lang: 'fr'), 'Jeu, 5 mars');
      expect(formatLocalizedWeekdayDate(dt, lang: 'de'), 'Do, 5. Mär');
    });

    test('authentic pt_BR, pt_PT, fr, and de vocabulary distinctions are preserved', () {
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

      // Authentic French (fr)
      expect(trForLang('Настройки', 'fr'), 'Paramètres');
      expect(trForLang('Любимое', 'fr'), 'Favoris');
      expect(trForLang('Загрузки', 'fr'), 'Téléchargements');
      expect(trForLang('Слушать вместе', 'fr'), 'Écouter ensemble');
      expect(trForLang('МОЯ ВОЛНА', 'fr'), 'MA VAGUE');
      expect(trForLang('Сохранить', 'fr'), 'Enregistrer');
      expect(trForLang('Поделиться', 'fr'), 'Partager');
      expect(trForLang('Удалить', 'fr'), 'Supprimer');
      expect(trForLang('Пароль', 'fr'), 'Mot de passe');

      // Authentic German (de)
      expect(trForLang('Настройки', 'de'), 'Einstellungen');
      expect(trForLang('Любимое', 'de'), 'Favoriten');
      expect(trForLang('Загрузки', 'de'), 'Downloads');
      expect(trForLang('Слушать вместе', 'de'), 'Zusammen hören');
      expect(trForLang('МОЯ ВОЛНА', 'de'), 'MEINE WELLE');
      expect(trForLang('Сохранить', 'de'), 'Speichern');
      expect(trForLang('Поделиться', 'de'), 'Teilen');
      expect(trForLang('Удалить', 'de'), 'Löschen');
      expect(trForLang('Пароль', 'de'), 'Passwort');
    });
  });

  group('100% i18n coverage & placeholder integrity across lib/', () {
    final dicts = <String, Map<String, String>>{
      'en': i18nEnMap,
      'es': i18nEsMap,
      'pt_BR': i18nPtBrMap,
      'pt_PT': i18nPtPtMap,
      'fr': i18nFrMap,
      'de': i18nDeMap,
    };

    test('every static tr(...) call in lib/**/*.dart exists in en, es, pt_BR, pt_PT, fr, de', () {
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

    test('zero duplicate keys in all 6 dictionary source files', () {
      final sources = <(String, String)>[
        ('lib/i18n.dart', 'const Map<String, String> _en = <String, String>{'),
        ('lib/i18n_es.dart', 'const Map<String, String> kI18nEs = <String, String>{'),
        ('lib/i18n_pt_br.dart', 'const Map<String, String> kI18nPtBr = <String, String>{'),
        ('lib/i18n_pt_pt.dart', 'const Map<String, String> kI18nPtPt = <String, String>{'),
        ('lib/i18n_fr.dart', 'const Map<String, String> kI18nFr = <String, String>{'),
        ('lib/i18n_de.dart', 'const Map<String, String> kI18nDe = <String, String>{'),
      ];
      for (final (path, marker) in sources) {
        final dups = _findDuplicateMapKeysInSource(path, marker);
        expect(
          dups,
          isEmpty,
          reason: '$path contains ${dups.length} duplicate keys: ${dups.take(10)}',
        );
      }
    });

    test('all 6 target dictionaries have 100% key parity (2,118/2,118), zero empty, zero Cyrillic, and zero forbidden copy', () {
      final enKeys = i18nEnMap.keys.toSet();
      expect(enKeys.length, greaterThanOrEqualTo(2099));
      expect(enKeys.length, 2118);
      final cyrRe = RegExp(r'[А-Яа-яЁё]');
      final forbiddenRe = RegExp(
        r'(gratuit\s+(pour\s+toujours|à\s+jamais)|gratuitement\s+pour\s+toujours|'
        r'für\s+immer\s+kostenlos|kostenlos\s+für\s+immer|dauerhaft\s+kostenlos|ewig\s+kostenlos|'
        r'free\s+forever|gratis\s+para\s+siempre|grátis\s+para\s+sempre)',
        caseSensitive: false,
      );

      for (final entry in dicts.entries) {
        final lang = entry.key;
        final map = entry.value;

        expect(
          map.length,
          enKeys.length,
          reason: '$lang key count ${map.length} != ${enKeys.length}',
        );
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
        final forbiddenHits = <String>[];
        for (final kv in map.entries) {
          if (kv.value.trim().isEmpty) {
            emptyVals.add(kv.key);
          }
          if (cyrRe.hasMatch(kv.value)) {
            cyrLeaks.add('${kv.key} -> ${kv.value}');
          }
          if (forbiddenRe.hasMatch(kv.value)) {
            forbiddenHits.add('${kv.key} -> ${kv.value}');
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
        expect(
          forbiddenHits,
          isEmpty,
          reason: '$lang has forbidden copy:\n${forbiddenHits.take(20).join('\n')}',
        );
      }
    });

    test('every {placeholder} in Russian keys is preserved verbatim in en, es, pt_BR, pt_PT, fr, de', () {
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

  group('7-language Flow selector dropdown widget', () {
    testWidgets(
      'renders all 7 languages with native labels and badges in dark & light Flow themes without overflow',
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
          expect(find.text('FR'), findsOneWidget);
          expect(find.text('DE'), findsOneWidget);

          await tester.tap(find.text('Français'));
          await tester.pumpAndSettle();
          expect(appLang.value, 'fr');
          expect(find.text('Français'), findsOneWidget);
          expect(find.text('Langue / Language'), findsOneWidget);

          await tester.tap(find.byKey(const ValueKey('test_lang_dropdown')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Deutsch'));
          await tester.pumpAndSettle();
          expect(appLang.value, 'de');
          expect(find.text('Deutsch'), findsOneWidget);
          expect(find.text('Sprache / Language'), findsOneWidget);
        }
      },
    );
  });
}

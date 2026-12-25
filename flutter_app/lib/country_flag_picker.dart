import 'package:flutter/material.dart';

import 'i18n.dart';
import 'theme.dart' show polyFontFallback;

class CountryFlagOption {
  const CountryFlagOption({
    required this.flag,
    required this.ru,
    required this.en,
    required this.code,
  });

  final String flag;
  final String ru;
  final String en;
  final String code;

  String get label => tr(ru);
}

const List<CountryFlagOption> kCountryFlags = [
  CountryFlagOption(flag: '🇷🇺', ru: 'Россия', en: 'Russia', code: 'RU'),
  CountryFlagOption(flag: '🇯🇵', ru: 'Япония', en: 'Japan', code: 'JP'),
  CountryFlagOption(flag: '🇨🇳', ru: 'Китай', en: 'China', code: 'CN'),
  CountryFlagOption(flag: '🇰🇿', ru: 'Казахстан', en: 'Kazakhstan', code: 'KZ'),
  CountryFlagOption(flag: '🇧🇾', ru: 'Беларусь', en: 'Belarus', code: 'BY'),
  CountryFlagOption(flag: '🇺🇦', ru: 'Украина', en: 'Ukraine', code: 'UA'),
  CountryFlagOption(flag: '🇺🇸', ru: 'США', en: 'USA', code: 'US'),
  CountryFlagOption(flag: '🇰🇷', ru: 'Южная Корея', en: 'South Korea', code: 'KR'),
  CountryFlagOption(flag: '🇩🇪', ru: 'Германия', en: 'Germany', code: 'DE'),
  CountryFlagOption(flag: '🇬🇧', ru: 'Великобритания', en: 'UK', code: 'GB'),
  CountryFlagOption(flag: '🇫🇷', ru: 'Франция', en: 'France', code: 'FR'),
  CountryFlagOption(flag: '🇮🇹', ru: 'Италия', en: 'Italy', code: 'IT'),
  CountryFlagOption(flag: '🇪🇸', ru: 'Испания', en: 'Spain', code: 'ES'),
  CountryFlagOption(flag: '🇹🇷', ru: 'Турция', en: 'Turkey', code: 'TR'),
  CountryFlagOption(flag: '🇵🇱', ru: 'Польша', en: 'Poland', code: 'PL'),
  CountryFlagOption(flag: '🇦🇲', ru: 'Армения', en: 'Armenia', code: 'AM'),
  CountryFlagOption(flag: '🇬🇪', ru: 'Грузия', en: 'Georgia', code: 'GE'),
  CountryFlagOption(flag: '🇦🇿', ru: 'Азербайджан', en: 'Azerbaijan', code: 'AZ'),
  CountryFlagOption(flag: '🇺🇿', ru: 'Узбекистан', en: 'Uzbekistan', code: 'UZ'),
  CountryFlagOption(flag: '🇰🇬', ru: 'Кыргызстан', en: 'Kyrgyzstan', code: 'KG'),
  CountryFlagOption(flag: '🇲🇩', ru: 'Молдова', en: 'Moldova', code: 'MD'),
  CountryFlagOption(flag: '🇱🇻', ru: 'Латвия', en: 'Latvia', code: 'LV'),
  CountryFlagOption(flag: '🇱🇹', ru: 'Литва', en: 'Lithuania', code: 'LT'),
  CountryFlagOption(flag: '🇪🇪', ru: 'Эстония', en: 'Estonia', code: 'EE'),
  CountryFlagOption(flag: '🇫🇮', ru: 'Финляндия', en: 'Finland', code: 'FI'),
  CountryFlagOption(flag: '🇸🇪', ru: 'Швеция', en: 'Sweden', code: 'SE'),
  CountryFlagOption(flag: '🇳🇴', ru: 'Норвегия', en: 'Norway', code: 'NO'),
  CountryFlagOption(flag: '🇳🇱', ru: 'Нидерланды', en: 'Netherlands', code: 'NL'),
  CountryFlagOption(flag: '🇨🇭', ru: 'Швейцария', en: 'Switzerland', code: 'CH'),
  CountryFlagOption(flag: '🇦🇹', ru: 'Австрия', en: 'Austria', code: 'AT'),
  CountryFlagOption(flag: '🇨🇿', ru: 'Чехия', en: 'Czechia', code: 'CZ'),
  CountryFlagOption(flag: '🇷🇸', ru: 'Сербия', en: 'Serbia', code: 'RS'),
  CountryFlagOption(flag: '🇵🇹', ru: 'Португалия', en: 'Portugal', code: 'PT'),
  CountryFlagOption(flag: '🇬🇷', ru: 'Греция', en: 'Greece', code: 'GR'),
  CountryFlagOption(flag: '🇮🇱', ru: 'Израиль', en: 'Israel', code: 'IL'),
  CountryFlagOption(flag: '🇦🇪', ru: 'ОАЭ', en: 'UAE', code: 'AE'),
  CountryFlagOption(flag: '🇹🇭', ru: 'Таиланд', en: 'Thailand', code: 'TH'),
  CountryFlagOption(flag: '🇻🇳', ru: 'Вьетнам', en: 'Vietnam', code: 'VN'),
  CountryFlagOption(flag: '🇮🇳', ru: 'Индия', en: 'India', code: 'IN'),
  CountryFlagOption(flag: '🇮🇩', ru: 'Индонезия', en: 'Indonesia', code: 'ID'),
  CountryFlagOption(flag: '🇨🇦', ru: 'Канада', en: 'Canada', code: 'CA'),
  CountryFlagOption(flag: '🇧🇷', ru: 'Бразилия', en: 'Brazil', code: 'BR'),
  CountryFlagOption(flag: '🇦🇷', ru: 'Аргентина', en: 'Argentina', code: 'AR'),
  CountryFlagOption(flag: '🇲🇽', ru: 'Мексика', en: 'Mexico', code: 'MX'),
  CountryFlagOption(flag: '🇦🇺', ru: 'Австралия', en: 'Australia', code: 'AU'),
  CountryFlagOption(flag: '🇹🇼', ru: 'Тайвань', en: 'Taiwan', code: 'TW'),
];

void insertFlagAtCursor(
  TextEditingController ctrl,
  String flag, {
  int? maxLength,
}) {
  final text = ctrl.text;
  final sel = ctrl.selection;
  final start = sel.isValid && sel.start >= 0 && sel.start <= text.length ? sel.start : text.length;
  final end = sel.isValid && sel.end >= start && sel.end <= text.length ? sel.end : start;
  final next = text.replaceRange(start, end, flag);
  if (maxLength != null && maxLength >= 0 && next.characters.length > maxLength) {
    return;
  }
  ctrl.value = TextEditingValue(
    text: next,
    selection: TextSelection.collapsed(offset: start + flag.length),
  );
}

Future<void> showCountryFlagPicker(
  BuildContext context,
  TextEditingController controller, {
  int? maxLength,
}) async {
  var query = '';
  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialogState) {
        final q = query.trim().toLowerCase();
        final filtered = q.isEmpty
            ? kCountryFlags
            : kCountryFlags
                .where(
                  (c) =>
                      c.label.toLowerCase().contains(q) ||
                      c.ru.toLowerCase().contains(q) ||
                      c.en.toLowerCase().contains(q) ||
                      c.code.toLowerCase().contains(q) ||
                      c.flag.contains(q),
                )
                .toList();
        return AlertDialog(
          title: Text(tr('Выбрать флаг страны')),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420, maxHeight: 360),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  autofocus: true,
                  decoration: InputDecoration(
                    hintText: tr('Поиск страны…'),
                    prefixIcon: const Icon(Icons.search_rounded, size: 20),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
                    isDense: true,
                  ),
                  onChanged: (v) => setDialogState(() => query = v),
                ),
                const SizedBox(height: 12),
                Flexible(
                  child: SingleChildScrollView(
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final c in filtered)
                          ActionChip(
                            onPressed: () {
                              insertFlagAtCursor(
                                controller,
                                c.flag,
                                maxLength: maxLength,
                              );
                              Navigator.of(ctx).pop();
                            },
                            label: Text(
                              '${c.flag} ${c.code}',
                              style: const TextStyle(
                                fontSize: 13.5,
                                fontFamilyFallback: polyFontFallback,
                              ),
                            ),
                            tooltip: c.label,
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(tr('Отмена')),
            ),
          ],
        );
      },
    ),
  );
}

class CountryFlagSuffixButton extends StatelessWidget {
  const CountryFlagSuffixButton({
    super.key,
    required this.controller,
    this.maxLength,
  });

  final TextEditingController controller;
  final int? maxLength;

  @override
  Widget build(BuildContext context) {
    final effectiveMaxLength =
        maxLength ?? context.findAncestorWidgetOfExactType<TextField>()?.maxLength;
    return IconButton(
      tooltip: tr('Добавить флаг страны'),
      onPressed: () => showCountryFlagPicker(
        context,
        controller,
        maxLength: effectiveMaxLength,
      ),
      icon: const Icon(Icons.flag_outlined, size: 20),
    );
  }
}

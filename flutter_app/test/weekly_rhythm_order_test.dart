import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/profile_rhythm_widget.dart';

void main() {
  group('rollingWeekToMonToSun (Ticket #36)', () {
    test('maps Tuesday rolling window [Wed..Tue] so Monday is Mon(0) and Tuesday is Tue(1)', () {
      // 2026-12-22 is a Tuesday (weekday == 2).
      // Rolling 7-day window [today-6 .. today]:
      //   idx 0: Wed 2026-12-16 -> 0.5h
      //   idx 1: Thu 2026-12-17 -> 1.0h
      //   idx 2: Fri 2026-12-18 -> 1.5h
      //   idx 3: Sat 2026-12-19 -> 2.0h
      //   idx 4: Sun 2026-12-20 -> 2.5h
      //   idx 5: Mon 2026-12-21 -> 3.0h (yesterday)
      //   idx 6: Tue 2026-12-22 -> 4.0h (today)
      final tuesday = DateTime(2026, 12, 22, 13, 0);
      expect(tuesday.weekday, DateTime.tuesday);

      final rolling = [0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 4.0];
      final monToSun = rollingWeekToMonToSun(rolling, today: tuesday);

      expect(monToSun, [
        3.0, // Mon (index 0)
        4.0, // Tue (index 1)
        0.5, // Wed (index 2)
        1.0, // Thu (index 3)
        1.5, // Fri (index 4)
        2.0, // Sat (index 5)
        2.5, // Sun (index 6)
      ]);
    });

    test('maps explicit `from` date cleanly across all 7 starting weekdays', () {
      for (var startDay = 14; startDay <= 20; startDay++) {
        final from = DateTime(2026, 12, startDay);
        final rolling = [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0];
        final monToSun = rollingWeekToMonToSun(rolling, from: from);
        for (var i = 0; i < 7; i++) {
          final wd = DateTime(from.year, from.month, from.day + i).weekday;
          expect(monToSun[wd - 1], rolling[i]);
        }
      }
    });

    test('returns 7 zeros when input length is invalid', () {
      expect(rollingWeekToMonToSun(const [1.0, 2.0]), List<double>.filled(7, 0.0));
    });
  });
}

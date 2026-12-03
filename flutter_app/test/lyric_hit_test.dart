import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/lyric_hit.dart';

void main() {
  const song = 'Is this the real life?\nIs this just fantasy?\nCaught in a landslide\nNo escape from reality';

  test('finds the line across two lines', () {
    expect(matchLine(song, 'is this the real life is this just fantasy'), 'Is this the real life? Is this just fantasy?');
  });

  test('tolerates a missing word and ё', () {
    expect(matchLine('Я танцую на руинах того, что было нашим', 'я танцую на руинах тогo что'), isNotNull);
    expect(matchLine('Всё идёт по плану', 'все идет по плану'), 'Всё идёт по плану');
  });

  test('short or unrelated queries give nothing', () {
    expect(matchLine(song, 'real life'), isNull);
    expect(matchLine(song, 'never gonna give you up'), isNull);
  });
}

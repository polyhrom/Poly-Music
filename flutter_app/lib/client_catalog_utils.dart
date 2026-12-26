// Shared pure-Dart text normalization, cross-script Cyrillic<->Latin matching,
// query cleaning, and candidate scoring utilities used by both the Client-First
// Album Resolver (`client_album_resolver.dart`) and Client-First Lyrics Resolver
// (`client_lyrics_resolver.dart`).
import 'dart:math' as math;

import 'src/rust/api/core.dart' show Track;

const String kCatalogDesktopUa =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

enum CatalogSpeedHint { none, spedUp, slowed }

class CleanedTrackQuery {
  const CleanedTrackQuery({
    required this.track,
    required this.artist,
    required this.channelArtist,
    required this.artistSources,
    required this.extractedFromTitle,
    required this.speed,
    required this.structural,
  });

  final String track;
  final String artist;
  final String channelArtist;
  final List<String> artistSources;
  final bool extractedFromTitle;
  final CatalogSpeedHint speed;
  final Set<String> structural;
}

String foldYo(String s) => s.replaceAll('ё', 'е').replaceAll('Ё', 'Е');

String normName(String s) => foldYo(s)
    .toLowerCase()
    .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), '');

List<String> wordTokens(String s) => foldYo(s)
    .toLowerCase()
    .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
    .trim()
    .split(RegExp(r'\s+'))
    .where((w) => w.isNotEmpty)
    .toList();

bool hasCyrillic(String s) {
  for (final r in s.runes) {
    if (r >= 0x0400 && r <= 0x04FF) return true;
  }
  return false;
}

String translitCyrToLat(String s) {
  final sb = StringBuffer();
  for (final ch in s.toLowerCase().split('')) {
    switch (ch) {
      case 'а':
        sb.write('a');
      case 'б':
        sb.write('b');
      case 'в':
        sb.write('v');
      case 'г':
      case 'ґ':
        sb.write('g');
      case 'д':
        sb.write('d');
      case 'е':
      case 'ё':
      case 'э':
        sb.write('e');
      case 'ж':
        sb.write('zh');
      case 'з':
        sb.write('z');
      case 'и':
      case 'і':
        sb.write('i');
      case 'й':
      case 'ы':
        sb.write('y');
      case 'к':
        sb.write('k');
      case 'л':
        sb.write('l');
      case 'м':
        sb.write('m');
      case 'н':
        sb.write('n');
      case 'о':
        sb.write('o');
      case 'п':
        sb.write('p');
      case 'р':
        sb.write('r');
      case 'с':
        sb.write('s');
      case 'т':
        sb.write('t');
      case 'у':
        sb.write('u');
      case 'ф':
        sb.write('f');
      case 'х':
        sb.write('kh');
      case 'ц':
        sb.write('ts');
      case 'ч':
        sb.write('ch');
      case 'ш':
        sb.write('sh');
      case 'щ':
        sb.write('shch');
      case 'ъ':
      case 'ь':
        break;
      case 'ю':
        sb.write('yu');
      case 'я':
        sb.write('ya');
      case 'є':
        sb.write('ye');
      case 'ї':
        sb.write('yi');
      default:
        sb.write(ch);
    }
  }
  return sb.toString();
}

String phoneticLatNorm(String s) => normName(s)
    .replaceAll('shch', 'sch')
    .replaceAll('kh', 'h')
    .replaceAll('yo', 'e')
    .replaceAll('ya', 'ia')
    .replaceAll('ja', 'ia')
    .replaceAll('yu', 'iu')
    .replaceAll('ju', 'iu')
    .replaceAll('ts', 'c')
    .replaceAll('w', 'v')
    .replaceAll('y', 'i')
    .replaceAll('j', 'i');

double normalizedLevenshtein(String a, String b) {
  if (a.isEmpty || b.isEmpty) return 0.0;
  if (a == b) return 1.0;
  final ra = a.runes.toList();
  final rb = b.runes.toList();
  final n = ra.length;
  final m = rb.length;
  final maxLen = math.max(n, m);
  if (maxLen == 0) return 1.0;

  var prev = List<int>.generate(m + 1, (j) => j);
  var curr = List<int>.filled(m + 1, 0);
  for (var i = 1; i <= n; i++) {
    curr[0] = i;
    for (var j = 1; j <= m; j++) {
      final cost = ra[i - 1] == rb[j - 1] ? 0 : 1;
      final del = prev[j] + 1;
      final ins = curr[j - 1] + 1;
      final sub = prev[j - 1] + cost;
      curr[j] = math.min(del, math.min(ins, sub));
    }
    final tmp = prev;
    prev = curr;
    curr = tmp;
  }
  return (1.0 - prev[m] / maxLen).clamp(0.0, 1.0);
}

double tokenSafeSim(String aRaw, String bRaw) {
  final na = normName(aRaw);
  final nb = normName(bRaw);
  if (na.isEmpty || nb.isEmpty) return 0.0;
  if (na == nb) return 1.0;
  final lev = normalizedLevenshtein(na, nb);
  final minChars = math.min(na.runes.length, nb.runes.length);
  if (minChars >= 4) {
    final ta = wordTokens(aRaw);
    final tb = wordTokens(bRaw);
    if (ta.isNotEmpty && tb.isNotEmpty) {
      final shorter = ta.length <= tb.length ? ta : tb;
      final longer = ta.length <= tb.length ? tb : ta;
      // Never boost a single token inside a multi-word name (e.g. "FACE" vs "No Face Pluto")
      // or reordered words (e.g. "HATE LOVE" vs "Love To Hate"): require >= 2 tokens,
      // ordered contiguous subsequence, and >= 0.66 token coverage.
      if (shorter.length >= 2 && shorter.length / longer.length >= 0.66) {
        var contiguousMatch = false;
        for (var i = 0; i <= longer.length - shorter.length; i++) {
          var ok = true;
          for (var j = 0; j < shorter.length; j++) {
            if (longer[i + j] != shorter[j]) {
              ok = false;
              break;
            }
          }
          if (ok) {
            contiguousMatch = true;
            break;
          }
        }
        if (contiguousMatch) {
          return math.max(lev, 0.90);
        }
      }
    }
  }
  return lev;
}

double crossScriptSim(String aRaw, String bRaw) {
  final base = tokenSafeSim(aRaw, bRaw);
  if (base >= 0.98 || hasCyrillic(aRaw) == hasCyrillic(bRaw)) {
    return base;
  }
  final ta = translitCyrToLat(aRaw);
  final tb = translitCyrToLat(bRaw);
  final s1 = tokenSafeSim(ta, tb) * 0.96;
  final pa = phoneticLatNorm(ta);
  final pb = phoneticLatNorm(tb);
  final s2 = (pa.isNotEmpty && pb.isNotEmpty)
      ? normalizedLevenshtein(pa, pb) * 0.94
      : 0.0;
  return math.max(base, math.max(s1, s2));
}

final RegExp _spedUpRe = RegExp(
  r'(sped\s*up|speed\s*up|spedup|speedup|nightcore|fast\s*ver(?:sion)?|pitched\s*up|high\s*pitch|chipmunk|спид\s*ап|спидап|найткор|быстр(?:ая|ой)\s*верс|ускор)',
  caseSensitive: false,
  unicode: true,
);
final RegExp _slowedRe = RegExp(
  r'(slowed|slow\s*down|slow\s*ver(?:sion)?|(?:super|ultra|mega|extra)\s*slow|reverb|daycore|chopped|screwed|pitched\s*down|low\s*pitch|слоу(?:ед|д)?|реверб|медленн(?:ая|ой)\s*верс|замедл)',
  caseSensitive: false,
  unicode: true,
);

/// Extracts an explicit decimal speed multiplier from a track title/artist,
/// such as `1.25x`, `1,25x`, `x1.2`, `×0.85`, `0.8x` (in `[0.45, 2.20]`,
/// excluding `~1.00x`). Requires a decimal separator to avoid false positives on
/// unrelated titles like `2x2` or `10x`.
final RegExp _explicitSpeedMultAfterRe = RegExp(
  r'(?:^|[^\p{L}\p{N}])(\d+[.,]\d{1,2})\s*[xх×](?:$|[^\p{L}\p{N}])',
  caseSensitive: false,
  unicode: true,
);
final RegExp _explicitSpeedMultBeforeRe = RegExp(
  r'(?:^|[^\p{L}\p{N}])[xх×]\s*(\d+[.,]\d{1,2})(?:$|[^\p{L}\p{N}])',
  caseSensitive: false,
  unicode: true,
);

double? extractExplicitSpeedMultiplier(String text) {
  for (final re in [_explicitSpeedMultAfterRe, _explicitSpeedMultBeforeRe]) {
    for (final m in re.allMatches(text)) {
      final raw = m.group(1)?.replaceAll(',', '.');
      final v = raw == null ? null : double.tryParse(raw);
      if (v != null && v >= 0.45 && v <= 2.20 && (v - 1.0).abs() >= 0.03) {
        return v;
      }
    }
  }
  return null;
}

CatalogSpeedHint detectSpeedInText(String text) {
  if (_spedUpRe.hasMatch(text)) return CatalogSpeedHint.spedUp;
  if (_slowedRe.hasMatch(text)) return CatalogSpeedHint.slowed;
  final mult = extractExplicitSpeedMultiplier(text);
  if (mult != null) {
    return mult > 1.0 ? CatalogSpeedHint.spedUp : CatalogSpeedHint.slowed;
  }
  return CatalogSpeedHint.none;
}

Set<String> extractStructuralModifiers(String title) {
  final low = foldYo(title.toLowerCase());
  final out = <String>{};
  final ptMatch = RegExp(
    r'\b(?:part|pt\.?|часть|ч\.?)\s*(\d+|i{1,3}|iv|v)\b',
    caseSensitive: false,
    unicode: true,
  ).firstMatch(low);
  if (ptMatch != null) {
    final raw = ptMatch.group(1)!.toLowerCase();
    final numStr = switch (raw) {
      'i' => '1',
      'ii' => '2',
      'iii' => '3',
      'iv' => '4',
      'v' => '5',
      _ => raw,
    };
    out.add('part:$numStr');
  }
  if (RegExp(r'\b(remix|rmx|ремикс)\b', unicode: true).hasMatch(low)) {
    out.add('remix');
  }
  if (RegExp(r'\bvip\b', unicode: true).hasMatch(low)) {
    out.add('vip');
  }
  if (RegExp(r'\b(acoustic|акустик|unplugged)\b', unicode: true).hasMatch(low)) {
    out.add('acoustic');
  }
  if (RegExp(r'\b(live|лайв|концерт)\b', unicode: true).hasMatch(low)) {
    out.add('live');
  }
  return out;
}

final RegExp _noiseParenRe = RegExp(
  r'[\(\[\{][^\)\]\}]*(official|video|audio|lyric|lyrics|visualizer|hd|4k|hq|mv|clip|клип|премьера|текст|explicit|clean|remaster|remastered|slowed|reverb|sped\s*up|speed\s*up|nightcore|daycore|8d|bass\s*boosted|prod\.?|feat\.?|ft\.?|with\s+)[^\)\]\}]*[\)\]\}]',
  caseSensitive: false,
  unicode: true,
);

String cleanLyricPart(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return '';
  s = s.replaceAll(_noiseParenRe, ' ');
  s = s.replaceAll(
    RegExp(
      r'\s+(?:feat\.?|ft\.?|featuring)\s+.*$',
      caseSensitive: false,
      unicode: true,
    ),
    '',
  );
  s = s.replaceAll(
    RegExp(
      r'\s+[-–—|]\s*(?:official.*|audio.*|video.*|lyric.*|remaster.*|hq|hd)$',
      caseSensitive: false,
      unicode: true,
    ),
    '',
  );
  return s.replaceAll(RegExp(r'\s+'), ' ').trim();
}

String cleanCoreTitle(String raw) {
  var s = cleanLyricPart(raw);
  s = s.replaceAll(RegExp(r'[\(\[\{][^\)\]\}]*[\)\]\}]'), ' ');
  s = s.replaceAll(
    RegExp(
      r'\s+[-–—]\s*(?:remaster|live|radio\s*edit|bonus\s*track|deluxe|single\s*version|album\s*version|acoustic|instrumental).*$',
      caseSensitive: false,
      unicode: true,
    ),
    '',
  );
  return s.replaceAll(RegExp(r'\s+'), ' ').trim();
}

String cleanArtistRaw(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return '';
  s = s.replaceAll(
    RegExp(r'\s*-\s*Topic$', caseSensitive: false),
    '',
  );
  s = s.replaceAll(
    RegExp(r'VEVO$', caseSensitive: false),
    '',
  );
  s = s.replaceAll(
    RegExp(r'\s+(?:Official|Music|Channel|Records)$', caseSensitive: false),
    '',
  );
  return s.replaceAll(RegExp(r'\s+'), ' ').trim();
}

List<String> splitArtistEntities(String raw) {
  final lowered = raw
      .replaceAll(
        RegExp(
          r'\s+(?:feat\.?|ft\.?|featuring|with|и|x|×)\s+',
          caseSensitive: false,
          unicode: true,
        ),
        ',',
      )
      .trim();
  final out = <String>[];
  for (final part in lowered.split(RegExp(r'[,&;/]'))) {
    final p = part.trim();
    if (p.isNotEmpty && normName(p).isNotEmpty) {
      out.add(p);
    }
  }
  return out;
}

bool looksLikeUploader(String artist) {
  final a = artist.trim();
  if (a.isEmpty) return true;
  final low = a.toLowerCase();
  const hints = [
    'upload',
    'reupload',
    'channel',
    'archive',
    'records',
    'label',
    'lyrics',
    'audio',
    'vibes',
    'edits',
    'musik',
    'канал',
    'архив',
    'музыка',
    'релиз',
  ];
  if (hints.any(low.contains)) return true;
  if (!a.contains(' ')) {
    final hasAlpha = RegExp(r'\p{L}', unicode: true).hasMatch(a);
    final hasUpper = a != a.toLowerCase();
    final digits = RegExp(r'[0-9]').allMatches(a).length;
    if ((hasAlpha && !hasUpper) || a.contains('_') || digits >= 3) {
      return true;
    }
  }
  return false;
}

CleanedTrackQuery analyzeTrackQuery(String rawTitle, String? rawArtist) {
  final titleTrim = rawTitle.trim();
  final channelClean = cleanArtistRaw(rawArtist ?? '');
  final speed = detectSpeedInText('$titleTrim ${rawArtist ?? ''}');
  final structural = extractStructuralModifiers(titleTrim);

  var track = titleTrim;
  var artist = channelClean;
  var extractedFromTitle = false;

  // Split "Artist - Track" / "Artist — Track" embedded in SoundCloud/YT titles.
  final dashMatch = RegExp(r'^(.+?)\s+[-–—]\s+(.+)$').firstMatch(titleTrim);
  if (dashMatch != null) {
    final lhs = cleanArtistRaw(dashMatch.group(1) ?? '');
    final rhs = (dashMatch.group(2) ?? '').trim();
    if (lhs.isNotEmpty && rhs.isNotEmpty && lhs.length <= 80) {
      final rhsLow = rhs.toLowerCase();
      final rhsIsSuffix = rhsLow.startsWith('official') ||
          rhsLow.startsWith('remaster') ||
          rhsLow.startsWith('live') ||
          rhsLow.startsWith('radio edit') ||
          rhsLow.startsWith('acoustic') ||
          rhsLow.startsWith('remix') ||
          rhsLow.startsWith('slowed') ||
          rhsLow.startsWith('sped up');
      if (!rhsIsSuffix) {
        final channelMatchesLhs = channelClean.isNotEmpty &&
            crossScriptSim(lhs, channelClean) >= 0.72;
        if (channelClean.isEmpty || looksLikeUploader(channelClean) || channelMatchesLhs) {
          artist = lhs;
          track = rhs;
          extractedFromTitle = true;
        }
      }
    }
  }

  final cleanedTrack = cleanLyricPart(track);
  final finalTrack = cleanedTrack.isNotEmpty ? cleanedTrack : track;
  final artistSources = <String>[
    if (artist.isNotEmpty) artist,
    if (channelClean.isNotEmpty && channelClean != artist) channelClean,
  ];

  return CleanedTrackQuery(
    track: finalTrack,
    artist: artist,
    channelArtist: channelClean,
    artistSources: artistSources,
    extractedFromTitle: extractedFromTitle,
    speed: speed,
    structural: structural,
  );
}

double scoreSingleAgainstEntities(String single, String candArtistRaw) {
  final candClean = cleanArtistRaw(candArtistRaw);
  var best = crossScriptSim(single, candClean);
  final se = splitArtistEntities(single);
  final ce = splitArtistEntities(candClean);
  for (final a in se) {
    for (final b in ce) {
      best = math.max(best, crossScriptSim(a, b) * 0.98);
    }
  }
  return best;
}

double scoreArtistMatch(CleanedTrackQuery q, String candArtistRaw) {
  final candClean = cleanArtistRaw(candArtistRaw);
  if (q.artist.isEmpty && q.artistSources.isEmpty) return 0.5;
  final candEntities = splitArtistEntities(candClean);
  var best = crossScriptSim(q.artist, candClean);
  if (q.channelArtist.isNotEmpty) {
    best = math.max(best, crossScriptSim(q.channelArtist, candClean));
  }
  final queryEntities = <String>[];
  for (final src in q.artistSources) {
    for (final e in splitArtistEntities(src)) {
      if (!queryEntities.contains(e)) queryEntities.add(e);
    }
  }
  for (final qe in queryEntities) {
    for (final ce in candEntities) {
      best = math.max(best, crossScriptSim(qe, ce) * 0.98);
    }
  }
  if (queryEntities.length >= 2 && candEntities.length >= 2) {
    final matched = queryEntities
        .where((qe) => candEntities.any((ce) => crossScriptSim(qe, ce) >= 0.88))
        .length;
    if (matched == queryEntities.length && matched == candEntities.length) {
      best = 1.0;
    } else if (matched >= 1) {
      best = math.max(best, 0.85);
    }
  }
  return best;
}

bool artistPassesGate(
  CleanedTrackQuery q,
  double ascore,
  String candArtistRaw,
) {
  if (q.artist.isEmpty) return true;
  if (q.extractedFromTitle) {
    final extSim = scoreSingleAgainstEntities(q.artist, candArtistRaw);
    if (extSim >= 0.65) return true;
    if (q.channelArtist.isNotEmpty && !looksLikeUploader(q.channelArtist)) {
      return scoreSingleAgainstEntities(q.channelArtist, candArtistRaw) >= 0.55;
    }
    return false;
  }
  return ascore >= 0.55;
}

double? structuralPenalty(Set<String> want, String candTitle) {
  final candMods = extractStructuralModifiers(candTitle);
  var pen = 0.0;
  final wantParts = want.where((s) => s.startsWith('part:')).toList()..sort();
  final candParts = candMods.where((s) => s.startsWith('part:')).toList()..sort();
  if (wantParts.isNotEmpty && wantParts.join(',') != candParts.join(',')) {
    return null;
  }
  if (wantParts.isEmpty && candParts.isNotEmpty) {
    pen += 0.55;
  }
  for (final tag in const ['remix', 'vip', 'acoustic', 'live']) {
    final w = want.contains(tag);
    final c = candMods.contains(tag);
    if (w && !c) {
      pen += 0.30;
    } else if (!w && c) {
      pen += 0.45;
    }
  }
  return pen;
}

double albumNoisePenalty(
  String seedRawTitle,
  String candTitle,
  String candArtist,
) {
  final seedToks = wordTokens(seedRawTitle).toSet();
  final candToks = wordTokens(candTitle);
  final artistToks = wordTokens(candArtist);

  var pen = 0.0;
  if (detectSpeedInText(seedRawTitle) == CatalogSpeedHint.none &&
      detectSpeedInText(candTitle) != CatalogSpeedHint.none) {
    pen += 1.0;
  }

  const hardNoise = [
    'karaoke',
    'караоке',
    'cover',
    'кавер',
    '8d',
    'tribute',
    'lullaby',
    'ringtone',
  ];
  for (final w in hardNoise) {
    if (!seedToks.contains(w) &&
        (candToks.contains(w) || artistToks.contains(w))) {
      pen += 1.1;
    }
  }

  const softNoise = [
    'remix',
    'rmx',
    'ремикс',
    'instrumental',
    'минус',
    'минусовка',
    'slowed',
    'reverb',
    'nightcore',
    'daycore',
    'spedup',
    'speedup',
  ];
  for (final w in softNoise) {
    if (!seedToks.contains(w) && candToks.contains(w)) {
      pen += 0.75;
    }
  }
  return pen;
}

double? scoreAlbumSongCandidate(
  CleanedTrackQuery seedQ,
  String seedRawTitle,
  double? seedDur,
  String candTitle,
  String candArtist,
  double? candDur, {
  bool ignoreArtistGate = false,
}) {
  final cleanCand = cleanLyricPart(candTitle);
  final coreCand = cleanCoreTitle(candTitle);
  final coreSeed = cleanCoreTitle(seedQ.track);

  final titleSim = math.max(
    crossScriptSim(cleanCand, seedQ.track),
    crossScriptSim(coreCand, coreSeed) * 0.96,
  );
  if (ignoreArtistGate) {
    if (titleSim < 0.90) return null;
    if (seedDur != null &&
        seedDur > 0 &&
        candDur != null &&
        candDur > 0 &&
        (seedDur - candDur).abs() > 12.0) {
      return null;
    }
  } else if (titleSim < 0.65 || (seedQ.artist.isEmpty && titleSim < 0.85)) {
    return null;
  }

  final double artistSim;
  if (ignoreArtistGate) {
    artistSim = 0.55;
  } else {
    artistSim = scoreArtistMatch(seedQ, candArtist);
    if (seedQ.artist.isNotEmpty &&
        !artistPassesGate(seedQ, artistSim, candArtist)) {
      return null;
    }
  }

  var durScore = 0.0;
  if (seedDur != null &&
      seedDur.isFinite &&
      seedDur > 0 &&
      candDur != null &&
      candDur.isFinite &&
      candDur > 0) {
    final diff = (seedDur - candDur).abs();
    if (diff <= 5.0) {
      durScore = 0.35;
    } else if (diff <= 12.0) {
      durScore = 0.18;
    } else if (diff <= 25.0) {
      durScore = 0.0;
    } else if (diff > 45.0 && seedQ.speed == CatalogSpeedHint.none) {
      durScore = -0.45;
    } else {
      durScore = -0.15;
    }
  }

  final pen = albumNoisePenalty(seedRawTitle, candTitle, candArtist);
  final total = titleSim * 1.4 + artistSim * 1.1 + durScore - pen;
  final minTotal = (seedQ.artist.isEmpty || ignoreArtistGate) ? 1.25 : 1.10;
  return total >= minTotal ? total : null;
}

String cleanBridgeAlbumTitle(String raw) {
  var s = raw.trim();
  const suffixes = [
    ' - Single',
    ' - EP',
    ' (Single)',
    ' (EP)',
    ' [Explicit]',
    ' (Explicit)',
    ' (Deluxe Edition)',
    ' (Deluxe)',
  ];
  var changed = true;
  while (changed) {
    changed = false;
    final low = s.toLowerCase();
    for (final suf in suffixes) {
      if (s.length > suf.length && low.endsWith(suf.toLowerCase())) {
        s = s.substring(0, s.length - suf.length).trim();
        changed = true;
        break;
      }
    }
  }
  return s;
}

double scoreCollectionPreference(
  String seedRawTitle,
  String seedTrack,
  String colName,
  int? trackCount,
) {
  final seedLow = foldYo(seedRawTitle.toLowerCase());
  final colLow = foldYo(colName.toLowerCase());
  final cleanCol = cleanBridgeAlbumTitle(colName);

  var delta = 0.0;
  final looksSingleName =
      colLow.endsWith(' - single') || colLow.endsWith(' (single)');
  if (trackCount != null) {
    if (trackCount >= 7 && !looksSingleName) {
      delta += 0.34;
    } else if (trackCount >= 4 && trackCount <= 6 && !looksSingleName) {
      delta += 0.18;
    } else if (trackCount <= 2) {
      delta -= 0.32;
    }
    if (looksSingleName && trackCount > 2) {
      delta -= 0.20;
    }
  } else if (looksSingleName) {
    delta -= 0.32;
  } else if (seedTrack.isNotEmpty && crossScriptSim(cleanCol, seedTrack) >= 0.92) {
    delta -= 0.14;
  } else {
    delta += 0.10;
  }

  final wantsLive = seedLow.contains('live') ||
      seedLow.contains('лайв') ||
      seedLow.contains('концерт');
  final wantsRemix = seedLow.contains('remix') ||
      seedLow.contains('rmx') ||
      seedLow.contains('ремикс');
  final wantsOst = seedLow.contains('soundtrack') ||
      seedLow.contains('ost') ||
      seedLow.contains('саундтрек');
  final wantsSymphony = seedLow.contains('symphon') ||
      seedLow.contains('симфон') ||
      seedLow.contains('оркестр');

  for (final pat in const [
    'greatest hits',
    'best of',
    'the highlights',
    'essential ',
    'anthology',
    'compilation',
    'сборник',
    'mixtape king',
    'karaoke',
    'караоке',
    'tribute',
    'lullaby',
    'instrumental',
  ]) {
    if (colLow.contains(pat)) {
      delta -= 0.48;
      break;
    }
  }
  if (!wantsLive &&
      (colLow.contains('live at ') ||
          colLow.contains('live in ') ||
          colLow.contains('live from ') ||
          colLow.contains('(live)') ||
          colLow.contains('[live]') ||
          colLow.contains('unplugged'))) {
    delta -= 0.45;
  }
  if (!wantsRemix && (colLow.contains('remixes') || colLow.contains('remix'))) {
    delta -= 0.42;
  }
  if (!wantsOst &&
      (colLow.contains('soundtrack') ||
          colLow.contains('саундтрек') ||
          colLow.contains('из сериала') ||
          colLow.contains('motion picture'))) {
    delta -= 0.35;
  }
  if (!wantsSymphony &&
      (colLow.contains('симфония') || colLow.contains('symphony'))) {
    delta -= 0.45;
  }
  if (colLow.contains('super deluxe') ||
      colLow.contains('anniversary') ||
      colLow.contains('expanded')) {
    delta -= 0.04;
  } else if (colLow.contains('deluxe') || colLow.contains('bonus edition')) {
    delta -= 0.02;
  }
  return delta;
}

int? parseYearFromText(String? s) {
  if (s == null || s.isEmpty) return null;
  final m = RegExp(r'\b(19\d{2}|20\d{2})\b').firstMatch(s);
  return m == null ? null : int.tryParse(m.group(1)!);
}

String inferAlbumKind(String hint, int trackCount) {
  final low = foldYo(hint.toLowerCase());
  if (low.contains('мини-альбом') || low.contains('миниальбом')) {
    return 'ep';
  }
  for (final tok in wordTokens(low)) {
    if (tok == 'single' || tok == 'сингл') return 'single';
    if (tok == 'ep' || tok == 'еп') return 'ep';
    if (tok == 'album' ||
        tok == 'альбом' ||
        tok == 'compilation' ||
        tok == 'сборник') {
      return 'album';
    }
  }
  if (trackCount <= 2) return 'single';
  if (trackCount <= 6) return 'ep';
  return 'album';
}

double? parseClockDuration(String? raw) {
  if (raw == null) return null;
  final parts = raw.trim().split(':');
  if (parts.length == 2) {
    final m = int.tryParse(parts[0]);
    final s = int.tryParse(parts[1]);
    if (m != null && s != null && m >= 0 && s >= 0 && s < 60) {
      return (m * 60 + s).toDouble();
    }
  } else if (parts.length == 3) {
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    final s = int.tryParse(parts[2]);
    if (h != null &&
        m != null &&
        s != null &&
        h >= 0 &&
        m >= 0 &&
        m < 60 &&
        s >= 0 &&
        s < 60) {
      return (h * 3600 + m * 60 + s).toDouble();
    }
  }
  return null;
}

const List<String> kAllowedCatalogArtDomains = [
  'ytimg.com',
  'googleusercontent.com',
  'ggpht.com',
  'sndcdn.com',
  'bcbits.com',
  'mzstatic.com',
  'dzcdn.net',
  'scdn.co',
  'spotifycdn.com',
  'yandex.net',
  'polyhrome.online',
];

bool isAllowedCatalogArtUrl(String? raw) {
  if (raw == null || raw.isEmpty || raw.length > 600) return false;
  final s = raw.trim();
  if (s.isEmpty || s.length > 600) return false;
  for (final cu in s.codeUnits) {
    if (cu <= 0x20 || cu == 0x7F) return false;
  }
  final uri = Uri.tryParse(s);
  if (uri == null ||
      uri.scheme.toLowerCase() != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      (uri.hasPort && uri.port != 443)) {
    return false;
  }
  final host = uri.host.toLowerCase();
  if (host.endsWith('.') || host.contains(':')) return false;
  return kAllowedCatalogArtDomains.any(
    (d) => host == d || host.endsWith('.$d'),
  );
}

String? hiresCatalogArt(String? raw) {
  if (raw == null || raw.trim().isEmpty) return null;
  var url = raw.trim();
  final uri = Uri.tryParse(url);
  if (uri == null || uri.scheme != 'https') return null;
  final host = uri.host.toLowerCase();
  if (host == 'mzstatic.com' || host.endsWith('.mzstatic.com')) {
    for (final small in const [
      '/100x100bb.',
      '/60x60bb.',
      '/30x30bb.',
      '/170x170bb.',
    ]) {
      if (url.contains(small)) {
        url = url.replaceFirst(small, '/600x600bb.');
        break;
      }
    }
  } else if (host == 'googleusercontent.com' ||
      host.endsWith('.googleusercontent.com') ||
      host == 'ggpht.com' ||
      host.endsWith('.ggpht.com')) {
    final eq = url.lastIndexOf('=');
    if (eq > 0) {
      final opts = url.substring(eq + 1);
      if (opts.startsWith('w') || opts.startsWith('s')) {
        url = '${url.substring(0, eq)}=w800-h800-l90-rj';
      }
    }
  } else if (host == 'sndcdn.com' || host.endsWith('.sndcdn.com')) {
    for (final small in const [
      '-large.',
      '-t300x300.',
      '-t200x200.',
      '-badge.',
      '-small.',
      '-t67x67.',
    ]) {
      if (url.contains(small)) {
        url = url.replaceFirst(small, '-t500x500.');
        break;
      }
    }
  } else if (host == 'ytimg.com' || host.endsWith('.ytimg.com')) {
    for (final small in const [
      '/default.jpg',
      '/mqdefault.jpg',
      '/sddefault.jpg',
    ]) {
      if (url.contains(small)) {
        url = url.replaceFirst(small, '/hqdefault.jpg');
        break;
      }
    }
  }
  return isAllowedCatalogArtUrl(url) ? url : null;
}

String _normTrackUrlId(String id) =>
    id.split(RegExp(r'[?#]')).first.replaceAll(RegExp(r'/+$'), '');

int? computeSeedTrackIndex(List<Track> tracks, Track seed) {
  final sid = seed.id.trim();
  if (sid.isNotEmpty) {
    final sidNorm = _normTrackUrlId(sid);
    for (var i = 0; i < tracks.length; i++) {
      final t = tracks[i];
      if ((seed.source.isEmpty || t.source == seed.source) &&
          (t.id == sid || _normTrackUrlId(t.id) == sidNorm)) {
        return i;
      }
    }
    for (var i = 0; i < tracks.length; i++) {
      final t = tracks[i];
      if (t.id == sid || _normTrackUrlId(t.id) == sidNorm) {
        return i;
      }
    }
  }
  final rawTitle = seed.title.trim();
  if (rawTitle.isEmpty) return null;
  final cleanSeed = cleanLyricPart(rawTitle);
  final coreSeed = cleanCoreTitle(rawTitle);
  final normSeed = normName(rawTitle);

  int? bestIdx;
  var bestScore = 0.0;
  for (var i = 0; i < tracks.length; i++) {
    final tr = tracks[i];
    double sc;
    if (normSeed.isNotEmpty && normName(tr.title) == normSeed) {
      sc = 1.05;
    } else {
      final s1 = crossScriptSim(cleanLyricPart(tr.title), cleanSeed);
      final s2 = crossScriptSim(cleanCoreTitle(tr.title), coreSeed) * 0.96;
      sc = math.max(s1, s2);
    }
    if (sc > bestScore) {
      bestScore = sc;
      bestIdx = i;
    }
  }
  return bestScore >= 0.72 ? bestIdx : null;
}

String decodeHtmlEntities(String input) {
  if (!input.contains('&')) return input;
  return input.replaceAllMapped(
    RegExp(r'&(#x[0-9a-fA-F]+|#\d+|[a-zA-Z]+);'),
    (m) {
      final ent = m.group(1)!;
      switch (ent) {
        case 'amp':
          return '&';
        case 'quot':
        case 'ldquo':
        case 'rdquo':
          return '"';
        case 'apos':
        case 'rsquo':
        case 'lsquo':
          return "'";
        case 'lt':
          return '<';
        case 'gt':
          return '>';
        case 'nbsp':
          return ' ';
        case 'ndash':
          return '–';
        case 'mdash':
          return '—';
        case 'hellip':
          return '…';
        default:
          if (ent.startsWith('#x') || ent.startsWith('#X')) {
            final cp = int.tryParse(ent.substring(2), radix: 16);
            if (cp != null && cp > 0 && cp <= 0x10FFFF) {
              return String.fromCharCode(cp);
            }
          } else if (ent.startsWith('#')) {
            final cp = int.tryParse(ent.substring(1));
            if (cp != null && cp > 0 && cp <= 0x10FFFF) {
              return String.fromCharCode(cp);
            }
          }
          return m.group(0)!;
      }
    },
  );
}

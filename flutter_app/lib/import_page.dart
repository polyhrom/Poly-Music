import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'api.dart';
import 'art.dart' show artImage;
import 'brand_icons.dart' show parseSvgPathData;
import 'confirm_dialog.dart';
import 'desktop/desktop_theme_tokens.dart'
    show DesktopNavController, DesktopNavScope, DesktopNavTab, DesktopTokens;
import 'flow_surface.dart'
    show FlowPlasmaTarget, FlowSurfaceCanvas, FlowSurfaceMode;
import 'i18n.dart';
import 'library_page.dart' show FavoritesPage, PlaylistPage, playlistsVersion;
import 'local_http.dart' show createLocalDirectHttpClient;
import 'player_extras.dart' show favoritesVersion;
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'poly_settings_controls.dart' show PolySettingsSwitch;
import 'src/rust/api/core.dart' show Track, trackFromLink;
import 'src/rust/api/import.dart';
import 'src/rust/api/library.dart';
import 'sync.dart' show scheduleSync;
import 'theme.dart' show isFlowSurfacePreset;

/// Settings key persisting normalized imported URLs for the re-import guard.
const String kImportedLinksHistoryKey = 'imported_links_history_v1';

const Color kAppleMusicBrandColor = Color(0xFFFA243C);

const List<String> _kBareImportDomains = <String>[
  'vk.com/',
  'm.vk.com/',
  'vk.ru/',
  'm.vk.ru/',
  'music.vk.com/',
  'vk.cc/',
  'music.yandex.ru/',
  'music.yandex.com/',
  'music.yandex.by/',
  'music.yandex.kz/',
  'open.spotify.com/',
  'play.spotify.com/',
  'spotify.link/',
  'spoti.fi/',
  'music.apple.com/',
  'geo.music.apple.com/',
  'embed.music.apple.com/',
  'itunes.apple.com/',
  'music.youtube.com/',
  'youtube.com/',
  'youtu.be/',
  'soundcloud.com/',
  'on.soundcloud.com/',
];

const Set<String> _kTrackingQueryKeys = <String>{
  'si',
  'utm_source',
  'utm_medium',
  'utm_campaign',
  'utm_content',
  'utm_term',
  'pt',
  'mt',
  'app',
  'ls',
  'l',
  'from',
  'ref',
  'fbclid',
  'yclid',
  'share_id',
};

String friendlyImportError(Object e) {
  final s = e.toString();
  final start = s.startsWith('AnyhowException(') ? 'AnyhowException('.length : 0;
  var end = s.length;
  if (end > start && s[end - 1] == ')') end--;
  return s.substring(start, end);
}

String _stripInvisibleChars(String raw) =>
    raw.replaceAll(RegExp(r'[\u200B\u200C\u200D\uFEFF\u2060]'), '');

String _trimTrailingUrlPunct(String raw) {
  var u = raw.trim();
  while (u.isNotEmpty && '.,;)]>"\'»'.contains(u[u.length - 1])) {
    u = u.substring(0, u.length - 1);
  }
  return u;
}

/// Extracts all URL-like tokens (including concatenated `https://...https://...`,
/// `spotify:...spotify:...`, or repeated bare domains) from [raw].
List<String> _extractUrlTokens(String raw) {
  final cleaned = _stripInvisibleChars(raw).trim();
  if (cleaned.isEmpty) return const <String>[];

  final out = <String>[];

  // 1. Split on explicit http(s):// or spotify: boundaries even without whitespace.
  final schemeRe = RegExp(
    r'(?:https?://|spotify:(?:playlist|album|track):)',
    caseSensitive: false,
  );
  final matches = schemeRe.allMatches(cleaned).toList();
  if (matches.isNotEmpty) {
    for (var i = 0; i < matches.length; i++) {
      final start = matches[i].start;
      final endLimit =
          i + 1 < matches.length ? matches[i + 1].start : cleaned.length;
      final slice = cleaned.substring(start, endLimit);
      final ws = slice.indexOf(RegExp(r'\s'));
      final tok = _trimTrailingUrlPunct(ws >= 0 ? slice.substring(0, ws) : slice);
      if (tok.isNotEmpty) out.add(tok);
    }
    return out;
  }

  // 2. Check bare domains without scheme (e.g. "music.apple.com/us/playlist/...").
  final lower = cleaned.toLowerCase();
  for (final domain in _kBareImportDomains) {
    var pos = 0;
    while (true) {
      final idx = lower.indexOf(domain, pos);
      if (idx < 0) break;
      final nextIdx = lower.indexOf(domain, idx + domain.length);
      final endLimit = nextIdx >= 0 ? nextIdx : cleaned.length;
      final slice = cleaned.substring(idx, endLimit);
      final ws = slice.indexOf(RegExp(r'\s'));
      final tok = _trimTrailingUrlPunct(ws >= 0 ? slice.substring(0, ws) : slice);
      if (tok.isNotEmpty) out.add(tok);
      pos = idx + tok.length.clamp(domain.length, cleaned.length - idx);
    }
    if (out.isNotEmpty) return out;
  }

  return out;
}

/// Normalizes a supported music service URL to a canonical deduplication key,
/// or returns `null` if [raw] does not contain a URL (e.g. plain-text tracklist).
@visibleForTesting
String? normalizeImportUrl(String raw) {
  final tokens = _extractUrlTokens(raw);
  if (tokens.isEmpty) return null;
  var first = tokens.first;

  // Convert Spotify URI (`spotify:playlist:<id>`) into canonical https URL.
  if (first.toLowerCase().startsWith('spotify:')) {
    final parts = first.split(':');
    if (parts.length >= 3 &&
        (parts[1] == 'playlist' || parts[1] == 'album' || parts[1] == 'track') &&
        parts[2].isNotEmpty) {
      return 'https://open.spotify.com/${parts[1]}/${parts[2]}';
    }
    return null;
  }

  if (first.toLowerCase().startsWith('http://')) {
    first = 'https://${first.substring(7)}';
  } else if (!first.toLowerCase().startsWith('https://')) {
    first = 'https://$first';
  }

  final uri = Uri.tryParse(first);
  if (uri == null || uri.host.isEmpty) return null;

  final host = uri.host.toLowerCase();
  var path = uri.path;
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }

  final keptParams = <String, String>{};
  final sortedKeys = uri.queryParameters.keys.toList()..sort();
  for (final k in sortedKeys) {
    final lk = k.toLowerCase();
    if (_kTrackingQueryKeys.contains(lk) || lk.startsWith('utm_')) continue;
    final v = uri.queryParameters[k];
    if (v != null && v.isNotEmpty) {
      keptParams[k] = v;
    }
  }

  final rebuilt = Uri(
    scheme: 'https',
    host: host,
    path: path,
    queryParameters: keptParams.isEmpty ? null : keptParams,
  );
  return rebuilt.toString();
}

/// Result of sanitizing user input for duplicate pasted URLs or duplicate track lines.
class SanitizedTransferInput {
  const SanitizedTransferInput({
    required this.text,
    required this.collapsedDuplicateUrl,
    required this.removedDuplicateLines,
  });

  final String text;
  final bool collapsedDuplicateUrl;
  final int removedDuplicateLines;
}

List<String> _splitVariantWords(String s) {
  return s
      .toLowerCase()
      .replaceAll('ё', 'е')
      .split(RegExp(r'[^\p{L}\p{N}.]+', unicode: true))
      .map((w) => w.replaceAll(RegExp(r'^\.+|\.+$'), ''))
      .where((w) => w.isNotEmpty)
      .toList();
}

bool _isSpeedMultiplierTok(String tok) {
  final t = tok.replaceAll('х', 'x');
  final m = RegExp(r'^(?:x(\d+(?:\.\d+)?)|(\d+(?:\.\d+)?)x)$').firstMatch(t);
  if (m == null) return false;
  final v = double.tryParse(m.group(1) ?? m.group(2) ?? '');
  return v != null && v >= 1.15 && v <= 2.0;
}

/// Extracts canonical sorted unique variant family tags from [title]
/// (`8d`, `acoustic`, `bass`, `cover`, `extended`, `instrumental`, `karaoke`,
/// `live`, `piano`, `remix`, `reverb`, `slowed`, `sped_up`).
@visibleForTesting
List<String> extractVariantTags(String title) {
  final low = title.toLowerCase().replaceAll('ё', 'е');
  final tokens = _splitVariantWords(low);
  final set = <String>{};

  bool hasBigram(String a, String b) {
    for (var i = 0; i + 1 < tokens.length; i++) {
      if (tokens[i] == a && tokens[i + 1] == b) return true;
    }
    return false;
  }

  for (var i = 0; i < tokens.length; i++) {
    final s = tokens[i];
    if (s == 'speedup' ||
        s == 'spedup' ||
        s == 'спидап' ||
        s == 'nightcore' ||
        s == 'найткор' ||
        s.startsWith('ускор') ||
        _isSpeedMultiplierTok(s)) {
      set.add('sped_up');
    }
    if (s == 'slowed' ||
        s == 'chopped' ||
        s == 'screwed' ||
        s.startsWith('замедл')) {
      set.add('slowed');
    }
    if (s == 'reverb' || s == 'reverbed' || s.startsWith('реверб')) {
      set.add('reverb');
    }
    if (s == 'remix' ||
        s == 'rmx' ||
        s == 'bootleg' ||
        s == 'бутлег' ||
        s == 'phonk' ||
        s == 'фонк' ||
        s == 'hardstyle' ||
        s == 'хардстайл' ||
        s == 'mashup' ||
        s == 'мэшап' ||
        s.startsWith('ремикс')) {
      set.add('remix');
    }
    if (s == 'acoustic' || s.startsWith('акуст')) set.add('acoustic');
    if (s == 'лайв') set.add('live');
    if (s == 'instrumental' ||
        s == 'минус' ||
        s == 'минусовка' ||
        s.startsWith('инструмент')) {
      set.add('instrumental');
    }
    if (s == 'karaoke' || s == 'караоке') set.add('karaoke');
    if (s == '8d' || s == '8д') set.add('8d');
    if (s == 'кавер') set.add('cover');
    if (s == 'эдит') set.add('extended');
    if (s == 'bassboost' ||
        s == 'bassboosted' ||
        s == 'бассбуст' ||
        s == 'басбуст') {
      set.add('bass');
    }
    if (i > 0 && i + 1 == tokens.length) {
      if (s == 'flip' || s == 'vip' || s == 'jersey') {
        set.add('remix');
      } else if (s == 'live') {
        set.add('live');
      } else if (s == 'piano' || s == 'пиано') {
        set.add('piano');
      } else if (s == 'cover') {
        set.add('cover');
      } else if (s == 'extended' || s == 'edit') {
        set.add('extended');
      }
    }
  }

  if (hasBigram('speed', 'up') ||
      hasBigram('sped', 'up') ||
      hasBigram('спид', 'ап') ||
      hasBigram('fast', 'version') ||
      hasBigram('fast', 'ver')) {
    set.add('sped_up');
  }
  if (hasBigram('slowed', 'down') || hasBigram('slow', 'version')) {
    set.add('slowed');
  }
  if (hasBigram('jersey', 'club') ||
      hasBigram('jersey', 'mix') ||
      hasBigram('vip', 'mix') ||
      hasBigram('mash', 'up')) {
    set.add('remix');
  }
  if (hasBigram('live', 'version') ||
      hasBigram('live', 'session') ||
      hasBigram('live', 'at') ||
      hasBigram('live', 'in') ||
      hasBigram('live', 'from')) {
    set.add('live');
  }
  if (hasBigram('piano', 'version') ||
      hasBigram('piano', 'cover') ||
      hasBigram('piano', 'solo')) {
    set.add('piano');
  }
  if (hasBigram('cover', 'by') ||
      hasBigram('piano', 'cover') ||
      hasBigram('acoustic', 'cover') ||
      hasBigram('guitar', 'cover') ||
      hasBigram('vocal', 'cover')) {
    set.add('cover');
  }
  if (hasBigram('radio', 'edit') ||
      hasBigram('club', 'mix') ||
      hasBigram('extended', 'mix') ||
      hasBigram('extended', 'version') ||
      hasBigram('extended', 'edit') ||
      hasBigram('tiktok', 'edit') ||
      hasBigram('original', 'mix')) {
    set.add('extended');
  }
  if (hasBigram('bass', 'boosted') ||
      hasBigram('bass', 'boost') ||
      hasBigram('басс', 'буст') ||
      hasBigram('бас', 'буст')) {
    set.add('bass');
  }
  if (hasBigram('8d', 'audio')) set.add('8d');

  for (final m in RegExp(r'[\(\[\{]([^\)\]\}]*)[\)\]\}]').allMatches(low)) {
    for (final tok in _splitVariantWords(m.group(1) ?? '')) {
      if (tok == 'flip' || tok == 'vip' || tok == 'jersey') {
        set.add('remix');
      } else if (tok == 'live') {
        set.add('live');
      } else if (tok == 'piano' || tok == 'пиано' || tok == 'фортепиано') {
        set.add('piano');
      } else if (tok == 'cover') {
        set.add('cover');
      } else if (tok == 'extended' || tok == 'edit') {
        set.add('extended');
      }
    }
  }

  final noBr = low.replaceAll(RegExp(r'[\(\[\{][^\)\]\}]*[\)\]\}]'), ' ');
  for (final sep in const [' - ', ' — ', ' – ', ' | ', ' / ']) {
    final idx = noBr.lastIndexOf(sep);
    if (idx > 0) {
      final tailToks = _splitVariantWords(noBr.substring(idx + sep.length));
      if (tailToks.isNotEmpty && tailToks.length <= 3) {
        final last = tailToks.last;
        if (last == 'flip' || last == 'vip' || last == 'jersey') {
          set.add('remix');
        } else if (last == 'live') {
          set.add('live');
        } else if (last == 'piano' || last == 'пиано') {
          set.add('piano');
        } else if (last == 'cover') {
          set.add('cover');
        } else if (last == 'extended' || last == 'edit') {
          set.add('extended');
        }
      }
    }
  }

  final sorted = set.toList()..sort();
  return sorted;
}

String _normalizeTrackTextCore(String s) {
  var t = s
      .toLowerCase()
      .replaceAll('ё', 'е')
      .replaceAll(RegExp(r'[\(\[\{][^\)\]\}]*[\)\]\}]'), ' ');
  for (final cut in const [' feat.', ' ft.', ' featuring ', ' prod.', ' prod by ']) {
    final i = t.indexOf(cut);
    if (i >= 0) t = t.substring(0, i);
  }
  bool isQualTail(String tail) {
    if (extractVariantTags(tail).isNotEmpty) return true;
    final toks = _splitVariantWords(tail);
    if (toks.isEmpty || toks.length > 5) return false;
    final qualRe = RegExp(
      r'^(?:remaster|ремастер|official|audio|video|lyrics?|hq|hd|4k|explicit|clean|single|bonus|deluxe|version|ver|версия|live|edit|mix|cover|piano|extended|vip|flip|radio|club)',
    );
    return toks.any((w) => qualRe.hasMatch(w));
  }

  var changed = true;
  while (changed) {
    changed = false;
    for (final sep in const [' - ', ' — ', ' – ', ' | ', ' / ']) {
      final idx = t.lastIndexOf(sep);
      if (idx > 0) {
        final left = t.substring(0, idx).trim();
        final right = t.substring(idx + sep.length).trim();
        if (left.isNotEmpty && isQualTail(right)) {
          t = left;
          changed = true;
          break;
        }
      }
    }
  }

  final rawToks = _splitVariantWords(t);
  if (rawToks.isEmpty) return '';

  const pairs = <String>{
    'speed up', 'sped up', 'спид ап', 'fast version', 'fast ver',
    'slowed down', 'slow version', 'jersey club', 'jersey mix', 'vip mix', 'mash up',
    'live version', 'live session', 'piano version', 'piano cover', 'acoustic cover',
    'radio edit', 'club mix', 'extended mix', 'extended version', 'extended edit', 'tiktok edit',
    'bass boosted', 'bass boost', 'басс буст', 'бас буст', '8d audio',
    'official audio', 'official video', 'lyric video', 'lyrics video', 'music video',
  };
  const singleDrop = <String>{
    'speedup', 'spedup', 'спидап', 'nightcore', 'найткор', 'slowed', 'chopped', 'screwed',
    'reverb', 'reverbed', 'remix', 'rmx', 'bootleg', 'бутлег', 'phonk', 'фонк', 'hardstyle', 'хардстайл',
    'mashup', 'мэшап', 'acoustic', 'лайв', 'instrumental', 'минус', 'минусовка', 'karaoke', 'караоке',
    '8d', '8д', 'кавер', 'эдит', 'bassboost', 'bassboosted', 'бассбуст', 'басбуст',
    'remastered', 'remaster', 'explicit', 'hq', 'hd', '4k', 'lyrics', 'lyric', 'official',
  };
  const trailingDrop = <String>{
    'live', 'cover', 'piano', 'пиано', 'edit', 'extended', 'flip', 'vip', 'jersey',
    'version', 'ver', 'версия', 'audio', 'video', 'mix', 'clean', 'music',
  };

  final kept = <String>[];
  for (var i = 0; i < rawToks.length; i++) {
    final a = rawToks[i];
    if (i + 2 < rawToks.length &&
        ((a == 'official' && rawToks[i + 1] == 'music' && rawToks[i + 2] == 'video') ||
            (a == 'tik' && rawToks[i + 1] == 'tok' && rawToks[i + 2] == 'edit'))) {
      i += 2;
      continue;
    }
    if (i + 1 < rawToks.length && pairs.contains('$a ${rawToks[i + 1]}')) {
      i += 1;
      continue;
    }
    if (singleDrop.contains(a) ||
        a.startsWith('ускор') ||
        a.startsWith('замедл') ||
        a.startsWith('реверб') ||
        a.startsWith('ремикс') ||
        a.startsWith('акуст') ||
        a.startsWith('инструмент') ||
        _isSpeedMultiplierTok(a)) {
      continue;
    }
    kept.add(a);
  }
  while (kept.length > 1 && trailingDrop.contains(kept.last)) {
    kept.removeLast();
  }
  final joined = (kept.isNotEmpty ? kept : rawToks).join(' ');
  return joined
      .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
      .trim();
}

/// Canonical variant-preserving deduplication key for `(artist, title)`:
/// `"{norm_artist}::{norm_base_title}::{sorted_unique_variant_tags}"`.
/// Preserves raw symbolic/Zalgo text when alphanumeric normalization is empty
/// so distinct symbolic tracks by the same artist never collapse.
@visibleForTesting
String normalizeTrackDedupKey(String artist, String title) {
  final aAlnum = artist
      .toLowerCase()
      .replaceAll('ё', 'е')
      .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
      .trim();
  final tAlnum = _normalizeTrackTextCore(title);
  final a = aAlnum.isNotEmpty
      ? aAlnum
      : artist.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  final t = tAlnum.isNotEmpty
      ? tAlnum
      : title.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  if (a.isEmpty && t.isEmpty) return '';
  final vars = extractVariantTags(title);
  return '$a::$t::${vars.join(',')}';
}

String _normalizeRawTrackLineKey(String rawLine) {
  var line = rawLine.trim();
  line = line.replaceFirst(RegExp(r'^\d{1,4}[.)]\s+'), '');
  for (final sep in const [' — ', ' – ', ' - ', '\t', '—', '–']) {
    final idx = line.indexOf(sep);
    if (idx > 0) {
      final a = line.substring(0, idx).trim().replaceAll('"', '');
      final t = line.substring(idx + sep.length).trim().replaceAll('"', '');
      final key = normalizeTrackDedupKey(a, t);
      if (key.isNotEmpty) return key;
    }
  }
  return line
      .toLowerCase()
      .replaceAll('ё', 'е')
      .replaceAll(RegExp(r'\s+'), ' ');
}

/// Detects double-pasted / concatenated / repeated URLs and duplicate raw text lines.
@visibleForTesting
SanitizedTransferInput sanitizeTransferInput(
  String raw, {
  String? previousText,
}) {
  final cleaned = _stripInvisibleChars(raw).trim();
  if (cleaned.isEmpty) {
    return const SanitizedTransferInput(
      text: '',
      collapsedDuplicateUrl: false,
      removedDuplicateLines: 0,
    );
  }

  final tokens = _extractUrlTokens(cleaned);
  if (tokens.isNotEmpty) {
    // 1. Multiple URL tokens in the pasted text itself (concatenated, space-separated, or multi-line).
    if (tokens.length >= 2) {
      final norms = tokens.map(normalizeImportUrl).toList();
      final firstNorm = norms.first;
      if (firstNorm != null && norms.every((n) => n == firstNorm)) {
        return SanitizedTransferInput(
          text: tokens.first,
          collapsedDuplicateUrl: true,
          removedDuplicateLines: 0,
        );
      }
      // If the same URL repeats consecutively inside a longer text, collapse to the first clean URL.
      if (firstNorm != null && norms.skip(1).any((n) => n == firstNorm)) {
        return SanitizedTransferInput(
          text: tokens.first,
          collapsedDuplicateUrl: true,
          removedDuplicateLines: 0,
        );
      }
    }

    // 2. Pasting the exact same URL that is already in the text field.
    if (previousText != null && previousText.trim().isNotEmpty) {
      final prevNorm = normalizeImportUrl(previousText);
      final curNorm = normalizeImportUrl(cleaned);
      if (prevNorm != null && curNorm != null && prevNorm == curNorm) {
        return SanitizedTransferInput(
          text: tokens.first,
          collapsedDuplicateUrl: true,
          removedDuplicateLines: 0,
        );
      }
    }

    return SanitizedTransferInput(
      text: cleaned,
      collapsedDuplicateUrl: false,
      removedDuplicateLines: 0,
    );
  }

  // 3. Raw multi-line text list: deduplicate identical track lines while preserving order.
  final lines = cleaned.split(RegExp(r'\r?\n'));
  if (lines.length >= 2) {
    final seen = <String>{};
    final kept = <String>[];
    var removed = 0;
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      if (trimmed.startsWith('#')) {
        kept.add(trimmed);
        continue;
      }
      final key = _normalizeRawTrackLineKey(trimmed);
      if (key.isEmpty || seen.add(key)) {
        kept.add(trimmed);
      } else {
        removed++;
      }
    }
    if (removed > 0) {
      return SanitizedTransferInput(
        text: kept.join('\n'),
        collapsedDuplicateUrl: false,
        removedDuplicateLines: removed,
      );
    }
  }

  return SanitizedTransferInput(
    text: cleaned,
    collapsedDuplicateUrl: false,
    removedDuplicateLines: 0,
  );
}

/// Deduplicated import items plus exact count of skipped duplicates.
class DeduplicatedImport {
  const DeduplicatedImport({
    required this.items,
    required this.skippedDuplicates,
  });

  final List<ImportItem> items;
  final int skippedDuplicates;
}

/// Deduplicates [items] against [existingTracks] AND against earlier entries in
/// [items] by both `(source, id)` and normalized `(artist, title)`.
@visibleForTesting
DeduplicatedImport deduplicateImportItems({
  required List<ImportItem> items,
  required List<Track> existingTracks,
}) {
  final seenIds = <String>{};
  final seenMeta = <String>{};

  for (final t in existingTracks) {
    if (t.source.isNotEmpty && t.id.isNotEmpty) {
      seenIds.add('${t.source}:${t.id}');
    }
    final mk = normalizeTrackDedupKey(t.artist, t.title);
    if (mk.isNotEmpty) seenMeta.add(mk);
  }

  final out = <ImportItem>[];
  var skipped = 0;

  for (final it in items) {
    final trk = it.track;
    final idKey = (trk != null && trk.source.isNotEmpty && trk.id.isNotEmpty)
        ? '${trk.source}:${trk.id}'
        : null;
    final itemMeta = normalizeTrackDedupKey(it.artist, it.title);
    final trackMeta = trk != null
        ? normalizeTrackDedupKey(trk.artist, trk.title)
        : '';

    final isDupById = idKey != null && seenIds.contains(idKey);
    final isDupByItemMeta = itemMeta.isNotEmpty && seenMeta.contains(itemMeta);
    final isDupByTrackMeta =
        trackMeta.isNotEmpty && seenMeta.contains(trackMeta);

    if (isDupById || isDupByItemMeta || isDupByTrackMeta) {
      skipped++;
      continue;
    }

    if (idKey != null) seenIds.add(idKey);
    if (itemMeta.isNotEmpty) seenMeta.add(itemMeta);
    if (trackMeta.isNotEmpty) seenMeta.add(trackMeta);
    out.add(it);
  }

  return DeduplicatedImport(items: out, skippedDuplicates: skipped);
}

/// Persisted record of a previously imported normalized URL.
@visibleForTesting
class ImportedLinkRecord {
  const ImportedLinkRecord({
    required this.url,
    required this.playlistId,
    required this.playlistName,
    required this.target,
    required this.count,
    required this.at,
    this.accountId,
  });

  final String url;
  final String playlistId;
  final String playlistName;

  /// `'playlist'` | `'favorites'` | `'both'`
  final String target;
  final int count;
  final int at;
  final int? accountId;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'url': url,
        'playlistId': playlistId,
        'playlistName': playlistName,
        'target': target,
        'count': count,
        'at': at,
        if (accountId != null && accountId! > 0) 'accountId': accountId,
      };

  static ImportedLinkRecord? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final url = (raw['url'] as String?)?.trim() ?? '';
    if (url.isEmpty) return null;
    final rawAccountId = (raw['accountId'] as num?)?.toInt();
    return ImportedLinkRecord(
      url: url,
      playlistId: (raw['playlistId'] as String?)?.trim() ?? '',
      playlistName: (raw['playlistName'] as String?)?.trim() ?? '',
      target: (raw['target'] as String?)?.trim() ?? 'playlist',
      count: (raw['count'] as num?)?.toInt() ?? 0,
      at: (raw['at'] as num?)?.toInt() ?? 0,
      accountId: (rawAccountId != null && rawAccountId > 0) ? rawAccountId : null,
    );
  }
}

Future<List<ImportedLinkRecord>> _loadImportedLinksHistory() async {
  try {
    final currentAccountId = Api.instance.account.value?.id;
    final raw = await getSetting(key: kImportedLinksHistoryKey);
    if (raw == null || raw.trim().isEmpty) return const <ImportedLinkRecord>[];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const <ImportedLinkRecord>[];
    final out = <ImportedLinkRecord>[];
    for (final e in decoded) {
      final rec = ImportedLinkRecord.fromJson(e);
      if (rec == null) continue;
      if (rec.accountId != null && rec.accountId! > 0) {
        if (currentAccountId == null || currentAccountId <= 0 || rec.accountId != currentAccountId) {
          continue;
        }
      }
      out.add(rec);
    }
    return out;
  } catch (_) {
    return const <ImportedLinkRecord>[];
  }
}

Future<void> _saveImportedLinkRecord(
  ImportedLinkRecord rec, {
  int? expectedSessionGen,
}) async {
  try {
    if (expectedSessionGen != null &&
        Api.instance.sessionGeneration != expectedSessionGen) {
      return;
    }
    final currentAccountId = Api.instance.account.value?.id;
    final scopedRec = (currentAccountId != null && currentAccountId > 0)
        ? ImportedLinkRecord(
            url: rec.url,
            playlistId: rec.playlistId,
            playlistName: rec.playlistName,
            target: rec.target,
            count: rec.count,
            at: rec.at,
            accountId: currentAccountId,
          )
        : rec;
    final existing = await _loadImportedLinksHistory();
    if (expectedSessionGen != null &&
        Api.instance.sessionGeneration != expectedSessionGen) {
      return;
    }
    final updated = <ImportedLinkRecord>[
      scopedRec,
      for (final r in existing)
        if (r.url != scopedRec.url) r,
    ].take(100).toList();
    await setSetting(
      key: kImportedLinksHistoryKey,
      value: jsonEncode([for (final r in updated) r.toJson()]),
    );
  } catch (_) {}
}

/// Whether a failed direct [importFetch] should transparently retry via the
/// Poly Music server (e.g. when Spotify or another service geo-blocks/throttles
/// a mobile carrier IP while the link itself is valid).
@visibleForTesting
bool shouldTryServerImportFallback(String link, Object err) {
  final lower = link.toLowerCase();
  final looksSupported = lower.contains('spotify') ||
      lower.contains('spoti.fi') ||
      lower.contains('music.apple.com') ||
      lower.contains('itunes.apple.com') ||
      lower.contains('youtube.com') ||
      lower.contains('youtu.be') ||
      lower.contains('soundcloud.com') ||
      lower.contains('music.yandex.') ||
      lower.contains('yandex.ru/music') ||
      lower.contains('yandex.com/music') ||
      lower.contains('vk.com/') ||
      lower.contains('vk.ru/') ||
      lower.contains('vk.cc/');
  if (!looksSupported) return false;
  final msg = friendlyImportError(err);
  if (msg.contains('Вставь ссылку') ||
      msg.contains('Не похоже на ссылку') ||
      msg.contains('Поддерживаются YouTube') ||
      msg.contains('Поддерживаются VK')) {
    return false;
  }
  return true;
}

/// Whether a local [importFetch] result for a Spotify playlist URL should be
/// transparently checked against `/api/music/import/fetch` to avoid the 100-track
/// `/embed/playlist` cap (e.g. if direct Pathfinder GraphQL was blocked by ISP).
@visibleForTesting
bool shouldTrySpotifyServerUpgrade(String link, ImportList list) {
  if (list.service != 'spotify' || list.items.length > 100) return false;
  final lower = link.toLowerCase();
  if (lower.contains('spotify:playlist:')) return true;
  if ((lower.contains('spotify.com/') ||
          lower.contains('spotify.link/') ||
          lower.contains('spoti.fi/') ||
          lower.contains('spotify.app.link/') ||
          lower.contains('spotify.onelink.me/')) &&
      !lower.contains('/track/') &&
      !lower.contains('/album/')) {
    return true;
  }
  return false;
}

/// Optional test hook overriding `Api.instance.importFetchServer` during widget tests.
@visibleForTesting
Future<Map<String, dynamic>> Function(String link)? debugServerImportFetchOverride;

const int _kRescueBatchSize = 15;

/// Optional test hook overriding `Api.instance.rescueImportTracks` during widget tests.
@visibleForTesting
Future<List<Map<String, dynamic>>> Function(List<Map<String, dynamic>> items)?
    debugImportRescueOverride;

final RegExp _kSpotifyIdRe = RegExp(r'^[A-Za-z0-9]{22}$');

bool _isValidSpotifyId(String id) => _kSpotifyIdRe.hasMatch(id);

String _hexEncodeUtf8(String value) {
  final bytes = utf8.encode(value);
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

/// Sends a bounded, best-effort substitution registration to the embedded local
/// Rust proxy (`/s/<tok>/<origSource>/<hexOrig>?ts=<targetSource>&ti=<hexTarget>`)
/// so Spotify tracks rescued or appended outside `importStart` warm `SUBST` and
/// persist to `subst_cache.json`. Never throws.
Future<void> _registerLocalSubstitution(
  String proxyUrl, {
  required String origSource,
  required String origId,
  required String targetSource,
  required String targetId,
}) async {
  if (kIsWeb) return;
  if (proxyUrl.isEmpty ||
      origSource.isEmpty ||
      origId.isEmpty ||
      targetSource.isEmpty ||
      targetId.isEmpty ||
      targetSource == 'spotify' ||
      (origSource == targetSource && origId == targetId)) {
    return;
  }
  final uri = Uri.tryParse(proxyUrl);
  if (uri == null ||
      uri.scheme != 'http' ||
      uri.host != '127.0.0.1' ||
      uri.port <= 0 ||
      uri.pathSegments.length < 4 ||
      uri.pathSegments[0] != 't' ||
      uri.pathSegments[1].length < 16) {
    return;
  }
  final tok = uri.pathSegments[1];
  final sUri = Uri(
    scheme: 'http',
    host: '127.0.0.1',
    port: uri.port,
    pathSegments: <String>[
      's',
      tok,
      origSource,
      _hexEncodeUtf8(origId),
    ],
    queryParameters: <String, String>{
      'ts': targetSource,
      'ti': _hexEncodeUtf8(targetId),
    },
  );
  final client = createLocalDirectHttpClient();
  try {
    await client.get(sUri).timeout(const Duration(seconds: 2));
  } catch (_) {
    // Best-effort local proxy hint; never interrupt transfer completion.
  } finally {
    client.close();
  }
}

/// Metadata for a single missing/failed entry sent to `POST /api/import/rescue`.
class RescueRequestEntry {
  final String label;
  final bool fromFailed;
  final String title;
  final String artist;
  final double durationSec;

  /// Original 0-based position in the imported playlist (`sourceItems`), used to
  /// splice rescued tracks back into their exact native order instead of prepending
  /// or appending them out of order.
  final int? sourceIndex;

  /// Canonical source track (e.g. a 22-char `spotify` track identity) carried from
  /// `sourceItems` so Server Rescue preserves the native platform identity while
  /// mapping audio playback to the rescued playable track.
  final Track? sourceTrack;

  const RescueRequestEntry({
    required this.label,
    required this.fromFailed,
    required this.title,
    required this.artist,
    required this.durationSec,
    this.sourceIndex,
    this.sourceTrack,
  });

  Map<String, dynamic> toPayload() => <String, dynamic>{
        'title': title,
        'artist': artist,
        'duration_sec': durationSec,
      };
}

String _formatImportItemLabel(ImportItem it) =>
    it.artist.isEmpty ? it.title : '${it.artist} — ${it.title}';

/// Maps `notFound` / `failed` labels back to parsed [ImportItem] metadata
/// (`title`, `artist`, `durationSec`, and exact `sourceIndex`), falling back to
/// splitting `"artist — title"`.
List<RescueRequestEntry> buildRescueEntries({
  required List<String> notFound,
  required List<String> failed,
  List<ImportItem>? sourceItems,
}) {
  final byExact = <String, List<int>>{};
  final byLower = <String, List<int>>{};
  if (sourceItems != null) {
    for (var i = 0; i < sourceItems.length; i++) {
      final it = sourceItems[i];
      final lbl = _formatImportItemLabel(it).trim();
      if (lbl.isNotEmpty) {
        (byExact[lbl] ??= <int>[]).add(i);
        (byLower[lbl.toLowerCase()] ??= <int>[]).add(i);
      }
      final tOnly = it.title.trim();
      if (tOnly.isNotEmpty) {
        (byLower[tOnly.toLowerCase()] ??= <int>[]).add(i);
      }
    }
  }
  final usedSourceIndices = <int>{};

  int? claimSourceIndex(String trimmed) {
    final exactList = byExact[trimmed];
    if (exactList != null) {
      for (final idx in exactList) {
        if (usedSourceIndices.add(idx)) return idx;
      }
    }
    final lowerList = byLower[trimmed.toLowerCase()];
    if (lowerList != null) {
      for (final idx in lowerList) {
        if (usedSourceIndices.add(idx)) return idx;
      }
    }
    return null;
  }

  RescueRequestEntry entryFor(String rawLabel, bool fromFailed) {
    final trimmed = rawLabel.trim();
    final srcIdx = claimSourceIndex(trimmed);
    if (srcIdx != null && sourceItems != null) {
      final matched = sourceItems[srcIdx];
      return RescueRequestEntry(
        label: rawLabel,
        fromFailed: fromFailed,
        title: matched.title,
        artist: matched.artist,
        durationSec: matched.durationSec,
        sourceIndex: srcIdx,
        sourceTrack: matched.track,
      );
    }
    var artist = '';
    var title = trimmed;
    for (final sep in const <String>[' — ', ' – ', ' - ']) {
      final idx = trimmed.indexOf(sep);
      if (idx > 0 && idx + sep.length < trimmed.length) {
        final left = trimmed.substring(0, idx).trim();
        final right = trimmed.substring(idx + sep.length).trim();
        if (left.isNotEmpty && right.isNotEmpty) {
          artist = left;
          title = right;
          break;
        }
      }
    }
    return RescueRequestEntry(
      label: rawLabel,
      fromFailed: fromFailed,
      title: title,
      artist: artist,
      durationSec: 0.0,
    );
  }

  final out = <RescueRequestEntry>[];
  for (final l in notFound) {
    if (l.trim().isNotEmpty) out.add(entryFor(l, false));
  }
  for (final l in failed) {
    if (l.trim().isNotEmpty) out.add(entryFor(l, true));
  }
  return out;
}

/// Merges server-rescued tracks back into `savedTracks` at their exact original
/// `sourceItems` positions (0..N-1) so rescued tracks never jump to the top or
/// bottom of a transferred Spotify/Yandex/Apple/VK playlist.
@visibleForTesting
List<Track> mergeRescuedTracksInSourceOrder({
  required List<Track> savedTracks,
  required Map<int, Track> rescuedBySourceIndex,
  required List<Track> unindexedRescued,
  required List<ImportItem>? sourceItems,
  required Set<int> missingSourceIndices,
}) {
  if (rescuedBySourceIndex.isEmpty && unindexedRescued.isEmpty) {
    return List<Track>.of(savedTracks);
  }
  if (sourceItems == null ||
      sourceItems.isEmpty ||
      rescuedBySourceIndex.isEmpty) {
    // Fallback when original source items are unavailable (e.g. re-opened screen):
    // append in order rather than prepending rescued tracks ahead of track #1.
    return <Track>[
      ...savedTracks,
      ...rescuedBySourceIndex.entries
          .toList()
          .letSort((a, b) => a.key.compareTo(b.key))
          .map((e) => e.value),
      ...unindexedRescued,
    ];
  }

  final n = sourceItems.length;
  final keptSourceIndices = <int>[
    for (var i = 0; i < n; i++)
      if (!missingSourceIndices.contains(i)) i,
  ];
  final slots = List<Track?>.filled(n, null);
  final overflowSaved = <Track>[];

  if (savedTracks.length == keptSourceIndices.length) {
    // Exact 1-to-1 match with source order (no internal dedup drops).
    for (var k = 0; k < savedTracks.length; k++) {
      slots[keptSourceIndices[k]] = savedTracks[k];
    }
  } else {
    // Some duplicate tracks were skipped during matching: place each saved track
    // monotonically into the best matching remaining `keptSourceIndices` slot.
    var cursor = 0;
    for (var k = 0; k < savedTracks.length; k++) {
      final t = savedTracks[k];
      final remainingSaved = savedTracks.length - 1 - k;
      final maxSlotIdx = keptSourceIndices.length - 1 - remainingSaved;
      if (cursor > maxSlotIdx || cursor >= keptSourceIndices.length) {
        overflowSaved.add(t);
        continue;
      }
      final tKey = normalizeTrackDedupKey(t.artist, t.title);
      final tTitle = normalizeTrackDedupKey('', t.title);
      var chosen = cursor;
      for (var c = cursor; c <= maxSlotIdx; c++) {
        final src = sourceItems[keptSourceIndices[c]];
        final sKey = normalizeTrackDedupKey(src.artist, src.title);
        final sTitle = normalizeTrackDedupKey('', src.title);
        if ((tKey.isNotEmpty && sKey == tKey) ||
            (tTitle.isNotEmpty &&
                sTitle.isNotEmpty &&
                (tTitle == sTitle ||
                    tTitle.contains(sTitle) ||
                    sTitle.contains(tTitle)))) {
          chosen = c;
          break;
        }
      }
      slots[keptSourceIndices[chosen]] = t;
      cursor = chosen + 1;
    }
  }

  final extraRescued = <Track>[];
  final sortedRescued = rescuedBySourceIndex.entries.toList()
    ..sort((a, b) => a.key.compareTo(b.key));
  for (final e in sortedRescued) {
    if (e.key >= 0 && e.key < n && slots[e.key] == null) {
      slots[e.key] = e.value;
    } else {
      extraRescued.add(e.value);
    }
  }

  return <Track>[
    for (final s in slots) ?s,
    ...overflowSaved,
    ...extraRescued,
    ...unindexedRescued,
  ];
}

extension _ListSortExt<T> on List<T> {
  List<T> letSort(int Function(T a, T b) cmp) {
    sort(cmp);
    return this;
  }
}

/// Hydrates a single rescued track map from `/api/import/rescue` via `trackFromLink`,
/// preserving `durationSec` when the link builder returns 0.
Future<Track?> hydrateRescuedTrack(
  Map<String, dynamic> raw, {
  double fallbackDurationSec = 0.0,
}) async {
  final source = (raw['source'] as String? ?? '').trim();
  final id = (raw['id'] as String? ?? '').trim();
  final title = (raw['title'] as String? ?? '').trim();
  final artist = (raw['artist'] as String? ?? '').trim();
  final artworkRaw = (raw['artwork'] as String?)?.trim();
  final artwork = (artworkRaw != null && artworkRaw.isNotEmpty) ? artworkRaw : null;
  final rawDur = (raw['duration_sec'] as num?)?.toDouble() ?? 0.0;
  final targetDur = rawDur > 0 ? rawDur : fallbackDurationSec;
  if (source.isEmpty || id.isEmpty || title.isEmpty) return null;

  try {
    final rebuilt = await trackFromLink(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: artwork,
    );
    if (rebuilt.durationSec > 0 || targetDur <= 0) {
      return rebuilt;
    }
    return Track(
      source: rebuilt.source,
      id: rebuilt.id,
      title: rebuilt.title,
      artist: rebuilt.artist,
      artwork: rebuilt.artwork,
      durationSec: targetDur,
      url: rebuilt.url,
    );
  } catch (_) {
    return Track(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: artwork,
      durationSec: targetDur,
      url: '',
    );
  }
}

final Set<String> _rescuedImportJobKeys = <String>{};

@visibleForTesting
void resetImportRescueCacheForTest() {
  _rescuedImportJobKeys.clear();
}

/// Converts a `/api/music/import/fetch` JSON payload into a native [ImportList].
@visibleForTesting
ImportList parseServerImportList(Map<String, dynamic> raw) {
  final err = raw['error'];
  if (err is String && err.trim().isNotEmpty) {
    throw Exception(err.trim());
  }
  final service = (raw['service'] as String?)?.trim() ?? '';
  final name = (raw['name'] as String?)?.trim() ?? '';
  final rawItems = raw['items'];
  if (service.isEmpty || rawItems is! List || rawItems.isEmpty) {
    throw Exception(tr('Плейлист закрыт или не найден'));
  }
  final items = <ImportItem>[];
  for (final entry in rawItems) {
    if (entry is! Map) continue;
    final title = (entry['title'] as String?)?.trim() ?? '';
    if (title.isEmpty) continue;
    final artist = (entry['artist'] as String?)?.trim() ?? '';
    final dur = (entry['duration_sec'] as num?)?.toDouble() ?? 0.0;
    Track? directTrack;
    final trk = entry['track'];
    if (trk is Map) {
      final src = (trk['source'] as String?)?.trim() ?? '';
      final id = (trk['id'] as String?)?.trim() ?? '';
      if (src.isNotEmpty && id.isNotEmpty) {
        directTrack = Track(
          source: src,
          id: id,
          title: (trk['title'] as String?)?.trim() ?? title,
          artist: (trk['artist'] as String?)?.trim() ?? artist,
          artwork: trk['artwork'] is String ? trk['artwork'] as String : null,
          durationSec: (trk['duration_sec'] as num?)?.toDouble() ?? dur,
          url: '',
        );
      }
    }
    items.add(
      ImportItem(
        title: title,
        artist: artist,
        durationSec: dur,
        track: directTrack,
      ),
    );
  }
  if (items.isEmpty) {
    throw Exception(tr('В плейлисте нет доступных треков'));
  }
  return ImportList(
    service: service,
    name: name.isEmpty ? service : name,
    items: items,
  );
}

bool _isDesktopImportContext(BuildContext context) =>
    DesktopNavScope.peek(context) != null ||
    (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux ||
            defaultTargetPlatform == TargetPlatform.macOS));

ThemeData _solidDarkImportTheme(BuildContext context) {
  final base = Theme.of(context);
  final cs = base.colorScheme;
  return base.copyWith(
    colorScheme: cs.copyWith(
      surface: DesktopTokens.s2,
      surfaceContainerLowest: DesktopTokens.s1,
      surfaceContainerLow: DesktopTokens.s2,
      surfaceContainer: DesktopTokens.s3,
      surfaceContainerHigh: DesktopTokens.s4,
      surfaceContainerHighest: const Color(0xFF3E3B44),
      primaryContainer: cs.primaryContainer.withValues(alpha: 1.0),
      secondaryContainer: cs.secondaryContainer.withValues(alpha: 1.0),
      tertiaryContainer: cs.tertiaryContainer.withValues(alpha: 1.0),
      outlineVariant: cs.outlineVariant.withValues(alpha: 1.0),
    ),
  );
}

Future<void> openImport(BuildContext context, {bool onboarding = false}) {
  if (_isDesktopImportContext(context)) {
    return showDesktopImportDialog(context, onboarding: onboarding);
  }
  return Navigator.of(context).push(
    MaterialPageRoute(builder: (_) => ImportPage(onboarding: onboarding)),
  );
}

Future<void> showDesktopImportDialog(
  BuildContext context, {
  bool onboarding = false,
}) {
  final nav = DesktopNavScope.peek(context);
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) {
      final isDark = Theme.of(ctx).brightness == Brightness.dark;
      final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
      final borderCol = isDark
          ? Colors.white.withValues(alpha: 0.10)
          : Colors.black.withValues(alpha: 0.10);
      Widget content = Theme(
        data: _solidDarkImportTheme(ctx),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 530, maxHeight: 680),
          child: _ImportFlowView(
            onboarding: onboarding,
            desktopModal: true,
            nav: nav,
          ),
        ),
      );
      if (nav != null) {
        content = DesktopNavScope(nav: nav, child: content);
      }
      return Dialog(
        backgroundColor: bg,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: borderCol, width: 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: content,
      );
    },
  );
}

class ImportPage extends StatelessWidget {
  const ImportPage({super.key, this.onboarding = false});

  final bool onboarding;

  @override
  Widget build(BuildContext context) {
    if (_isDesktopImportContext(context)) {
      final nav = DesktopNavScope.peek(context);
      void dismissRoute() {
        if (onboarding) {
          setSetting(key: 'import_offered', value: '1');
        }
        Navigator.of(context).maybePop();
      }

      return Theme(
        data: _solidDarkImportTheme(context),
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.escape): dismissRoute,
          },
          child: Focus(
            autofocus: true,
            child: Material(
              color: Colors.black.withValues(alpha: 0.56),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: dismissRoute,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: 20,
                    ),
                    child: GestureDetector(
                      onTap: () {},
                      child: Builder(
                        builder: (ctx) {
                          final isDark =
                              Theme.of(ctx).brightness == Brightness.dark;
                          return Material(
                            color: isDark
                                ? const Color(0xFF000000)
                                : const Color(0xFFF4F3EE),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(18),
                              side: BorderSide(
                                color: isDark
                                    ? Colors.white.withValues(alpha: 0.13)
                                    : const Color(0xFF101012)
                                        .withValues(alpha: 0.11),
                                width: 1,
                              ),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(
                                maxWidth: 530,
                                maxHeight: 680,
                              ),
                              child: _ImportFlowView(
                                onboarding: onboarding,
                                desktopModal: true,
                                nav: nav,
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }
    return _ImportFlowView(
      onboarding: onboarding,
      desktopModal: false,
      nav: null,
    );
  }
}

class _ImportFlowView extends StatefulWidget {
  const _ImportFlowView({
    required this.onboarding,
    required this.desktopModal,
    required this.nav,
  });

  final bool onboarding;
  final bool desktopModal;
  final DesktopNavController? nav;

  @override
  State<_ImportFlowView> createState() => _ImportFlowViewState();
}

enum _Step { input, preview, progress, done }

enum _TransferStage { fetching, matching, saving }

class _ReimportGuardState {
  const _ReimportGuardState({
    required this.record,
    required this.playlistExists,
    required this.displayName,
  });

  final ImportedLinkRecord record;
  final bool playlistExists;
  final String displayName;
}

class _ImportFlowViewState extends State<_ImportFlowView> {
  _Step _step = _Step.input;
  _TransferStage _stage = _TransferStage.fetching;

  final TextEditingController _linkCtrl = TextEditingController();
  final TextEditingController _nameCtrl = TextEditingController();
  bool _busy = false;
  bool _startingTransfer = false;
  bool _sanitizingInput = false;
  String? _error;
  bool _fav = false;
  bool _offeredMarked = false;
  String _selectedSource = 'yandex';

  /// Subtle non-intrusive inline toast (e.g. duplicate paste / list copied).
  String? _notice;
  Timer? _noticeTimer;

  /// Re-import guard banner shown when submitting a previously imported URL.
  _ReimportGuardState? _reimportGuard;

  /// Active transfer metadata & deduplication tracking.
  String? _activeNormalizedUrl;
  ImportList? _rawList;
  ImportList? _list;
  String? _targetExistingPlaylistId;
  bool _onlyNewMode = false;
  int _skippedDuplicates = 0;

  /// Live progress state for both Rust background jobs and local only-new append.
  ImportJob? _job;
  Timer? _poll;
  bool _pollInFlight = false;
  bool _finalizingJob = false;
  bool _fetchChecking = false;
  bool _rescuing = false;
  bool _localRunning = false;
  bool _localCancelled = false;
  int _localTotal = 0;
  int _localDone = 0;
  int _localFound = 0;
  String? _localCurrentTrack;
  List<String> _localNotFound = const <String>[];

  /// Detailed summary state on `_Step.done`.
  List<Track> _transferredTracks = const <Track>[];
  List<String> _doneNotFound = const <String>[];
  List<String> _doneFailed = const <String>[];
  bool _doneListsReady = false;
  int _doneFoundCount = 0;
  String _donePlaylistId = '';
  String _donePlaylistName = '';
  bool _doneLiked = false;
  bool _transferredExpanded = false;
  bool _notFoundExpanded = false;
  bool _failedExpanded = false;

  void _showNotice(String msg) {
    _noticeTimer?.cancel();
    if (!mounted) return;
    setState(() => _notice = msg);
    _noticeTimer = Timer(const Duration(milliseconds: 2600), () {
      if (mounted) setState(() => _notice = null);
    });
  }

  void _syncSourceFromText(String raw) {
    final s = raw.toLowerCase();
    String? detected;
    if (s.contains('vk.com') || s.contains('vk.ru') || s.contains('vk.cc')) {
      detected = 'vk';
    } else if (s.contains('yandex')) {
      detected = 'yandex';
    } else if (s.contains('spotify') || s.contains('spoti.fi')) {
      detected = 'spotify';
    } else if (s.contains('music.apple.com') || s.contains('itunes.apple.com')) {
      detected = 'apple';
    } else if (s.contains('youtube') || s.contains('youtu.be')) {
      detected = 'youtube';
    } else if (s.contains('soundcloud')) {
      detected = 'soundcloud';
    }
    if (detected != null && detected != _selectedSource && mounted) {
      setState(() => _selectedSource = detected!);
    }
  }

  (String, String) _sourceHint(String id) {
    switch (id) {
      case 'yandex':
        return (
          tr('Яндекс Музыка'),
          tr('ссылка на открытый плейлист, альбом или коллекцию «Мне нравится» (music.yandex.ru/…).'),
        );
      case 'spotify':
        return (
          'Spotify',
          tr('ссылка на публичный плейлист или альбом (open.spotify.com/…). Приватные плейлисты можно вставить списком или .txt файлом.'),
        );
      case 'apple':
        return (
          'Apple Music',
          tr('ссылка на публичный плейлист, альбом или трек Apple Music (music.apple.com/…). Вход в аккаунт не нужен.'),
        );
      case 'youtube':
        return (
          'YouTube Music',
          tr('ссылка на плейлист или альбом YouTube / YouTube Music (music.youtube.com/…).'),
        );
      case 'soundcloud':
        return (
          'SoundCloud',
          tr('ссылка на плейлист, альбом или лайки профиля SoundCloud (soundcloud.com/…).'),
        );
      case 'vk':
      default:
        return (
          tr('VK Музыка'),
          tr('ссылка на плейлист, альбом или открытые аудиозаписи (vk.com/audios…). Если профиль закрыт — вставь треки списком или выбери .txt файл.'),
        );
    }
  }

  @override
  void initState() {
    super.initState();
    _linkCtrl.addListener(() => _syncSourceFromText(_linkCtrl.text));
    final startGen = Api.instance.sessionGeneration;
    // An import already running (or just finished) → show it.
    importStatus().then((j) async {
      if (!mounted || j == null || Api.instance.sessionGeneration != startGen) {
        return;
      }
      if (j.running) {
        setState(() {
          _job = j;
          _stage = _TransferStage.matching;
          _step = _Step.progress;
        });
        _startPolling();
      } else if (!_finalizingJob) {
        _finalizingJob = true;
        try {
          await _populateDoneFromJob(
            j,
            recordHistory: false,
            expectedSessionGen: startGen,
          );
        } finally {
          _finalizingJob = false;
        }
      }
    }).catchError((_) {});
  }

  void _startPolling() {
    _poll?.cancel();
    final startGen = Api.instance.sessionGeneration;
    _poll = Timer.periodic(const Duration(milliseconds: 600), (t) async {
      if (_finalizingJob || _pollInFlight || !mounted) return;
      if (Api.instance.sessionGeneration != startGen) {
        t.cancel();
        return;
      }
      _pollInFlight = true;
      try {
        final j = await importStatus();
        if (!mounted ||
            j == null ||
            _finalizingJob ||
            Api.instance.sessionGeneration != startGen) {
          return;
        }
        if (j.running) {
          setState(() {
            _job = j;
            _stage = _TransferStage.matching;
          });
          return;
        }
        t.cancel();
        _poll = null;
        _finalizingJob = true;
        setState(() {
          _job = j;
          _stage = _TransferStage.saving;
        });
        try {
          await _populateDoneFromJob(
            j,
            recordHistory: !j.cancelled,
            expectedSessionGen: startGen,
          );
        } finally {
          _finalizingJob = false;
        }
      } catch (_) {
      } finally {
        _pollInFlight = false;
      }
    });
  }

  Future<({
    List<Track> tracks,
    Map<int, Track> bySourceIndex,
    List<Track> unindexedTracks,
    Set<int> rescuedIndices,
  })> _runServerRescueEntries(
    List<RescueRequestEntry> entries, {
    required List<Track> existingTracks,
  }) async {
    final rescueFn = debugImportRescueOverride ??
        (Api.instance.signedIn ? Api.instance.rescueImportTracks : null);
    if (rescueFn == null || entries.isEmpty) {
      return (
        tracks: const <Track>[],
        bySourceIndex: const <int, Track>{},
        unindexedTracks: const <Track>[],
        rescuedIndices: const <int>{},
      );
    }

    final seenIds = <String>{
      for (final t in existingTracks)
        if (t.source.isNotEmpty && t.id.isNotEmpty) '${t.source}:${t.id}',
    };
    final seenMeta = <String>{
      for (final t in existingTracks)
        if (normalizeTrackDedupKey(t.artist, t.title) case final k
            when k.isNotEmpty)
          k,
    };

    final rescuedTracks = <Track>[];
    final bySourceIndex = <int, Track>{};
    final unindexedTracks = <Track>[];
    final rescuedIndices = <int>{};

    for (var offset = 0; offset < entries.length; offset += _kRescueBatchSize) {
      if (!mounted) break;
      final end = offset + _kRescueBatchSize > entries.length
          ? entries.length
          : offset + _kRescueBatchSize;
      final slice = entries.sublist(offset, end);
      List<Map<String, dynamic>> hits;
      try {
        hits = await rescueFn(slice.map((e) => e.toPayload()).toList());
      } catch (_) {
        continue;
      }
      for (final raw in hits) {
        final localIdx = (raw['index'] as num?)?.toInt();
        if (localIdx == null || localIdx < 0 || localIdx >= slice.length) {
          continue;
        }
        final entry = slice[localIdx];
        final sp = entry.sourceTrack;
        Track? track;
        if (sp != null &&
            sp.source == 'spotify' &&
            _isValidSpotifyId(sp.id)) {
          final rescuedSource = (raw['source'] as String? ?? '').trim();
          final rescuedId = (raw['id'] as String? ?? '').trim();
          final rescuedTitle = (raw['title'] as String? ?? '').trim();
          final rescuedArtRaw = (raw['artwork'] as String?)?.trim();
          final rescuedArtwork =
              (rescuedArtRaw != null && rescuedArtRaw.isNotEmpty)
                  ? rescuedArtRaw
                  : null;
          final rawDur = (raw['duration_sec'] as num?)?.toDouble() ?? 0.0;
          final targetDur = sp.durationSec > 0
              ? sp.durationSec
              : (entry.durationSec > 0 ? entry.durationSec : rawDur);
          if (rescuedSource.isNotEmpty &&
              rescuedId.isNotEmpty &&
              rescuedTitle.isNotEmpty) {
            final title = sp.title.trim().isNotEmpty ? sp.title : entry.title;
            final artist =
                sp.artist.trim().isNotEmpty ? sp.artist : entry.artist;
            final artwork =
                (sp.artwork != null && sp.artwork!.trim().isNotEmpty)
                    ? sp.artwork
                    : rescuedArtwork;
            try {
              final rebuilt = await trackFromLink(
                source: 'spotify',
                id: sp.id,
                title: title,
                artist: artist,
                artwork: artwork,
              );
              track = (rebuilt.durationSec > 0 || targetDur <= 0)
                  ? rebuilt
                  : Track(
                      source: rebuilt.source,
                      id: rebuilt.id,
                      title: rebuilt.title,
                      artist: rebuilt.artist,
                      artwork: rebuilt.artwork,
                      durationSec: targetDur,
                      url: rebuilt.url,
                    );
            } catch (_) {
              track = Track(
                source: 'spotify',
                id: sp.id,
                title: title,
                artist: artist,
                artwork: artwork,
                durationSec: targetDur,
                url: sp.url,
              );
            }
            await _registerLocalSubstitution(
              track.url,
              origSource: 'spotify',
              origId: sp.id,
              targetSource: rescuedSource,
              targetId: rescuedId,
            );
          }
        } else {
          track = await hydrateRescuedTrack(
            raw,
            fallbackDurationSec: entry.durationSec,
          );
        }
        if (track == null) continue;
        rescuedIndices.add(offset + localIdx);
        final idKey = (track.source.isNotEmpty && track.id.isNotEmpty)
            ? '${track.source}:${track.id}'
            : null;
        final mk = normalizeTrackDedupKey(track.artist, track.title);
        final dupId = idKey != null && !seenIds.add(idKey);
        final dupMeta = mk.isNotEmpty && !seenMeta.add(mk);
        if (!dupId && !dupMeta) {
          rescuedTracks.add(track);
          final srcIdx = entry.sourceIndex;
          if (srcIdx != null && !bySourceIndex.containsKey(srcIdx)) {
            bySourceIndex[srcIdx] = track;
          } else {
            unindexedTracks.add(track);
          }
        }
      }
    }

    return (
      tracks: rescuedTracks,
      bySourceIndex: bySourceIndex,
      unindexedTracks: unindexedTracks,
      rescuedIndices: rescuedIndices,
    );
  }

  Future<void> _populateDoneFromJob(
    ImportJob j, {
    required bool recordHistory,
    int? expectedSessionGen,
  }) async {
    final sessionGen = expectedSessionGen ?? Api.instance.sessionGeneration;
    var savedTracks = <Track>[];
    try {
      final allPlaylists = await playlists();
      for (final p in allPlaylists) {
        if (p.id == j.playlistId) {
          savedTracks = List<Track>.of(p.tracks);
          break;
        }
      }
    } catch (_) {}

    var remainingNotFound = List<String>.of(j.notFound);
    var remainingFailed = List<String>.of(j.failed);
    var rescuedCount = 0;

    final jobKey = j.playlistId.isNotEmpty
        ? 'pl:${j.playlistId}'
        : 'job:${j.name}:${j.total}:${j.done}:${j.found}:${j.notFound.length}:${j.failed.length}';
    final canRescue = !j.running &&
        !j.cancelled &&
        (j.notFound.isNotEmpty || j.failed.isNotEmpty) &&
        (debugImportRescueOverride != null || Api.instance.signedIn) &&
        !_rescuedImportJobKeys.contains(jobKey);

    if (canRescue) {
      _rescuedImportJobKeys.add(jobKey);
      if (mounted) {
        setState(() {
          _job = j;
          _stage = _TransferStage.saving;
          _step = _Step.progress;
          _rescuing = true;
        });
      }
      try {
        final sourceItems = _list?.items ?? _rawList?.items;
        final entries = buildRescueEntries(
          notFound: j.notFound,
          failed: j.failed,
          sourceItems: sourceItems,
        );
        final result = await _runServerRescueEntries(
          entries,
          existingTracks: savedTracks,
        );
        if (result.rescuedIndices.isNotEmpty) {
          remainingNotFound = <String>[];
          remainingFailed = <String>[];
          for (var i = 0; i < entries.length; i++) {
            if (result.rescuedIndices.contains(i)) continue;
            if (entries[i].fromFailed) {
              remainingFailed.add(entries[i].label);
            } else {
              remainingNotFound.add(entries[i].label);
            }
          }
        }
        if (result.tracks.isNotEmpty) {
          rescuedCount = result.tracks.length;
          final missingSourceIndices = <int>{
            for (final e in entries)
              if (e.sourceIndex != null) e.sourceIndex!,
          };
          // Splice rescued tracks into their exact native playlist positions instead
          // of calling `addTracksToPlaylist`, which prepends tracks to the very top!
          final orderedTracks = mergeRescuedTracksInSourceOrder(
            savedTracks: savedTracks,
            rescuedBySourceIndex: result.bySourceIndex,
            unindexedRescued: result.unindexedTracks,
            sourceItems: sourceItems,
            missingSourceIndices: missingSourceIndices,
          );
          if (j.playlistId.isNotEmpty) {
            try {
              await reorderPlaylistTracks(
                id: j.playlistId,
                tracks: orderedTracks,
              );
              final allPlaylists = await playlists();
              var refreshed = false;
              for (final p in allPlaylists) {
                if (p.id == j.playlistId) {
                  savedTracks = List<Track>.of(p.tracks);
                  refreshed = true;
                  break;
                }
              }
              if (!refreshed) {
                savedTracks = orderedTracks;
              }
            } catch (_) {
              savedTracks = orderedTracks;
            }
          } else {
            savedTracks = orderedTracks;
          }
          if (_fav) {
            try {
              await likeTracks(tracks: result.tracks);
              final currentFavs = await favorites();
              final importedKeys = <String>{
                for (final t in savedTracks) '${t.source}:${t.id}',
              };
              final orderedFavs = <Track>[
                ...savedTracks,
                for (final f in currentFavs)
                  if (!importedKeys.contains('${f.source}:${f.id}')) f,
              ];
              await reorderFavorites(tracks: orderedFavs);
            } catch (_) {}
          }
          playlistsVersion.value++;
          favoritesVersion.value++;
          scheduleSync();
        }
      } finally {
        if (mounted) {
          setState(() => _rescuing = false);
        } else {
          _rescuing = false;
        }
      }
    }

    if (Api.instance.sessionGeneration != sessionGen) return;

    if (recordHistory && !j.cancelled) {
      final url = _activeNormalizedUrl;
      if (url != null && url.isNotEmpty) {
        final target = j.playlistId.isNotEmpty
            ? (_fav ? 'both' : 'playlist')
            : 'favorites';
        await _saveImportedLinkRecord(
          ImportedLinkRecord(
            url: url,
            playlistId: j.playlistId,
            playlistName: j.name.isNotEmpty ? j.name : (_list?.name ?? ''),
            target: target,
            count: savedTracks.isNotEmpty
                ? savedTracks.length
                : (j.found + rescuedCount),
            at: DateTime.now().millisecondsSinceEpoch,
          ),
          expectedSessionGen: sessionGen,
        );
      }
      playlistsVersion.value++;
      favoritesVersion.value++;
      scheduleSync();
    } else if (recordHistory && j.cancelled) {
      playlistsVersion.value++;
      favoritesVersion.value++;
      scheduleSync();
    }

    if (!mounted) return;
    setState(() {
      _job = j;
      _transferredTracks = savedTracks;
      _doneNotFound = remainingNotFound;
      _doneFailed = remainingFailed;
      _doneListsReady = true;
      _doneFoundCount = savedTracks.isNotEmpty
          ? savedTracks.length
          : (j.found + rescuedCount);
      _donePlaylistId = j.playlistId;
      _donePlaylistName = j.name.isNotEmpty ? j.name : (_list?.name ?? '');
      _doneLiked = _fav;
      _transferredExpanded = false;
      _notFoundExpanded = false;
      _failedExpanded = false;
      _step = _Step.done;
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    _noticeTimer?.cancel();
    _linkCtrl.dispose();
    _nameCtrl.dispose();
    super.dispose();
  }

  void _markOnboardingOffered() {
    if (widget.onboarding && !_offeredMarked) {
      _offeredMarked = true;
      setSetting(key: 'import_offered', value: '1');
    }
  }

  void _exit() {
    _markOnboardingOffered();
    if (mounted) Navigator.of(context).pop();
  }

  void _handleInputChanged(String raw) {
    if (_sanitizingInput) return;
    if (_reimportGuard != null) {
      final curNorm = normalizeImportUrl(raw);
      if (curNorm != _reimportGuard!.record.url) {
        setState(() => _reimportGuard = null);
      }
    }
    final sanitized = sanitizeTransferInput(raw);
    if (sanitized.collapsedDuplicateUrl) {
      _sanitizingInput = true;
      _linkCtrl.value = TextEditingValue(
        text: sanitized.text,
        selection: TextSelection.collapsed(offset: sanitized.text.length),
      );
      _sanitizingInput = false;
      _showNotice(tr('Эта ссылка уже вставлена'));
    }
  }

  Future<void> _paste() async {
    if (_busy) return;
    ClipboardData? data;
    try {
      data = await Clipboard.getData('text/plain');
    } catch (_) {
      return;
    }
    if (!mounted) return;
    final text = data?.text;
    if (text == null || text.trim().isEmpty) return;

    final sanitized = sanitizeTransferInput(
      text,
      previousText: _linkCtrl.text,
    );
    _sanitizingInput = true;
    _linkCtrl.value = TextEditingValue(
      text: sanitized.text,
      selection: TextSelection.collapsed(offset: sanitized.text.length),
    );
    _sanitizingInput = false;
    setState(() {
      _error = null;
      _reimportGuard = null;
    });
    if (sanitized.collapsedDuplicateUrl) {
      _showNotice(tr('Эта ссылка уже вставлена'));
    } else if (sanitized.removedDuplicateLines > 0) {
      _showNotice(
        tr('Удалено дубликатов строк: {n}')
            .replaceAll('{n}', '${sanitized.removedDuplicateLines}'),
      );
    }
  }

  Future<void> _pickTextFile() async {
    if (_busy) return;
    try {
      final files = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['txt', 'csv', 'm3u', 'm3u8'],
      );
      if (files.isEmpty) return;
      final f = files.first;
      final raw = await f.readAsBytes();
      final content = utf8.decode(raw, allowMalformed: true).trim();
      if (content.isEmpty || !mounted) return;
      final sanitized = sanitizeTransferInput(content);
      _sanitizingInput = true;
      _linkCtrl.value = TextEditingValue(
        text: sanitized.text,
        selection: TextSelection.collapsed(offset: sanitized.text.length),
      );
      _sanitizingInput = false;
      setState(() {
        _error = null;
        _reimportGuard = null;
      });
      if (sanitized.removedDuplicateLines > 0) {
        _showNotice(
          tr('Удалено дубликатов строк: {n}')
              .replaceAll('{n}', '${sanitized.removedDuplicateLines}'),
        );
      }
      await _fetch();
    } catch (e) {
      if (mounted) setState(() => _error = friendlyImportError(e));
    }
  }

  Future<ImportList> _hydrateServerImportTracks(ImportList list) async {
    var needsHydration = false;
    for (final it in list.items) {
      if (it.track != null && it.track!.url.isEmpty) {
        needsHydration = true;
        break;
      }
    }
    if (!needsHydration) return list;
    final hydrated = <ImportItem>[];
    for (final it in list.items) {
      final t = it.track;
      if (t != null && t.url.isEmpty) {
        try {
          final rebuilt = await trackFromLink(
            source: t.source,
            id: t.id,
            title: t.title,
            artist: t.artist,
            artwork: t.artwork,
          );
          hydrated.add(
            ImportItem(
              title: it.title,
              artist: it.artist,
              durationSec: it.durationSec,
              track: rebuilt.durationSec > 0 || it.durationSec <= 0
                  ? rebuilt
                  : Track(
                      source: rebuilt.source,
                      id: rebuilt.id,
                      title: rebuilt.title,
                      artist: rebuilt.artist,
                      artwork: rebuilt.artwork,
                      durationSec: it.durationSec,
                      url: rebuilt.url,
                    ),
            ),
          );
          continue;
        } catch (_) {}
      }
      hydrated.add(it);
    }
    return ImportList(service: list.service, name: list.name, items: hydrated);
  }

  Future<List<Track>> _existingTracksForCurrentTarget() async {
    final existing = <Track>[];
    if (_targetExistingPlaylistId != null &&
        _targetExistingPlaylistId!.isNotEmpty) {
      try {
        final pls = await playlists();
        for (final p in pls) {
          if (p.id == _targetExistingPlaylistId) {
            existing.addAll(p.tracks);
            break;
          }
        }
      } catch (_) {}
    }
    if (_fav) {
      try {
        existing.addAll(await favorites());
      } catch (_) {}
    }
    return existing;
  }

  Future<void> _recomputeDedupForPreview() async {
    final raw = _rawList;
    if (raw == null) return;
    final existing = await _existingTracksForCurrentTarget();
    final dedup = deduplicateImportItems(
      items: raw.items,
      existingTracks: existing,
    );
    if (!mounted) return;
    setState(() {
      _list = ImportList(
        service: raw.service,
        name: raw.name,
        items: dedup.items,
      );
      _skippedDuplicates = dedup.skippedDuplicates;
    });
  }

  Future<void> _fetch({
    bool bypassReimportGuard = false,
    String? onlyNewPlaylistId,
    String? onlyNewPlaylistName,
    bool onlyNewFavorites = false,
  }) async {
    if (_busy || _fetchChecking) return;
    _fetchChecking = true;

    final sanitized = sanitizeTransferInput(_linkCtrl.text);
    final link = sanitized.text.trim();
    if (sanitized.collapsedDuplicateUrl || sanitized.removedDuplicateLines > 0) {
      _sanitizingInput = true;
      _linkCtrl.value = TextEditingValue(
        text: link,
        selection: TextSelection.collapsed(offset: link.length),
      );
      _sanitizingInput = false;
      if (sanitized.collapsedDuplicateUrl) {
        _showNotice(tr('Эта ссылка уже вставлена'));
      } else if (sanitized.removedDuplicateLines > 0) {
        _showNotice(
          tr('Удалено дубликатов строк: {n}')
              .replaceAll('{n}', '${sanitized.removedDuplicateLines}'),
        );
      }
    }

    if (link.isEmpty) {
      _fetchChecking = false;
      if (mounted) setState(() => _error = tr('Вставь ссылку'));
      return;
    }

    final normalizedUrl = normalizeImportUrl(link);

    try {
      // Check re-import guard before fetching a URL that was already imported.
      if (!bypassReimportGuard && normalizedUrl != null) {
        final history = await _loadImportedLinksHistory();
        if (!mounted) return;
        ImportedLinkRecord? prev;
        for (final r in history) {
          if (r.url == normalizedUrl) {
            prev = r;
            break;
          }
        }
        if (prev != null) {
          PlaylistInfo? existingPl;
          if (prev.playlistId.isNotEmpty) {
            try {
              final pls = await playlists();
              for (final p in pls) {
                if (p.id == prev.playlistId) {
                  existingPl = p;
                  break;
                }
              }
            } catch (_) {}
          }
          if (!mounted) return;
          final isFavTarget =
              prev.target == 'favorites' || prev.target == 'both';
          if (existingPl != null || isFavTarget) {
            setState(() {
              _error = null;
              _reimportGuard = _ReimportGuardState(
                record: prev!,
                playlistExists: existingPl != null,
                displayName: existingPl?.name ??
                    (prev.playlistName.isNotEmpty
                        ? prev.playlistName
                        : tr('Любимое')),
              );
            });
            return;
          }
        }
      }

      if (!mounted) return;
      setState(() {
        _busy = true;
        _error = null;
        _reimportGuard = null;
        _activeNormalizedUrl = normalizedUrl;
        _onlyNewMode = bypassReimportGuard;
        _targetExistingPlaylistId = onlyNewPlaylistId;
        _fav = onlyNewFavorites;
        _stage = _TransferStage.fetching;
        _step = _Step.progress;
      });
    } finally {
      _fetchChecking = false;
    }

    try {
      ImportList list;
      try {
        list = await importFetch(link: link);
        if ((Api.instance.signedIn || debugServerImportFetchOverride != null) &&
            shouldTrySpotifyServerUpgrade(link, list)) {
          try {
            final raw = debugServerImportFetchOverride != null
                ? await debugServerImportFetchOverride!(link)
                : await Api.instance.importFetchServer(link);
            final serverList =
                await _hydrateServerImportTracks(parseServerImportList(raw));
            if (serverList.items.length > list.items.length) {
              list = serverList;
            }
          } catch (_) {
            // Keep local list when server upgrade fails or is offline.
          }
        }
      } catch (localErr) {
        if ((Api.instance.signedIn || debugServerImportFetchOverride != null) &&
            shouldTryServerImportFallback(link, localErr)) {
          try {
            final raw = debugServerImportFetchOverride != null
                ? await debugServerImportFetchOverride!(link)
                : await Api.instance.importFetchServer(link);
            list = await _hydrateServerImportTracks(parseServerImportList(raw));
          } catch (serverErr) {
            if (serverErr is ApiException &&
                (serverErr.code == 'network' || serverErr.code == 'timeout')) {
              throw localErr;
            }
            rethrow;
          }
        } else {
          rethrow;
        }
      }
      if (!mounted) return;

      if (list.service == 'text' &&
          (_selectedSource == 'spotify' ||
              _selectedSource == 'youtube' ||
              _selectedSource == 'soundcloud')) {
        list = ImportList(
          service: _selectedSource,
          name: list.name,
          items: list.items,
        );
      }

      _rawList = list;
      final existing = await _existingTracksForCurrentTarget();
      final dedup = deduplicateImportItems(
        items: list.items,
        existingTracks: existing,
      );
      if (!mounted) return;

      // If in "Only new" mode and everything is already present, present a clean summary immediately.
      if (_onlyNewMode && dedup.items.isEmpty) {
        setState(() {
          _list = ImportList(
            service: list.service,
            name: list.name,
            items: const <ImportItem>[],
          );
          _skippedDuplicates = dedup.skippedDuplicates;
          _transferredTracks = const <Track>[];
          _doneNotFound = const <String>[];
          _doneFailed = const <String>[];
          _doneListsReady = true;
          _doneFoundCount = 0;
          _donePlaylistId = onlyNewPlaylistId ?? '';
          _donePlaylistName = onlyNewPlaylistName ?? list.name;
          _doneLiked = onlyNewFavorites;
          _job = null;
          _step = _Step.done;
        });
        return;
      }

      _list = ImportList(
        service: list.service,
        name: list.name,
        items: dedup.items,
      );
      _skippedDuplicates = dedup.skippedDuplicates;
      _nameCtrl.text = (onlyNewPlaylistName != null &&
              onlyNewPlaylistName.trim().isNotEmpty)
          ? onlyNewPlaylistName
          : list.name;
      setState(() => _step = _Step.preview);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = friendlyImportError(e);
        _step = _Step.input;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _transfer() async {
    if (_startingTransfer || _localRunning) return;
    final raw = _rawList ?? _list;
    if (raw == null) return;

    setState(() {
      _startingTransfer = true;
      _error = null;
    });

    try {
      // Re-run deduplication right before saving against target playlist / Favorites.
      final existing = await _existingTracksForCurrentTarget();
      final dedup = deduplicateImportItems(
        items: raw.items,
        existingTracks: existing,
      );
      final targetList = ImportList(
        service: raw.service,
        name: raw.name,
        items: dedup.items,
      );
      _list = targetList;
      _skippedDuplicates = dedup.skippedDuplicates;

      final chosenName = _nameCtrl.text.trim().isEmpty
          ? targetList.name
          : _nameCtrl.text.trim();

      if (targetList.items.isEmpty) {
        if (!mounted) return;
        setState(() {
          _transferredTracks = const <Track>[];
          _doneNotFound = const <String>[];
          _doneFailed = const <String>[];
          _doneListsReady = true;
          _doneFoundCount = 0;
          _donePlaylistId = _targetExistingPlaylistId ?? '';
          _donePlaylistName = chosenName;
          _doneLiked = _fav;
          _job = null;
          _step = _Step.done;
        });
        return;
      }

      // When appending ONLY NEW tracks to an existing playlist (re-import guard),
      // match & append directly into that existing playlist without creating a duplicate.
      if (_targetExistingPlaylistId != null &&
          _targetExistingPlaylistId!.isNotEmpty) {
        await _runLocalAppendTransfer(
          list: targetList,
          playlistId: _targetExistingPlaylistId!,
          playlistName: chosenName,
          like: _fav,
          existingTracks: existing,
        );
        return;
      }

      await importStart(
        list: targetList,
        name: chosenName,
        like: _fav,
      );
      final j = await importStatus();
      if (!mounted) return;
      setState(() {
        _job = j;
        _error = null;
        _stage = _TransferStage.matching;
        _step = _Step.progress;
      });
      _startPolling();
    } catch (e) {
      if (mounted) setState(() => _error = friendlyImportError(e));
    } finally {
      if (mounted) setState(() => _startingTransfer = false);
    }
  }

  Future<void> _runLocalAppendTransfer({
    required ImportList list,
    required String playlistId,
    required String playlistName,
    required bool like,
    required List<Track> existingTracks,
  }) async {
    final startGen = Api.instance.sessionGeneration;
    _localRunning = true;
    _localCancelled = false;
    final matchedSlots = List<Track?>.filled(list.items.length, null);
    final matched = <Track>[];
    final notFound = <String>[];
    final seenIds = <String>{
      for (final t in existingTracks)
        if (t.source.isNotEmpty && t.id.isNotEmpty) '${t.source}:${t.id}',
    };
    final seenMeta = <String>{
      for (final t in existingTracks)
        if (normalizeTrackDedupKey(t.artist, t.title) case final k
            when k.isNotEmpty)
          k,
    };
    var extraDups = 0;

    if (mounted) {
      setState(() {
        _job = null;
        _localTotal = list.items.length;
        _localDone = 0;
        _localFound = 0;
        _localNotFound = const <String>[];
        _localCurrentTrack = list.items.isNotEmpty
            ? _formatItemLabel(list.items.first)
            : null;
        _stage = _TransferStage.matching;
        _step = _Step.progress;
      });
    }

    try {
      for (var i = 0; i < list.items.length; i++) {
        if (_localCancelled || !mounted) break;
        final it = list.items[i];
        final label = _formatItemLabel(it);
        if (mounted) {
          setState(() => _localCurrentTrack = label);
        }
        Track? resolved = it.track;
        final isSpotifySeed = resolved != null &&
            resolved.source == 'spotify' &&
            _isValidSpotifyId(resolved.id);
        if (isSpotifySeed) {
          final sp = resolved;
          Track? playable;
          try {
            playable = await importMatch(
              title: it.title,
              artist: it.artist,
              durationSec: it.durationSec,
            );
          } catch (_) {
            playable = null;
          }
          if (playable != null) {
            final title = sp.title.trim().isNotEmpty ? sp.title : it.title;
            final artist = sp.artist.trim().isNotEmpty ? sp.artist : it.artist;
            final artwork =
                (sp.artwork != null && sp.artwork!.trim().isNotEmpty)
                    ? sp.artwork
                    : playable.artwork;
            final targetDur = sp.durationSec > 0
                ? sp.durationSec
                : (it.durationSec > 0
                    ? it.durationSec
                    : playable.durationSec);
            try {
              final rebuilt = await trackFromLink(
                source: 'spotify',
                id: sp.id,
                title: title,
                artist: artist,
                artwork: artwork,
              );
              resolved = (rebuilt.durationSec > 0 || targetDur <= 0)
                  ? rebuilt
                  : Track(
                      source: rebuilt.source,
                      id: rebuilt.id,
                      title: rebuilt.title,
                      artist: rebuilt.artist,
                      artwork: rebuilt.artwork,
                      durationSec: targetDur,
                      url: rebuilt.url,
                    );
            } catch (_) {
              resolved = Track(
                source: 'spotify',
                id: sp.id,
                title: title,
                artist: artist,
                artwork: artwork,
                durationSec: targetDur,
                url: sp.url,
              );
            }
            await _registerLocalSubstitution(
              resolved.url,
              origSource: 'spotify',
              origId: sp.id,
              targetSource: playable.source,
              targetId: playable.id,
            );
          } else {
            resolved = null;
          }
        } else if (resolved == null) {
          try {
            resolved = await importMatch(
              title: it.title,
              artist: it.artist,
              durationSec: it.durationSec,
            );
          } catch (_) {
            resolved = null;
          }
        }
        if (_localCancelled) break;
        if (resolved != null) {
          final idKey = (resolved.source.isNotEmpty && resolved.id.isNotEmpty)
              ? '${resolved.source}:${resolved.id}'
              : null;
          final mk = normalizeTrackDedupKey(resolved.artist, resolved.title);
          final dupId = idKey != null && !seenIds.add(idKey);
          final dupMeta = mk.isNotEmpty && !seenMeta.add(mk);
          if (dupId || dupMeta) {
            extraDups++;
          } else {
            matchedSlots[i] = resolved;
            matched.add(resolved);
          }
        } else {
          notFound.add(label);
        }
        if (mounted) {
          setState(() {
            _localDone = i + 1;
            _localFound = matched.length;
            _localNotFound = List<String>.of(notFound);
          });
        }
      }

      if (mounted) {
        setState(() => _stage = _TransferStage.saving);
      }

      if (!_localCancelled &&
          notFound.isNotEmpty &&
          (debugImportRescueOverride != null || Api.instance.signedIn)) {
        if (mounted) setState(() => _rescuing = true);
        try {
          final entries = buildRescueEntries(
            notFound: notFound,
            failed: const <String>[],
            sourceItems: list.items,
          );
          final res = await _runServerRescueEntries(
            entries,
            existingTracks: <Track>[...existingTracks, ...matched],
          );
          if (res.rescuedIndices.isNotEmpty) {
            final remaining = <String>[];
            for (var i = 0; i < entries.length; i++) {
              if (!res.rescuedIndices.contains(i)) {
                remaining.add(entries[i].label);
              }
            }
            notFound
              ..clear()
              ..addAll(remaining);
          }
          if (res.tracks.isNotEmpty) {
            for (final e in res.bySourceIndex.entries) {
              if (e.key >= 0 &&
                  e.key < matchedSlots.length &&
                  matchedSlots[e.key] == null) {
                matchedSlots[e.key] = e.value;
              }
            }
            matched
              ..clear()
              ..addAll(matchedSlots.whereType<Track>())
              ..addAll(res.unindexedTracks);
          }
        } finally {
          if (mounted) {
            setState(() => _rescuing = false);
          } else {
            _rescuing = false;
          }
        }
      }

      if (Api.instance.sessionGeneration != startGen) return;

      if (matched.isNotEmpty) {
        await addTracksToPlaylist(id: playlistId, tracks: matched);
        if (like) {
          await likeTracks(tracks: matched);
        }
      }

      if (Api.instance.sessionGeneration != startGen) return;

      final url = _activeNormalizedUrl;
      if (!_localCancelled && url != null && url.isNotEmpty) {
        await _saveImportedLinkRecord(
          ImportedLinkRecord(
            url: url,
            playlistId: playlistId,
            playlistName: playlistName,
            target: like ? 'both' : 'playlist',
            count: matched.length,
            at: DateTime.now().millisecondsSinceEpoch,
          ),
          expectedSessionGen: startGen,
        );
      }

      playlistsVersion.value++;
      favoritesVersion.value++;
      scheduleSync();

      if (!mounted) return;
      setState(() {
        _skippedDuplicates += extraDups;
        _transferredTracks = matched;
        _doneNotFound = notFound;
        _doneFailed = const <String>[];
        _doneListsReady = true;
        _doneFoundCount = matched.length;
        _donePlaylistId = playlistId;
        _donePlaylistName = playlistName;
        _doneLiked = like;
        _transferredExpanded = false;
        _notFoundExpanded = false;
        _failedExpanded = false;
        _step = _Step.done;
      });
    } finally {
      _localRunning = false;
    }
  }

  String _formatItemLabel(ImportItem it) =>
      it.artist.isEmpty ? it.title : '${it.artist} — ${it.title}';

  void _openPlaylist(String playlistId) {
    _markOnboardingOffered();
    final nav = widget.nav ?? DesktopNavScope.peek(context);
    if (widget.desktopModal || nav != null) {
      Navigator.of(context).pop();
      if (playlistId.isNotEmpty) {
        nav?.openPlaylist(playlistId);
      } else {
        nav?.selectTab(DesktopNavTab.library);
      }
    } else if (playlistId.isNotEmpty) {
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => PlaylistPage(id: playlistId)),
      );
    } else {
      Navigator.of(context).popUntil((r) => r.isFirst);
    }
  }

  void _openFavorites() {
    _markOnboardingOffered();
    final nav = widget.nav ?? DesktopNavScope.peek(context);
    if (widget.desktopModal || nav != null) {
      Navigator.of(context).pop();
      nav?.selectTab(DesktopNavTab.favorites);
    } else {
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => const FavoritesPage()),
      );
    }
  }

  void _resetForNewImport() {
    _markOnboardingOffered();
    importClear();
    setState(() {
      _step = _Step.input;
      _stage = _TransferStage.fetching;
      _error = null;
      _reimportGuard = null;
      _job = null;
      _rawList = null;
      _list = null;
      _targetExistingPlaylistId = null;
      _onlyNewMode = false;
      _skippedDuplicates = 0;
      _transferredTracks = const <Track>[];
      _doneNotFound = const <String>[];
      _doneFailed = const <String>[];
      _doneListsReady = false;
      _doneFoundCount = 0;
      _rescuing = false;
      _donePlaylistId = '';
      _donePlaylistName = '';
      _doneLiked = false;
      _transferredExpanded = false;
      _notFoundExpanded = false;
      _failedExpanded = false;
    });
  }

  Widget _noticePill(Color ink, bool isDark) {
    final msg = _notice;
    if (msg == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 180),
        opacity: 1.0,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: ink.withValues(alpha: isDark ? 0.09 : 0.07),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: ink.withValues(alpha: isDark ? 0.14 : 0.12),
              width: 1,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.info_outline_rounded,
                size: 14,
                color: ink.withValues(alpha: 0.78),
              ),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  msg,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: ink.withValues(alpha: 0.88),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _reimportGuardBanner(Color ink, Color priFg, bool isDark) {
    final guard = _reimportGuard;
    if (guard == null) return const SizedBox.shrink();
    final hairline = ink.withValues(alpha: isDark ? 0.14 : 0.12);
    final subtleBg = ink.withValues(alpha: isDark ? 0.06 : 0.05);
    final isFavOnly = !guard.playlistExists &&
        (guard.record.target == 'favorites' || guard.record.target == 'both');
    final promptText = isFavOnly
        ? tr('Эта ссылка уже переносилась ранее в Любимое — открыть Любимое или перенести только новые треки?')
        : tr('Эта ссылка уже переносилась ранее в «{name}» — открыть плейлист или перенести только новые треки?')
            .replaceAll('{name}', guard.displayName);

    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: isDark
              ? Colors.white.withValues(alpha: 0.045)
              : Colors.black.withValues(alpha: 0.035),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: hairline, width: 1),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.history_rounded,
                  size: 16,
                  color: ink.withValues(alpha: 0.78),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    promptText,
                    style: TextStyle(
                      fontSize: 12.4,
                      fontWeight: FontWeight.w500,
                      color: ink.withValues(alpha: 0.90),
                      height: 1.4,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _ImportPillButton(
                  label: tr('Открыть'),
                  background: ink,
                  foreground: priFg,
                  onTap: () {
                    if (guard.playlistExists &&
                        guard.record.playlistId.isNotEmpty) {
                      _openPlaylist(guard.record.playlistId);
                    } else {
                      _openFavorites();
                    }
                  },
                ),
                _ImportPillButton(
                  label: tr('Только новые'),
                  background: subtleBg,
                  foreground: ink.withValues(alpha: 0.90),
                  borderColor: hairline,
                  onTap: () {
                    _fetch(
                      bypassReimportGuard: true,
                      onlyNewPlaylistId: guard.playlistExists
                          ? guard.record.playlistId
                          : null,
                      onlyNewPlaylistName: guard.displayName,
                      onlyNewFavorites: guard.record.target == 'favorites' ||
                          guard.record.target == 'both',
                    );
                  },
                ),
                _ImportPillButton(
                  label: tr('Отмена'),
                  background: Colors.transparent,
                  foreground: ink.withValues(alpha: 0.62),
                  onTap: () => setState(() => _reimportGuard = null),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _input(bool desktop) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.48 : 0.56);
    final inkMute = ink.withValues(alpha: isDark ? 0.38 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);
    final fieldBg =
        isDark ? Colors.white.withValues(alpha: 0.032) : Colors.white;
    final priFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final hintPair = _sourceHint(_selectedSource);

    final sources = <(String, String)>[
      ('vk', 'VK'),
      ('yandex', tr('Яндекс')),
      ('spotify', 'Spotify'),
      ('apple', 'Apple Music'),
      ('youtube', 'YouTube'),
      ('soundcloud', 'SC'),
    ];

    final children = <Widget>[
      Text(
        tr('Вставь ссылку на плейлист, альбом или лайки — перенесём треки вместе с названием.'),
        style: TextStyle(
          fontSize: desktop ? 12.6 : 13.5,
          color: inkSoft,
          height: 1.46,
        ),
      ),
      SizedBox(height: desktop ? 16 : 18),
      Container(
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: hairline, width: 1)),
        ),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (var i = 0; i < sources.length; i++) ...[
                if (i > 0) const SizedBox(width: 14),
                _ImportSourceTab(
                  id: sources[i].$1,
                  label: sources[i].$2,
                  active: _selectedSource == sources[i].$1,
                  onTap: () => setState(() => _selectedSource = sources[i].$1),
                ),
              ],
            ],
          ),
        ),
      ),
      SizedBox(height: desktop ? 18 : 20),
      TextField(
        controller: _linkCtrl,
        minLines: 1,
        maxLines: 4,
        textInputAction: TextInputAction.search,
        onChanged: _handleInputChanged,
        onSubmitted: (_) {
          if (!_busy) _fetch();
        },
        style: TextStyle(fontSize: 13, color: ink),
        decoration: InputDecoration(
          hintText: tr('Ссылка на плейлист или список треков'),
          hintStyle: TextStyle(fontSize: 13, color: inkMute),
          filled: true,
          fillColor: fieldBg,
          contentPadding: const EdgeInsets.fromLTRB(15, 13, 10, 13),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: hairline, width: 1),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: hairline, width: 1),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide:
                BorderSide(color: ink.withValues(alpha: 0.30), width: 1.2),
          ),
          suffixIcon: Padding(
            padding: const EdgeInsets.only(right: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _ImportFieldIconBtn(
                  tooltip: tr('Из файла (.txt)'),
                  icon: Icons.upload_file_outlined,
                  onTap: _busy ? null : _pickTextFile,
                ),
                const SizedBox(width: 4),
                _ImportFieldIconBtn(
                  tooltip: tr('Вставить'),
                  icon: Icons.content_paste_rounded,
                  onTap: _busy ? null : _paste,
                ),
              ],
            ),
          ),
        ),
      ),
      _noticePill(ink, isDark),
      _reimportGuardBanner(ink, priFg, isDark),
      if (_error != null) ...[
        const SizedBox(height: 8),
        Text(
          _error!,
          style: TextStyle(color: cs.error, fontSize: 12.5),
        ),
      ],
      const SizedBox(height: 18),
      Align(
        alignment: Alignment.centerLeft,
        child: Container(
          decoration: BoxDecoration(
            color: ink,
            borderRadius: BorderRadius.circular(999),
            boxShadow: [
              BoxShadow(
                color: ink.withValues(alpha: isDark ? 0.10 : 0.12),
                blurRadius: 12,
              ),
            ],
          ),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(999),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _busy ? null : () => _fetch(),
              borderRadius: BorderRadius.circular(999),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 24, vertical: 11),
                child: _busy
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: PolyLiquidLoader(strokeWidth: 2, color: priFg),
                      )
                    : Text(
                        tr('Найти'),
                        style: TextStyle(
                          fontSize: 13.4,
                          fontWeight: FontWeight.w600,
                          color: priFg,
                        ),
                      ),
              ),
            ),
          ),
        ),
      ),
      SizedBox(height: desktop ? 22 : 20),
      Container(
        padding: const EdgeInsets.only(top: 14),
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: hairline, width: 1)),
        ),
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: '${hintPair.$1}: ',
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: ink.withValues(alpha: 0.78),
                ),
              ),
              TextSpan(text: hintPair.$2),
            ],
          ),
          style: TextStyle(fontSize: 11.4, color: inkMute, height: 1.46),
        ),
      ),
    ];

    if (desktop) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(26, 2, 26, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 32),
      children: children,
    );
  }

  Widget _preview(bool desktop) {
    final list = _list!;
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.48 : 0.56);
    final inkMute = ink.withValues(alpha: isDark ? 0.38 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);
    final subtleBg = ink.withValues(alpha: isDark ? 0.06 : 0.05);
    final fieldBg =
        isDark ? Colors.white.withValues(alpha: 0.032) : Colors.white;
    final priFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final total = list.items.length;
    final first = list.items.take(5).toList();
    final rest = total - first.length;

    final children = <Widget>[
      Container(
        padding: const EdgeInsets.symmetric(vertical: 14),
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: hairline, width: 1),
            bottom: BorderSide(color: hairline, width: 1),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (_ServiceVectorGlyph.supports(list.service)) ...[
                  _ServiceVectorGlyph(
                    id: list.service,
                    size: 14,
                    color: inkSoft,
                  ),
                  const SizedBox(width: 6),
                ],
                Text(
                  _serviceName(list.service).toUpperCase(),
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.4,
                    color: inkMute,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              list.name,
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.35,
                color: ink,
              ),
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  _onlyNewMode
                      ? tr('Новых треков для переноса: {n}')
                          .replaceAll('{n}', '$total')
                      : tr('{n} треков').replaceAll('{n}', '$total'),
                  style: TextStyle(fontSize: 12, color: inkSoft),
                ),
                if (_skippedDuplicates > 0)
                  _StatBadge(
                    label: tr('Пропущено дубликатов: {n}')
                        .replaceAll('{n}', '$_skippedDuplicates'),
                    ink: ink,
                    isDark: isDark,
                    subtle: true,
                  ),
              ],
            ),
          ],
        ),
      ),
      const SizedBox(height: 14),
      TextField(
        controller: _nameCtrl,
        readOnly: _targetExistingPlaylistId != null,
        onSubmitted: (_) {
          if (!_startingTransfer) _transfer();
        },
        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: ink),
        decoration: InputDecoration(
          labelText: tr('Название плейлиста'),
          labelStyle: TextStyle(fontSize: 12.5, color: inkSoft),
          filled: true,
          fillColor: fieldBg,
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 15, vertical: 13),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: hairline, width: 1),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: hairline, width: 1),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide:
                BorderSide(color: ink.withValues(alpha: 0.30), width: 1.2),
          ),
        ),
      ),
      const SizedBox(height: 6),
      Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: hairline, width: 1)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                tr('Ещё и в Любимое'),
                style: TextStyle(
                    fontSize: 13, fontWeight: FontWeight.w600, color: ink),
              ),
            ),
            PolySettingsSwitch(
              value: _fav,
              onChanged: (v) {
                setState(() => _fav = v);
                unawaited(_recomputeDedupForPreview());
              },
            ),
          ],
        ),
      ),
      const SizedBox(height: 10),
      for (final it in first)
        Container(
          padding: const EdgeInsets.symmetric(vertical: 6),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: ink.withValues(alpha: isDark ? 0.055 : 0.07),
                width: 1,
              ),
            ),
          ),
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: it.artist,
                  style: TextStyle(fontWeight: FontWeight.w600, color: ink),
                ),
                TextSpan(
                  text: it.artist.isEmpty ? it.title : ' — ${it.title}',
                  style: TextStyle(color: inkSoft),
                ),
              ],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12.2),
          ),
        ),
      if (rest > 0)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            tr('и ещё {n}').replaceAll('{n}', '$rest'),
            style: TextStyle(fontSize: 11.5, color: inkMute),
          ),
        ),
      if (_error != null) ...[
        const SizedBox(height: 10),
        Text(_error!, style: TextStyle(color: cs.error, fontSize: 12.5)),
      ],
      const SizedBox(height: 18),
      Row(
        children: [
          Material(
            color: subtleBg,
            borderRadius: BorderRadius.circular(999),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _startingTransfer
                  ? null
                  : () => setState(() {
                        _step = _Step.input;
                        _error = null;
                        _onlyNewMode = false;
                        _targetExistingPlaylistId = null;
                      }),
              borderRadius: BorderRadius.circular(999),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                child: Text(
                  tr('Назад'),
                  style: TextStyle(
                    fontSize: 12.6,
                    fontWeight: FontWeight.w600,
                    color: ink.withValues(alpha: 0.86),
                  ),
                ),
              ),
            ),
          ),
          const Spacer(),
          Material(
            color: ink.withValues(alpha: _startingTransfer ? 0.55 : 1.0),
            borderRadius: BorderRadius.circular(999),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _startingTransfer ? null : _transfer,
              borderRadius: BorderRadius.circular(999),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 22, vertical: 11),
                child: _startingTransfer
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: PolyLiquidLoader(strokeWidth: 2, color: priFg),
                      )
                    : Text(
                        tr('Перенести'),
                        style: TextStyle(
                          fontSize: 13.4,
                          fontWeight: FontWeight.w600,
                          color: priFg,
                        ),
                      ),
              ),
            ),
          ),
        ],
      ),
    ];

    if (desktop) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(26, 2, 26, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 32),
      children: children,
    );
  }

  String? _currentMatchingTrackLabel(int done) {
    if (_localRunning) return _localCurrentTrack;
    final items = _list?.items;
    if (items == null || items.isEmpty) return null;
    final idx = done.clamp(0, items.length - 1);
    return _formatItemLabel(items[idx]);
  }

  Widget _progress(bool desktop) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.54 : 0.58);
    final inkMute = ink.withValues(alpha: isDark ? 0.38 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.14 : 0.12);
    final cardBg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final subtleBg = ink.withValues(alpha: isDark ? 0.06 : 0.05);

    final j = _job;
    final total = _localRunning ? _localTotal : (j?.total ?? 0);
    final done = _localRunning ? _localDone : (j?.done ?? 0);
    final found = _localRunning ? _localFound : (j?.found ?? 0);
    final notFoundCount =
        _localRunning ? _localNotFound.length : (j?.notFound.length ?? 0);
    final waiting = !_localRunning && (j?.waiting == true);

    final double targetFraction;
    if (_stage == _TransferStage.fetching) {
      targetFraction = 0.0;
    } else if (_stage == _TransferStage.saving) {
      targetFraction = 1.0;
    } else {
      targetFraction = total == 0 ? 0.0 : (done / total).clamp(0.0, 1.0);
    }
    final percent = (targetFraction * 100).round().clamp(0, 100);
    final currentTrack = _stage == _TransferStage.matching
        ? _currentMatchingTrackLabel(done)
        : null;
    final savingName = _nameCtrl.text.trim().isNotEmpty
        ? _nameCtrl.text.trim()
        : (j?.name ?? _list?.name ?? '');

    final content = Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: hairline, width: 1),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  tr('АКТИВНЫЙ ПЕРЕНОС').toUpperCase(),
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.4,
                    color: inkMute,
                  ),
                ),
              ),
              if (_stage != _TransferStage.fetching)
                Padding(
                  padding: const EdgeInsets.only(right: 10),
                  child: Text(
                    '$percent%',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: ink,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              const SizedBox(
                width: 24,
                height: 24,
                child: PolyLiquidLoader(size: 24),
              ),
            ],
          ),
          const SizedBox(height: 14),
          // 3-Stage Step Indicator: 1. Загрузка списка -> 2. Поиск треков -> 3. Сохранение
          _TransferStageStepper(
            stage: _stage,
            ink: ink,
            isDark: isDark,
          ),
          const SizedBox(height: 16),
          // Smooth animated progress bar
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: _stage == _TransferStage.fetching
                ? LinearProgressIndicator(
                    minHeight: 5,
                    backgroundColor: ink.withValues(alpha: 0.12),
                    valueColor: AlwaysStoppedAnimation<Color>(ink),
                  )
                : TweenAnimationBuilder<double>(
                    tween: Tween<double>(end: targetFraction),
                    duration: const Duration(milliseconds: 260),
                    curve: Curves.easeOutCubic,
                    builder: (_, val, _) => LinearProgressIndicator(
                      value: val,
                      minHeight: 5,
                      backgroundColor: ink.withValues(alpha: 0.12),
                      valueColor: AlwaysStoppedAnimation<Color>(ink),
                    ),
                  ),
          ),
          const SizedBox(height: 16),
          if (_stage == _TransferStage.fetching) ...[
            Text(
              tr('Загружаю список из {service}…')
                  .replaceAll('{service}', _serviceName(_selectedSource)),
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.35,
                color: ink,
              ),
            ),
          ] else if (_stage == _TransferStage.saving) ...[
            Text(
              _rescuing
                  ? tr('Добираем оставшиеся треки через сервер…')
                  : (savingName.isNotEmpty
                      ? tr('Сохраняю треки в «{name}»…')
                          .replaceAll('{name}', savingName)
                      : tr('Сохраняю треки в Любимое…')),
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.35,
                color: ink,
              ),
            ),
            if (_rescuing) ...[
              const SizedBox(height: 6),
              Text(
                tr('Проверяем ненайденные треки на сервере'),
                style: TextStyle(fontSize: 12.2, color: inkSoft),
              ),
            ],
          ] else ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(
                  tr('{done} из {total}')
                      .replaceAll('{done}', '$done')
                      .replaceAll('{total}', '$total'),
                  style: TextStyle(
                    fontSize: 19,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.4,
                    color: ink,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '$percent%',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: inkSoft,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
            if (currentTrack != null && currentTrack.isNotEmpty) ...[
              const SizedBox(height: 6),
              Row(
                children: [
                  Icon(
                    Icons.graphic_eq_rounded,
                    size: 14,
                    color: inkSoft,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      tr('Сейчас: {track}').replaceAll('{track}', currentTrack),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.2,
                        fontWeight: FontWeight.w500,
                        color: ink.withValues(alpha: 0.80),
                      ),
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 8),
            Text(
              tr('Найдено: {x} · Не найдено: {y}')
                  .replaceAll('{x}', '$found')
                  .replaceAll('{y}', '$notFoundCount'),
              style: TextStyle(
                fontSize: 12.4,
                color: inkSoft,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            if (_skippedDuplicates > 0) ...[
              const SizedBox(height: 6),
              Text(
                tr('Пропущено дубликатов: {n}')
                    .replaceAll('{n}', '$_skippedDuplicates'),
                style: TextStyle(fontSize: 11.6, color: inkMute),
              ),
            ],
            if (waiting) ...[
              const SizedBox(height: 8),
              Text(
                tr('Нет связи — жду и продолжу сам'),
                style: TextStyle(fontSize: 12.2, color: inkSoft),
              ),
            ],
          ],
          if (_stage == _TransferStage.matching) ...[
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: Text(
                    tr('Можно свернуть приложение — перенос продолжится'),
                    style:
                        TextStyle(fontSize: 11.4, color: inkMute, height: 1.35),
                  ),
                ),
                const SizedBox(width: 12),
                Material(
                  color: subtleBg,
                  shape: StadiumBorder(
                    side: BorderSide(color: hairline, width: 1),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () async {
                      if (!await showPolyConfirmDialog(
                        context,
                        title: tr('Остановить перенос?'),
                        message: tr('Перенос оставшихся треков будет прерван.'),
                      )) {
                        return;
                      }
                      if (_localRunning) {
                        _localCancelled = true;
                      } else {
                        await importCancel();
                      }
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      child: Text(
                        tr('Отмена'),
                        style: TextStyle(
                          fontSize: 12.4,
                          fontWeight: FontWeight.w600,
                          color: ink.withValues(alpha: 0.88),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );

    if (desktop) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(26, 16, 26, 26),
        child: content,
      );
    }
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: content,
      ),
    );
  }

  Widget _doneView(bool desktop) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.54 : 0.58);
    final inkMute = ink.withValues(alpha: isDark ? 0.40 : 0.46);
    final hairline = ink.withValues(alpha: isDark ? 0.12 : 0.11);
    final subtleBg = ink.withValues(alpha: isDark ? 0.06 : 0.05);
    final priFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);

    final j = _job;
    final transferredCount = _transferredTracks.isNotEmpty
        ? _transferredTracks.length
        : (_doneListsReady ? _doneFoundCount : (j?.found ?? 0));
    final name = _donePlaylistName.isNotEmpty
        ? _donePlaylistName
        : (j?.name ?? _list?.name ?? '');
    final playlistId =
        _donePlaylistId.isNotEmpty ? _donePlaylistId : (j?.playlistId ?? '');
    final missing = _doneListsReady
        ? _doneNotFound
        : (j?.notFound ?? const <String>[]);
    final failed = _doneListsReady
        ? _doneFailed
        : (j?.failed ?? const <String>[]);
    final allDuplicatesOnly =
        transferredCount == 0 && missing.isEmpty && _skippedDuplicates > 0;

    final children = <Widget>[
      SizedBox(height: desktop ? 6 : 20),
      Center(
        child: Container(
          width: 46,
          height: 46,
          decoration: BoxDecoration(color: ink, shape: BoxShape.circle),
          alignment: Alignment.center,
          child: Icon(Icons.check_rounded, size: 25, color: priFg),
        ),
      ),
      SizedBox(height: desktop ? 14 : 18),
      Text(
        allDuplicatesOnly && name.isNotEmpty
            ? tr('Все треки из этой ссылки уже есть в «{name}»')
                .replaceAll('{name}', name)
            : tr('Перенос завершён'),
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 18,
          fontWeight: FontWeight.w800,
          letterSpacing: -0.35,
          color: ink,
        ),
      ),
      if (!allDuplicatesOnly && name.isNotEmpty) ...[
        const SizedBox(height: 4),
        Text(
          '«$name»',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 13.2, color: inkSoft),
        ),
      ],
      const SizedBox(height: 14),
      // Clean summary stat badges
      Wrap(
        alignment: WrapAlignment.center,
        spacing: 8,
        runSpacing: 8,
        children: [
          _StatBadge(
            label: tr('Перенесено: {n}')
                .replaceAll('{n}', '$transferredCount'),
            ink: ink,
            isDark: isDark,
          ),
          if (missing.isNotEmpty)
            _StatBadge(
              label: tr('Не найдено: {n}')
                  .replaceAll('{n}', '${missing.length}'),
              ink: ink,
              isDark: isDark,
              subtle: true,
            ),
          if (_skippedDuplicates > 0)
            _StatBadge(
              label: tr('Пропущено дубликатов: {n}')
                  .replaceAll('{n}', '$_skippedDuplicates'),
              ink: ink,
              isDark: isDark,
              subtle: true,
            ),
        ],
      ),
      _noticePill(ink, isDark),
      const SizedBox(height: 16),

      // Expandable «Перенесённые треки (N) ▾» section
      if (_transferredTracks.isNotEmpty) ...[
        _ExpandableReportSection(
          title: tr('Перенесённые треки ({n})')
              .replaceAll('{n}', '${_transferredTracks.length}'),
          expanded: _transferredExpanded,
          onToggle: () =>
              setState(() => _transferredExpanded = !_transferredExpanded),
          ink: ink,
          hairline: hairline,
          isDark: isDark,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 230),
            child: ListView.separated(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
              itemCount: _transferredTracks.length,
              separatorBuilder: (_, _) => Divider(
                height: 1,
                color: ink.withValues(alpha: isDark ? 0.06 : 0.07),
              ),
              itemBuilder: (_, idx) => _TransferredTrackRow(
                track: _transferredTracks[idx],
                ink: ink,
                inkSoft: inkSoft,
                inkMute: inkMute,
                isDark: isDark,
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
      ],

      // Expandable «Не удалось найти (M) ▾» section with Copy list button
      if (missing.isNotEmpty) ...[
        _ExpandableReportSection(
          title: tr('Не удалось найти ({n})')
              .replaceAll('{n}', '${missing.length}'),
          expanded: _notFoundExpanded,
          onToggle: () =>
              setState(() => _notFoundExpanded = !_notFoundExpanded),
          ink: ink,
          hairline: hairline,
          isDark: isDark,
          trailingAction: _CopyMissingButton(
            ink: ink,
            isDark: isDark,
            onTap: () async {
              await Clipboard.setData(ClipboardData(text: missing.join('\n')));
              _showNotice(tr('Список скопирован'));
            },
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 200),
            child: ListView.separated(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
              itemCount: missing.length,
              separatorBuilder: (_, _) => Divider(
                height: 1,
                color: ink.withValues(alpha: isDark ? 0.06 : 0.07),
              ),
              itemBuilder: (_, idx) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: Text(
                  missing[idx],
                  style: TextStyle(fontSize: 12.2, color: inkSoft),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
      ],

      // Expandable network-failed section (when offline retries exhausted)
      if (failed.isNotEmpty) ...[
        _ExpandableReportSection(
          title: tr('Не удалось проверить — не было связи ({n})')
              .replaceAll('{n}', '${failed.length}'),
          expanded: _failedExpanded,
          onToggle: () => setState(() => _failedExpanded = !_failedExpanded),
          ink: ink,
          hairline: hairline,
          isDark: isDark,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 160),
            child: ListView.separated(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
              itemCount: failed.length,
              separatorBuilder: (_, _) => Divider(
                height: 1,
                color: ink.withValues(alpha: isDark ? 0.06 : 0.07),
              ),
              itemBuilder: (_, idx) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: Text(
                  failed[idx],
                  style: TextStyle(fontSize: 12.2, color: inkSoft),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
      ],

      SizedBox(height: desktop ? 10 : 14),
      // Clean Action CTAs
      Wrap(
        alignment: WrapAlignment.center,
        spacing: 10,
        runSpacing: 10,
        children: [
          _ImportPillButton(
            label: tr('Перенести ещё'),
            background: subtleBg,
            foreground: ink.withValues(alpha: 0.88),
            borderColor: hairline,
            onTap: _resetForNewImport,
          ),
          if (_doneLiked && playlistId.isNotEmpty)
            _ImportPillButton(
              label: tr('Открыть Любимое'),
              background: subtleBg,
              foreground: ink.withValues(alpha: 0.90),
              borderColor: hairline,
              onTap: _openFavorites,
            ),
          if (playlistId.isNotEmpty)
            _ImportPillButton(
              label: tr('Открыть плейлист'),
              background: ink,
              foreground: priFg,
              onTap: () => _openPlaylist(playlistId),
            )
          else
            _ImportPillButton(
              label: tr('Открыть Любимое'),
              background: ink,
              foreground: priFg,
              onTap: _openFavorites,
            ),
        ],
      ),
    ];

    if (desktop) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(26, 6, 26, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 32),
      children: children,
    );
  }

  String _serviceName(String service) {
    switch (service) {
      case 'youtube':
        return 'YouTube Music';
      case 'soundcloud':
        return 'SoundCloud';
      case 'spotify':
        return 'Spotify';
      case 'apple':
        return 'Apple Music';
      case 'yandex':
        return tr('Яндекс Музыка');
      case 'vk':
        return tr('VK Музыка');
      case 'text':
        return tr('Список треков');
      default:
        return service;
    }
  }

  Widget _desktopHeader(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    final subtleBg = ink.withValues(alpha: isDark ? 0.055 : 0.05);
    return Padding(
      padding: const EdgeInsets.fromLTRB(26, 24, 24, 10),
      child: Row(
        children: [
          Expanded(
            child: Text(
              tr('Перенос музыки'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.55,
                height: 1.15,
                color: ink,
              ),
            ),
          ),
          if (widget.onboarding) ...[
            TextButton(
              onPressed: _exit,
              style: TextButton.styleFrom(foregroundColor: inkSoft),
              child: Text(tr('Пропустить')),
            ),
            const SizedBox(width: 6),
          ],
          Material(
            color: subtleBg,
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _exit,
              child: SizedBox(
                width: 30,
                height: 30,
                child: Icon(Icons.close_rounded, size: 15, color: inkSoft),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final body = switch (_step) {
      _Step.input => _input(widget.desktopModal),
      _Step.preview => _preview(widget.desktopModal),
      _Step.progress => _progress(widget.desktopModal),
      _Step.done => _doneView(widget.desktopModal),
    };

    if (widget.desktopModal) {
      final plasmaTarget = FlowPlasmaTarget(
        centerX: 0.86,
        centerY: 0.07,
        spread: 0.54,
        intensity: _step == _Step.progress ? 0.72 : 0.64,
        paletteMix: _step == _Step.progress ? 0.0 : 1.0,
        safeLeftPx: 270,
        minSafeLeft: 0.54,
        maxSafeLeft: 0.68,
      );
      return PopScope(
        canPop: true,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) _markOnboardingOffered();
        },
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.escape): _exit,
          },
          child: ColoredBox(
            color: bg,
            child: Stack(
              children: [
                Positioned.fill(
                  child: IgnorePointer(
                    child: FlowSurfaceCanvas(
                      mode: FlowSurfaceMode.halftoneWave,
                      isLight: !isDark,
                      plasmaTarget: plasmaTarget,
                    ),
                  ),
                ),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _desktopHeader(context),
                    Flexible(child: body),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    final isFlow = isFlowSurfacePreset();
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    const mobilePlasma = FlowPlasmaTarget(
      centerX: 0.90,
      centerY: 0.08,
      spread: 0.44,
      intensity: 0.56,
      paletteMix: 1.0,
      safeLeftPx: 255,
      minSafeLeft: 0.66,
      maxSafeLeft: 0.76,
    );
    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        title: Text(
          tr('Перенос музыки'),
          style: TextStyle(
            fontSize: 21,
            fontWeight: FontWeight.w800,
            letterSpacing: -0.55,
            color: ink,
          ),
        ),
        automaticallyImplyLeading: !widget.onboarding,
        actions: widget.onboarding
            ? [
                TextButton(
                  onPressed: _exit,
                  child: Text(tr('Пропустить')),
                ),
              ]
            : const [],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (isFlow)
            Positioned.fill(
              child: IgnorePointer(
                child: FlowSurfaceCanvas(
                  mode: FlowSurfaceMode.halftoneWave,
                  isLight: !isDark,
                  plasmaTarget: mobilePlasma,
                ),
              ),
            ),
          body,
        ],
      ),
    );
  }
}

class _TransferStageStepper extends StatelessWidget {
  const _TransferStageStepper({
    required this.stage,
    required this.ink,
    required this.isDark,
  });

  final _TransferStage stage;
  final Color ink;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    final stages = <(_TransferStage, String, String)>[
      (_TransferStage.fetching, '1', tr('Загрузка списка')),
      (_TransferStage.matching, '2', tr('Поиск треков')),
      (_TransferStage.saving, '3', tr('Сохранение')),
    ];
    final activeIdx = stage.index;
    final priFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);

    return Row(
      children: [
        for (var i = 0; i < stages.length; i++) ...[
          if (i > 0)
            Container(
              width: 14,
              height: 1.2,
              margin: const EdgeInsets.symmetric(horizontal: 4),
              color: i <= activeIdx
                  ? ink.withValues(alpha: 0.45)
                  : ink.withValues(alpha: 0.14),
            ),
          Expanded(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  width: 18,
                  height: 18,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: i <= activeIdx
                        ? ink
                        : ink.withValues(alpha: isDark ? 0.10 : 0.08),
                  ),
                  alignment: Alignment.center,
                  child: i < activeIdx
                      ? Icon(Icons.check_rounded, size: 11, color: priFg)
                      : Text(
                          stages[i].$2,
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            color: i == activeIdx
                                ? priFg
                                : ink.withValues(alpha: 0.45),
                          ),
                        ),
                ),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    stages[i].$3,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.2,
                      fontWeight:
                          i == activeIdx ? FontWeight.w700 : FontWeight.w500,
                      color: i <= activeIdx
                          ? ink.withValues(alpha: i == activeIdx ? 0.96 : 0.68)
                          : ink.withValues(alpha: 0.36),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _StatBadge extends StatelessWidget {
  const _StatBadge({
    required this.label,
    required this.ink,
    required this.isDark,
    this.subtle = false,
  });

  final String label;
  final Color ink;
  final bool isDark;
  final bool subtle;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
      decoration: BoxDecoration(
        color: subtle
            ? ink.withValues(alpha: isDark ? 0.06 : 0.05)
            : ink.withValues(alpha: isDark ? 0.13 : 0.10),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(
          color: ink.withValues(alpha: subtle ? 0.10 : 0.18),
          width: 1,
        ),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11.8,
          fontWeight: subtle ? FontWeight.w500 : FontWeight.w700,
          color: ink.withValues(alpha: subtle ? 0.72 : 0.94),
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

class _ExpandableReportSection extends StatelessWidget {
  const _ExpandableReportSection({
    required this.title,
    required this.expanded,
    required this.onToggle,
    required this.ink,
    required this.hairline,
    required this.isDark,
    required this.child,
    this.trailingAction,
  });

  final String title;
  final bool expanded;
  final VoidCallback onToggle;
  final Color ink;
  final Color hairline;
  final bool isDark;
  final Widget child;
  final Widget? trailingAction;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: isDark
            ? Colors.white.withValues(alpha: 0.03)
            : Colors.black.withValues(alpha: 0.025),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: hairline, width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: ink,
                      ),
                    ),
                  ),
                  if (trailingAction != null) ...[
                    trailingAction!,
                    const SizedBox(width: 8),
                  ],
                  AnimatedRotation(
                    duration: const Duration(milliseconds: 180),
                    turns: expanded ? 0.5 : 0.0,
                    child: Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 19,
                      color: ink.withValues(alpha: 0.68),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (expanded) ...[
            Divider(height: 1, color: hairline),
            child,
          ],
        ],
      ),
    );
  }
}

class _CopyMissingButton extends StatelessWidget {
  const _CopyMissingButton({
    required this.ink,
    required this.isDark,
    required this.onTap,
  });

  final Color ink;
  final bool isDark;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: ink.withValues(alpha: isDark ? 0.08 : 0.07),
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.copy_rounded,
                size: 12,
                color: ink.withValues(alpha: 0.78),
              ),
              const SizedBox(width: 4),
              Text(
                tr('Скопировать список'),
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: ink.withValues(alpha: 0.84),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TransferredTrackRow extends StatelessWidget {
  const _TransferredTrackRow({
    required this.track,
    required this.ink,
    required this.inkSoft,
    required this.inkMute,
    required this.isDark,
  });

  final Track track;
  final Color ink;
  final Color inkSoft;
  final Color inkMute;
  final bool isDark;

  String _sourceBadge(String src) {
    switch (src.toLowerCase()) {
      case 'youtube':
        return 'YT';
      case 'soundcloud':
        return 'SC';
      case 'bandcamp':
        return 'BC';
      default:
        return src.isEmpty ? '•' : src.toUpperCase();
    }
  }

  @override
  Widget build(BuildContext context) {
    final art = track.artwork;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(7),
            child: Container(
              width: 34,
              height: 34,
              color: ink.withValues(alpha: isDark ? 0.08 : 0.06),
              child: (art != null && art.isNotEmpty)
                  ? artImage(art, fit: BoxFit.cover, size: 34)
                  : Icon(Icons.music_note_rounded, size: 16, color: inkMute),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  track.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.4,
                    fontWeight: FontWeight.w600,
                    color: ink,
                  ),
                ),
                if (track.artist.isNotEmpty)
                  Text(
                    track.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.4, color: inkSoft),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: ink.withValues(alpha: isDark ? 0.08 : 0.06),
              borderRadius: BorderRadius.circular(5),
            ),
            child: Text(
              _sourceBadge(track.source),
              style: TextStyle(
                fontSize: 9.8,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.4,
                color: inkSoft,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ImportPillButton extends StatelessWidget {
  const _ImportPillButton({
    required this.label,
    required this.background,
    required this.foreground,
    required this.onTap,
    this.borderColor,
  });

  final String label;
  final Color background;
  final Color foreground;
  final VoidCallback onTap;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: background,
      shape: StadiumBorder(
        side: borderColor != null
            ? BorderSide(color: borderColor!, width: 1)
            : BorderSide.none,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12.6,
              fontWeight: FontWeight.w600,
              color: foreground,
            ),
          ),
        ),
      ),
    );
  }
}

class _ImportFieldIconBtn extends StatelessWidget {
  const _ImportFieldIconBtn({
    required this.tooltip,
    required this.icon,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    return Tooltip(
      message: tooltip,
      child: Material(
        color: ink.withValues(alpha: isDark ? 0.055 : 0.05),
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(8),
          child: SizedBox(
            width: 30,
            height: 30,
            child: Icon(
              icon,
              size: 15,
              color: ink.withValues(alpha: onTap == null ? 0.25 : 0.68),
            ),
          ),
        ),
      ),
    );
  }
}

class _ImportSourceTab extends StatefulWidget {
  const _ImportSourceTab({
    required this.id,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String id;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  State<_ImportSourceTab> createState() => _ImportSourceTabState();
}

class _ImportSourceTabState extends State<_ImportSourceTab> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final fg = widget.active
        ? ink
        : ink.withValues(
            alpha: _hovered
                ? (isDark ? 0.78 : 0.80)
                : (isDark ? 0.48 : 0.54),
          );
    final underlineColor = widget.active ? ink : Colors.transparent;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: InkWell(
        key: ValueKey('import_source_tab_${widget.id}'),
        onTap: widget.onTap,
        splashFactory: NoSplash.splashFactory,
        highlightColor: Colors.transparent,
        hoverColor: Colors.transparent,
        child: IntrinsicWidth(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2, bottom: 9),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _ServiceVectorGlyph(id: widget.id, size: 15, color: fg),
                    const SizedBox(width: 6),
                    Text(
                      widget.label,
                      style: TextStyle(
                        fontSize: 12.8,
                        fontWeight:
                            widget.active ? FontWeight.w600 : FontWeight.w500,
                        letterSpacing: -0.15,
                        color: fg,
                      ),
                    ),
                  ],
                ),
              ),
              AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOutCubic,
                height: 2.0,
                decoration: BoxDecoration(
                  color: underlineColor,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ServiceVectorGlyph extends StatelessWidget {
  const _ServiceVectorGlyph({
    required this.id,
    required this.size,
    required this.color,
  });

  final String id;
  final double size;
  final Color color;

  static const Set<String> _supportedIds = {
    'vk',
    'yandex',
    'spotify',
    'apple',
    'youtube',
    'soundcloud',
  };

  static bool supports(String id) => _supportedIds.contains(id);

  static final Map<String, Path> _cache = <String, Path>{};

  static const String _vkSvg =
      'M12.77 17.6c-6.25 0-9.82-4.28-9.96-11.4h3.13c.1 5.22 2.4 7.43 4.22 '
      '7.88V6.2h2.95v4.5c1.8-.19 3.69-2.25 4.33-4.5h2.95c-.49 2.77-2.54 '
      '4.83-4 5.68 1.46.69 3.79 2.48 4.68 5.72h-3.25c-.7-2.18-2.44-3.87-'
      '4.71-4.1v4.1h-.35z';

  static const String _spotifySvg =
      'M12 2.5a9.5 9.5 0 1 0 0 19 9.5 9.5 0 0 0 0-19zm4.35 13.7a.72.72 0 0 1-1 '
      '.24c-2.72-1.66-6.15-2.04-10.18-1.11a.72.72 0 0 1-.32-1.4c4.42-1.01 '
      '8.2-.57 11.26 1.29.34.2.45.65.24.98zm1.16-2.59a.9.9 0 0 1-1.24.3c-'
      '3.12-1.92-7.87-2.47-11.56-1.35a.9.9 0 0 1-.52-1.72c4.22-1.28 9.46-.66 '
      '13.02 1.53.42.26.56.82.3 1.24zm.1-2.7C13.87 8.69 7.7 8.49 4.13 9.57'
      'a1.08 1.08 0 0 1-.63-2.07c4.1-1.24 10.92-1 15.22 1.55a1.08 1.08 0 0 '
      '1-1.11 1.86z';

  static const String _appleSvg =
      'M17.05 20.28c-.98.95-2.05.8-3.08.35-1.09-.46-2.09-.48-3.24 0-1.44.62-'
      '2.2.44-3.06-.35C2.79 15.25 3.51 7.59 9.05 7.31c1.35.07 2.29.74 3.08.8 '
      '1.18-.24 2.31-.93 3.57-.84 1.51.12 2.65.72 3.4 1.8-3.12 1.87-2.38 '
      '5.98.48 7.13-.57 1.5-1.31 2.99-2.54 4.09zM12.03 7.25c-.15-2.23 1.66-'
      '4.07 3.74-4.25.29 2.58-2.34 4.5-3.74 4.25z';

  static const String _youtubeBodySvg =
      'M22.05 7.12a2.72 2.72 0 0 0-1.91-1.92C18.45 4.75 12 4.75 12 4.75s-'
      '6.45 0-8.14.45A2.72 2.72 0 0 0 1.95 7.12C1.5 8.82 1.5 12 1.5 12s0 '
      '3.18.45 4.88a2.72 2.72 0 0 0 1.91 1.92c1.69.45 8.14.45 8.14.45s6.45 '
      '0 8.14-.45a2.72 2.72 0 0 0 1.91-1.92C22.5 15.18 22.5 12 22.5 12s0-'
      '3.18-.45-4.88z';

  static Path _scaleAroundCenter(Path src, double scale) {
    final m = Matrix4.identity()
      ..translateByDouble(12.0, 12.0, 0.0, 1.0)
      ..scaleByDouble(scale, scale, 1.0, 1.0)
      ..translateByDouble(-12.0, -12.0, 0.0, 1.0);
    return src.transform(m.storage);
  }

  static Path _buildYandexPath() {
    // Crisp circular Yandex Music emblem with boolean-cutout stylized music note.
    final circle = Path()
      ..addOval(Rect.fromCircle(center: const Offset(12, 12), radius: 9.8));
    final noteHeadRaw = Path()
      ..addOval(
        Rect.fromCenter(center: const Offset(9.5, 15.0), width: 5.5, height: 4.0),
      );
    final rot = Matrix4.identity()
      ..translateByDouble(9.5, 15.0, 0.0, 1.0)
      ..rotateZ(-0.28)
      ..translateByDouble(-9.5, -15.0, 0.0, 1.0);
    final noteHead = noteHeadRaw.transform(rot.storage);

    final stem = Path()
      ..addRRect(
        RRect.fromLTRBR(10.5, 6.7, 12.6, 15.1, const Radius.circular(0.95)),
      );
    final flag = Path()
      ..moveTo(10.5, 7.6)
      ..cubicTo(10.5, 6.8, 11.1, 6.4, 12.0, 6.55)
      ..cubicTo(14.0, 6.85, 15.9, 7.65, 16.95, 8.35)
      ..cubicTo(17.45, 8.70, 17.55, 9.40, 17.20, 9.95)
      ..cubicTo(16.85, 10.45, 16.15, 10.55, 15.55, 10.25)
      ..cubicTo(14.55, 9.75, 13.45, 9.45, 12.4, 9.35)
      ..lineTo(10.5, 9.35)
      ..close();

    final note = Path.combine(
      PathOperation.union,
      Path.combine(PathOperation.union, noteHead, stem),
      flag,
    );
    return Path.combine(PathOperation.difference, circle, note);
  }

  static Path _buildYoutubePath() {
    // Authentic rounded-rectangle YouTube play emblem with clean play triangle cutout.
    final body = parseSvgPathData(_youtubeBodySvg);
    final play = Path()
      ..moveTo(9.85, 8.75)
      ..lineTo(15.75, 12.0)
      ..lineTo(9.85, 15.25)
      ..close();
    return Path.combine(PathOperation.difference, body, play);
  }

  static Path _buildSoundCloudPath() {
    // Authentic SoundCloud 4 left vertical equalizer bars + bold flat-bottom cloud.
    final p = Path()
      ..addRRect(
        RRect.fromLTRBR(1.5, 12.6, 2.95, 17.6, const Radius.circular(0.72)),
      )
      ..addRRect(
        RRect.fromLTRBR(3.85, 9.8, 5.30, 17.6, const Radius.circular(0.72)),
      )
      ..addRRect(
        RRect.fromLTRBR(6.20, 10.9, 7.65, 17.6, const Radius.circular(0.72)),
      )
      ..addRRect(
        RRect.fromLTRBR(8.55, 7.8, 10.00, 17.6, const Radius.circular(0.72)),
      );

    final cloud = Path()
      ..moveTo(11.15, 7.45)
      ..cubicTo(11.15, 6.95, 11.45, 6.62, 11.95, 6.50)
      ..cubicTo(12.65, 6.32, 13.45, 6.26, 14.25, 6.35)
      ..cubicTo(16.75, 6.62, 18.65, 8.55, 18.92, 10.98)
      ..cubicTo(19.22, 10.88, 19.55, 10.84, 19.90, 10.86)
      ..cubicTo(21.42, 10.95, 22.55, 12.22, 22.55, 13.78)
      ..cubicTo(22.55, 15.88, 20.92, 17.60, 18.95, 17.60)
      ..lineTo(11.80, 17.60)
      ..cubicTo(11.40, 17.60, 11.15, 17.32, 11.15, 16.92)
      ..close();

    return p..addPath(cloud, Offset.zero);
  }

  static Path _buildPathFor(String key) {
    switch (key) {
      case 'yandex':
        return _buildYandexPath();
      case 'spotify':
        return _scaleAroundCenter(parseSvgPathData(_spotifySvg), 1.03)
          ..fillType = PathFillType.evenOdd;
      case 'apple':
        return _scaleAroundCenter(parseSvgPathData(_appleSvg), 1.03);
      case 'youtube':
        return _buildYoutubePath();
      case 'soundcloud':
        return _buildSoundCloudPath();
      case 'vk':
      default:
        return _scaleAroundCenter(parseSvgPathData(_vkSvg), 1.10);
    }
  }

  Path _pathFor(String key) => _cache.putIfAbsent(key, () => _buildPathFor(key));

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      key: ValueKey('service_brand_glyph_$id'),
      dimension: size,
      child: CustomPaint(
        painter: _SvgGlyphPainter(path: _pathFor(id), color: color),
      ),
    );
  }
}

class _SvgGlyphPainter extends CustomPainter {
  const _SvgGlyphPainter({required this.path, required this.color});

  final Path path;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24.0, size.height / 24.0);
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _SvgGlyphPainter old) =>
      old.path != path || old.color != color;
}

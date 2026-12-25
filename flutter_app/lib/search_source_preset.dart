// Poly Music — Custom Search Source Preset ("Своё")
// Persists the user's named subset of real search providers (SoundCloud,
// YouTube, Bandcamp, Spotify) and the last selected search source via the
// existing Rust KV settings store. Pure Dart: no FRB/ABI changes required.
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;

import 'api.dart' show Api;
import 'i18n.dart' show tr;
import 'search_source_wheel.dart' show SearchSourceBadge, SearchSourceOption;
import 'settings_page.dart' show tick;
import 'src/rust/api/core.dart' show Artist, Track, artist, searchIn, trackFromLink;
import 'src/rust/api/library.dart' show getSetting, setSetting;

const String kCustomSearchSourceId = 'custom';
const String kSearchCustomPresetSettingKey = 'search_custom_preset_v1';
const String kSearchSourceLastSettingKey = 'search_source_last_v1';

const List<String> kSupportedSearchSources = <String>[
  'soundcloud',
  'youtube',
  'bandcamp',
  'spotify',
];

const List<String> kDefaultCustomSearchSources = <String>[
  'soundcloud',
  'youtube',
  'spotify',
];

const String kDefaultCustomPresetNameRu = 'Своё 1';
const String kDefaultCustomPresetNameEn = 'Custom 1';

const List<SearchSourceOption> kSearchProviderOptions = <SearchSourceOption>[
  SearchSourceOption(
    id: 'soundcloud',
    label: 'SoundCloud',
    badgeColor: Color(0xFFFF5500),
  ),
  SearchSourceOption(
    id: 'youtube',
    label: 'YouTube',
    badgeColor: Color(0xFFFF1F3D),
  ),
  SearchSourceOption(
    id: 'bandcamp',
    label: 'Bandcamp',
    badgeColor: Color(0xFF1DA0C3),
  ),
  SearchSourceOption(
    id: 'spotify',
    label: 'Spotify',
    badgeColor: Color(0xFF1DB954),
  ),
];

String searchProviderLabel(String id) {
  for (final opt in kSearchProviderOptions) {
    if (opt.id == id) return opt.label;
  }
  return id;
}

class CustomSearchPreset {
  const CustomSearchPreset({
    required this.name,
    required this.sources,
  });

  final String name;
  final List<String> sources;

  static const CustomSearchPreset defaults = CustomSearchPreset(
    name: kDefaultCustomPresetNameRu,
    sources: kDefaultCustomSearchSources,
  );

  bool get isDefaultName {
    final trimmed = name.trim();
    return trimmed.isEmpty ||
        trimmed == kDefaultCustomPresetNameRu ||
        trimmed == kDefaultCustomPresetNameEn;
  }

  /// Concise label shown inside the radial wheel pill (matches the concept
  /// mockup where the default preset displays «Своё», while a renamed preset
  /// displays the user's chosen name).
  String get wheelLabel => isDefaultName ? tr('Своё') : name.trim();

  String get displayName =>
      isDefaultName ? tr(kDefaultCustomPresetNameRu) : name.trim();

  String get sourcesSummary =>
      sources.map(searchProviderLabel).join(', ');

  String get tooltipText => '$displayName · $sourcesSummary';

  CustomSearchPreset copyWith({String? name, List<String>? sources}) {
    return CustomSearchPreset(
      name: name ?? this.name,
      sources: sources ?? this.sources,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name.trim().isEmpty ? kDefaultCustomPresetNameRu : name.trim(),
        'sources': sanitizeSources(sources),
      };

  static List<String> sanitizeSources(Iterable<String> raw) {
    final out = <String>[];
    final seen = <String>{};
    for (final s in raw) {
      final norm = s.trim().toLowerCase();
      if (kSupportedSearchSources.contains(norm) && seen.add(norm)) {
        out.add(norm);
      }
    }
    if (out.isEmpty) {
      return List<String>.of(kDefaultCustomSearchSources);
    }
    // Keep canonical order matching the preset editor checklist.
    out.sort(
      (a, b) => kSupportedSearchSources
          .indexOf(a)
          .compareTo(kSupportedSearchSources.indexOf(b)),
    );
    return out;
  }

  static CustomSearchPreset fromRawJson(String? raw) {
    if (raw == null || raw.trim().isEmpty) return defaults;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return defaults;
      final name = (decoded['name'] as String?)?.trim();
      final rawSources = (decoded['sources'] as List?)
              ?.whereType<String>()
              .toList() ??
          const <String>[];
      return CustomSearchPreset(
        name: (name == null || name.isEmpty)
            ? kDefaultCustomPresetNameRu
            : name,
        sources: sanitizeSources(rawSources),
      );
    } catch (_) {
      return defaults;
    }
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! CustomSearchPreset) return false;
    if (other.name != name || other.sources.length != sources.length) {
      return false;
    }
    for (var i = 0; i < sources.length; i++) {
      if (other.sources[i] != sources[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(name, Object.hashAll(sources));
}

final ValueNotifier<CustomSearchPreset> customSearchPreset =
    ValueNotifier<CustomSearchPreset>(CustomSearchPreset.defaults);

final ValueNotifier<String> activeSearchSource = ValueNotifier<String>('all');

bool _searchPresetPrefsLoaded = false;
Future<void>? _searchPresetLoadInFlight;

/// Whether persisted search source & custom preset settings have been loaded.
bool get isSearchSourcePrefsLoaded => _searchPresetPrefsLoaded;

String normalizeSearchSourceId(String? raw) {
  final norm = raw?.trim().toLowerCase() ?? 'all';
  if (norm == 'all' ||
      norm == kCustomSearchSourceId ||
      kSupportedSearchSources.contains(norm)) {
    return norm;
  }
  return 'all';
}

Future<void> ensureSearchSourcePrefsLoaded() {
  if (_searchPresetPrefsLoaded) return Future.value();
  return _searchPresetLoadInFlight ??= () async {
    try {
      final rawPreset = await getSetting(key: kSearchCustomPresetSettingKey);
      customSearchPreset.value = CustomSearchPreset.fromRawJson(rawPreset);
    } catch (_) {}
    try {
      final rawSource = await getSetting(key: kSearchSourceLastSettingKey);
      activeSearchSource.value = normalizeSearchSourceId(rawSource);
    } catch (_) {}
    _searchPresetPrefsLoaded = true;
    _searchPresetLoadInFlight = null;
  }();
}

/// Normalizes a track or artist source to one of the supported artist-profile
/// tabs (`'spotify'`, `'youtube'`, `'soundcloud'`), preserving `'spotify'`.
String normalizeArtistSource(
  String? raw, {
  String fallback = 'soundcloud',
}) {
  return switch (raw?.trim().toLowerCase()) {
    'spotify' => 'spotify',
    'youtube' => 'youtube',
    'soundcloud' => 'soundcloud',
    _ => fallback,
  };
}

/// Human-readable label for a track/artist source.
String artistSourceDisplayLabel(String? raw) =>
    switch (raw?.trim().toLowerCase()) {
      'spotify' => 'Spotify',
      'youtube' => 'YouTube Music',
      'bandcamp' => 'Bandcamp',
      _ => 'SoundCloud',
    };

/// Injectable hooks so unit tests can exercise server fallback & hydration
/// deterministically without initializing Rust FFI or hitting live endpoints.
@visibleForTesting
Future<List<Track>> Function({required String query, required String source})?
    debugLocalSearchInOverride;

@visibleForTesting
Future<Artist> Function({
  required String source,
  required String name,
  String? seedId,
})? debugLocalArtistOverride;

@visibleForTesting
bool Function()? debugIsSignedInOverride;

@visibleForTesting
Future<List<Map<String, dynamic>>> Function({
  required String query,
  required String source,
})? debugServerSearchOverride;

@visibleForTesting
Future<Map<String, dynamic>?> Function({
  required String name,
  required String source,
})? debugServerArtistOverride;

@visibleForTesting
Future<Track> Function({
  required String source,
  required String id,
  required String title,
  required String artist,
  String? artwork,
})? debugTrackFromLinkOverride;

/// Resets in-memory state for deterministic unit/widget tests.
@visibleForTesting
void resetSearchSourcePresetForTest({
  CustomSearchPreset preset = CustomSearchPreset.defaults,
  String source = 'all',
}) {
  _searchPresetPrefsLoaded = false;
  _searchPresetLoadInFlight = null;
  debugLocalSearchInOverride = null;
  debugLocalArtistOverride = null;
  debugIsSignedInOverride = null;
  debugServerSearchOverride = null;
  debugServerArtistOverride = null;
  debugTrackFromLinkOverride = null;
  customSearchPreset.value = preset;
  activeSearchSource.value = normalizeSearchSourceId(source);
}

Future<void> setActiveSearchSource(String id) async {
  final next = normalizeSearchSourceId(id);
  activeSearchSource.value = next;
  try {
    await setSetting(key: kSearchSourceLastSettingKey, value: next);
  } catch (_) {}
}

Future<CustomSearchPreset> saveCustomSearchPreset(
  CustomSearchPreset next, {
  bool activate = true,
}) async {
  final sanitized = CustomSearchPreset(
    name: next.name.trim().isEmpty
        ? kDefaultCustomPresetNameRu
        : next.name.trim(),
    sources: CustomSearchPreset.sanitizeSources(next.sources),
  );
  customSearchPreset.value = sanitized;
  try {
    await setSetting(
      key: kSearchCustomPresetSettingKey,
      value: jsonEncode(sanitized.toJson()),
    );
  } catch (_) {}
  if (activate) {
    await setActiveSearchSource(kCustomSearchSourceId);
  }
  return sanitized;
}

/// Returns the list of source ids to query for live quick-search suggestions.
/// When [includeSpotify] is `false`, `'spotify'` is NEVER returned (even when
/// `source == 'spotify'` or inside `'custom'`) so typing never spams Spotify API;
/// local cache suggestions still display immediately.
List<String> resolveQuickSearchSources(
  String source, {
  required bool includeSpotify,
}) {
  final norm = normalizeSearchSourceId(source);
  if (norm == kCustomSearchSourceId) {
    final selected = CustomSearchPreset.sanitizeSources(
      customSearchPreset.value.sources,
    );
    if (!includeSpotify) {
      return selected.where((s) => s != 'spotify').toList();
    }
    return selected;
  }
  if (norm == 'all') {
    return includeSpotify
        ? const <String>['soundcloud', 'youtube', 'spotify']
        : const <String>['soundcloud', 'youtube'];
  }
  if (norm == 'spotify' && !includeSpotify) {
    return const <String>[];
  }
  return <String>[norm];
}

/// Returns the artist lookup priority order matching the active search source.
List<String> artistSearchOrderForSource(String source) {
  final norm = normalizeSearchSourceId(source);
  if (norm == 'youtube') return const <String>['youtube'];
  if (norm == 'soundcloud') return const <String>['soundcloud'];
  if (norm == 'spotify') return const <String>['spotify', 'youtube', 'soundcloud'];
  if (norm == 'bandcamp') return const <String>[];
  if (norm == kCustomSearchSourceId) {
    final enabled = customSearchPreset.value.sources.toSet();
    final order = <String>[];
    for (final src in const ['spotify', 'youtube', 'soundcloud']) {
      if (enabled.contains(src)) order.add(src);
    }
    return order;
  }
  return const <String>['youtube', 'soundcloud'];
}

/// Converts raw server track JSON maps (`{source, id, title, artist, artwork, duration_sec}`)
/// into playable local-proxy [Track]s via [trackFromLink], preserving `durationSec`.
Future<List<Track>> hydrateServerTracks(
  List<Map<String, dynamic>> raw,
) async {
  if (raw.isEmpty) return const <Track>[];
  final hydrate = debugTrackFromLinkOverride ?? trackFromLink;
  final out = <Track>[];
  final seen = <String>{};
  for (final m in raw) {
    final src = (m['source'] as String? ?? '').trim();
    final id = (m['id'] as String? ?? '').trim();
    final title = (m['title'] as String? ?? '').trim();
    if (src.isEmpty || id.isEmpty || title.isEmpty) continue;
    if (!seen.add('$src:$id')) continue;
    final artist = (m['artist'] as String? ?? '').trim();
    final rawArt = (m['artwork'] as String?)?.trim();
    final artwork = (rawArt != null && rawArt.isNotEmpty) ? rawArt : null;
    final rawDur = (m['duration_sec'] as num?)?.toDouble() ?? 0.0;
    try {
      final t = await hydrate(
        source: src,
        id: id,
        title: title,
        artist: artist,
        artwork: artwork,
      );
      final durationSec =
          (rawDur.isFinite && rawDur > 0) ? rawDur : t.durationSec;
      out.add(
        Track(
          source: t.source,
          id: t.id,
          title: t.title,
          artist: t.artist,
          artwork: t.artwork,
          durationSec: durationSec,
          url: t.url,
        ),
      );
    } catch (_) {}
  }
  return out;
}

/// Fetches an artist profile from the Poly Music server (`GET /api/music/artist`)
/// and hydrates its tracks into local-proxy playable [Track]s.
Future<(Artist, String)?> fetchArtistServerFallback(
  String query, {
  String source = 'spotify',
  String? seedId,
}) async {
  final canFallback = debugIsSignedInOverride?.call() ?? Api.instance.signedIn;
  if (!canFallback) return null;
  final clean = query.trim();
  if (clean.isEmpty) return null;
  try {
    final data = debugServerArtistOverride != null
        ? await debugServerArtistOverride!(name: clean, source: source)
        : await Api.instance.fetchArtistServer(
            name: clean,
            source: source,
            seedId: seedId,
          );
    if (data == null) return null;
    final name = (data['name'] as String?)?.trim() ?? '';
    if (name.isEmpty) return null;
    final rawTracks = data['tracks'];
    final trackMaps = rawTracks is List
        ? [
            for (final item in rawTracks)
              if (item is Map) Map<String, dynamic>.from(item),
          ]
        : const <Map<String, dynamic>>[];
    final tracks = await hydrateServerTracks(trackMaps);
    if (tracks.isEmpty) return null;
    final rawAvatar = (data['avatar'] as String?)?.trim();
    final avatar =
        (rawAvatar != null && rawAvatar.isNotEmpty) ? rawAvatar : null;
    final rawFollowers = data['followers']?.toString().trim();
    final followers = (rawFollowers != null && rawFollowers.isNotEmpty)
        ? rawFollowers
        : null;
    final resolvedSource = (data['source'] as String?)?.trim();
    return (
      Artist(
        name: name,
        avatar: avatar,
        followers: followers,
        tracks: tracks,
      ),
      (resolvedSource != null && resolvedSource.isNotEmpty)
          ? resolvedSource
          : source,
    );
  } catch (_) {
    return null;
  }
}

/// Loads an artist profile locally via Rust first; when [source] is `'spotify'`
/// and local lookup fails or returns zero tracks while signed in, transparently
/// falls back to the Poly Music server (`GET /api/music/artist`) and hydrates
/// the returned tracks into local-proxy playable [Track]s.
Future<Artist> loadArtistWithServerFallback({
  required String source,
  required String name,
  String? seedId,
}) async {
  final normSrc = normalizeArtistSource(source);
  final localFetch = debugLocalArtistOverride ?? artist;
  Artist? localArtist;
  Object? localErr;
  try {
    localArtist = await localFetch(
      source: normSrc,
      name: name,
      seedId: seedId,
    );
  } catch (e) {
    localErr = e;
  }
  if (localErr == null && localArtist != null && localArtist.tracks.isNotEmpty) {
    return localArtist;
  }
  final canFallback = debugIsSignedInOverride?.call() ?? Api.instance.signedIn;
  if (normSrc == 'spotify' && canFallback) {
    final srv = await fetchArtistServerFallback(
      name,
      source: 'spotify',
      seedId: seedId,
    );
    if (srv != null && srv.$1.tracks.isNotEmpty) {
      return srv.$1;
    }
  }
  if (localArtist != null) return localArtist;
  if (localErr != null) throw localErr;
  return Artist(name: name, tracks: const <Track>[]);
}

bool _looksLikeNotFoundError(Object e) =>
    e.toString().toLowerCase().contains('ничего не нашлось');

Future<List<Track>> _searchServerAndHydrate(
  String query,
  String source,
) async {
  final raw = debugServerSearchOverride != null
      ? await debugServerSearchOverride!(query: query, source: source)
      : await Api.instance.searchMusicServer(query: query, source: source);
  if (raw.isEmpty) return const <Track>[];
  return hydrateServerTracks(raw);
}

Future<List<Track>> _searchSingleProviderWithFallback({
  required String query,
  required String source,
}) async {
  final localSearch = debugLocalSearchInOverride ?? searchIn;
  final canFallback = debugIsSignedInOverride?.call() ?? Api.instance.signedIn;

  List<Track> localTracks = const <Track>[];
  Object? localErr;
  try {
    localTracks = await localSearch(query: query, source: source);
  } catch (e) {
    localErr = e;
  }

  if (localErr == null && localTracks.isNotEmpty) {
    return localTracks;
  }

  final shouldFallbackSpotify = source == 'spotify';
  final shouldFallbackYouTube =
      source == 'youtube' &&
      localErr != null &&
      !_looksLikeNotFoundError(localErr);
  final shouldFallbackAll =
      source == 'all' &&
      localErr != null &&
      !_looksLikeNotFoundError(localErr);

  if (canFallback &&
      (shouldFallbackSpotify || shouldFallbackYouTube || shouldFallbackAll)) {
    try {
      final serverTracks = await _searchServerAndHydrate(query, source);
      if (serverTracks.isNotEmpty) {
        return serverTracks;
      }
    } catch (_) {}
  }

  if (localErr != null) {
    throw localErr;
  }
  return localTracks;
}

/// Executes a track search respecting either a built-in source or the user's
/// saved custom preset (`'custom'`), transparently falling back to the Poly Music
/// server when Spotify (or YouTube on blocked networks) fails locally while signed in.
///
/// For `'custom'`, delegates directly when 1 or all 4 providers are enabled;
/// otherwise fans out in parallel and interleaves round-robin with deduplication.
Future<List<Track>> searchWithSelectedSource({
  required String query,
  required String source,
}) async {
  final norm = normalizeSearchSourceId(source);
  if (norm != kCustomSearchSourceId) {
    return _searchSingleProviderWithFallback(query: query, source: norm);
  }

  final selected =
      CustomSearchPreset.sanitizeSources(customSearchPreset.value.sources);
  if (selected.length == 1) {
    return _searchSingleProviderWithFallback(
      query: query,
      source: selected.first,
    );
  }
  if (selected.length >= kSupportedSearchSources.length) {
    return _searchSingleProviderWithFallback(query: query, source: 'all');
  }

  Object? firstError;
  var succeeded = 0;
  final lists = await Future.wait<List<Track>>(
    selected.map((src) async {
      try {
        final found = await _searchSingleProviderWithFallback(
          query: query,
          source: src,
        );
        succeeded++;
        return found;
      } catch (e) {
        firstError ??= e;
        return const <Track>[];
      }
    }),
  );

  if (succeeded == 0 && firstError != null) {
    throw firstError!;
  }

  final merged = <Track>[];
  final seen = <String>{};
  final maxLen = lists.fold<int>(0, (acc, l) => math.max(acc, l.length));
  for (var i = 0; i < maxLen; i++) {
    for (final list in lists) {
      if (i < list.length) {
        final t = list[i];
        if (seen.add('${t.source}:${t.id}')) {
          merged.add(t);
        }
      }
    }
  }
  return merged;
}

/// Shows the responsive "Свой пресет" editor:
/// - Bottom sheet on mobile/narrow viewports (`width < 600`)
/// - Centered modal dialog on desktop/wide viewports (`width >= 600`)
///
/// Returns the saved [CustomSearchPreset], or `null` if cancelled.
Future<CustomSearchPreset?> showCustomSearchPresetSheet(
  BuildContext context, {
  CustomSearchPreset? initial,
}) async {
  final preset = initial ?? customSearchPreset.value;
  final isCompact = MediaQuery.sizeOf(context).width < 600;
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final sheetBg = isDark ? const Color(0xFF14151A) : const Color(0xFFFFFFFF);

  final CustomSearchPreset? draft;
  if (isCompact) {
    draft = await showModalBottomSheet<CustomSearchPreset>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black.withValues(alpha: isDark ? 0.62 : 0.34),
      builder: (sheetCtx) => _CustomPresetSheetContainer(
        bgColor: sheetBg,
        isBottomSheet: true,
        child: _CustomPresetEditorBody(
          initial: preset,
          isBottomSheet: true,
          onCancel: () => Navigator.of(sheetCtx).pop(),
          onSave: (res) => Navigator.of(sheetCtx).pop(res),
        ),
      ),
    );
  } else {
    draft = await showDialog<CustomSearchPreset>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: isDark ? 0.62 : 0.34),
      builder: (dialogCtx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: _CustomPresetSheetContainer(
            bgColor: sheetBg,
            isBottomSheet: false,
            child: _CustomPresetEditorBody(
              initial: preset,
              isBottomSheet: false,
              onCancel: () => Navigator.of(dialogCtx).pop(),
              onSave: (res) => Navigator.of(dialogCtx).pop(res),
            ),
          ),
        ),
      ),
    );
  }

  if (draft == null) return null;
  return saveCustomSearchPreset(draft, activate: true);
}

class _CustomPresetSheetContainer extends StatelessWidget {
  const _CustomPresetSheetContainer({
    required this.bgColor,
    required this.isBottomSheet,
    required this.child,
  });

  final Color bgColor;
  final bool isBottomSheet;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final screenH = MediaQuery.sizeOf(context).height;
    final maxH = math.max(240.0, screenH * 0.88 - (isBottomSheet ? viewInsets.bottom : 0));
    final borderColor = isDark
        ? Colors.white.withValues(alpha: 0.12)
        : const Color(0xFF111214).withValues(alpha: 0.06);

    final radius = isBottomSheet
        ? const BorderRadius.vertical(top: Radius.circular(28))
        : BorderRadius.circular(24);

    return AnimatedPadding(
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOut,
      padding: EdgeInsets.only(bottom: isBottomSheet ? viewInsets.bottom : 0),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxH),
        child: Container(
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: radius,
            border: Border.all(color: borderColor, width: 1),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: isDark ? 0.55 : 0.16),
                blurRadius: 40,
                offset: const Offset(0, 12),
              ),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: child,
        ),
      ),
    );
  }
}

class _CustomPresetEditorBody extends StatefulWidget {
  const _CustomPresetEditorBody({
    required this.initial,
    required this.isBottomSheet,
    required this.onCancel,
    required this.onSave,
  });

  final CustomSearchPreset initial;
  final bool isBottomSheet;
  final VoidCallback onCancel;
  final ValueChanged<CustomSearchPreset> onSave;

  @override
  State<_CustomPresetEditorBody> createState() =>
      _CustomPresetEditorBodyState();
}

class _CustomPresetEditorBodyState extends State<_CustomPresetEditorBody> {
  late final TextEditingController _nameCtrl;
  final FocusNode _nameFocus = FocusNode();
  late final Set<String> _selected;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.initial.displayName);
    _selected = Set<String>.of(widget.initial.sources);
    _nameFocus.addListener(_onNameFocusChanged);
  }

  void _onNameFocusChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _nameFocus.removeListener(_onNameFocusChanged);
    _nameCtrl.dispose();
    _nameFocus.dispose();
    super.dispose();
  }

  void _toggleSource(String id) {
    tick();
    setState(() {
      if (_selected.contains(id)) {
        _selected.remove(id);
      } else {
        _selected.add(id);
      }
    });
  }

  void _cancel() {
    if (_closing) return;
    _closing = true;
    tick();
    widget.onCancel();
  }

  void _submit() {
    if (_closing || _selected.isEmpty) return;
    _closing = true;
    tick();
    final trimmed = _nameCtrl.text.trim();
    widget.onSave(
      CustomSearchPreset(
        name: trimmed.isEmpty ? kDefaultCustomPresetNameRu : trimmed,
        sources: CustomSearchPreset.sanitizeSources(_selected),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF14151B);
    final muted = ink.withValues(alpha: isDark ? 0.62 : 0.64);
    final fieldBg =
        isDark ? const Color(0xFF0C0D11) : const Color(0xFFFBFBF9);
    final fieldFocused = _nameFocus.hasFocus;
    final fieldBorder = isDark
        ? Colors.white.withValues(alpha: fieldFocused ? 0.48 : 0.22)
        : const Color(0xFF1F222C).withValues(alpha: fieldFocused ? 0.72 : 0.42);
    final primaryBg =
        isDark ? const Color(0xFFF4F3EE) : const Color(0xFF232530);
    final primaryFg =
        isDark ? const Color(0xFF101014) : const Color(0xFFFFFFFF);
    final checkboxBorder = isDark
        ? Colors.white.withValues(alpha: 0.34)
        : const Color(0xFF232530).withValues(alpha: 0.28);
    final canSave = _selected.isNotEmpty;

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.escape): _cancel,
        const SingleActivator(LogicalKeyboardKey.enter): _submit,
        const SingleActivator(LogicalKeyboardKey.numpadEnter): _submit,
      },
      child: Focus(
        autofocus: true,
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            24,
            widget.isBottomSheet ? 10 : 22,
            24,
            widget.isBottomSheet ? 22 : 18,
          ),
          child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.isBottomSheet) ...[
            Center(
              child: Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.only(bottom: 18),
                decoration: BoxDecoration(
                  color: ink.withValues(alpha: isDark ? 0.24 : 0.16),
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
          ],
          Text(
            tr('Свой пресет'),
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.4,
              color: ink,
            ),
          ),
          const SizedBox(height: 18),
          Text(
            tr('Название:'),
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w500,
              color: muted,
            ),
          ),
          const SizedBox(height: 8),
          AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            height: 48,
            decoration: BoxDecoration(
              color: fieldBg,
              borderRadius: BorderRadius.circular(13),
              border: Border.all(
                color: fieldBorder,
                width: fieldFocused ? 1.5 : 1.25,
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _nameCtrl,
                    focusNode: _nameFocus,
                    maxLength: 24,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _submit(),
                    style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w600,
                      color: ink,
                    ),
                    decoration: InputDecoration(
                      border: InputBorder.none,
                      counterText: '',
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                      hintText: tr(kDefaultCustomPresetNameRu),
                      hintStyle: TextStyle(
                        color: ink.withValues(alpha: 0.35),
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: tr('Переименовать'),
                  onPressed: () {
                    _nameFocus.requestFocus();
                    _nameCtrl.selection = TextSelection(
                      baseOffset: 0,
                      extentOffset: _nameCtrl.text.length,
                    );
                  },
                  icon: Icon(
                    Icons.edit_outlined,
                    size: 19,
                    color: ink.withValues(alpha: 0.72),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),
          Text(
            tr('Искать треки в выбранных сервисах:'),
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w500,
              color: muted,
            ),
          ),
          const SizedBox(height: 10),
          for (final opt in kSearchProviderOptions) ...[
            _ProviderCheckboxRow(
              option: opt,
              checked: _selected.contains(opt.id),
              ink: ink,
              primaryBg: primaryBg,
              primaryFg: primaryFg,
              borderColor: checkboxBorder,
              onTap: () => _toggleSource(opt.id),
            ),
          ],
          if (!canSave) ...[
            const SizedBox(height: 6),
            Text(
              tr('Выберите хотя бы один сервис'),
              style: TextStyle(
                fontSize: 12.2,
                fontWeight: FontWeight.w500,
                color: isDark
                    ? const Color(0xFFFF8A8A)
                    : const Color(0xFFC62828),
              ),
            ),
          ],
          const SizedBox(height: 22),
          SizedBox(
            height: 50,
            child: FilledButton(
              onPressed: canSave ? _submit : null,
              style: FilledButton.styleFrom(
                backgroundColor: primaryBg,
                foregroundColor: primaryFg,
                disabledBackgroundColor: ink.withValues(alpha: 0.14),
                disabledForegroundColor: ink.withValues(alpha: 0.40),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                textStyle: const TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
              child: Text(tr('Сохранить')),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 40,
            child: TextButton(
              onPressed: _cancel,
              style: TextButton.styleFrom(
                foregroundColor: ink,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                textStyle: const TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              child: Text(tr('Отмена')),
            ),
          ),
        ],
      ),
        ),
      ),
    );
  }
}

class _ProviderCheckboxRow extends StatelessWidget {
  const _ProviderCheckboxRow({
    required this.option,
    required this.checked,
    required this.ink,
    required this.primaryBg,
    required this.primaryFg,
    required this.borderColor,
    required this.onTap,
  });

  final SearchSourceOption option;
  final bool checked;
  final Color ink;
  final Color primaryBg;
  final Color primaryFg;
  final Color borderColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      checked: checked,
      button: true,
      label: option.label,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
            child: Row(
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 140),
                  curve: Curves.easeOut,
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    color: checked ? primaryBg : Colors.transparent,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: checked ? primaryBg : borderColor,
                      width: 1.5,
                    ),
                  ),
                  alignment: Alignment.center,
                  child: checked
                      ? Icon(Icons.check_rounded, size: 15, color: primaryFg)
                      : null,
                ),
                const SizedBox(width: 12),
                SearchSourceBadge(option: option, size: 26),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    option.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: checked ? FontWeight.w600 : FontWeight.w500,
                      color: ink,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

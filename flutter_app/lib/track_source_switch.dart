// Poly Music — Switch Track Audio Source ("Другой источник")
// Lets the user pick an alternative upload/provider (SoundCloud, YouTube,
// Bandcamp, Spotify) for any track from the ⋮ menu and swap it in-place inside
// the active queue without resetting My Wave or playback flow.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;

import 'art.dart' show artImage;
import 'audio.dart' show PolyAudioHandler, TrackSourceReplaceResult;
import 'i18n.dart' show appLang, tr;
import 'main.dart' show audio;
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'search_source_preset.dart'
    show kSearchProviderOptions, kSupportedSearchSources, searchProviderLabel;
import 'search_source_wheel.dart' show SearchSourceBadge, SearchSourceOption;
import 'settings_page.dart' show tick;
import 'src/rust/api/core.dart' show Track, searchIn;

typedef TrackSourceSearchFn = Future<List<Track>> Function(
  String query,
  String source,
);

/// Builds a clean search query (`"$artist $title"`) to find alternative audio
/// uploads of [track].
String buildAlternativeSourceQuery(Track track) {
  final artist = track.artist.trim();
  final title = track.title.trim();
  if (artist.isEmpty) return title;
  if (title.isEmpty) return artist;
  final normArtist = artist.toLowerCase();
  final normTitle = title.toLowerCase();
  if (normTitle.startsWith(normArtist)) return title;
  return '$artist $title';
}

/// Returns real supported providers ordered with alternative sources first,
/// followed by [currentSource] last (so users can also pick another upload such
/// as an uncensored version on the same platform).
List<String> alternativeProvidersForSource(String currentSource) {
  final norm = currentSource.trim().toLowerCase();
  const preferredOrder = <String>['soundcloud', 'youtube', 'spotify', 'bandcamp'];
  final others = <String>[
    for (final s in preferredOrder)
      if (s != norm && kSupportedSearchSources.contains(s)) s,
  ];
  if (kSupportedSearchSources.contains(norm)) {
    others.add(norm);
  }
  return others;
}

final RegExp _normTokRe = RegExp(r'[^a-zа-я0-9]+', unicode: true);

Set<String> _tokens(String raw) {
  final norm = raw
      .toLowerCase()
      .replaceAll('ё', 'е')
      .replaceAll(_normTokRe, ' ')
      .trim();
  if (norm.isEmpty) return const <String>{};
  return norm.split(' ').where((w) => w.length >= 2).toSet();
}

/// Deduplicates, excludes the exact same [original] track, and ranks
/// alternative candidates by provider diversity, title/artist overlap, and
/// duration proximity.
List<Track> rankAlternativeSourceTracks(
  Track original,
  Iterable<Track> candidates,
) {
  final origKey = '${original.source}:${original.id}';
  final titleTokens = _tokens(original.title);
  final artistTokens = _tokens(original.artist);
  final seen = <String>{origKey};
  final scored = <({Track track, int score, int order})>[];
  var idx = 0;

  for (final cand in candidates) {
    final key = '${cand.source}:${cand.id}';
    if (!seen.add(key)) continue;

    var score = 0;
    if (cand.source != original.source) score += 25;

    final cTitle = _tokens(cand.title);
    final cArtist = _tokens(cand.artist);
    final cAll = <String>{...cTitle, ...cArtist};

    if (titleTokens.isNotEmpty) {
      final hits = titleTokens.where(cAll.contains).length;
      score += ((hits / titleTokens.length) * 50).round();
    }
    if (artistTokens.isNotEmpty) {
      final hits = artistTokens.where(cAll.contains).length;
      score += ((hits / artistTokens.length) * 30).round();
    }

    if (original.durationSec > 0 && cand.durationSec > 0) {
      final diff = (original.durationSec - cand.durationSec).abs();
      if (diff <= 15) {
        score += 15;
      } else if (diff <= 45) {
        score += 8;
      } else if (diff >= 180) {
        score -= 10;
      }
    }

    scored.add((track: cand, score: score, order: idx++));
  }

  scored.sort((a, b) {
    final s = b.score.compareTo(a.score);
    if (s != 0) return s;
    return a.order.compareTo(b.order);
  });
  return [for (final item in scored) item.track];
}

/// Queries all supported providers in parallel for alternative versions of
/// [original] and returns ranked deduplicated matches.
Future<List<Track>> searchAlternativeTrackSources(
  Track original, {
  TrackSourceSearchFn? searchFn,
}) async {
  final query = buildAlternativeSourceQuery(original);
  if (query.isEmpty) return const <Track>[];

  final providers = alternativeProvidersForSource(original.source);
  final fn = searchFn ??
      ((String q, String src) => searchIn(query: q, source: src));

  Object? firstErr;
  var succeeded = 0;
  final lists = await Future.wait<List<Track>>(
    providers.map((src) async {
      try {
        final found = await fn(query, src).timeout(
          const Duration(seconds: 10),
          onTimeout: () => const <Track>[],
        );
        succeeded++;
        return found.take(8).toList();
      } catch (e) {
        firstErr ??= e;
        return const <Track>[];
      }
    }),
  );

  if (succeeded == 0 && firstErr != null) {
    throw firstErr!;
  }

  // Round-robin interleave before ranking so ties stay diverse across providers.
  final interleaved = <Track>[];
  final maxLen = lists.fold<int>(0, (acc, l) => math.max(acc, l.length));
  for (var i = 0; i < maxLen; i++) {
    for (final list in lists) {
      if (i < list.length) interleaved.add(list[i]);
    }
  }
  return rankAlternativeSourceTracks(original, interleaved);
}

String _fmtDur(double sec) {
  if (!sec.isFinite || sec <= 0) return '';
  final total = sec.round();
  final m = total ~/ 60;
  final s = total % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
}

SearchSourceOption _optionForSource(String id) {
  for (final opt in kSearchProviderOptions) {
    if (opt.id == id) return opt;
  }
  return SearchSourceOption(
    id: id,
    label: searchProviderLabel(id),
    badgeColor: const Color(0xFF2A2D36),
  );
}

PolyAudioHandler? _resolveAudioHandler(PolyAudioHandler? override) {
  if (override != null) return override;
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

/// Opens the responsive "Другой источник" picker (bottom sheet on mobile,
/// centered dialog on desktop), allowing the user to replace [track] with an
/// alternative version without resetting My Wave.
Future<Track?> showTrackSourceSwitchSheet(
  BuildContext context,
  Track track, {
  PolyAudioHandler? handler,
  TrackSourceSearchFn? searchFn,
}) async {
  final isCompact = MediaQuery.sizeOf(context).width < 600;
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final sheetBg = isDark ? const Color(0xFF14151A) : const Color(0xFFFFFFFF);
  final borderColor = isDark
      ? Colors.white.withValues(alpha: 0.12)
      : const Color(0xFF111214).withValues(alpha: 0.08);
  final messenger = ScaffoldMessenger.maybeOf(context);

  final Track? picked;
  if (isCompact) {
    picked = await showModalBottomSheet<Track>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black.withValues(alpha: isDark ? 0.62 : 0.34),
      builder: (sheetCtx) => _TrackSourceSheetShell(
        bgColor: sheetBg,
        borderColor: borderColor,
        isBottomSheet: true,
        child: _TrackSourceSwitchBody(
          track: track,
          isBottomSheet: true,
          searchFn: searchFn,
          onCancel: () => Navigator.of(sheetCtx).pop(),
          onPick: (t) => Navigator.of(sheetCtx).pop(t),
        ),
      ),
    );
  } else {
    picked = await showDialog<Track>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: isDark ? 0.62 : 0.34),
      builder: (dialogCtx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: _TrackSourceSheetShell(
            bgColor: sheetBg,
            borderColor: borderColor,
            isBottomSheet: false,
            child: _TrackSourceSwitchBody(
              track: track,
              isBottomSheet: false,
              searchFn: searchFn,
              onCancel: () => Navigator.of(dialogCtx).pop(),
              onPick: (t) => Navigator.of(dialogCtx).pop(t),
            ),
          ),
        ),
      ),
    );
  }

  if (picked == null) return null;

  final h = _resolveAudioHandler(handler);
  if (h != null) {
    try {
      final res = await h.replaceTrackInQueue(
        original: track,
        replacement: picked,
      );
      final srcLabel = searchProviderLabel(picked.source);
      final msg = switch (res) {
        TrackSourceReplaceResult.replacedCurrent =>
          tr('Источник заменён: {s}').replaceAll('{s}', srcLabel),
        TrackSourceReplaceResult.replacedQueued =>
          tr('Источник обновлён в очереди: {s}').replaceAll('{s}', srcLabel),
        TrackSourceReplaceResult.playedStandalone =>
          tr('Воспроизводится из {s}').replaceAll('{s}', srcLabel),
      };
      messenger?.showSnackBar(SnackBar(content: Text(msg)));
    } catch (_) {
      messenger?.showSnackBar(SnackBar(content: Text(tr('Не получилось'))));
    }
  }
  return picked;
}

class _TrackSourceSheetShell extends StatelessWidget {
  const _TrackSourceSheetShell({
    required this.bgColor,
    required this.borderColor,
    required this.isBottomSheet,
    required this.child,
  });

  final Color bgColor;
  final Color borderColor;
  final bool isBottomSheet;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final screenH = MediaQuery.sizeOf(context).height;
    final maxH = math.max(300.0, screenH * 0.84);
    final radius = isBottomSheet
        ? const BorderRadius.vertical(top: Radius.circular(26))
        : BorderRadius.circular(22);

    return ConstrainedBox(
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
    );
  }
}

class _TrackSourceSwitchBody extends StatefulWidget {
  const _TrackSourceSwitchBody({
    required this.track,
    required this.isBottomSheet,
    required this.onCancel,
    required this.onPick,
    this.searchFn,
  });

  final Track track;
  final bool isBottomSheet;
  final VoidCallback onCancel;
  final ValueChanged<Track> onPick;
  final TrackSourceSearchFn? searchFn;

  @override
  State<_TrackSourceSwitchBody> createState() => _TrackSourceSwitchBodyState();
}

class _TrackSourceSwitchBodyState extends State<_TrackSourceSwitchBody> {
  String _filter = 'all';
  bool _loading = true;
  bool _failed = false;
  bool _closing = false;
  List<Track> _results = const <Track>[];
  int _reqSeq = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final seq = ++_reqSeq;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final found = await searchAlternativeTrackSources(
        widget.track,
        searchFn: widget.searchFn,
      );
      if (!mounted || seq != _reqSeq) return;
      setState(() {
        _results = found;
        _loading = false;
        _failed = false;
      });
    } catch (_) {
      if (!mounted || seq != _reqSeq) return;
      setState(() {
        _results = const <Track>[];
        _loading = false;
        _failed = true;
      });
    }
  }

  void _cancel() {
    if (_closing) return;
    _closing = true;
    tick();
    widget.onCancel();
  }

  void _select(Track t) {
    if (_closing) return;
    _closing = true;
    tick();
    widget.onPick(t);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF14151B);
    final muted = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    final hairline = ink.withValues(alpha: isDark ? 0.10 : 0.09);
    final pillBg = ink.withValues(alpha: isDark ? 0.07 : 0.055);
    final currentOpt = _optionForSource(widget.track.source);

    final filtered = _filter == 'all'
        ? _results
        : _results.where((t) => t.source == _filter).toList();

    final filterIds = <String>['all', ...alternativeProvidersForSource(widget.track.source)];

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.escape): _cancel,
      },
      child: Focus(
        autofocus: true,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                22,
                widget.isBottomSheet ? 10 : 18,
                18,
                12,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.isBottomSheet)
                    Center(
                      child: Container(
                        width: 40,
                        height: 4,
                        margin: const EdgeInsets.only(bottom: 14),
                        decoration: BoxDecoration(
                          color: ink.withValues(alpha: isDark ? 0.24 : 0.16),
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                    ),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          tr('Другой источник'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 19.5,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.35,
                            color: ink,
                          ),
                        ),
                      ),
                      if (!widget.isBottomSheet)
                        IconButton(
                          tooltip: tr('Отмена'),
                          visualDensity: VisualDensity.compact,
                          onPressed: _cancel,
                          icon: Icon(Icons.close_rounded, size: 19, color: muted),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      SearchSourceBadge(option: currentOpt, size: 18),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          widget.track.artist.trim().isNotEmpty
                              ? '${widget.track.artist} — ${widget.track.title}'
                              : widget.track.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.6,
                            fontWeight: FontWeight.w500,
                            color: muted,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        tr('Текущий: {s}').replaceAll('{s}', currentOpt.label),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.2,
                          fontWeight: FontWeight.w600,
                          color: ink.withValues(alpha: 0.45),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (var i = 0; i < filterIds.length; i++) ...[
                          if (i > 0) const SizedBox(width: 6),
                          _ProviderFilterChip(
                            id: filterIds[i],
                            selected: _filter == filterIds[i],
                            count: filterIds[i] == 'all'
                                ? _results.length
                                : _results
                                    .where((t) => t.source == filterIds[i])
                                    .length,
                            ink: ink,
                            isDark: isDark,
                            pillBg: pillBg,
                            onTap: () {
                              tick();
                              setState(() => _filter = filterIds[i]);
                            },
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, thickness: 1, color: hairline),
            Flexible(
              child: _loading
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 42),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const PolyLiquidLoader(),
                          const SizedBox(height: 12),
                          Text(
                            tr('Ищем альтернативы…'),
                            style: TextStyle(fontSize: 12.8, color: muted),
                          ),
                        ],
                      ),
                    )
                  : _failed
                      ? Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 24,
                            vertical: 34,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.cloud_off_rounded, size: 30, color: muted),
                              const SizedBox(height: 8),
                              Text(
                                tr('Не получилось — проверь интернет'),
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 13.2, color: muted),
                              ),
                              const SizedBox(height: 12),
                              TextButton(
                                onPressed: () => unawaited(_load()),
                                child: Text(tr('Попробовать снова')),
                              ),
                            ],
                          ),
                        )
                      : filtered.isEmpty
                          ? Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 24,
                                vertical: 34,
                              ),
                              child: Text(
                                tr('Альтернативных версий не найдено'),
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 13.2, color: muted),
                              ),
                            )
                          : ListView.separated(
                              shrinkWrap: true,
                              padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
                              itemCount: filtered.length,
                              separatorBuilder: (_, _) => const SizedBox(height: 2),
                              itemBuilder: (context, idx) {
                                final cand = filtered[idx];
                                final opt = _optionForSource(cand.source);
                                final dur = _fmtDur(cand.durationSec);
                                return Material(
                                  color: Colors.transparent,
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(12),
                                    onTap: () => _select(cand),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 8,
                                      ),
                                      child: Row(
                                        children: [
                                          ClipRRect(
                                            borderRadius: BorderRadius.circular(8),
                                            child: SizedBox.square(
                                              dimension: 42,
                                              child: (cand.artwork != null &&
                                                      cand.artwork!.isNotEmpty)
                                                  ? artImage(cand.artwork!, size: 42)
                                                  : ColoredBox(
                                                      color: pillBg,
                                                      child: Icon(
                                                        Icons.music_note_rounded,
                                                        size: 19,
                                                        color: muted,
                                                      ),
                                                    ),
                                            ),
                                          ),
                                          const SizedBox(width: 11),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Text(
                                                  cand.title,
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 13.8,
                                                    fontWeight: FontWeight.w600,
                                                    color: ink,
                                                  ),
                                                ),
                                                const SizedBox(height: 2),
                                                Text(
                                                  dur.isNotEmpty
                                                      ? '${cand.artist} · $dur'
                                                      : cand.artist,
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 12.1,
                                                    color: muted,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 4,
                                            ),
                                            decoration: BoxDecoration(
                                              color: pillBg,
                                              borderRadius:
                                                  BorderRadius.circular(999),
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                SearchSourceBadge(
                                                  option: opt,
                                                  size: 16,
                                                ),
                                                const SizedBox(width: 5),
                                                Text(
                                                  opt.label,
                                                  style: TextStyle(
                                                    fontSize: 11.2,
                                                    fontWeight: FontWeight.w600,
                                                    color: ink.withValues(
                                                      alpha: 0.84,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ProviderFilterChip extends StatelessWidget {
  const _ProviderFilterChip({
    required this.id,
    required this.selected,
    required this.count,
    required this.ink,
    required this.isDark,
    required this.pillBg,
    required this.onTap,
  });

  final String id;
  final bool selected;
  final int count;
  final Color ink;
  final bool isDark;
  final Color pillBg;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final label = id == 'all'
        ? (appLang.value == 'en' ? 'All' : 'Все')
        : searchProviderLabel(id);
    final bg = selected ? ink : pillBg;
    final fg = selected
        ? (isDark ? const Color(0xFF0A0B0E) : Colors.white)
        : ink.withValues(alpha: 0.80);

    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (id != 'all') ...[
                SearchSourceBadge(option: _optionForSource(id), size: 15),
                const SizedBox(width: 5),
              ],
              Text(
                count > 0 ? '$label · $count' : label,
                style: TextStyle(
                  fontSize: 11.8,
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

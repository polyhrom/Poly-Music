// Desktop «Моя неделя» view matching `V.week` in `server/src/desktop/views.js`:
// borderless silk-wave hero stage (Artist of Week + Catmull-Rom rhythm canvas)
// and 2-column Top Tracks of the Week chart.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import '../poly_liquid_loader.dart' show PolyLiquidLoader;

import '../ambient_pulse.dart' show AmbientPulse;
import '../anim_settings.dart'
    show AnimationQuality, animQuality, isReducedMotion;
import '../art.dart';
import '../artist_page.dart';
import '../artist_avatars.dart' show lookupArtistAvatar;
import '../flow_surface.dart' show FlowTextVeil;
import '../history.dart';
import '../i18n.dart';
import '../main.dart' show audio;
import '../player_extras.dart' show favoritesVersion;
import '../profile_rhythm_widget.dart' show ProfileWeeklyRhythm;
import '../settings_page.dart' show tick;
import '../smart_wave.dart' show toggleTrackFavoriteWithWave;
import '../src/rust/api/core.dart';
import '../src/rust/api/library.dart';
import '../week_page.dart' show showDesktopWeekShareDialog;
import 'desktop_motion.dart'
    show DesktopCascadeItem, DesktopSmoothEllipticalGlow, DesktopSmoothVignette;
import 'desktop_theme_tokens.dart' show DesktopNavController, DesktopTokens;

class DesktopWeekView extends StatefulWidget {
  const DesktopWeekView({super.key, required this.nav});

  final DesktopNavController nav;

  @override
  State<DesktopWeekView> createState() => _DesktopWeekViewState();
}

/// Clears static desktop week summary cache on sign-out or account switch.
void resetDesktopWeekMemoryCache() {
  _DesktopWeekViewState._cached = null;
}

class _DesktopWeekViewState extends State<DesktopWeekView> {
  static WeekData? _cached;

  WeekData? _data = _cached;
  bool _loading = _cached == null;
  String? _artistAvatar;
  Set<String> _likedKeys = const {};
  String? _playingUrl;
  bool _isPlaying = false;
  final ScrollController _scrollCtrl = ScrollController();
  final ValueNotifier<bool> _rhythmVisible = ValueNotifier<bool>(true);
  late String _lastSearchQuery = widget.nav.searchQuery;
  StreamSubscription? _mediaSub;
  StreamSubscription? _playSub;

  void _onWeekScroll() {
    if (!_scrollCtrl.hasClients) return;
    final visible = _scrollCtrl.offset < 340.0;
    if (_rhythmVisible.value != visible) {
      _rhythmVisible.value = visible;
    }
  }

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_onWeekScroll);
    widget.nav.addListener(_onNavChanged);
    historyVersion.addListener(_load);
    favoritesVersion.addListener(_loadLikes);
    _syncAudio();
    _hookAudio();
    unawaited(_load());
    unawaited(_loadLikes());
  }

  @override
  void didUpdateWidget(covariant DesktopWeekView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.nav != widget.nav) {
      oldWidget.nav.removeListener(_onNavChanged);
      _lastSearchQuery = widget.nav.searchQuery;
      widget.nav.addListener(_onNavChanged);
    }
  }

  @override
  void dispose() {
    _scrollCtrl.removeListener(_onWeekScroll);
    _scrollCtrl.dispose();
    _rhythmVisible.dispose();
    widget.nav.removeListener(_onNavChanged);
    historyVersion.removeListener(_load);
    favoritesVersion.removeListener(_loadLikes);
    _mediaSub?.cancel();
    _playSub?.cancel();
    super.dispose();
  }

  void _onNavChanged() {
    final next = widget.nav.searchQuery;
    if (next == _lastSearchQuery) return;
    _lastSearchQuery = next;
    if (mounted) setState(() {});
  }

  void _syncAudio() {
    try {
      _playingUrl = audio.current?.url;
      _isPlaying = audio.player.playing;
    } catch (_) {}
  }

  void _hookAudio() {
    try {
      _mediaSub = audio.mediaItem.listen((_) {
        if (mounted) setState(_syncAudio);
      });
      _playSub = audio.player.playingStream.listen((_) {
        if (mounted) setState(_syncAudio);
      });
    } catch (_) {}
  }

  Future<void> _load() async {
    try {
      final d = await weekSummary();
      _cached = d;
      if (!mounted) return;
      setState(() {
        _data = d;
        _loading = false;
      });
      if (d.topArtist != null) {
        final av = await lookupArtistAvatar(d.topArtist!.$1).catchError((_) => null);
        if (mounted && av != null && av.isNotEmpty) {
          setState(() => _artistAvatar = av);
        }
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _loadLikes() async {
    try {
      final favs = await favorites();
      if (!mounted) return;
      setState(() {
        _likedKeys = {for (final t in favs) '${t.source}:${t.id}'};
      });
    } catch (_) {}
  }

  Future<void> _toggleFav(Track t) async {
    tick();
    final key = '${t.source}:${t.id}';
    final was = _likedKeys.contains(key);
    setState(() {
      final next = Set<String>.of(_likedKeys);
      was ? next.remove(key) : next.add(key);
      _likedKeys = next;
    });
    try {
      await toggleTrackFavoriteWithWave(t);
      favoritesVersion.value++;
    } catch (_) {
      if (mounted) {
        setState(() {
          final next = Set<String>.of(_likedKeys);
          was ? next.add(key) : next.remove(key);
          _likedKeys = next;
        });
      }
    }
  }

  String _rangeLabel(DateTime from, DateTime to) {
    final ru = appLang.value == 'ru';
    const ruM = ['янв', 'фев', 'мар', 'апр', 'май', 'июн', 'июл', 'авг', 'сен', 'окт', 'ноя', 'дек'];
    const enM = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    if (ru) {
      return '${from.day} ${ruM[from.month - 1]} — ${to.day} ${ruM[to.month - 1]}';
    }
    return '${enM[from.month - 1]} ${from.day} — ${enM[to.month - 1]} ${to.day}';
  }

  String _fmtMin(int m) {
    if (m < 1) return '—';
    final h = m ~/ 60;
    final rm = m % 60;
    if (h > 0) return rm > 0 ? '$h ч $rm мин' : '$h ч';
    return '$rm мин';
  }

  String _fmtDiff(int dm) {
    final sign = dm >= 0 ? '+' : '−';
    final a = dm.abs();
    if (a < 60) return '$sign$a мин';
    final h = a ~/ 60;
    final rm = a % 60;
    return rm > 0 ? '$sign$h ч $rm мин' : '$sign$h ч';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context);

    if (_loading) {
      return const Center(child: PolyLiquidLoader());
    }

    final d = _data;
    if (d == null || d.plays == 0) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: FlowTextVeil(
            padX: 28,
            padY: 16,
            alignment: Alignment.center,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.insights_rounded, size: 48, color: cs.onSurfaceVariant),
                const SizedBox(height: 12),
                Text(
                  tr('Твоя неделя'),
                  style: t.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 6),
                Text(
                  tr('Нет данных за эту неделю'),
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.105);

    final totalMin = (d.hours * 60).floor();
    final diffMin = ((d.hours - d.prevHours) * 60).floor();
    final dayLabels = [
      for (var i = 0; i < 7; i++)
        const ['Вс', 'Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб'][
            d.from.add(Duration(days: i)).weekday % 7],
    ];
    final dayMins = [for (final h in d.days) h * 60.0];
    final maxMin = dayMins.fold<double>(0, math.max);
    final usePlays = maxMin < 0.5;
    final rawVals = usePlays
        ? [for (final p in d.dayPlays) p.toDouble()]
        : dayMins;
    var peakIdx = 0;
    for (var i = 1; i < 7; i++) {
      if (rawVals[i] > rawVals[peakIdx]) peakIdx = i;
    }

    // Reorder 7-day rolling window into Mon(0)..Sun(6) for ProfileWeeklyRhythm polar radar.
    final monToSunDays = List<double>.filled(7, 0.0);
    for (var i = 0; i < 7 && i < d.days.length; i++) {
      final wd = d.from.add(Duration(days: i)).weekday;
      monToSunDays[wd - 1] = d.days[i];
    }

    final qLower = widget.nav.searchQuery.trim().toLowerCase();
    final topEntries = [
      for (var i = 0; i < d.topTracks.length; i++)
        if (qLower.isEmpty ||
            d.topTracks[i].$1.title.toLowerCase().contains(qLower) ||
            d.topTracks[i].$1.artist.toLowerCase().contains(qLower))
          (d.topTracks[i].$1, d.topTracks[i].$2, i),
    ];
    final allTopTracks = [for (final x in d.topTracks) x.$1];
    final maxPlays = d.topTracks.isNotEmpty
        ? math.max(1, d.topTracks.first.$2)
        : 1;
    final peakDayLabel = dayLabels[peakIdx];
    final peakMin = dayMins[peakIdx].round();
    final peakPlays = d.dayPlays[peakIdx];

    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth.isFinite ? constraints.maxWidth : 900.0;
        final compact = w < 720;
        final hPad = compact ? 22.0 : 34.0;
        final singleCol = w < 820;

        final shareBtn = Material(
          color: isDark
              ? const Color(0xFF08080A)
              : const Color(0xFF111214).withValues(alpha: 0.055),
          borderRadius: BorderRadius.circular(10),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () {
              tick();
              showDesktopWeekShareDialog(context, initialData: d);
            },
            borderRadius: BorderRadius.circular(10),
            child: Container(
              height: 33,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.12)
                      : const Color(0xFF111214).withValues(alpha: 0.09),
                  width: 1,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.ios_share_rounded, size: 14.5, color: ink2),
                  const SizedBox(width: 7),
                  Text(
                    tr('Поделиться'),
                    style: TextStyle(
                      fontSize: 12.2,
                      fontWeight: FontWeight.w600,
                      color: ink,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

        final leftStage = _buildEditorialLeftStage(
          context,
          d: d,
          totalMin: totalMin,
          diffMin: diffMin,
          peakDayLabel: peakDayLabel,
          peakMin: peakMin,
          ink: ink,
          ink2: ink2,
          ink3: ink3,
          hairline: hairline,
          isDark: isDark,
        );

        final rightRadar = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Text(
                  tr('Ритм').toUpperCase(),
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.25,
                    color: ink3,
                  ),
                ),
                const Spacer(),
                Text(
                  '${peakDayLabel.toUpperCase()} · $peakPlays ${plural(peakPlays, 'трек', 'трека', 'треков', 'track', 'tracks').toUpperCase()}',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.0,
                    color: ink,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            ProfileWeeklyRhythm(
              days: monToSunDays,
              playsCount: d.plays,
              radarOnly: true,
            ),
          ],
        );

        return SingleChildScrollView(
          controller: _scrollCtrl,
          padding: EdgeInsets.fromLTRB(hPad, 18, hPad, 40),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Editorial header
              DesktopCascadeItem(
                index: 0,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '03 · WEEKLY REPORT · ${_rangeLabel(d.from, d.to).toUpperCase()}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 1.35,
                              color: ink3,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            tr('Твоя неделя'),
                            style: TextStyle(
                              fontSize: compact ? 26 : 32,
                              height: 1.06,
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.9,
                              color: ink,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    shareBtn,
                  ],
                ),
              ),
              const SizedBox(height: 22),

              // Asymmetric 2-column hero stage (Artist + KPIs | Liquid Thermal Polar Radar)
              DesktopCascadeItem(
                index: 1,
                child: Container(
                  padding: const EdgeInsets.only(bottom: 22),
                  decoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: hairline, width: 1)),
                  ),
                  child: singleCol
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            leftStage,
                            const SizedBox(height: 22),
                            rightRadar,
                          ],
                        )
                      : Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Expanded(flex: 12, child: leftStage),
                            const SizedBox(width: 32),
                            Expanded(flex: 9, child: rightRadar),
                          ],
                        ),
                ),
              ),

              if (d.topTracks.isNotEmpty) ...[
                const SizedBox(height: 22),
                DesktopCascadeItem(
                  index: 2,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Expanded(
                        child: Text(
                          tr('Топ недели'),
                          style: TextStyle(
                            fontSize: 16.5,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.3,
                            color: ink,
                          ),
                        ),
                      ),
                      Text(
                        tr('По числу прослушиваний').toUpperCase(),
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 1.15,
                          color: ink3,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                if (topEntries.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 32),
                    child: Center(
                      child: Text(
                        'Ничего не найдено по запросу «${widget.nav.searchQuery.trim()}»',
                        style: TextStyle(color: ink2),
                      ),
                    ),
                  )
                else
                  LayoutBuilder(
                    builder: (context, c) {
                      Widget rowFor((Track, int, int) item) {
                        final (trk, cnt, origIdx) = item;
                        final isCur =
                            _playingUrl != null && _playingUrl == trk.url;
                        final row = _WeekChartRow(
                          rank: origIdx + 1,
                          track: trk,
                          playsCount: cnt,
                          maxPlays: maxPlays,
                          isCurrent: isCur,
                          isPlaying: isCur && _isPlaying,
                          isLiked:
                              _likedKeys.contains('${trk.source}:${trk.id}'),
                          onPlay: () {
                            tick();
                            audio.playList(allTopTracks, origIdx);
                          },
                          onToggleLike: () => _toggleFav(trk),
                          onArtistTap: () => openArtist(context, trk),
                          onMore: () => showTrackMenu(context, trk),
                        );
                        return origIdx < 12
                            ? DesktopCascadeItem(index: 3 + origIdx, child: row)
                            : row;
                      }

                      final cols = c.maxWidth >= 1340 && topEntries.length >= 9
                          ? 3
                          : (c.maxWidth >= 700 && topEntries.length >= 4
                              ? 2
                              : 1);
                      if (cols == 1) {
                        return Column(
                          children: [for (final e in topEntries) rowFor(e)],
                        );
                      }
                      final perCol = (topEntries.length / cols).ceil();
                      return Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (var col = 0; col < cols; col++) ...[
                            if (col > 0) const SizedBox(width: 28),
                            Expanded(
                              child: Column(
                                children: [
                                  for (final e in topEntries
                                      .skip(col * perCol)
                                      .take(perCol))
                                    rowFor(e),
                                ],
                              ),
                            ),
                          ],
                        ],
                      );
                    },
                  ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildEditorialLeftStage(
    BuildContext context, {
    required WeekData d,
    required int totalMin,
    required int diffMin,
    required String peakDayLabel,
    required int peakMin,
    required Color ink,
    required Color ink2,
    required Color ink3,
    required Color hairline,
    required bool isDark,
  }) {
    final topArtist = d.topArtist;
    final deltaColor = diffMin >= 0
        ? (isDark ? const Color(0xFF5ED38D) : const Color(0xFF198754))
        : const Color(0xFFE25C5C);

    final kpiStrip = Container(
      padding: const EdgeInsets.only(top: 16),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: hairline, width: 1)),
      ),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(right: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: _fmtMin(totalMin),
                            style: TextStyle(
                              fontSize: 21,
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.6,
                              color: ink,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                          if (diffMin != 0)
                            TextSpan(
                              text: ' ${_fmtDiff(diffMin)}',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                                color: deltaColor,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      tr('Время').toUpperCase(),
                      style: TextStyle(
                        fontSize: 9.8,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 1.0,
                        color: ink3,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            VerticalDivider(width: 1, thickness: 1, color: hairline),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${d.plays}',
                      style: TextStyle(
                        fontSize: 21,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.6,
                        color: ink,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      plural(
                        d.plays,
                        'трек',
                        'трека',
                        'треков',
                        'track',
                        'tracks',
                      ).toUpperCase(),
                      style: TextStyle(
                        fontSize: 9.8,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 1.0,
                        color: ink3,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            VerticalDivider(width: 1, thickness: 1, color: hairline),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(left: 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      peakDayLabel,
                      style: TextStyle(
                        fontSize: 21,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.6,
                        color: ink,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${tr('Пик').toUpperCase()} · ${_fmtMin(peakMin).toUpperCase()}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 9.8,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.9,
                        color: ink3,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (topArtist != null) ...[
          Row(
            children: [
              _ArtistTiltCover(
                avatarUrl: _artistAvatar,
                onTap: () => _openTopArtist(context, d, topArtist.$1),
              ),
              const SizedBox(width: 18),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      tr('Артист недели').toUpperCase(),
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 1.25,
                        color: ink3,
                      ),
                    ),
                    const SizedBox(height: 4),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => _openTopArtist(context, d, topArtist.$1),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              topArtist.$1,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 28,
                                height: 1.08,
                                fontWeight: FontWeight.w800,
                                letterSpacing: -0.9,
                                color: ink,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Icon(
                            Icons.north_east_rounded,
                            size: 18,
                            color: ink2,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${topArtist.$2} ${tr('у артиста')} · #1',
                      style: TextStyle(fontSize: 12.4, color: ink2),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
        ],
        kpiStrip,
      ],
    );
  }

  void _openTopArtist(BuildContext context, WeekData d, String name) {
    tick();
    for (final (trk, _) in d.topTracks) {
      if (trk.artist == name) {
        openArtist(context, trk);
        return;
      }
    }
    widget.nav.openArtistView(name, source: 'soundcloud');
  }

  Widget _buildLeftStage(
    BuildContext context, {
    required WeekData d,
    required int totalMin,
    required int diffMin,
  }) {
    final cs = Theme.of(context).colorScheme;
    final topArtist = d.topArtist;

    final kpis = Wrap(
      spacing: 10,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: _fmtMin(totalMin),
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w800,
                  color: cs.onSurface,
                ),
              ),
              TextSpan(
                text: '  ${_fmtDiff(diffMin)}',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: cs.primary,
                ),
              ),
            ],
          ),
        ),
        Text('·', style: TextStyle(color: cs.outline)),
        Text.rich(
          TextSpan(
            style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
            children: [
              TextSpan(
                text: '${d.plays} ',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w800,
                  color: cs.onSurface,
                ),
              ),
              TextSpan(
                text: plural(d.plays, 'трек', 'трека', 'треков', 'track', 'tracks'),
              ),
            ],
          ),
        ),
        if (topArtist != null) ...[
          Text('·', style: TextStyle(color: cs.outline)),
          Text.rich(
            TextSpan(
              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
              children: [
                TextSpan(
                  text: '${topArtist.$2} ',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                    color: cs.onSurface,
                  ),
                ),
                TextSpan(text: tr('у артиста')),
              ],
            ),
          ),
        ],
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: FlowTextVeil(
                padX: 26,
                padY: 14,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      tr('Твоя неделя'),
                      style: TextStyle(
                        fontSize: 32,
                        height: 1.08,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.9,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _rangeLabel(d.from, d.to),
                      style: TextStyle(
                        fontSize: 13,
                        color: cs.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            IconButton.filledTonal(
              tooltip: tr('Поделиться'),
              onPressed: () {
                tick();
                showDesktopWeekShareDialog(context, initialData: d);
              },
              icon: const Icon(Icons.ios_share_rounded, size: 19),
            ),
          ],
        ),
        const SizedBox(height: 16),
        if (topArtist != null)
          Row(
            children: [
              _ArtistTiltCover(
                avatarUrl: _artistAvatar,
                onTap: () => _openTopArtist(context, d, topArtist.$1),
              ),
              const SizedBox(width: 18),
              Expanded(
                child: FlowTextVeil(
                  padX: 28,
                  padY: 16,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tr('Артист недели').toUpperCase(),
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.9,
                          color: cs.primary,
                        ),
                      ),
                      const SizedBox(height: 3),
                      InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: () => _openTopArtist(context, d, topArtist.$1),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                topArtist.$1,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 28,
                                  height: 1.12,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -0.8,
                                  color: cs.onSurface,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Icon(
                              Icons.north_east_rounded,
                              size: 18,
                              color: cs.onSurfaceVariant,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      kpis,
                    ],
                  ),
                ),
              ),
            ],
          )
        else
          FlowTextVeil(padX: 24, padY: 12, child: kpis),
      ],
    );
  }
}

class _ArtistTiltCover extends StatefulWidget {
  const _ArtistTiltCover({required this.avatarUrl, required this.onTap});

  final String? avatarUrl;
  final VoidCallback onTap;

  @override
  State<_ArtistTiltCover> createState() => _ArtistTiltCoverState();
}

class _ArtistTiltCoverState extends State<_ArtistTiltCover> {
  double _rx = 0;
  double _ry = 0;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final hasArt = widget.avatarUrl != null && widget.avatarUrl!.isNotEmpty;
    final radius = BorderRadius.circular(10);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onHover: (e) {
        final nx = (e.localPosition.dx / 84.0 * 2 - 1).clamp(-1.0, 1.0);
        final ny = (e.localPosition.dy / 84.0 * 2 - 1).clamp(-1.0, 1.0);
        setState(() {
          _rx = -ny * 0.08;
          _ry = nx * 0.08;
        });
      },
      onExit: (_) => setState(() {
        _rx = 0;
        _ry = 0;
      }),
      child: GestureDetector(
        onTap: widget.onTap,
        child: TweenAnimationBuilder<Matrix4>(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
          tween: Matrix4Tween(
            begin: Matrix4.identity(),
            end: Matrix4.identity()
              ..setEntry(3, 2, 0.002)
              ..rotateX(_rx)
              ..rotateY(_ry),
          ),
          builder: (context, m, child) => Transform(
            transform: m,
            alignment: Alignment.center,
            child: child,
          ),
          child: SizedBox.square(
            dimension: 84,
            child: Container(
              decoration: BoxDecoration(
                color: ink.withValues(alpha: isDark ? 0.08 : 0.07),
                borderRadius: radius,
              ),
              foregroundDecoration: BoxDecoration(
                borderRadius: radius,
                border: Border.all(
                  color: ink.withValues(alpha: isDark ? 0.12 : 0.10),
                  width: 1.0,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: ClipRRect(
                borderRadius: radius,
                child: hasArt
                    ? SizedBox.expand(
                        child: artImage(widget.avatarUrl!, size: 96),
                      )
                    : Center(
                        child: Icon(
                          Icons.person_rounded,
                          size: 36,
                          color: ink.withValues(alpha: 0.54),
                        ),
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WeekRhythmWidget extends StatefulWidget {
  const _WeekRhythmWidget({
    required this.dayLabels,
    required this.dayMins,
    required this.dayPlays,
    required this.usePlays,
    required this.peakIdx,
    required this.anyPlaying,
    this.visibleListenable,
  });

  final List<String> dayLabels;
  final List<double> dayMins;
  final List<int> dayPlays;
  final bool usePlays;
  final int peakIdx;
  final bool anyPlaying;
  final ValueListenable<bool>? visibleListenable;

  @override
  State<_WeekRhythmWidget> createState() => _WeekRhythmWidgetState();
}

class _WeekRhythmWidgetState extends State<_WeekRhythmWidget> {
  final ValueNotifier<double> _phase = ValueNotifier<double>(0.0);
  final ValueNotifier<double> _energy = ValueNotifier<double>(1.0);
  late final Listenable _repaint = Listenable.merge([_phase, _energy]);
  int? _hoverIdx;
  bool _subscribed = false;
  bool _subscribedHighRate = false;

  @override
  void initState() {
    super.initState();
    _energy.value = widget.anyPlaying ? 1.32 : 1.0;
    animQuality.addListener(_onExternalChange);
    widget.visibleListenable?.addListener(_onExternalChange);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant _WeekRhythmWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visibleListenable != widget.visibleListenable) {
      oldWidget.visibleListenable?.removeListener(_onExternalChange);
      widget.visibleListenable?.addListener(_onExternalChange);
    }
    _syncTicker();
  }

  @override
  void dispose() {
    animQuality.removeListener(_onExternalChange);
    widget.visibleListenable?.removeListener(_onExternalChange);
    _unsubscribe();
    _phase.dispose();
    _energy.dispose();
    super.dispose();
  }

  void _onExternalChange() {
    if (mounted) _syncTicker();
  }

  void _unsubscribe() {
    if (!_subscribed) return;
    _subscribed = false;
    AmbientPulse.instance.unsubscribe(_onPulse);
  }

  void _onPulse() {
    if (!mounted) {
      _unsubscribe();
      return;
    }
    final dt = AmbientPulse.instance.lastDtSec;
    const targetE = 1.32;
    _energy.value += (targetE - _energy.value) * math.min(1.0, dt * 4.5);
    _phase.value += dt;
  }

  void _syncTicker() {
    final visible = widget.visibleListenable?.value ?? true;
    final disabled = AmbientPulse.isWidgetTest ||
        animQuality.value == AnimationQuality.off ||
        !visible ||
        MediaQuery.disableAnimationsOf(context) ||
        !TickerMode.valuesOf(context).enabled;
    if (disabled || !widget.anyPlaying) {
      _unsubscribe();
      _energy.value = 1.0;
      return;
    }
    final wantHighRate = !isReducedMotion;
    if (_subscribed && _subscribedHighRate != wantHighRate) {
      _unsubscribe();
    }
    if (!_subscribed) {
      _subscribed = true;
      _subscribedHighRate = wantHighRate;
      AmbientPulse.instance.subscribe(_onPulse, highRate: wantHighRate);
    }
  }

  String _fmtDayMin(double mins, int plays) {
    final m = mins.round();
    if (m >= 60) {
      final h = m ~/ 60;
      final rm = m % 60;
      return rm > 0 ? '$h ч $rm мин' : '$h ч';
    }
    if (m >= 1) return '$m мин';
    return plays > 0 ? '< 1 мин' : '0 мин';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final idx = _hoverIdx ?? widget.peakIdx;
    final lbl = widget.dayLabels[idx];
    final mins = widget.dayMins[idx];
    final trk = widget.dayPlays[idx];
    final timeStr = _fmtDayMin(mins, trk);
    final trStr = '$trk ${plural(trk, 'трек', 'трека', 'треков', 'track', 'tracks')}';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            FlowTextVeil(
              padX: 18,
              padY: 8,
              child: Text(
                tr('Ритм прослушиваний'),
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
            const Spacer(),
            FlowTextVeil(
              padX: 18,
              padY: 8,
              alignment: AlignmentDirectional.centerEnd,
              child: Text(
                _hoverIdx == null
                    ? '${tr('Пик')} · $lbl, $timeStr · $trStr'
                    : '$lbl · $timeStr · $trStr',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: (_hoverIdx == null || idx == widget.peakIdx)
                      ? cs.primary
                      : cs.onSurface,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        MouseRegion(
          cursor: SystemMouseCursors.precise,
          onHover: (e) {
            final box = context.findRenderObject() as RenderBox?;
            final w = box?.size.width ?? 1.0;
            final next = ((e.localPosition.dx / w) * 7).floor().clamp(0, 6);
            if (_hoverIdx != next) setState(() => _hoverIdx = next);
          },
          onExit: (_) => setState(() => _hoverIdx = null),
          child: SizedBox(
            height: 92,
            child: RepaintBoundary(
              child: CustomPaint(
                painter: _WeekRhythmPainter(
                  rawVals: widget.usePlays
                      ? [for (final p in widget.dayPlays) p.toDouble()]
                      : widget.dayMins,
                  peakIdx: widget.peakIdx,
                  hoverIdx: _hoverIdx,
                  tSecNotifier: _phase,
                  energyNotifier: _energy,
                  repaint: _repaint,
                  primary: cs.primary,
                  ringColor: cs.surface,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 4),
        Row(
          children: [
            for (var i = 0; i < 7; i++)
              Expanded(
                child: FlowTextVeil(
                  padX: 12,
                  padY: 6,
                  alignment: Alignment.center,
                  child: Text(
                    widget.dayLabels[i],
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: _hoverIdx == i
                          ? FontWeight.w800
                          : (i == widget.peakIdx
                              ? FontWeight.w700
                              : FontWeight.w500),
                      color: _hoverIdx == i
                          ? cs.onSurface
                          : (i == widget.peakIdx
                              ? cs.primary
                              : cs.onSurfaceVariant),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

class _WeekRhythmPainter extends CustomPainter {
  _WeekRhythmPainter({
    required this.rawVals,
    required this.peakIdx,
    required this.hoverIdx,
    required this.tSecNotifier,
    required this.energyNotifier,
    required Listenable repaint,
    required this.primary,
    required this.ringColor,
  }) : super(repaint: repaint);

  final List<double> rawVals;
  final int peakIdx;
  final int? hoverIdx;
  final ValueNotifier<double> tSecNotifier;
  final ValueNotifier<double> energyNotifier;
  final Color primary;
  final Color ringColor;

  static double _catmull(List<double> vals, double u) {
    final n = vals.length;
    final clamped = u.clamp(0.0, (n - 1).toDouble());
    final i = math.min(n - 2, clamped.floor());
    final t = clamped - i;
    final p0 = vals[math.max(0, i - 1)];
    final p1 = vals[i];
    final p2 = vals[i + 1];
    final p3 = vals[math.min(n - 1, i + 2)];
    final t2 = t * t;
    final t3 = t2 * t;
    return 0.5 *
        ((2 * p1) +
            (-p0 + p2) * t +
            (2 * p0 - 5 * p1 + 4 * p2 - p3) * t2 +
            (-p0 + 3 * p1 - 3 * p2 + p3) * t3);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    if (w <= 0 || h <= 0 || rawVals.length < 7) return;

    final tSec = tSecNotifier.value;
    final energy = energyNotifier.value;
    final baseY = h - 14.0;
    const topPad = 16.0;
    final maxH = baseY - topPad;
    final dayX = [for (var i = 0; i < 7; i++) (w / 14.0) + (i * w / 7.0)];
    final maxVal = math.max(1.0, rawVals.fold<double>(0.0, math.max));
    final normVals = [for (final v in rawVals) (v / maxVal) * maxH];
    final xStart = dayX.first;
    final xSpan = dayX.last - xStart;

    double evalY(double u) =>
        baseY - _catmull(normVals, u).clamp(1.5, maxH + 3.0);

    // Subtle baseline
    canvas.drawLine(
      Offset(xStart - 10, baseY),
      Offset(dayX.last + 10, baseY),
      Paint()
        ..shader = LinearGradient(
          colors: [
            Colors.transparent,
            Colors.white.withValues(alpha: 0.09),
            Colors.white.withValues(alpha: 0.09),
            Colors.transparent,
          ],
          stops: const [0.0, 0.08, 0.92, 1.0],
        ).createShader(Rect.fromLTWH(xStart - 10, baseY, xSpan + 20, 1))
        ..strokeWidth = 1.0,
    );

    const steps = 110;
    final pts = <Offset>[];
    for (var k = 0; k <= steps; k++) {
      final frac = k / steps;
      pts.add(Offset(xStart + frac * xSpan, evalY(frac * 6.0)));
    }

    // Two harmonic silk ribbons around the spline
    final hsl = HSLColor.fromColor(primary);
    final secondary = hsl.withHue((hsl.hue + 26) % 360).toColor();
    final ribbons = [
      (col: primary, alpha: 0.28, w: 1.5, amp: 5.2, freq: 2.3, speed: 1.85, phase: 0.0),
      (col: secondary, alpha: 0.24, w: 1.3, amp: 4.2, freq: 3.1, speed: 2.45, phase: 2.1),
    ];
    for (final rb in ribbons) {
      final p = Path();
      for (var k = 0; k < pts.length; k++) {
        final frac = k / steps;
        final env = math.sin(math.pi * frac);
        final dy = math.sin(frac * math.pi * rb.freq - tSec * rb.speed + rb.phase) *
            rb.amp *
            env *
            energy;
        final py = math.min(baseY - 1, pts[k].dy + dy);
        if (k == 0) {
          p.moveTo(pts[k].dx, py);
        } else {
          p.lineTo(pts[k].dx, py);
        }
      }
      canvas.drawPath(
        p,
        Paint()
          ..color = rb.col.withValues(alpha: rb.alpha)
          ..style = PaintingStyle.stroke
          ..strokeWidth = rb.w
          ..strokeCap = StrokeCap.round,
      );
    }

    // Area fill + primary spline
    final areaPath = Path()..moveTo(pts.first.dx, baseY);
    final splinePath = Path();
    for (var k = 0; k < pts.length; k++) {
      areaPath.lineTo(pts[k].dx, pts[k].dy);
      if (k == 0) {
        splinePath.moveTo(pts[k].dx, pts[k].dy);
      } else {
        splinePath.lineTo(pts[k].dx, pts[k].dy);
      }
    }
    areaPath
      ..lineTo(pts.last.dx, baseY)
      ..close();

    canvas.drawPath(
      areaPath,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            primary.withValues(alpha: 0.30),
            primary.withValues(alpha: 0.04),
            Colors.transparent,
          ],
          stops: const [0.0, 0.8, 1.0],
        ).createShader(Rect.fromLTWH(xStart, topPad, xSpan, maxH)),
    );

    canvas.drawPath(
      splinePath,
      Paint()
        ..color = primary.withValues(alpha: 0.94)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5
        ..strokeCap = StrokeCap.round,
    );

    // Day dots & pulsing peak halo
    for (var i = 0; i < 7; i++) {
      final center = Offset(dayX[i], evalY(i.toDouble()));
      if (i == peakIdx) {
        final pulse = 0.5 + 0.5 * math.sin(tSec * 2.8);
        canvas.drawCircle(
          center,
          8.0 + pulse * 5.0,
          Paint()..color = primary.withValues(alpha: 0.16 + pulse * 0.12),
        );
        canvas.drawCircle(center, 4.8, Paint()..color = primary);
        canvas.drawCircle(
          center,
          4.8,
          Paint()
            ..color = ringColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.0,
        );
      } else {
        canvas.drawCircle(
          center,
          2.6,
          Paint()..color = primary.withValues(alpha: 0.56),
        );
      }
    }

    // Hover indicator line & orb
    if (hoverIdx != null) {
      final hx = dayX[hoverIdx!];
      final hy = evalY(hoverIdx!.toDouble());
      canvas.drawLine(
        Offset(hx, topPad - 4),
        Offset(hx, baseY),
        Paint()
          ..color = Colors.white.withValues(alpha: 0.28)
          ..strokeWidth = 1.0,
      );
      canvas.drawCircle(Offset(hx, hy), 9.0, Paint()..color = primary.withValues(alpha: 0.28));
      canvas.drawCircle(Offset(hx, hy), 4.8, Paint()..color = Colors.white);
      canvas.drawCircle(
        Offset(hx, hy),
        4.8,
        Paint()
          ..color = primary
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _WeekRhythmPainter oldDelegate) =>
      oldDelegate.tSecNotifier != tSecNotifier ||
      oldDelegate.energyNotifier != energyNotifier ||
      oldDelegate.hoverIdx != hoverIdx ||
      oldDelegate.peakIdx != peakIdx ||
      oldDelegate.primary != primary;
}

class _WeekChartRow extends StatefulWidget {
  const _WeekChartRow({
    required this.rank,
    required this.track,
    required this.playsCount,
    this.maxPlays = 1,
    required this.isCurrent,
    required this.isPlaying,
    required this.isLiked,
    required this.onPlay,
    required this.onToggleLike,
    required this.onArtistTap,
    required this.onMore,
  });

  final int rank;
  final Track track;
  final int playsCount;
  final int maxPlays;
  final bool isCurrent;
  final bool isPlaying;
  final bool isLiked;
  final VoidCallback onPlay;
  final VoidCallback onToggleLike;
  final VoidCallback onArtistTap;
  final VoidCallback onMore;

  @override
  State<_WeekChartRow> createState() => _WeekChartRowState();
}

class _WeekChartRowState extends State<_WeekChartRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.42);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.10);
    final t = widget.track;
    final hasArt = t.artwork != null && t.artwork!.isNotEmpty;
    final frac = (widget.playsCount / math.max(1, widget.maxPlays))
        .clamp(0.08, 1.0);
    final bg = widget.isCurrent
        ? ink.withValues(alpha: isDark ? 0.08 : 0.065)
        : (_hovered ? ink.withValues(alpha: 0.04) : Colors.transparent);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: widget.onPlay,
          borderRadius: BorderRadius.circular(8),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 9),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: hairline, width: 1)),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 24,
                  child: widget.isCurrent && widget.isPlaying
                      ? Icon(Icons.graphic_eq_rounded, size: 15, color: ink)
                      : Text(
                          widget.rank.toString().padLeft(2, '0'),
                          style: TextStyle(
                            fontSize: 11.2,
                            fontWeight: FontWeight.w700,
                            color: widget.rank == 1 ? ink : ink3,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                ),
                const SizedBox(width: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: SizedBox.square(
                    dimension: 38,
                    child: hasArt
                        ? artImage(t.artwork!, size: 38)
                        : ColoredBox(
                            color: ink.withValues(alpha: 0.08),
                            child: Center(
                              child: Icon(
                                Icons.music_note_rounded,
                                size: 17,
                                color: ink2,
                              ),
                            ),
                          ),
                  ),
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: ink,
                        ),
                      ),
                      if (t.artist.trim().isNotEmpty)
                        GestureDetector(
                          onTap: widget.onArtistTap,
                          child: Text(
                            t.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11.4, color: ink2),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                SizedBox(
                  width: 52,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${widget.playsCount}',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: ink2,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(height: 4),
                      Container(
                        height: 2,
                        width: 52,
                        decoration: BoxDecoration(
                          color: hairline,
                          borderRadius: BorderRadius.circular(2),
                        ),
                        alignment: Alignment.centerLeft,
                        child: FractionallySizedBox(
                          widthFactor: frac,
                          child: Container(
                            decoration: BoxDecoration(
                              color: ink,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                AnimatedOpacity(
                  duration: const Duration(milliseconds: 120),
                  opacity: (_hovered || widget.isLiked) ? 1.0 : 0.0,
                  child: IconButton(
                    iconSize: 16,
                    style: IconButton.styleFrom(
                      fixedSize: const Size.square(28),
                      minimumSize: const Size.square(28),
                      padding: EdgeInsets.zero,
                    ),
                    onPressed: widget.onToggleLike,
                    icon: Icon(
                      widget.isLiked
                          ? Icons.favorite_rounded
                          : Icons.favorite_border_rounded,
                      color: widget.isLiked ? ink : ink2,
                    ),
                  ),
                ),
                IconButton(
                  iconSize: 16,
                  style: IconButton.styleFrom(
                    fixedSize: const Size.square(28),
                    minimumSize: const Size.square(28),
                    padding: EdgeInsets.zero,
                  ),
                  onPressed: widget.onMore,
                  icon: Icon(
                    Icons.more_horiz_rounded,
                    color: _hovered ? ink : ink3,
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

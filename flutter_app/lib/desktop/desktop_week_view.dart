// Desktop «Моя неделя» view matching `V.week` in `server/src/desktop/views.js`:
// borderless silk-wave hero stage (Artist of Week + Catmull-Rom rhythm canvas)
// and 2-column Top Tracks of the Week chart.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../poly_liquid_loader.dart' show PolyLiquidLoader;

import '../api.dart' show Api;
import '../art.dart';
import '../artist_page.dart';
import '../artist_avatars.dart' show lookupArtistAvatar;
import '../flow_surface.dart' show FlowTextVeil;
import '../history.dart';
import '../i18n.dart';
import '../main.dart' show audio;
import '../player_extras.dart' show favoritesVersion;
import '../profile_rhythm_widget.dart'
    show ProfileWeeklyRhythm, rollingWeekToMonToSun;
import '../settings_page.dart' show tick;
import '../smart_wave.dart' show toggleTrackFavoriteWithWave;
import '../src/rust/api/core.dart';
import '../src/rust/api/library.dart';
import '../week_page.dart' show showDesktopWeekShareDialog;
import 'desktop_motion.dart' show DesktopCascadeItem;
import 'desktop_theme_tokens.dart' show DesktopNavController;

class DesktopWeekView extends StatefulWidget {
  const DesktopWeekView({super.key, required this.nav});

  final DesktopNavController nav;

  @override
  State<DesktopWeekView> createState() => _DesktopWeekViewState();
}

/// Clears static desktop week summary cache on sign-out or account switch.
void resetDesktopWeekMemoryCache() {
  _DesktopWeekViewState._cached = null;
  _DesktopWeekViewState._cachedEpoch = -1;
}

class _DesktopWeekViewState extends State<DesktopWeekView> {
  static WeekData? _cached;
  static int _cachedEpoch = -1;

  WeekData? _data =
      _cachedEpoch == Api.instance.sessionGeneration ? _cached : null;
  late bool _loading = _data == null;
  String? _artistAvatar;
  String? _artistAvatarFor;
  Set<String> _likedKeys = const {};
  String? _playingKey;
  bool _isPlaying = false;
  int _loadSeq = 0;
  final ScrollController _scrollCtrl = ScrollController();
  late String _lastSearchQuery = widget.nav.searchQuery;
  StreamSubscription? _mediaSub;
  StreamSubscription? _playSub;

  @override
  void initState() {
    super.initState();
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
    _scrollCtrl.dispose();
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
      final cur = audio.current;
      _playingKey = cur == null ? null : '${cur.source}:${cur.id}';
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
    final epoch = Api.instance.sessionGeneration;
    final seq = ++_loadSeq;
    try {
      final d = await weekSummary();
      if (epoch != Api.instance.sessionGeneration || seq != _loadSeq) return;
      _cached = d;
      _cachedEpoch = epoch;
      if (!mounted) return;
      final artistName = d.topArtist?.$1;
      setState(() {
        _data = d;
        _loading = false;
        if (artistName != _artistAvatarFor) {
          _artistAvatar = null;
          _artistAvatarFor = artistName;
        }
      });
      if (artistName != null && artistName.isNotEmpty) {
        final av = await lookupArtistAvatar(artistName).catchError((_) => null);
        if (!mounted ||
            seq != _loadSeq ||
            epoch != Api.instance.sessionGeneration ||
            _data?.topArtist?.$1 != artistName) {
          return;
        }
        setState(() {
          _artistAvatar = (av != null && av.isNotEmpty) ? av : null;
          _artistAvatarFor = artistName;
        });
      }
    } catch (_) {
      if (mounted &&
          seq == _loadSeq &&
          epoch == Api.instance.sessionGeneration) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _loadLikes() async {
    final epoch = Api.instance.sessionGeneration;
    try {
      final favs = await favorites();
      if (!mounted || epoch != Api.instance.sessionGeneration) return;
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
    final en = appLang.value == 'en';
    final h = m ~/ 60;
    final rm = m % 60;
    if (en) {
      if (h > 0) return rm > 0 ? '${h}h ${rm}m' : '${h}h';
      return '${rm}m';
    }
    if (h > 0) return rm > 0 ? '$h ч $rm мин' : '$h ч';
    return '$rm мин';
  }

  String _fmtDiff(int dm) {
    final en = appLang.value == 'en';
    final sign = dm >= 0 ? '+' : '−';
    final a = dm.abs();
    if (en) {
      if (a < 60) return '$sign${a}m';
      final h = a ~/ 60;
      final rm = a % 60;
      return rm > 0 ? '$sign${h}h ${rm}m' : '$sign${h}h';
    }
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
    if (d == null || (d.plays == 0 && d.hours <= 0)) {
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

    final isAllTime = d.isAllTimeFallback;
    final totalMin = (d.hours * 60).floor();
    final diffMin = isAllTime ? 0 : ((d.hours - d.prevHours) * 60).floor();
    final weekdayNames = appLang.value == 'en'
        ? const ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat']
        : const ['Вс', 'Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб'];
    final dayLabels = [
      for (var i = 0; i < 7; i++)
        weekdayNames[d.from.add(Duration(days: i)).weekday % 7],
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
    final monToSunDays = rollingWeekToMonToSun(d.days, from: d.from);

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
    final peakMin = dayMins[peakIdx].round();
    final peakPlays = d.dayPlays[peakIdx];
    final hasPeakData = peakPlays > 0 || peakMin > 0;
    final peakDayLabel = hasPeakData ? dayLabels[peakIdx] : '—';
    final rightRadarMeta = peakPlays > 0
        ? '${peakDayLabel.toUpperCase()} · $peakPlays ${plural(peakPlays, 'трек', 'трека', 'треков', 'track', 'tracks').toUpperCase()}'
        : (peakMin > 0
            ? '${peakDayLabel.toUpperCase()} · ${_fmtMin(peakMin).toUpperCase()}'
            : tr('За всё время').toUpperCase());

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
                  rightRadarMeta,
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
                            isAllTime
                                ? '03 · ${tr('Статистика').toUpperCase()} · ${tr('За всё время').toUpperCase()}'
                                : '03 · WEEKLY REPORT · ${_rangeLabel(d.from, d.to).toUpperCase()}',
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
                          isAllTime ? tr('Популярные треки') : tr('Топ недели'),
                          style: TextStyle(
                            fontSize: 16.5,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.3,
                            color: ink,
                          ),
                        ),
                      ),
                      Text(
                        (isAllTime
                                ? tr('За всё время')
                                : tr('По числу прослушиваний'))
                            .toUpperCase(),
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
                        appLang.value == 'en'
                            ? 'Nothing found for "${widget.nav.searchQuery.trim()}"'
                            : 'Ничего не найдено по запросу «${widget.nav.searchQuery.trim()}»',
                        style: TextStyle(color: ink2),
                      ),
                    ),
                  )
                else
                  LayoutBuilder(
                    builder: (context, c) {
                      Widget rowFor((Track, int, int) item) {
                        final (trk, cnt, origIdx) = item;
                        final trackKey = '${trk.source}:${trk.id}';
                        final isCur =
                            _playingKey != null && _playingKey == trackKey;
                        final row = _WeekChartRow(
                          rank: origIdx + 1,
                          track: trk,
                          playsCount: cnt,
                          maxPlays: maxPlays,
                          isCurrent: isCur,
                          isPlaying: isCur && _isPlaying,
                          isLiked: _likedKeys.contains(trackKey),
                          onPlay: () {
                            tick();
                            try {
                              if (isCur) {
                                if (_isPlaying) {
                                  unawaited(audio.pause().catchError((_) {}));
                                } else {
                                  unawaited(audio.play().catchError((_) {}));
                                }
                              } else {
                                unawaited(
                                  audio
                                      .playList(allTopTracks, origIdx)
                                      .catchError((_) {}),
                                );
                              }
                            } catch (_) {}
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
                      (d.isAllTimeFallback
                              ? tr('Главный артист')
                              : tr('Артист недели'))
                          .toUpperCase(),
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
    final norm = name.trim().toLowerCase();
    for (final (trk, _) in d.topTracks) {
      if (trk.artist.trim().toLowerCase() == norm) {
        openArtist(context, trk);
        return;
      }
    }
    widget.nav.openArtistView(name);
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
                  child: IgnorePointer(
                    ignoring: !(_hovered || widget.isLiked),
                    child: IconButton(
                      iconSize: 16,
                      tooltip: widget.isLiked
                          ? tr('Убрать из любимых')
                          : tr('В любимые'),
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

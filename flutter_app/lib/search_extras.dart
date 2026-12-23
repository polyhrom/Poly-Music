import 'dart:async';
import 'dart:math' as math;
import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'ambient_pulse.dart';
import 'anim_settings.dart' show AnimationQuality, animQuality;
import 'api.dart' show Api;
import 'art.dart' show artImage;
import 'artist_page.dart' show showTrackMenu;
import 'audio.dart' show PolyAudioHandler;
import 'i18n.dart' show tr, appLang;
import 'main.dart'
    show
        audio,
        TrackGroup,
        MiniPlayer,
        peekAmbientCoverGlow,
        resolveAmbientCoverGlow;
import 'responsive.dart';
import 'selection.dart';
import 'settings_page.dart' show tick;
import 'silk_wave.dart' show PolySilkWave;
import 'smart_wave.dart' show smartWave;
import 'social.dart' show openUserProfile, parseProfileUser;
import 'src/rust/api/core.dart';
import 'theme.dart' show isFlowSurfacePreset;

class FriendsNowRow extends StatefulWidget {
  const FriendsNowRow({super.key});
  @override
  State<FriendsNowRow> createState() => _FriendsNowRowState();
}

class _FriendsNowRowState extends State<FriendsNowRow> {
  List<Map<String, dynamic>>? _friends;

  @override
  void initState() {
    super.initState();
    _load();
  }

  List<Map<String, dynamic>> _parseFriendsList(Object? raw) {
    if (raw is! List) return const <Map<String, dynamic>>[];
    return [
      for (final item in raw)
        if (item is Map) Map<String, dynamic>.from(item),
    ];
  }

  Future<void> _load() async {
    try {
      final cached = await Api.instance.cachedFriends();
      if (cached != null && mounted) {
        setState(() => _friends = _parseFriendsList(cached['friends']));
      }
    } catch (_) {}
    try {
      final fresh = await Api.instance.friends();
      if (mounted) {
        setState(() => _friends = _parseFriendsList(fresh['friends']));
      }
    } catch (_) {}
  }

  Future<void> _onTap(Map<String, dynamic> f) async {
    final activity = f['activity'];
    final actMap = activity is Map ? activity : null;
    final kind = actMap?['kind'] as String?;
    if (kind == 'listening') {
      final rawTrack = actMap?['track'];
      final track = rawTrack is Map ? Map<String, dynamic>.from(rawTrack) : null;
      final source = track?['source'] as String?;
      final id = track?['id'] as String?;
      final title = track?['title'] as String?;
      final artist = track?['artist'] as String?;
      if (source != null && id != null && title != null && artist != null) {
        try {
          final t = await trackFromLink(
            source: source,
            id: id,
            title: title,
            artist: artist,
            artwork: track?['artwork'] as String?,
          );
          audio.playList([t], 0);
        } catch (_) {}
      }
    } else {
      if (!mounted) return;
      final u = parseProfileUser(f);
      openUserProfile(context, u.handle, initial: u);
    }
  }

  @override
  Widget build(BuildContext context) {
    final friends = _friends;
    if (friends == null || friends.isEmpty) return const SizedBox.shrink();

    final sorted = [...friends]..sort((a, b) {
      final ka = a['activity']?['kind'] as String?;
      final kb = b['activity']?['kind'] as String?;
      int rank(String? k) => k == 'listening' ? 0 : k == 'online' ? 1 : 2;
      final ra = rank(ka), rb = rank(kb);
      if (ra != rb) return ra.compareTo(rb);
      if (ra == 2) {
        final la = a['activity']?['last_seen'] as int? ?? 0;
        final lb = b['activity']?['last_seen'] as int? ?? 0;
        return lb.compareTo(la);
      }
      return 0;
    });
    final shown = sorted.take(12).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2).copyWith(bottom: 10),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(tr('Сейчас слушают'), style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800)),
              Text(tr('друзья'), style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: Theme.of(context).colorScheme.onSurfaceVariant)),
            ],
          ),
        ),
        SizedBox(
          height: 104,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: shown.length,
            separatorBuilder: (_, _) => const SizedBox(width: 12),
            itemBuilder: (context, i) => _FriendItem(friend: shown[i], onTap: () => _onTap(shown[i])),
          ),
        ),
      ],
    );
  }
}

class _FriendItem extends StatefulWidget {
  final Map<String, dynamic> friend;
  final VoidCallback onTap;
  const _FriendItem({required this.friend, required this.onTap});
  @override
  State<_FriendItem> createState() => _FriendItemState();
}

class _FriendItemState extends State<_FriendItem> {
  final ValueNotifier<double> _phase = ValueNotifier<double>(0.0);
  bool _listening = false;

  @override
  void initState() {
    super.initState();
    _listening = widget.friend['activity']?['kind'] == 'listening';
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncPulse();
  }

  @override
  void didUpdateWidget(covariant _FriendItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextListening = widget.friend['activity']?['kind'] == 'listening';
    if (nextListening != _listening) {
      _listening = nextListening;
      _syncPulse();
    }
  }

  void _onPulse() {
    if (!mounted) return;
    _phase.value = (_phase.value + AmbientPulse.instance.lastDtSec / 0.90) % 1.0;
  }

  void _syncPulse() {
    if (!mounted) return;
    final animOk = !AmbientPulse.isWidgetTest &&
        !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.valuesOf(context).enabled;
    if (_listening && animOk) {
      AmbientPulse.instance.subscribe(_onPulse, highRate: false);
    } else {
      AmbientPulse.instance.unsubscribe(_onPulse);
    }
  }

  @override
  void dispose() {
    AmbientPulse.instance.unsubscribe(_onPulse);
    _phase.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final f = widget.friend;
    final name = (f['name'] as String?) ?? '';
    final avatar = f['avatar_url'] as String?;
    final track = _listening ? (f['activity']?['track'] as Map<String, dynamic>?) : null;
    final trackArt = track?['artwork'] as String?;
    final cs = Theme.of(context).colorScheme;
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final flowInk = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final flowFallbackBg =
        isDark ? const Color(0xFF151519) : const Color(0xFFE4E2DA);
    final isOnline = f['activity']?['kind'] == 'online' || f['online'] == true;

    return GestureDetector(
      onTap: widget.onTap,
      child: SizedBox(
        width: 74,
        child: Column(
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                Center(
                  child: isFlow
                      ? Container(
                          width: 58,
                          height: 58,
                          padding: const EdgeInsets.all(2),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: flowBg,
                            border: Border.all(
                              color: _listening
                                  ? flowInk
                                  : flowInk.withValues(alpha: 0.14),
                              width: _listening ? 1.4 : 1.0,
                            ),
                          ),
                          child: ClipOval(
                            child: avatar != null
                                ? SizedBox.expand(
                                    child: artImage(avatar, size: 54),
                                  )
                                : ColoredBox(
                                    color: flowFallbackBg,
                                    child: Center(
                                      child: Text(
                                        name.isNotEmpty
                                            ? name.characters.first.toUpperCase()
                                            : '',
                                        style: TextStyle(
                                          fontSize: 20,
                                          fontWeight: FontWeight.w800,
                                          color: flowInk,
                                        ),
                                      ),
                                    ),
                                  ),
                          ),
                        )
                      : (avatar != null
                          ? ClipOval(
                              child: SizedBox.square(
                                dimension: 58,
                                child: artImage(avatar, size: 58),
                              ),
                            )
                          : Container(
                              width: 58,
                              height: 58,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: Color.alphaBlend(
                                  cs.primaryContainer.withValues(alpha: 1.0),
                                  cs.surface.withValues(alpha: 1.0),
                                ),
                              ),
                              child: Center(
                                child: Text(
                                  name.isNotEmpty
                                      ? name.characters.first.toUpperCase()
                                      : '',
                                  style: const TextStyle(
                                    fontSize: 22,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            )),
                ),
                if (_listening && trackArt != null)
                  Positioned(
                    bottom: 0,
                    right: 0,
                    child: Container(
                      padding: const EdgeInsets.all(2),
                      decoration: BoxDecoration(
                        color: isFlow ? flowBg : cs.surface,
                        borderRadius: BorderRadius.circular(9),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(7),
                        child: SizedBox.square(
                          dimension: 24,
                          child: artImage(trackArt, size: 24),
                        ),
                      ),
                    ),
                  )
                else if (isFlow && !_listening && isOnline)
                  Positioned(
                    bottom: 2,
                    right: 6,
                    child: Container(
                      width: 12,
                      height: 12,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: const Color(0xFF3ED988),
                        border: Border.all(color: flowBg, width: 2),
                      ),
                    ),
                  ),
                if (_listening)
                  Positioned(
                    bottom: 0,
                    left: 0,
                    child: RepaintBoundary(
                      child: Container(
                        width: 18,
                        height: 18,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: isFlow ? flowInk : cs.primary,
                          border: isFlow
                              ? Border.all(color: flowBg, width: 1.5)
                              : null,
                        ),
                        child: Center(
                          child: ValueListenableBuilder<double>(
                            valueListenable: _phase,
                            builder: (context, t, _) {
                              double h(double phase) =>
                                  4 +
                                  6 *
                                      (0.5 +
                                          0.5 *
                                              math.sin(
                                                2 * math.pi * (t + phase),
                                              ));
                              final barColor = isFlow ? flowBg : cs.onPrimary;
                              return Row(
                                mainAxisSize: MainAxisSize.min,
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  Container(width: 2, height: h(0), color: barColor),
                                  const SizedBox(width: 1.5),
                                  Container(
                                    width: 2,
                                    height: h(0.33),
                                    color: barColor,
                                  ),
                                  const SizedBox(width: 1.5),
                                  Container(
                                    width: 2,
                                    height: h(0.66),
                                    color: barColor,
                                  ),
                                ],
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              name,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: isFlow ? flowInk : null,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            Text(
              _subtitle(f),
              style: TextStyle(
                fontSize: 10.5,
                color: isFlow
                    ? flowInk.withValues(alpha: isDark ? 0.54 : 0.56)
                    : cs.onSurfaceVariant,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
    );
  }
}

String _subtitle(Map<String, dynamic> f) {
  final kind = f['activity']?['kind'] as String?;
  if (kind == 'listening') return (f['activity']?['track']?['artist'] as String?) ?? '';
  if (kind == 'online') return tr('в сети');
  final lastSeen = f['activity']?['last_seen'] as int?;
  if (lastSeen == null) return '';
  final diff = DateTime.now().millisecondsSinceEpoch - lastSeen;
  final m = diff ~/ 60000;
  if (m < 60) return '$m ${tr('мин назад')}';
  final h = m ~/ 60;
  if (h < 24) return '$h ${tr('ч назад')}';
  final d = h ~/ 24;
  if (d == 1) return tr('вчера');
  return '$d ${tr('дн назад')}';
}

class Mood {
  const Mood(
    this.id,
    this.ru,
    this.en,
    this.subtitleRu,
    this.subtitleEn,
    this.color1,
    this.color2,
    this.icon,
    this.queries, {
    this.waveMoodId,
  });

  final String id;
  final String ru;
  final String en;
  final String subtitleRu;
  final String subtitleEn;
  final Color color1;
  final Color color2;
  final IconData icon;
  final List<String> queries;
  final int? waveMoodId;

  String get title => appLang.value == 'ru' ? ru : en;
  String get subtitle => appLang.value == 'ru' ? subtitleRu : subtitleEn;
}

const moods = <Mood>[
  Mood(
    'night',
    'Ночной драйв',
    'Night drive',
    'Синтвейв, дорога, неон',
    'Synthwave, road, neon',
    Color(0xFF4B36B8),
    Color(0xFF140E33),
    Icons.directions_car_rounded,
    ['night drive synthwave', 'phonk night drive', 'dark pop night'],
  ),
  Mood(
    'energetic',
    'Бодрое',
    'Energetic',
    'Заряд энергии и ритм',
    'Energy boost & rhythm',
    Color(0xFF1D8F5E),
    Color(0xFF072619),
    Icons.wb_sunny_rounded,
    ['upbeat energetic music', 'feel good hits', 'energetic electronic'],
    waveMoodId: 2,
  ),
  Mood(
    'chill',
    'Спокойное',
    'Calm',
    'Чилл, лоу-фай, уют',
    'Chill, lofi, cozy',
    Color(0xFF23907A),
    Color(0xFF08241E),
    Icons.spa_rounded,
    ['chill lofi', 'chill vibes', 'lofi hip hop'],
    waveMoodId: 3,
  ),
  Mood(
    'sad',
    'Грустное',
    'Sad',
    'Дождь за окном',
    'Rain outside',
    Color(0xFF356AA6),
    Color(0xFF0B1A2E),
    Icons.water_drop_rounded,
    ['sad songs', 'грустные песни', 'sad lofi'],
    waveMoodId: 1,
  ),
];

Mood? moodById(String? id) {
  if (id == null || id.isEmpty) return null;
  for (final m in moods) {
    if (m.id == id) return m;
  }
  return null;
}

/// Tone pair helper preserved for compatibility.
(Color, Color) moodTone(ColorScheme cs, int i) {
  if (i >= 0 && i < moods.length) {
    return (moods[i].color1, Colors.white);
  }
  return (cs.primaryContainer, cs.onPrimaryContainer);
}

final Map<String, List<String>> _moodCoverCache = {};
final Map<String, Future<List<String>>> _moodCoverInFlight = {};

Future<List<String>> _loadMoodCovers(Mood mood) {
  final cached = _moodCoverCache[mood.id];
  if (cached != null) return Future.value(cached);
  return _moodCoverInFlight.putIfAbsent(mood.id, () async {
    try {
      final tracks = await searchIn(query: mood.queries.first, source: 'youtube');
      final urls = <String>[];
      for (final t in tracks) {
        final art = t.artwork?.trim();
        if (art != null && art.isNotEmpty && !urls.contains(art)) {
          urls.add(art);
          if (urls.length >= 3) break;
        }
      }
      if (urls.isNotEmpty) {
        _moodCoverCache[mood.id] = urls;
      }
      return urls;
    } catch (_) {
      return const <String>[];
    } finally {
      _moodCoverInFlight.remove(mood.id);
    }
  });
}

/// Fetches tracks for [mood], blending personalized `smartWave(moodOverride: ...)`
/// results (when [Mood.waveMoodId] is set and non-empty) with search results.
Future<List<Track>> fetchMoodTracks(Mood mood) async {
  final waveFuture = mood.waveMoodId != null
      ? smartWave(moodOverride: mood.waveMoodId, stateless: true).catchError((_) => <Track>[])
      : Future.value(const <Track>[]);
  final searchFuture = Future.wait(
    mood.queries.map((q) => searchIn(query: q, source: 'all').catchError((_) => <Track>[])),
  );

  final waveTracks = await waveFuture;
  final searchLists = await searchFuture;

  final searchMerged = <Track>[];
  final searchSeen = <String>{};
  if (searchLists.isNotEmpty) {
    final maxLen = searchLists.map((l) => l.length).fold<int>(0, math.max);
    for (var i = 0; i < maxLen; i++) {
      for (final list in searchLists) {
        if (i < list.length) {
          final t = list[i];
          if (searchSeen.add('${t.source}:${t.id}')) {
            searchMerged.add(t);
          }
        }
      }
    }
  }

  if (waveTracks.isEmpty) return searchMerged;

  final blended = <Track>[];
  final seen = <String>{};
  var wi = 0;
  var si = 0;
  while (wi < waveTracks.length || si < searchMerged.length) {
    for (var k = 0; k < 2 && wi < waveTracks.length; k++, wi++) {
      final wt = waveTracks[wi];
      if (seen.add('${wt.source}:${wt.id}')) blended.add(wt);
    }
    if (si < searchMerged.length) {
      final st = searchMerged[si++];
      if (seen.add('${st.source}:${st.id}')) blended.add(st);
    }
  }
  return blended;
}

class MoodGrid extends StatelessWidget {
  const MoodGrid({super.key});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 2, top: 18, bottom: 10),
          child: Text(
            tr('Настроение'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800),
          ),
        ),
        LayoutBuilder(
          builder: (context, constraints) {
            final maxW = constraints.maxWidth.isFinite
                ? constraints.maxWidth
                : MediaQuery.sizeOf(context).width;
            final cols = maxW >= 820 ? 4 : 2;
            final gap = maxW < 340 ? 8.0 : 10.0;
            final tileW = (maxW - gap * (cols - 1)) / cols;
            final scaled14 = MediaQuery.textScalerOf(context).scale(14.0);
            final textGrow = (scaled14 - 14.0).clamp(0.0, 14.0) * 1.65;
            final tileH = (tileW * 0.625).clamp(104.0, 150.0) + textGrow;
            return GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: moods.length,
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: cols,
                mainAxisSpacing: gap,
                crossAxisSpacing: gap,
                mainAxisExtent: tileH,
              ),
              itemBuilder: (context, i) => _MoodTile(mood: moods[i]),
            );
          },
        ),
      ],
    );
  }
}

class _MoodTile extends StatefulWidget {
  const _MoodTile({required this.mood});
  final Mood mood;

  @override
  State<_MoodTile> createState() => _MoodTileState();
}

class _MoodTileState extends State<_MoodTile> {
  List<String> _covers = const [];

  @override
  void initState() {
    super.initState();
    _covers = _moodCoverCache[widget.mood.id] ?? const [];
    if (_covers.isEmpty) {
      _fetchCovers();
    }
  }

  @override
  void didUpdateWidget(covariant _MoodTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mood.id != widget.mood.id) {
      _covers = _moodCoverCache[widget.mood.id] ?? const [];
      if (_covers.isEmpty) _fetchCovers();
    }
  }

  Future<void> _fetchCovers() async {
    final urls = await _loadMoodCovers(widget.mood);
    if (mounted && urls.isNotEmpty) {
      setState(() => _covers = urls);
    }
  }

  @override
  Widget build(BuildContext context) {
    final mood = widget.mood;
    final midColor = Color.lerp(mood.color1, mood.color2, 0.45)!;
    return LayoutBuilder(
      builder: (context, c) {
        final w = c.maxWidth;
        final h = c.maxHeight;
        final compact = w < 150;
        final radius = compact ? 18.0 : 22.0;
        final padSide = compact ? 11.0 : 14.0;
        final padTop = compact ? 10.0 : 12.0;
        final padBottom = compact ? 10.0 : 12.0;
        final badgeDim = compact ? 27.0 : 30.0;
        final coverSide = math.min(w * 0.30, h * 0.43).clamp(28.0, 50.0);
        final step = coverSide * 0.36;

        return Material(
          color: mood.color2,
          borderRadius: BorderRadius.circular(radius),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => MoodPage(mood: mood)),
            ),
            child: Stack(
              fit: StackFit.expand,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: Alignment.topLeft,
                      radius: 1.45,
                      colors: [mood.color1, midColor, mood.color2],
                      stops: const [0.0, 0.48, 1.0],
                    ),
                  ),
                ),
                const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: [0.30, 1.0],
                      colors: [Colors.transparent, Color(0x59000000)],
                    ),
                  ),
                ),
                for (final k in const [2, 1, 0])
                  Positioned(
                    top: padTop,
                    right: padSide - 2 + k * step,
                    width: coverSide,
                    height: coverSide,
                    child: IgnorePointer(
                      child: Transform.rotate(
                        angle: k * -7.0 * math.pi / 180.0,
                        alignment: Alignment.bottomRight,
                        child: Transform.scale(
                          scale: 1.0 - k * 0.10,
                          alignment: Alignment.bottomRight,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(10),
                              boxShadow: const [
                                BoxShadow(
                                  color: Color(0x88000000),
                                  blurRadius: 12,
                                  spreadRadius: -3,
                                  offset: Offset(0, 5),
                                ),
                              ],
                            ),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(10),
                              child: k < _covers.length
                                  ? SizedBox.square(
                                      dimension: coverSide,
                                      child: artImage(_covers[k], size: coverSide),
                                    )
                                  : DecoratedBox(
                                      decoration: BoxDecoration(
                                        color: Color.lerp(
                                          mood.color1,
                                          Colors.white,
                                          0.16 - k * 0.04,
                                        )!.withValues(alpha: 0.28),
                                        border: Border.all(
                                          color: const Color(0x22FFFFFF),
                                          width: 0.8,
                                        ),
                                      ),
                                    ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                Positioned(
                  top: padTop,
                  left: padSide,
                  child: Container(
                    width: badgeDim,
                    height: badgeDim,
                    decoration: BoxDecoration(
                      color: const Color(0x26FFFFFF),
                      borderRadius: BorderRadius.circular(compact ? 8.5 : 10),
                    ),
                    child: Center(
                      child: Icon(
                        mood.icon,
                        color: Colors.white,
                        size: compact ? 16 : 18,
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: padSide,
                  right: padSide,
                  bottom: padBottom,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        mood.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: compact ? 13.0 : 14.5,
                          fontWeight: FontWeight.w800,
                          color: Colors.white,
                          height: 1.15,
                          shadows: const [
                            Shadow(
                              color: Color(0x99000000),
                              blurRadius: 8,
                              offset: Offset(0, 1),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 1.5),
                      Text(
                        mood.subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: compact ? 10.5 : 11.5,
                          fontWeight: FontWeight.w500,
                          color: Colors.white.withValues(alpha: 0.76),
                          height: 1.15,
                          shadows: const [
                            Shadow(
                              color: Color(0x88000000),
                              blurRadius: 6,
                              offset: Offset(0, 1),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class MoodPage extends StatefulWidget {
  const MoodPage({super.key, required this.mood});
  final Mood mood;
  @override
  State<MoodPage> createState() => _MoodPageState();
}

class _MoodPageState extends State<MoodPage> {
  List<Track> _list = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final merged = await fetchMoodTracks(widget.mood);
      if (mounted) {
        setState(() {
          _list = merged.take(60).toList();
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _play(List<Track> tracks) {
    final waveMoodId = widget.mood.waveMoodId;
    audio.playList(
      List<Track>.of(tracks),
      0,
      more: waveMoodId != null
          ? () => smartWave(moodOverride: waveMoodId, stateless: true)
          : null,
      wave: waveMoodId != null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isLight = Theme.of(context).brightness == Brightness.light;
    final layout = ScreenLayout.of(context);
    final hPad = layout.horizontalPadding;
    final mood = widget.mood;
    return Scaffold(
      backgroundColor: cs.surface,
      bottomNavigationBar: const SafeArea(
        top: false,
        child: Column(mainAxisSize: MainAxisSize.min, children: [MiniPlayer()]),
      ),
      body: WithSelection(
        allTracks: () => _list,
        builder: (context, sel) => CustomScrollView(
          slivers: [
            SliverAppBar(
              pinned: true,
              expandedHeight: layout.isSplitOrShort ? 156 : 200,
              backgroundColor: isLight ? mood.color2 : cs.surface,
              surfaceTintColor: Colors.transparent,
              foregroundColor: Colors.white,
              title: Text(
                mood.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w800),
              ),
              flexibleSpace: FlexibleSpaceBar(
                background: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: isLight
                          ? [mood.color1, mood.color2]
                          : [mood.color1, mood.color2, cs.surface],
                      stops: isLight ? const [0.0, 1.0] : const [0.0, 0.62, 1.0],
                    ),
                  ),
                  child: SafeArea(
                    bottom: false,
                    child: Stack(
                      children: [
                        Align(
                          alignment: const Alignment(0.84, 0.15),
                          child: Container(
                            width: layout.isSplitOrShort ? 74 : 96,
                            height: layout.isSplitOrShort ? 74 : 96,
                            decoration: const BoxDecoration(
                              color: Color(0x24FFFFFF),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              mood.icon,
                              size: layout.isSplitOrShort ? 38 : 50,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        Positioned(
                          left: hPad,
                          right: hPad + 88,
                          bottom: 16,
                          child: Text(
                            mood.subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.82),
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (_loading)
              const SliverFillRemaining(child: Center(child: PolyLiquidLoader()))
            else if (_list.isEmpty)
              SliverFillRemaining(
                child: Center(
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: hPad),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          tr('Ничего не нашлось — проверь интернет'),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 12),
                        TextButton(onPressed: _load, child: Text(tr('Повторить'))),
                      ],
                    ),
                  ),
                ),
              )
            else ...[
              SliverToBoxAdapter(
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 680),
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(hPad, 12, hPad, 12),
                      child: ClampedTextScale.chrome(
                        child: Row(
                          children: [
                            Expanded(
                              child: SizedBox(
                                height: 46,
                                child: FilledButton.icon(
                                  onPressed: () => _play(_list),
                                  icon: const Icon(Icons.play_arrow_rounded, size: 20),
                                  label: Text(
                                    tr('Слушать'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  style: FilledButton.styleFrom(
                                    padding: EdgeInsets.symmetric(
                                      horizontal: layout.isUltraCompact ? 10 : 16,
                                    ),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(24),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: SizedBox(
                                height: 46,
                                child: FilledButton.tonalIcon(
                                  onPressed: () => _play(List.of(_list)..shuffle()),
                                  icon: const Icon(Icons.shuffle_rounded, size: 19),
                                  label: Text(
                                    tr('Перемешать'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  style: FilledButton.styleFrom(
                                    padding: EdgeInsets.symmetric(
                                      horizontal: layout.isUltraCompact ? 10 : 16,
                                    ),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(24),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  math.max(hPad, (MediaQuery.sizeOf(context).width - 680) / 2 + hPad),
                  0,
                  math.max(hPad, (MediaQuery.sizeOf(context).width - 680) / 2 + hPad),
                  sel.active ? 96 : 24,
                ),
                sliver: TrackGroup(tracks: _list, selection: sel, sliver: true),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

PolyAudioHandler? _safeLyricHitAudio() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

/// Shared borderless ambient spotlight card («Шёлковый свет») used by both
/// [LyricHitCard] (square track cover) and artist search matches (circular
/// artist avatar) on desktop and mobile.
///
/// Renders zero hard box borders: a feathered dual-lobe radial glow anchored
/// behind the left artwork/avatar and right action button, plus a 3-layer silk
/// audio wave that dissolves smoothly into the app background. Motion is driven
/// solely by [AmbientPulse] via a repaint [ValueNotifier] so zero widget
/// rebuilds occur per frame and GPU usage drops to 0% when motion is disabled
/// or in widget tests.
class SearchSpotlightCard extends StatefulWidget {
  const SearchSpotlightCard({
    super.key,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.artworkUrl,
    this.circularArtwork = false,
    this.fallbackIcon = Icons.music_note_rounded,
    this.isPlaying = false,
    this.onLongPress,
    this.onSecondaryTap,
    this.onMenuTap,
    this.onPlayTap,
    this.playTooltip,
    this.bottomMargin = 10,
  });

  final String title;
  final String subtitle;
  final String? artworkUrl;
  final bool circularArtwork;
  final IconData fallbackIcon;
  final bool isPlaying;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onSecondaryTap;
  final VoidCallback? onMenuTap;
  final VoidCallback? onPlayTap;
  final String? playTooltip;
  final double bottomMargin;

  @override
  State<SearchSpotlightCard> createState() => _SearchSpotlightCardState();
}

class _SearchSpotlightCardState extends State<SearchSpotlightCard> {
  final ValueNotifier<double> _phase = ValueNotifier<double>(0.65);

  bool _hovered = false;
  bool _pulseSubscribed = false;
  Color? _coverGlow;
  String? _coverKey;

  @override
  void initState() {
    super.initState();
    _resolveCoverGlow();
    animQuality.addListener(_onAnimQualityChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncPulse();
  }

  @override
  void didUpdateWidget(covariant SearchSpotlightCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isPlaying != widget.isPlaying) {
      _syncPulse();
    }
    if (oldWidget.artworkUrl != widget.artworkUrl) {
      _resolveCoverGlow();
    }
  }

  @override
  void deactivate() {
    _unsubscribePulse();
    super.deactivate();
  }

  @override
  void dispose() {
    _unsubscribePulse();
    animQuality.removeListener(_onAnimQualityChanged);
    _phase.dispose();
    super.dispose();
  }

  void _onAnimQualityChanged() {
    if (!mounted) return;
    _syncPulse();
    setState(() {});
  }

  void _resolveCoverGlow() {
    final url = widget.artworkUrl;
    _coverKey = url;
    if (url == null || url.isEmpty) {
      _coverGlow = null;
      return;
    }
    final cached = peekAmbientCoverGlow(url);
    if (cached != null) {
      _coverGlow = cached;
      return;
    }
    if (AmbientPulse.isWidgetTest) return;
    unawaited(
      resolveAmbientCoverGlow(url).then((vivid) {
        if (vivid != null && mounted && _coverKey == url && _coverGlow != vivid) {
          setState(() => _coverGlow = vivid);
        }
      }),
    );
  }

  bool _shouldAnimate() {
    if (!mounted || AmbientPulse.isWidgetTest) return false;
    if (animQuality.value == AnimationQuality.off) return false;
    if (MediaQuery.disableAnimationsOf(context)) return false;
    if (!TickerMode.valuesOf(context).enabled) return false;
    return true;
  }

  void _syncPulse() {
    final animate = _shouldAnimate() && widget.isPlaying;
    if (!animate) {
      _unsubscribePulse();
      return;
    }
    if (_pulseSubscribed) return;
    AmbientPulse.instance.subscribe(_onPulse, highRate: true);
    _pulseSubscribed = true;
  }

  void _unsubscribePulse() {
    if (!_pulseSubscribed) return;
    AmbientPulse.instance.unsubscribe(_onPulse);
    _pulseSubscribed = false;
  }

  void _onPulse() {
    if (!mounted) {
      _unsubscribePulse();
      return;
    }
    _phase.value += AmbientPulse.instance.lastDtSec * 1.55;
  }

  Widget _buildArtwork(ColorScheme cs, Color auraColor, double size, double radius) {
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowInk = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final artwork = widget.artworkUrl;
    final canLoad = artwork != null &&
        artwork.isNotEmpty &&
        !AmbientPulse.isWidgetTest &&
        (artwork.startsWith('https://') ||
            artwork.startsWith('http://') ||
            artwork.startsWith('file://') ||
            artwork.startsWith('/'));
    final borderRadius = BorderRadius.circular(widget.circularArtwork ? size * 0.5 : radius);
    final inner = canLoad
        ? SizedBox.square(
            dimension: size,
            child: artImage(artwork, size: size),
          )
        : Container(
            width: size,
            height: size,
            color: isFlow
                ? (isDark ? const Color(0xFF151519) : const Color(0xFFE4E2DA))
                : (widget.circularArtwork
                    ? Color.alphaBlend(cs.primary.withValues(alpha: 0.24), cs.surfaceContainerHigh)
                    : cs.surfaceContainerHigh),
            child: Icon(
              widget.fallbackIcon,
              size: size * 0.46,
              color: isFlow
                  ? flowInk.withValues(alpha: 0.72)
                  : (widget.circularArtwork ? cs.primary : cs.onSurfaceVariant),
            ),
          );

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: widget.circularArtwork ? BoxShape.circle : BoxShape.rectangle,
        borderRadius: widget.circularArtwork ? null : borderRadius,
        border: isFlow
            ? Border.all(
                color: flowInk.withValues(alpha: isDark ? 0.14 : 0.11),
                width: 1,
              )
            : null,
        boxShadow: isFlow
            ? [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.34 : 0.12),
                  blurRadius: 14,
                  offset: const Offset(0, 6),
                ),
              ]
            : [
                BoxShadow(
                  color: auraColor.withValues(alpha: widget.isPlaying ? 0.44 : 0.28),
                  blurRadius: widget.isPlaying ? 24 : 18,
                  spreadRadius: -2,
                ),
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.40),
                  blurRadius: 16,
                  offset: const Offset(0, 7),
                ),
              ],
      ),
      child: widget.circularArtwork
          ? ClipOval(child: inner)
          : ClipRRect(borderRadius: borderRadius, child: inner),
    );
  }

  Widget _buildPlayButton(ColorScheme cs, bool isDark, double size) {
    final isFlow = isFlowSurfacePreset();
    final btnBg = isFlow
        ? (isDark ? Colors.white : const Color(0xFF101012))
        : cs.primary;
    final btnFg = isFlow
        ? (isDark ? Colors.black : const Color(0xFFF4F3EE))
        : cs.onPrimary;
    final playing = widget.isPlaying;
    final animated = _shouldAnimate();
    final radius = playing
        ? size * 0.32
        : (_hovered ? size * 0.36 : size * 0.5);
    final btn = SizedBox(
      width: size + 8,
      height: size + 8,
      child: Stack(
        alignment: Alignment.center,
        clipBehavior: Clip.none,
        children: [
          if (playing && animated)
            Positioned.fill(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _LyricPlayRingPainter(
                    phase: _phase,
                    color: btnBg,
                    buttonSize: size,
                    cornerRadius: radius,
                  ),
                ),
              ),
            ),
          AnimatedContainer(
            duration: animated
                ? const Duration(milliseconds: 240)
                : Duration.zero,
            curve: Curves.easeOutBack,
            width: size,
            height: size,
            decoration: BoxDecoration(
              color: btnBg,
              borderRadius: BorderRadius.circular(radius),
              boxShadow: isFlow
                  ? null
                  : [
                      BoxShadow(
                        color: cs.primary.withValues(alpha: isDark ? 0.44 : 0.28),
                        blurRadius: 16,
                        spreadRadius: -4,
                        offset: const Offset(0, 6),
                      ),
                    ],
            ),
            child: Material(
              type: MaterialType.transparency,
              borderRadius: BorderRadius.circular(radius),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: widget.onPlayTap,
                customBorder: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(radius),
                ),
                child: Center(
                  child: AnimatedSwitcher(
                    duration: animated
                        ? const Duration(milliseconds: 180)
                        : Duration.zero,
                    transitionBuilder: (child, anim) => ScaleTransition(
                      scale: anim,
                      child: FadeTransition(opacity: anim, child: child),
                    ),
                    child: Icon(
                      playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                      key: ValueKey<bool>(playing),
                      size: size * 0.52,
                      color: btnFg,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
    if (widget.playTooltip != null) {
      return Tooltip(message: widget.playTooltip!, child: btn);
    }
    return btn;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    final accentPrimary = cs.primary;
    final deepGlow = _coverGlow != null
        ? Color.lerp(cs.primaryContainer, _coverGlow!, 0.28)!
        : cs.primaryContainer;

    return Padding(
      padding: EdgeInsets.only(bottom: widget.bottomMargin),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) {
          if (!_hovered) setState(() => _hovered = true);
        },
        onExit: (_) {
          if (_hovered) setState(() => _hovered = false);
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          onLongPress: widget.onLongPress,
          onSecondaryTapDown:
              widget.onSecondaryTap != null ? (_) => widget.onSecondaryTap!() : null,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final maxW = constraints.maxWidth.isFinite
                  ? constraints.maxWidth
                  : MediaQuery.sizeOf(context).width;
              final wide = maxW >= 560;
              final coverSize = wide ? 58.0 : 48.0;
              final coverRadius = wide ? 14.0 : 12.0;
              final playSize = wide ? 46.0 : 42.0;

              final isFlow = isFlowSurfacePreset();
              final flowInk =
                  isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
              final flowHairline =
                  flowInk.withValues(alpha: isDark ? 0.085 : 0.09);

              return DecoratedBox(
                decoration: isFlow
                    ? BoxDecoration(
                        color: _hovered
                            ? flowInk.withValues(alpha: 0.036)
                            : Colors.transparent,
                        border: Border(
                          bottom: BorderSide(color: flowHairline, width: 1),
                        ),
                      )
                    : const BoxDecoration(),
                child: Stack(
                  children: [
                    if (!isFlow)
                      Positioned.fill(
                        child: IgnorePointer(
                          child: PolySilkWave(
                            showGlow: true,
                            showStrands: true,
                            boosted: widget.isPlaying,
                            hovered: _hovered,
                            deepGlowOverride: deepGlow,
                            isPlayingOverride: widget.isPlaying ? true : null,
                          ),
                        ),
                      ),
                    Padding(
                      padding: wide
                          ? const EdgeInsets.fromLTRB(12, 13, 10, 13)
                          : const EdgeInsets.fromLTRB(6, 10, 4, 10),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          _buildArtwork(cs, accentPrimary, coverSize, coverRadius),
                          SizedBox(width: wide ? 14 : 11),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  widget.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: wide ? 18.5 : 16,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: -0.25,
                                    height: 1.2,
                                    color: isFlow ? flowInk : cs.onSurface,
                                  ),
                                ),
                                if (widget.subtitle.isNotEmpty) ...[
                                  SizedBox(height: wide ? 3 : 2),
                                  Text(
                                    widget.subtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: wide ? 13.5 : 12.5,
                                      fontWeight: FontWeight.w500,
                                      color: isFlow
                                          ? flowInk.withValues(
                                              alpha: isDark ? 0.54 : 0.56,
                                            )
                                          : cs.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          if (widget.onMenuTap != null) ...[
                            SizedBox(width: wide ? 10 : 4),
                            IconButton(
                              tooltip: tr('Ещё'),
                              onPressed: widget.onMenuTap,
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints.tightFor(
                                width: 36,
                                height: 36,
                              ),
                              icon: Icon(
                                Icons.more_vert_rounded,
                                size: 20,
                                color: isFlow
                                    ? flowInk.withValues(
                                        alpha: isDark ? 0.54 : 0.56,
                                      )
                                    : cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                          if (widget.onPlayTap != null) ...[
                            SizedBox(
                              width: widget.onMenuTap != null
                                  ? (wide ? 4 : 2)
                                  : (wide ? 12 : 8),
                            ),
                            _buildPlayButton(cs, isDark, playSize),
                          ] else ...[
                            const SizedBox(width: 8),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 24,
                              color: isFlow
                                  ? flowInk.withValues(
                                      alpha: isDark ? 0.54 : 0.56,
                                    )
                                  : cs.onSurfaceVariant,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Borderless ambient spotlight card for lyric-matched search hits.
class LyricHitCard extends StatefulWidget {
  const LyricHitCard({
    super.key,
    required this.track,
    required this.line,
    required this.query,
    this.isPlayingOverride,
    this.onPlayTap,
    this.onMenuTap,
  });

  final Track track;
  final String line;
  final String query;
  final bool? isPlayingOverride;
  final VoidCallback? onPlayTap;
  final VoidCallback? onMenuTap;

  @override
  State<LyricHitCard> createState() => _LyricHitCardState();
}

class _LyricHitCardState extends State<LyricHitCard> {
  bool _isCurrent = false;
  bool _isPlaying = false;
  StreamSubscription<MediaItem?>? _mediaSub;
  StreamSubscription<bool>? _playSub;

  bool get _effectivePlaying => widget.isPlayingOverride ?? (_isCurrent && _isPlaying);

  @override
  void initState() {
    super.initState();
    _syncAudioState();
    _hookAudio();
  }

  @override
  void didUpdateWidget(covariant LyricHitCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.track.url != widget.track.url ||
        oldWidget.track.id != widget.track.id ||
        oldWidget.track.source != widget.track.source ||
        oldWidget.isPlayingOverride != widget.isPlayingOverride) {
      _syncAudioState();
    }
  }

  @override
  void dispose() {
    _mediaSub?.cancel();
    _playSub?.cancel();
    super.dispose();
  }

  void _syncAudioState() {
    final h = _safeLyricHitAudio();
    final cur = h?.current;
    final t = widget.track;
    final curMatch = cur != null &&
        (cur.url == t.url ||
            (cur.source.isNotEmpty &&
                cur.id.isNotEmpty &&
                cur.source == t.source &&
                cur.id == t.id));
    _isCurrent = curMatch;
    _isPlaying = curMatch && (h?.player.playing ?? false);
  }

  void _hookAudio() {
    final h = _safeLyricHitAudio();
    if (h == null) return;
    _mediaSub = h.mediaItem.listen((_) {
      if (!mounted) return;
      final prevCur = _isCurrent;
      final prevPlay = _isPlaying;
      _syncAudioState();
      if (prevCur != _isCurrent || prevPlay != _isPlaying) setState(() {});
    });
    _playSub = h.player.playingStream.listen((_) {
      if (!mounted) return;
      final prevPlay = _isPlaying;
      _syncAudioState();
      if (prevPlay != _isPlaying) setState(() {});
    });
  }

  void _handlePlayTap() {
    tick();
    if (widget.onPlayTap != null) {
      widget.onPlayTap!();
      return;
    }
    final h = _safeLyricHitAudio();
    if (h == null) return;
    if (_isCurrent) {
      _isPlaying ? h.pause() : h.play();
    } else {
      h.playList([widget.track], 0);
    }
  }

  void _handleMenuTap() {
    tick();
    if (widget.onMenuTap != null) {
      widget.onMenuTap!();
      return;
    }
    showTrackMenu(context, widget.track);
  }

  @override
  Widget build(BuildContext context) => SearchSpotlightCard(
    title: widget.track.title,
    subtitle: widget.track.artist,
    artworkUrl: widget.track.artwork,
    circularArtwork: false,
    fallbackIcon: Icons.music_note_rounded,
    isPlaying: _effectivePlaying,
    onTap: _handlePlayTap,
    onLongPress: _handleMenuTap,
    onSecondaryTap: _handleMenuTap,
    onMenuTap: _handleMenuTap,
    onPlayTap: _handlePlayTap,
  );
}

class _LyricPlayRingPainter extends CustomPainter {
  _LyricPlayRingPainter({
    required this.phase,
    required this.color,
    required this.buttonSize,
    required this.cornerRadius,
  }) : super(repaint: phase);

  final ValueNotifier<double> phase;
  final Color color;
  final double buttonSize;
  final double cornerRadius;

  @override
  void paint(Canvas canvas, Size size) {
    final cycle = (phase.value * 0.35) % 1.0;
    final eased = Curves.easeOut.transform(cycle);
    final expand = 2.0 + eased * 10.0;
    final alpha = ((1.0 - eased) * 0.52).clamp(0.0, 0.52);
    if (alpha <= 0.01) return;

    final rect = Rect.fromCenter(
      center: Offset(size.width * 0.5, size.height * 0.5),
      width: buttonSize + expand,
      height: buttonSize + expand,
    );
    final rrect = RRect.fromRectAndRadius(
      rect,
      Radius.circular(cornerRadius + expand * 0.35),
    );
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..color = color.withValues(alpha: alpha);
    canvas.drawRRect(rrect, paint);
  }

  @override
  bool shouldRepaint(covariant _LyricPlayRingPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.buttonSize != buttonSize ||
      oldDelegate.cornerRadius != cornerRadius;
}

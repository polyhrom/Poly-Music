import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'art.dart' show artImage;
import 'artist_avatars.dart' show lookupArtistAvatar;
import 'artist_page.dart' show showTrackMenu;
import 'desktop/desktop_theme_tokens.dart' show DesktopNavScope, DesktopTokens;
import 'history.dart' show WeekData, historyVersion, weekSummary;
import 'i18n.dart' show tr, plural, appLang;
import 'main.dart' show audio;
import 'stats_tiles.dart' show artistAvatarLookup;
import 'sync.dart' show syncVersion;

bool _isDesktopShareEnv(BuildContext context) {
  if (DesktopNavScope.peek(context) != null) return true;
  if (kIsWeb) return false;
  return defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux ||
      defaultTargetPlatform == TargetPlatform.macOS;
}

ThemeData _opaqueWeekDialogTheme(BuildContext context) {
  final base = Theme.of(context);
  final cs = base.colorScheme;
  return base.copyWith(
    colorScheme: cs.copyWith(
      surfaceContainerLowest: DesktopTokens.s1,
      surfaceContainerLow: DesktopTokens.s2,
      surfaceContainer: DesktopTokens.s3,
      surfaceContainerHigh: DesktopTokens.s4,
      surfaceContainerHighest: const Color(0xFF3E3B44),
      outlineVariant: DesktopTokens.outv,
    ),
  );
}

/// Centered opaque Desktop modal for sharing «Моя неделя» as PNG or via OS share.
Future<void> showDesktopWeekShareDialog(
  BuildContext context, {
  WeekData? initialData,
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (_) => _DesktopWeekShareDialog(initialData: initialData),
  );
}

class _DesktopWeekShareDialog extends StatefulWidget {
  const _DesktopWeekShareDialog({this.initialData});

  final WeekData? initialData;

  @override
  State<_DesktopWeekShareDialog> createState() =>
      _DesktopWeekShareDialogState();
}

class _DesktopWeekShareDialogState extends State<_DesktopWeekShareDialog> {
  final GlobalKey _cardKey = GlobalKey();
  late Future<WeekData> _weekFuture = widget.initialData != null
      ? Future<WeekData>.value(widget.initialData!)
      : weekSummary();
  bool _busy = false;

  void _retryLoad() {
    if (!mounted) return;
    setState(() {
      _weekFuture = weekSummary();
    });
  }

  Future<Uint8List?> _capturePngBytes() async {
    final ro = _cardKey.currentContext?.findRenderObject();
    if (ro is! RenderRepaintBoundary) return null;
    final image = await ro.toImage(pixelRatio: 2.0);
    try {
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      return byteData?.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }

  Future<void> _savePng(WeekData d) async {
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final bytes = await _capturePngBytes();
      if (bytes == null) throw StateError('RepaintBoundary unavailable');
      final stamp =
          '${d.to.year}-${d.to.month.toString().padLeft(2, '0')}-${d.to.day.toString().padLeft(2, '0')}';
      if (kIsWeb) {
        await SharePlus.instance.share(
          ShareParams(
            files: [
              XFile.fromData(
                bytes,
                mimeType: 'image/png',
                name: 'poly-week-$stamp.png',
              ),
            ],
          ),
        );
        return;
      }
      Directory? dir;
      try {
        dir = await getDownloadsDirectory();
      } catch (_) {}
      if (dir == null || !await dir.exists()) {
        dir = await getTemporaryDirectory();
      }
      final sep = Platform.pathSeparator;
      var outFile = File('${dir.path}${sep}poly-week-$stamp.png');
      if (await outFile.exists()) {
        outFile = File(
          '${dir.path}${sep}poly-week-$stamp-${DateTime.now().millisecondsSinceEpoch}.png',
        );
      }
      await outFile.writeAsBytes(bytes, flush: true);
      if (!mounted) return;
      messenger?.showSnackBar(
        SnackBar(
          content: Text('${tr('Сохранено')}: ${outFile.path}'),
          action: SnackBarAction(
            label: tr('Копировать'),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: outFile.path));
            },
          ),
        ),
      );
    } catch (_) {
      if (mounted) {
        messenger?.showSnackBar(SnackBar(content: Text(tr('Не получилось'))));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _sharePng() async {
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final bytes = await _capturePngBytes();
      if (bytes == null) throw StateError('RepaintBoundary unavailable');
      if (kIsWeb) {
        await SharePlus.instance.share(
          ShareParams(
            files: [
              XFile.fromData(
                bytes,
                mimeType: 'image/png',
                name: 'poly-week.png',
              ),
            ],
            text: tr('Моя неделя в Poly Music'),
          ),
        );
        return;
      }
      final dir = await getTemporaryDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}poly-week.png');
      await f.writeAsBytes(bytes, flush: true);
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(f.path, mimeType: 'image/png')],
          text: tr('Моя неделя в Poly Music'),
        ),
      );
    } catch (_) {
      if (mounted) {
        messenger?.showSnackBar(SnackBar(content: Text(tr('Не получилось'))));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final screen = MediaQuery.sizeOf(context);

    return Theme(
      data: _opaqueWeekDialogTheme(context),
      child: Dialog(
        backgroundColor: DesktopTokens.dialogSurface(context),
        surfaceTintColor: Colors.transparent,
        shape: DesktopTokens.dialogShape(context),
        clipBehavior: Clip.antiAlias,
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 480,
            maxHeight: math.max(320.0, screen.height - 40),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 18, 14, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        tr('Поделиться неделей'),
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: tr('Закрыть'),
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close_rounded, size: 20),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: FutureBuilder<WeekData>(
                  future: _weekFuture,
                  builder: (context, snap) {
                    if (snap.hasError) {
                      return Padding(
                        padding: const EdgeInsets.all(32),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.error_outline_rounded,
                              size: 44,
                              color: cs.onSurfaceVariant,
                            ),
                            const SizedBox(height: 12),
                            Text(
                              tr('Не удалось загрузить статистику'),
                              textAlign: TextAlign.center,
                              style: TextStyle(color: cs.onSurfaceVariant),
                            ),
                            const SizedBox(height: 12),
                            FilledButton.tonal(
                              onPressed: _retryLoad,
                              child: Text(tr('Повторить')),
                            ),
                          ],
                        ),
                      );
                    }
                    if (!snap.hasData) {
                      return const SizedBox(
                        height: 220,
                        child: Center(child: PolyLiquidLoader()),
                      );
                    }
                    final d = snap.data!;
                    if (d.plays == 0) {
                      return Padding(
                        padding: const EdgeInsets.all(32),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.insights_rounded,
                              size: 44,
                              color: cs.onSurfaceVariant,
                            ),
                            const SizedBox(height: 12),
                            Text(
                              tr('Пока мало прослушиваний — загляни через пару дней'),
                              textAlign: TextAlign.center,
                              style: TextStyle(color: cs.onSurfaceVariant),
                            ),
                          ],
                        ),
                      );
                    }
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Flexible(
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.fromLTRB(24, 4, 24, 4),
                            child: Center(
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: RepaintBoundary(
                                  key: _cardKey,
                                  child: _DesktopWeekSummaryCard(data: d),
                                ),
                              ),
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(24, 14, 24, 20),
                          child: Row(
                            children: [
                              Expanded(
                                child: FilledButton.tonalIcon(
                                  onPressed: _busy ? null : () => _savePng(d),
                                  icon: const Icon(
                                    Icons.download_rounded,
                                    size: 18,
                                  ),
                                  label: Text(tr('Сохранить PNG')),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: FilledButton.icon(
                                  onPressed: _busy ? null : _sharePng,
                                  icon: const Icon(
                                    Icons.ios_share_rounded,
                                    size: 18,
                                  ),
                                  label: Text(tr('Поделиться')),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DesktopWeekSummaryCard extends StatefulWidget {
  const _DesktopWeekSummaryCard({required this.data});

  final WeekData data;

  @override
  State<_DesktopWeekSummaryCard> createState() =>
      _DesktopWeekSummaryCardState();
}

class _DesktopWeekSummaryCardState extends State<_DesktopWeekSummaryCard> {
  String? _avatarArtist;
  Future<String?>? _avatarFuture;

  @override
  void initState() {
    super.initState();
    _syncAvatarFuture();
  }

  @override
  void didUpdateWidget(covariant _DesktopWeekSummaryCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncAvatarFuture();
  }

  void _syncAvatarFuture() {
    final name = widget.data.topArtist?.$1;
    if (name == null || name.isEmpty) {
      _avatarArtist = null;
      _avatarFuture = null;
      return;
    }
    if (name == _avatarArtist && _avatarFuture != null) return;
    _avatarArtist = name;
    final fn = artistAvatarLookup ?? lookupArtistAvatar;
    _avatarFuture = fn(name).catchError((_) => null);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final d = widget.data;
    final radius = BorderRadius.circular(24);
    final usePlays = d.days.fold<double>(0.0, math.max) <= 0.0;
    final vals = usePlays
        ? [for (final p in d.dayPlays) p.toDouble()]
        : d.days;
    final maxVal = vals.fold<double>(0.0, math.max);
    final maxIdx = maxVal <= 0.0 ? -1 : vals.indexOf(maxVal);
    final ru = appLang.value == 'ru';
    const ruD = ['пн', 'вт', 'ср', 'чт', 'пт', 'сб', 'вс'];
    const enD = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

    return SizedBox(
      width: 416,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: radius,
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFF171520),
              Color(0xFF121018),
            ],
          ),
        ),
        foregroundDecoration: BoxDecoration(
          borderRadius: radius,
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.10),
            width: 1.0,
          ),
        ),
        child: ClipRRect(
          borderRadius: radius,
          child: Stack(
            children: [
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(0.92, -0.88),
                      radius: 1.15,
                      stops: const [0.0, 0.35, 0.72, 1.0],
                      colors: [
                        cs.primary.withValues(alpha: 0.42),
                        cs.primary.withValues(alpha: 0.18),
                        cs.primary.withValues(alpha: 0.04),
                        Colors.transparent,
                      ],
                    ),
                  ),
                ),
              ),
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(-0.88, 0.90),
                      radius: 1.05,
                      stops: const [0.0, 0.36, 0.74, 1.0],
                      colors: [
                        cs.tertiary.withValues(alpha: 0.30),
                        cs.tertiary.withValues(alpha: 0.12),
                        cs.tertiary.withValues(alpha: 0.03),
                        Colors.transparent,
                      ],
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(22),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      d.isAllTimeFallback
                          ? '${tr('Статистика').toUpperCase()} · ${tr('За всё время').toUpperCase()}'
                          : '${tr('Твоя неделя').toUpperCase()} · ${_weekRangeText(d.from, d.to)}',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.6,
                        color: Colors.white.withValues(alpha: 0.76),
                      ),
                    ),
                    const SizedBox(height: 10),
                    _weekHoursRow(d.hours, integerSize: 48, unitSize: 22),
                    const SizedBox(height: 6),
                    Text(
                      _weekStatsLineText(d),
                      style: TextStyle(
                        fontSize: 13.5,
                        color: Colors.white.withValues(alpha: 0.80),
                      ),
                    ),
                    const SizedBox(height: 18),
                    SizedBox(
                      height: 64,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          for (var i = 0; i < 7; i++) ...[
                            if (i > 0) const SizedBox(width: 6),
                            Expanded(
                              child: Align(
                                alignment: Alignment.bottomCenter,
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 28),
                                  child: Container(
                                    width: double.infinity,
                                    height: maxVal <= 0.0
                                        ? 6.0
                                        : (vals[i] / maxVal * 64.0)
                                            .clamp(6.0, 64.0),
                                    decoration: BoxDecoration(
                                      color: i == maxIdx
                                          ? Colors.white.withValues(alpha: 0.90)
                                          : Colors.white.withValues(alpha: 0.22),
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        for (var i = 0; i < 7; i++) ...[
                          if (i > 0) const SizedBox(width: 6),
                          Expanded(
                            child: Center(
                              child: Text(
                                ru
                                    ? ruD[(d.from.add(Duration(days: i)).weekday -
                                            1) %
                                        7]
                                    : enD[(d.from.add(Duration(days: i)).weekday -
                                            1) %
                                        7],
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: i == maxIdx
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  color: Colors.white.withValues(
                                    alpha: i == maxIdx ? 0.92 : 0.62,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    if (d.topArtist != null) ...[
                      const SizedBox(height: 16),
                      _buildTopArtistCard(d.topArtist!),
                    ],
                    if (d.topTracks.isNotEmpty) ...[
                      const SizedBox(height: 14),
                      for (var i = 0; i < d.topTracks.length && i < 3; i++)
                        _buildTopTrackRow(d, i),
                    ],
                    const SizedBox(height: 14),
                    Text(
                      '♪ Poly Music',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: Colors.white.withValues(alpha: 0.68),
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
  }

  Widget _buildTopArtistCard((String, int) ta) {
    final (name, n) = ta;
    final letter = name.isNotEmpty ? name.characters.first.toUpperCase() : '?';
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
      ),
      child: Row(
        children: [
          FutureBuilder<String?>(
            future: _avatarFuture,
            builder: (context, snap) => _weekArtistAvatar(
              url: snap.data,
              letter: letter,
              size: 48,
              fallbackAlpha: 0.14,
              fontSize: 20,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tr('Артист недели'),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: Colors.white.withValues(alpha: 0.72),
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    color: Colors.white,
                  ),
                ),
                Text(
                  '$n ${plural(n, 'прослушивание', 'прослушивания', 'прослушиваний', 'listen', 'listens')}',
                  style: TextStyle(
                    fontSize: 12,
                    color: Colors.white.withValues(alpha: 0.76),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTopTrackRow(WeekData d, int i) {
    final (t, count) = d.topTracks[i];
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          SizedBox(
            width: 18,
            child: Text(
              '${i + 1}',
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w900,
                color: Colors.white.withValues(alpha: 0.72),
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          const SizedBox(width: 8),
          _weekTrackThumb(t.artwork, fallbackAlpha: 0.12),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  t.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
                if (t.artist.trim().isNotEmpty)
                  Text(
                    t.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: Colors.white.withValues(alpha: 0.68),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(
            '$count×',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: Colors.white.withValues(alpha: 0.66),
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

String _weekRangeText(DateTime from, DateTime to) {
  final ru = appLang.value == 'ru';
  const ruM = [
    'янв',
    'фев',
    'мар',
    'апр',
    'май',
    'июн',
    'июл',
    'авг',
    'сен',
    'окт',
    'ноя',
    'дек',
  ];
  const enM = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  if (ru) {
    if (from.month == to.month) return '${from.day}–${to.day} ${ruM[from.month - 1]}';
    return '${from.day} ${ruM[from.month - 1]} – ${to.day} ${ruM[to.month - 1]}';
  }
  if (from.month == to.month) return '${enM[from.month - 1]} ${from.day}–${to.day}';
  return '${enM[from.month - 1]} ${from.day} – ${enM[to.month - 1]} ${to.day}';
}

Widget _weekHoursRow(
  double h, {
  double integerSize = 64,
  double unitSize = 26,
}) {
  final ru = appLang.value == 'ru';
  final tenths = (h * 10).round();
  final ip = tenths ~/ 10;
  final dp = tenths % 10;
  final dec = ru ? ',$dp' : '.$dp';
  final unit = ru ? ' ч' : ' h';
  return Row(
    crossAxisAlignment: CrossAxisAlignment.end,
    children: [
      Text(
        '$ip',
        style: TextStyle(
          fontSize: integerSize,
          height: 1.0,
          fontWeight: FontWeight.w900,
          color: Colors.white,
          letterSpacing: -2,
        ),
      ),
      Text(
        dec,
        style: TextStyle(
          fontSize: unitSize,
          fontWeight: FontWeight.w900,
          color: Colors.white,
        ),
      ),
      Text(
        unit,
        style: TextStyle(
          fontSize: unitSize,
          fontWeight: FontWeight.w900,
          color: Colors.white,
        ),
      ),
    ],
  );
}

String _weekStatsLineText(WeekData d) {
  final ru = appLang.value == 'ru';
  final plays = d.plays;
  final pWord = plural(plays, 'трек', 'трека', 'треков', 'track', 'tracks');
  final buf = StringBuffer('$plays $pWord');
  if (d.prevHours != 0) {
    final diff = (d.hours - d.prevHours).abs();
    final n = ru
        ? diff.toStringAsFixed(1).replaceAll('.', ',')
        : diff.toStringAsFixed(1);
    final cmp = d.hours >= d.prevHours
        ? tr('на {n} ч больше, чем на прошлой')
        : tr('на {n} ч меньше, чем на прошлой');
    buf.write(' · ${cmp.replaceAll('{n}', n)}');
  }
  return buf.toString();
}

class WeekPage extends StatefulWidget {
  const WeekPage({super.key});

  @override
  State<WeekPage> createState() => _WeekPageState();
}

class _WeekPageState extends State<WeekPage> {
  final _cardKey = GlobalKey();
  bool _busy = false;
  late Future<WeekData> _week;
  String? _cachedArtistName;
  Future<String?>? _artistAvatarFuture;

  @override
  void initState() {
    super.initState();
    _week = weekSummary();
    syncVersion.addListener(_reloadWeek);
    historyVersion.addListener(_reloadWeek);
  }

  @override
  void dispose() {
    syncVersion.removeListener(_reloadWeek);
    historyVersion.removeListener(_reloadWeek);
    super.dispose();
  }

  void _reloadWeek() {
    if (!mounted) return;
    setState(() {
      _week = weekSummary();
    });
  }

  Future<String?>? _avatarFor(String name) {
    if (_cachedArtistName == name && _artistAvatarFuture != null) {
      return _artistAvatarFuture;
    }
    _cachedArtistName = name;
    final fn = artistAvatarLookup ?? lookupArtistAvatar;
    _artistAvatarFuture = fn(name).catchError((_) => null);
    return _artistAvatarFuture;
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final isDesktop = _isDesktopShareEnv(context);
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: isDesktop ? Text(tr('Поделиться неделей')) : null,
      ),
      body: FutureBuilder<WeekData>(
        future: _week,
        builder: (context, snap) {
          if (snap.hasError) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.error_outline_rounded, size: 44, color: t.colorScheme.onSurfaceVariant),
                  const SizedBox(height: 12),
                  Text(tr('Не удалось загрузить статистику'), textAlign: TextAlign.center, style: TextStyle(color: t.colorScheme.onSurfaceVariant)),
                  const SizedBox(height: 12),
                  FilledButton.tonal(onPressed: _reloadWeek, child: Text(tr('Повторить'))),
                ]),
              ),
            );
          }
          if (!snap.hasData) return const Center(child: PolyLiquidLoader());
          final d = snap.data!;
          if (d.plays == 0) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.insights_rounded, size: 48, color: t.colorScheme.onSurfaceVariant),
                  const SizedBox(height: 12),
                  Text(tr('Пока мало прослушиваний — загляни через пару дней'), textAlign: TextAlign.center, style: TextStyle(color: t.colorScheme.onSurfaceVariant)),
                ]),
              ),
            );
          }
          if (isDesktop) {
            return Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 464),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: RepaintBoundary(
                          key: _cardKey,
                          child: _DesktopWeekSummaryCard(data: d),
                        ),
                      ),
                      const SizedBox(height: 16),
                      Row(
                        children: [
                          Expanded(
                            child: FilledButton.tonalIcon(
                              onPressed: _busy ? null : () => _share(save: true, data: d),
                              icon: const Icon(Icons.download_rounded),
                              label: Text(tr('Сохранить PNG')),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: FilledButton.icon(
                              onPressed: _busy ? null : () => _share(save: false, data: d),
                              icon: const Icon(Icons.ios_share_rounded),
                              label: Text(tr('Поделиться')),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            );
          }
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              RepaintBoundary(
                key: _cardKey,
                child: AspectRatio(
                  aspectRatio: 9 / 16,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(28),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        DecoratedBox(
                          decoration: BoxDecoration(color: t.colorScheme.surfaceContainerHigh),
                        ),
                        DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: RadialGradient(
                              center: const Alignment(1.0, -1.0),
                              radius: 1.2,
                              colors: [
                                t.colorScheme.primary.withValues(alpha: 0.85),
                                t.colorScheme.primary.withValues(alpha: 0),
                              ],
                            ),
                          ),
                        ),
                        DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: RadialGradient(
                              center: const Alignment(-1.0, 1.0),
                              radius: 1.0,
                              colors: [
                                t.colorScheme.tertiary.withValues(alpha: 0.7),
                                t.colorScheme.tertiary.withValues(alpha: 0),
                              ],
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.all(20),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                d.isAllTimeFallback
                                    ? '${tr('Статистика').toUpperCase()} · ${tr('За всё время').toUpperCase()}'
                                    : '${tr('Твоя неделя').toUpperCase()} · ${_weekRangeText(d.from, d.to)}',
                                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xD9FFFFFF), letterSpacing: 0.3),
                              ),
                              const SizedBox(height: 12),
                              _weekHoursRow(d.hours),
                              const SizedBox(height: 8),
                              Text(
                                _weekStatsLineText(d),
                                style: const TextStyle(fontSize: 14, color: Color(0xD9FFFFFF)),
                              ),
                              const SizedBox(height: 24),
                              _bars(d),
                              if (d.topArtist != null) ...[
                                const SizedBox(height: 24),
                                _artist(d.topArtist!),
                              ],
                              if (d.topTracks.isNotEmpty) ...[
                                const SizedBox(height: 24),
                                for (var i = 0; i < d.topTracks.length && i < 3; i++)
                                  _trackRow(d, i),
                              ],
                              const Spacer(),
                              const Text('♪ Poly Music', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Color(0xB3FFFFFF))),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.tonalIcon(
                      onPressed: _busy ? null : () => _share(save: true, data: d),
                      icon: const Icon(Icons.download_rounded),
                      label: Text(tr('Сохранить')),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _busy ? null : () => _share(save: false, data: d),
                      icon: const Icon(Icons.ios_share_rounded),
                      label: Text(tr('Поделиться')),
                    ),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _bars(WeekData d) {
    final ru = appLang.value == 'ru';
    const ruD = ['пн', 'вт', 'ср', 'чт', 'пт', 'сб', 'вс'];
    const enD = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    final max = d.days.reduce((a, b) => a > b ? a : b);
    final maxIdx = max == 0 ? -1 : d.days.indexOf(max);
    return Column(
      children: [
        SizedBox(
          height: 56,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              for (var i = 0; i < 7; i++) ...[
                if (i > 0) const SizedBox(width: 6),
                Expanded(
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 28),
                      child: Container(
                        width: double.infinity,
                        height: max == 0 ? 4 : (d.days[i] / max * 56).clamp(4.0, 56.0),
                        decoration: BoxDecoration(
                          color: i == maxIdx
                              ? Colors.white.withValues(alpha: 0.90)
                              : Colors.white.withValues(alpha: 0.28),
                          borderRadius: BorderRadius.circular(8),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            for (var i = 0; i < 7; i++) ...[
              if (i > 0) const SizedBox(width: 6),
              Expanded(
                child: Center(
                  child: Text(
                    ru ? ruD[(d.from.add(Duration(days: i)).weekday - 1) % 7] : enD[(d.from.add(Duration(days: i)).weekday - 1) % 7],
                    style: const TextStyle(fontSize: 10.5, color: Color(0xB3FFFFFF)),
                  ),
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }

  Widget _artist((String, int) ta) {
    final (name, n) = ta;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.25), borderRadius: BorderRadius.circular(18)),
      child: Row(
        children: [
          FutureBuilder<String?>(
            future: _avatarFor(name),
            builder: (context, snap) => _weekArtistAvatar(
              url: snap.data,
              letter: name.isNotEmpty ? name.characters.first.toUpperCase() : '?',
              size: 56,
              fallbackAlpha: 0.15,
              fontSize: 24,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(tr('Артист недели'), style: const TextStyle(fontSize: 12.5, color: Color(0xCCFFFFFF))),
                const SizedBox(height: 2),
                Text(name, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: Colors.white)),
                const SizedBox(height: 2),
                Text('$n ${plural(n, 'прослушивание', 'прослушивания', 'прослушиваний', 'listen', 'listens')}', style: const TextStyle(fontSize: 12.5, color: Color(0xCCFFFFFF))),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _trackRow(WeekData d, int i) {
    final (t, _) = d.topTracks[i];
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => audio.playList([for (final (tt, _) in d.topTracks) tt], i),
      onLongPress: () => showTrackMenu(context, t),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            Text('${i + 1}', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w900, color: Color(0xB3FFFFFF))),
            const SizedBox(width: 10),
            _weekTrackThumb(t.artwork, fallbackAlpha: 0.1),
            const SizedBox(width: 10),
            Expanded(
              child: Text('${t.title} · ${t.artist}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, color: Colors.white)),
            ),
            if (!_busy) ...[
              const SizedBox(width: 4),
              IconButton(
                tooltip: tr('Ещё'),
                onPressed: () => showTrackMenu(context, t),
                style: IconButton.styleFrom(
                  padding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  minimumSize: const Size.square(28),
                  fixedSize: const Size.square(28),
                ),
                icon: const Icon(Icons.more_vert_rounded, size: 18, color: Color(0xB3FFFFFF)),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _share({required bool save, WeekData? data}) async {
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final isDesktop = _isDesktopShareEnv(context);
    try {
      final ro = _cardKey.currentContext?.findRenderObject();
      if (ro is! RenderRepaintBoundary) {
        throw StateError('RepaintBoundary unavailable');
      }
      final image = await ro.toImage(pixelRatio: isDesktop ? 2.0 : 3.0);
      late final Uint8List bytes;
      try {
        final bd = await image.toByteData(format: ui.ImageByteFormat.png);
        if (bd == null) throw StateError('PNG encoding failed');
        bytes = bd.buffer.asUint8List();
      } finally {
        image.dispose();
      }
      final stamp = data != null
          ? '${data.to.year}-${data.to.month.toString().padLeft(2, '0')}-${data.to.day.toString().padLeft(2, '0')}'
          : '${DateTime.now().millisecondsSinceEpoch}';
      if (kIsWeb) {
        await SharePlus.instance.share(
          ShareParams(
            files: [
              XFile.fromData(
                bytes,
                mimeType: 'image/png',
                name: 'poly-week-$stamp.png',
              ),
            ],
            text: save ? null : tr('Моя неделя в Poly Music'),
          ),
        );
        return;
      }
      if (save && isDesktop) {
        Directory? dir;
        try {
          dir = await getDownloadsDirectory();
        } catch (_) {}
        if (dir == null || !await dir.exists()) {
          dir = await getTemporaryDirectory();
        }
        final sep = Platform.pathSeparator;
        final outFile = File('${dir.path}${sep}poly-week-$stamp.png');
        await outFile.writeAsBytes(bytes, flush: true);
        if (mounted) {
          messenger?.showSnackBar(
            SnackBar(content: Text('${tr('Сохранено')}: ${outFile.path}')),
          );
        }
        return;
      }
      final dir = await getTemporaryDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}poly-week.png');
      await f.writeAsBytes(bytes, flush: true);
      await SharePlus.instance.share(ShareParams(files: [XFile(f.path, mimeType: 'image/png')], text: save ? null : tr('Моя неделя в Poly Music')));
    } catch (_) {
      if (mounted) {
        messenger?.showSnackBar(SnackBar(content: Text(tr('Не получилось'))));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }
}

/// Circular artist avatar with an inset 1px foreground border to prevent edge bleed.
Widget _weekArtistAvatar({
  required String? url,
  required String letter,
  required double size,
  required double fallbackAlpha,
  required double fontSize,
}) {
  final hasArt = url != null && url.isNotEmpty;
  return SizedBox.square(
    dimension: size,
    child: Container(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: hasArt ? DesktopTokens.s3 : Colors.white.withValues(alpha: fallbackAlpha),
      ),
      foregroundDecoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.10),
          width: 1.0,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(0.5),
        child: ClipOval(
          child: hasArt
              ? SizedBox.expand(child: artImage(url, size: size))
              : Center(
                  child: Text(
                    letter,
                    style: TextStyle(
                      fontSize: fontSize,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                    ),
                  ),
                ),
        ),
      ),
    ),
  );
}

/// 36x36 track cover thumbnail with an inset 1px foreground border.
Widget _weekTrackThumb(String? artwork, {required double fallbackAlpha}) {
  final hasArt = artwork != null && artwork.isNotEmpty;
  final outerRadius = BorderRadius.circular(8);
  return SizedBox.square(
    dimension: 36,
    child: Container(
      decoration: BoxDecoration(
        color: hasArt ? DesktopTokens.s3 : Colors.white.withValues(alpha: fallbackAlpha),
        borderRadius: outerRadius,
      ),
      foregroundDecoration: BoxDecoration(
        borderRadius: outerRadius,
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.08),
          width: 1.0,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(0.5),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(7.5),
          child: hasArt
              ? SizedBox.expand(child: artImage(artwork, size: 36))
              : const Center(
                  child: Icon(Icons.music_note_rounded, color: Colors.white, size: 18),
                ),
        ),
      ),
    ),
  );
}

// Poly Music — «Итоги года 2026» (Avant-Garde Editorial Zine × Horizon Optics)
// Seven full-bleed collectible art posters built on bespoke darkroom & risograph
// print plates (`assets/year_review/*.webp`), brutalist Cyrillic typography
// (`Oswald` condensed, `Unbounded` wide, `JetBrainsMono` indices), real optical
// motion-blur display type, and a dual-edition (Matrix / Paper) 9:16 share poster.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'art.dart' show artImage;
import 'artist_avatars.dart' show lookupArtistAvatar;
import 'avatar.dart' show PolyStarburstMark;
import 'i18n.dart' show decimal, plural, tr;
import 'main.dart' show audio;
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'src/rust/api/core.dart' show Track;
import 'stats_tiles.dart' show artistAvatarLookup;
import 'year_review_data.dart';

const _kPlateCover = 'assets/year_review/plate_01_cover.webp';
const _kPlateTime = 'assets/year_review/plate_02_time.webp';
const _kPlateArtist = 'assets/year_review/plate_03_artist.webp';
const _kPlateTracks = 'assets/year_review/plate_04_tracks.webp';
const _kPlateArchetype = 'assets/year_review/plate_05_archetype.webp';
const _kPlateCollection = 'assets/year_review/plate_06_collection.webp';
const _kPlateCollectorDark = 'assets/year_review/plate_07_collector_dark.webp';
const _kPlateCollectorPaper = 'assets/year_review/plate_07_collector_paper.webp';

/// Opens the fullscreen «Итоги года 2026» Editorial Poster Stories experience.
Future<void> openYearReview(
  BuildContext context, {
  YearReviewData? initialData,
}) async {
  unawaited(markYearReview2026Seen());
  await Navigator.of(context, rootNavigator: true).push(
    PageRouteBuilder<void>(
      opaque: true,
      transitionDuration: const Duration(milliseconds: 340),
      reverseTransitionDuration: const Duration(milliseconds: 220),
      pageBuilder: (_, _, _) => YearReviewPage(initialData: initialData),
      transitionsBuilder: (_, anim, _, child) => FadeTransition(
        opacity: CurvedAnimation(parent: anim, curve: Curves.easeOutCubic),
        child: child,
      ),
    ),
  );
}

/// Flow-native Swiss archival entry banner shown automatically Dec 31 – Jan 15
/// on both Mobile & Desktop (adapts seamlessly to Flow Matrix & Flow Paper).
class YearReviewBannerCard extends StatelessWidget {
  const YearReviewBannerCard({
    super.key,
    this.compact = false,
    this.onTap,
  });

  final bool compact;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF0A0B0E) : const Color(0xFFECEAE3);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ink2 = isDark ? const Color(0xFF8E95A3) : const Color(0xFF6B6B73);
    final hairline = ink.withValues(alpha: 0.14);
    final swatchSize = compact ? 52.0 : 60.0;

    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap ?? () => openYearReview(context),
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 12 : 16,
            vertical: compact ? 11 : 14,
          ),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            color: bg,
            border: Border.all(color: hairline, width: 1.0),
          ),
          child: Row(
            children: [
              // Miniature reeded-glass optical cover swatch
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: SizedBox(
                  width: swatchSize,
                  height: swatchSize,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Image.asset(
                        _kPlateCover,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) =>
                            const ColoredBox(color: Color(0xFF0A0B0E)),
                      ),
                      DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.22),
                            width: 0.9,
                          ),
                        ),
                      ),
                      Center(
                        child: PolyStarburstMark(
                          size: compact ? 22 : 26,
                          color: Colors.white,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Text(
                          'ARCHIVE // 2026',
                          style: TextStyle(
                            fontFamily: 'JetBrainsMono',
                            fontSize: 9.5,
                            fontWeight: FontWeight.w600,
                            color: ink2,
                            letterSpacing: 1.4,
                          ),
                        ),
                        const SizedBox(width: 8),
                        const _PolyPrismDots(size: 4.5),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      tr('Твои итоги года готовы!'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: compact ? 14.5 : 15.5,
                        fontWeight: FontWeight.w800,
                        color: ink,
                        letterSpacing: -0.3,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      tr('Любимые артисты, часы музыки и твоя музыкальная карточка 2026'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: ink2,
                        height: 1.25,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: ink,
                ),
                child: Icon(
                  Icons.arrow_forward_rounded,
                  size: 17,
                  color: isDark ? Colors.black : Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class YearReviewPage extends StatefulWidget {
  const YearReviewPage({super.key, this.initialData});

  final YearReviewData? initialData;

  @override
  State<YearReviewPage> createState() => _YearReviewPageState();
}

class _YearReviewPageState extends State<YearReviewPage>
    with TickerProviderStateMixin {
  static const int _slideCount = 7;
  static const Duration _slideDuration = Duration(seconds: 8);

  late Future<YearReviewData> _dataFuture;
  late final AnimationController _progress;
  late final PageController _pageCtrl;

  final FocusNode _focusNode = FocusNode();
  final GlobalKey _shareCardKey = GlobalKey();

  int _index = 0;
  int? _programmaticTarget;
  bool _paused = false;
  bool _sharing = false;
  bool _sharePosterPaper = false;
  int? _playingTrackIdx;
  String? _topArtistAvatarName;
  Future<String?>? _topArtistAvatarFuture;

  bool get _isDesktop =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS);

  // Paper slides: Slide 002 (Time), Slide 006 (Torn Zine Collection), Slide 007 Paper edition
  bool get _isLightChrome =>
      _index == 1 ||
      _index == 5 ||
      (_index == _slideCount - 1 && _sharePosterPaper);

  @override
  void initState() {
    super.initState();
    _dataFuture = widget.initialData != null
        ? Future<YearReviewData>.value(widget.initialData!)
        : loadYearReviewData();
    _pageCtrl = PageController();
    _progress = AnimationController(vsync: this, duration: _slideDuration)
      ..addStatusListener((status) {
        if (status == AnimationStatus.completed && mounted) {
          if (_index < _slideCount - 1) {
            _goTo(_index + 1);
          }
        }
      });
    _startProgressIfReady();
  }

  void _startProgressIfReady() {
    _dataFuture.then((d) {
      if (!mounted) return;
      if (d.hasEnoughData && !_paused && _index < _slideCount - 1) {
        _progress.forward(from: 0);
      }
      if (d.topArtists.isNotEmpty) {
        _ensureArtistAvatar(d.topArtists.first.$1);
      }
    }).catchError((_) {});
  }

  void _ensureArtistAvatar(String name) {
    if (name.isEmpty || _topArtistAvatarName == name) return;
    _topArtistAvatarName = name;
    final fn = artistAvatarLookup ?? lookupArtistAvatar;
    setState(() {
      _topArtistAvatarFuture = fn(name).catchError((_) => null);
    });
  }

  @override
  void dispose() {
    _progress.dispose();
    _pageCtrl.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _goTo(int next) {
    final clamped = next.clamp(0, _slideCount - 1);
    _onSlideChanged(clamped);
    if (_pageCtrl.hasClients && _pageCtrl.page?.round() != clamped) {
      _programmaticTarget = clamped;
      _pageCtrl
          .animateToPage(
            clamped,
            duration: const Duration(milliseconds: 340),
            curve: const Cubic(0.22, 1.0, 0.36, 1.0),
          )
          .whenComplete(() {
        if (_programmaticTarget == clamped) {
          _programmaticTarget = null;
        }
      });
    }
  }

  void _handlePageChanged(int page) {
    final target = _programmaticTarget;
    if (target != null && page != target) return;
    if (target == page) _programmaticTarget = null;
    if (page != _index) {
      _onSlideChanged(page);
    }
  }

  void _onSlideChanged(int clamped) {
    if (!mounted) return;
    setState(() => _index = clamped);
    _progress.stop();
    if (clamped == _slideCount - 1) {
      _progress.value = 1.0;
    } else if (!_paused) {
      _progress.forward(from: 0);
    } else {
      _progress.value = 0;
    }
  }

  void _next() {
    if (_index < _slideCount - 1) _goTo(_index + 1);
  }

  void _prev() {
    if (_index > 0) {
      _goTo(_index - 1);
    } else {
      _goTo(0);
    }
  }

  void _togglePause() {
    setState(() => _paused = !_paused);
    if (_paused) {
      _progress.stop();
    } else if (_index < _slideCount - 1) {
      _progress.forward();
    }
  }

  Future<Uint8List?> _captureShareCard() async {
    final boundary =
        _shareCardKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return null;
    final image = await boundary.toImage(pixelRatio: 3.0);
    try {
      final bd = await image.toByteData(format: ui.ImageByteFormat.png);
      return bd?.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }

  Future<void> _saveOrShare({
    required bool saveOnly,
    required YearReviewData d,
  }) async {
    if (_sharing) return;
    setState(() => _sharing = true);
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final bytes = await _captureShareCard();
      if (bytes == null) return;
      if (kIsWeb) {
        await SharePlus.instance.share(
          ShareParams(
            files: [
              XFile.fromData(
                bytes,
                mimeType: 'image/png',
                name: 'poly-music-2026.png',
              ),
            ],
            text: saveOnly ? null : tr('Мои итоги 2026 в Poly Music'),
          ),
        );
        return;
      }
      if (saveOnly) {
        Directory? dir;
        try {
          dir = await getDownloadsDirectory();
        } catch (_) {}
        if (dir == null || !await dir.exists()) {
          dir = await getTemporaryDirectory();
        }
        final sep = Platform.pathSeparator;
        final out = File('${dir.path}${sep}poly-music-2026.png');
        await out.writeAsBytes(bytes, flush: true);
        if (!mounted) return;
        messenger?.showSnackBar(
          SnackBar(content: Text('${tr('Сохранено')}: ${out.path}')),
        );
      } else {
        final tmp = await getTemporaryDirectory();
        final file =
            File('${tmp.path}${Platform.pathSeparator}poly-music-2026.png');
        await file.writeAsBytes(bytes, flush: true);
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(file.path, mimeType: 'image/png')],
            text: tr('Мои итоги 2026 в Poly Music'),
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        messenger?.showSnackBar(
          SnackBar(content: Text(tr('Не удалось сохранить карточку'))),
        );
      }
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.sizeOf(context);
    final wideStage = _isDesktop || mq.width > 560;

    return KeyboardListener(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: (ev) {
        if (ev is! KeyDownEvent) return;
        if (ev.logicalKey == LogicalKeyboardKey.arrowRight) {
          _next();
        } else if (ev.logicalKey == LogicalKeyboardKey.arrowLeft) {
          _prev();
        } else if (ev.logicalKey == LogicalKeyboardKey.space) {
          _togglePause();
        } else if (ev.logicalKey == LogicalKeyboardKey.escape) {
          Navigator.of(context).maybePop();
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: FutureBuilder<YearReviewData>(
          future: _dataFuture,
          builder: (context, snap) {
            if (snap.hasError) return _buildErrorState(context);
            if (!snap.hasData) {
              return const Center(child: PolyLiquidLoader(color: Colors.white));
            }
            final data = snap.data!;
            if (!data.hasEnoughData) return _buildEmptyState(context);
            if (data.topArtists.isNotEmpty && _topArtistAvatarName == null) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) _ensureArtistAvatar(data.topArtists.first.$1);
              });
            }

            final stage = _buildStoryStage(context, data);
            if (!wideStage) return stage;

            return Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    _DesktopNavCircle(
                      icon: Icons.chevron_left_rounded,
                      onPressed: _index > 0 ? _prev : null,
                    ),
                    const SizedBox(width: 24),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: 440,
                        maxHeight: math.min(820.0, mq.height - 36),
                      ),
                      child: AspectRatio(
                        aspectRatio: 9 / 16.5,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(22),
                          child: Container(
                            decoration: BoxDecoration(
                              color: Colors.black,
                              borderRadius: BorderRadius.circular(22),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.16),
                                width: 1.0,
                              ),
                            ),
                            child: stage,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 24),
                    _DesktopNavCircle(
                      icon: Icons.chevron_right_rounded,
                      onPressed: _index < _slideCount - 1 ? _next : null,
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildErrorState(BuildContext context) {
    return SafeArea(
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.error_outline_rounded,
                size: 40,
                color: Colors.white.withValues(alpha: 0.72),
              ),
              const SizedBox(height: 12),
              Text(
                tr('Не удалось загрузить статистику'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.78),
                  fontSize: 14,
                ),
              ),
              const SizedBox(height: 18),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).maybePop(),
                    child: Text(
                      tr('Закрыть'),
                      style: const TextStyle(color: Colors.white70),
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.white,
                      foregroundColor: Colors.black,
                    ),
                    onPressed: () {
                      setState(() => _dataFuture = loadYearReviewData());
                      _startProgressIfReady();
                    },
                    child: Text(tr('Повторить')),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    return SafeArea(
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 340),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: SizedBox(
                    width: 132,
                    height: 132,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Image.asset(
                          _kPlateCover,
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) =>
                              const ColoredBox(color: Color(0xFF0A0B0E)),
                        ),
                        const Center(
                          child: PolyStarburstMark(size: 42, color: Colors.white),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 22),
                Text(
                  tr('Итоги года 2026').toUpperCase(),
                  style: const TextStyle(
                    fontFamily: 'Unbounded',
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 1.4,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  tr('Послушай несколько треков — и здесь появятся твои персональные итоги 2026 года!'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13.5,
                    color: Colors.white.withValues(alpha: 0.62),
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 24),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: BorderSide(color: Colors.white.withValues(alpha: 0.28)),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 26,
                      vertical: 12,
                    ),
                  ),
                  onPressed: () => Navigator.of(context).maybePop(),
                  child: Text(tr('Понятно')),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStoryStage(BuildContext context, YearReviewData d) {
    final isLight = _isLightChrome;
    final chromeInk = isLight ? const Color(0xFF0E0E10) : Colors.white;
    final chromeMuted = isLight
        ? const Color(0xFF0E0E10).withValues(alpha: 0.56)
        : Colors.white.withValues(alpha: 0.56);
    final chromeTrack = isLight
        ? const Color(0xFF0E0E10).withValues(alpha: 0.16)
        : Colors.white.withValues(alpha: 0.20);

    return ColoredBox(
      color: isLight ? const Color(0xFFECEBE4) : Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Full-bleed swipeable 7-poster PageView
          PageView.builder(
            controller: _pageCtrl,
            itemCount: _slideCount,
            onPageChanged: _handlePageChanged,
            physics: const BouncingScrollPhysics(),
            itemBuilder: (context, idx) => _buildPosterSlide(context, idx, d),
          ),

          // Tap-left / tap-right navigation zones behind buttons (disabled on interactive tracklist & share)
          if (_index != 3 && _index < _slideCount - 1)
            Positioned.fill(
              child: Padding(
                padding: const EdgeInsets.only(top: 76, bottom: 68),
                child: Row(
                  children: [
                    Expanded(
                      flex: 32,
                      child: GestureDetector(
                        behavior: HitTestBehavior.translucent,
                        onTap: _prev,
                        child: const SizedBox.expand(),
                      ),
                    ),
                    Expanded(
                      flex: 68,
                      child: GestureDetector(
                        behavior: HitTestBehavior.translucent,
                        onTap: _next,
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ],
                ),
              ),
            ),

          // Whisper-thin top progress ticks + minimal corner close/pause
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 12, 0),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        for (var i = 0; i < _slideCount; i++) ...[
                          if (i > 0) const SizedBox(width: 4),
                          Expanded(
                            child: SizedBox(
                              height: 1.5,
                              child: AnimatedBuilder(
                                animation: _progress,
                                builder: (_, _) {
                                  final val = i < _index
                                      ? 1.0
                                      : (i == _index ? _progress.value : 0.0);
                                  return LinearProgressIndicator(
                                    value: val,
                                    backgroundColor: chromeTrack,
                                    valueColor: AlwaysStoppedAnimation(chromeInk),
                                  );
                                },
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Text(
                          '00${_index + 1}',
                          style: TextStyle(
                            fontFamily: 'JetBrainsMono',
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 1.2,
                            color: chromeInk.withValues(alpha: 0.78),
                          ),
                        ),
                        const Spacer(),
                        if (_index < _slideCount - 1)
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: _togglePause,
                            child: Padding(
                              padding: const EdgeInsets.all(6),
                              child: Icon(
                                _paused
                                    ? Icons.play_arrow_rounded
                                    : Icons.pause_rounded,
                                color: chromeInk.withValues(alpha: 0.72),
                                size: 17,
                              ),
                            ),
                          ),
                        GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => Navigator.of(context).maybePop(),
                          child: Padding(
                            padding: const EdgeInsets.all(6),
                            child: Icon(
                              Icons.close_rounded,
                              color: chromeInk.withValues(alpha: 0.72),
                              size: 18,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),

          // Minimal Swiss editorial bottom bar (NO bulky Material pill blobs!)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: SafeArea(
              top: false,
              child: _index < _slideCount - 1
                  ? _buildSlideFooter(chromeInk, chromeMuted)
                  : _buildShareFooter(d, chromeInk, chromeMuted),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSlideFooter(Color ink, Color muted) {
    // On Slide 006 (torn collage), dark scraps touch bottom-left & blue ink touches bottom-right:
    // use a clean paper-tape backing on the micro tags so they stay 100% razor-sharp!
    final onTornZine = _index == 5;
    final tagBg = onTornZine ? const Color(0xFFE7E5DF).withValues(alpha: 0.92) : Colors.transparent;
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 0, 14, 12),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Container(
            padding: onTornZine
                ? const EdgeInsets.symmetric(horizontal: 7, vertical: 3)
                : EdgeInsets.zero,
            color: tagBg,
            child: Text(
              '0${_index + 1} / 0$_slideCount',
              style: TextStyle(
                fontFamily: 'JetBrainsMono',
                fontSize: 10,
                fontWeight: FontWeight.w600,
                letterSpacing: 1.4,
                color: onTornZine ? ink : muted,
              ),
            ),
          ),
          // Whisper-clean hairline editorial action (preserves exact `Дальше` text!)
          InkWell(
            onTap: _next,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: tagBg,
                border: Border(
                  bottom: BorderSide(
                    color: ink.withValues(alpha: 0.78),
                    width: 1.0,
                  ),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    tr('Дальше'),
                    style: TextStyle(
                      fontFamily: 'JetBrainsMono',
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 1.2,
                      color: ink,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    '→',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: ink,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildShareFooter(YearReviewData d, Color ink, Color muted) {
    final isPaper = _sharePosterPaper;
    final priBg = isPaper ? const Color(0xFF0E0E10) : Colors.white;
    final priFg = isPaper ? Colors.white : Colors.black;
    final border = ink.withValues(alpha: 0.24);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: InkWell(
                  onTap: _sharing
                      ? null
                      : () => _saveOrShare(saveOnly: true, d: d),
                  child: Container(
                    height: 40,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: isPaper
                          ? const Color(0xFFE6E4DC)
                          : const Color(0xFF0C0D10),
                      border: Border.all(color: border, width: 1.0),
                    ),
                    child: Text(
                      tr('Сохранить PNG'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'JetBrainsMono',
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.8,
                        color: ink,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: InkWell(
                  onTap: _sharing
                      ? null
                      : () => _saveOrShare(saveOnly: false, d: d),
                  child: Container(
                    height: 40,
                    alignment: Alignment.center,
                    color: priBg,
                    child: Text(
                      tr('Поделиться'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'JetBrainsMono',
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.9,
                        color: priFg,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              // Clean Flow underline tabs: MATRIX · PAPER
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _editionTab(
                    'MATRIX',
                    !_sharePosterPaper,
                    ink,
                    () => setState(() => _sharePosterPaper = false),
                  ),
                  const SizedBox(width: 14),
                  _editionTab(
                    'PAPER',
                    _sharePosterPaper,
                    ink,
                    () => setState(() => _sharePosterPaper = true),
                  ),
                ],
              ),
              const SizedBox(width: 8),
              Flexible(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _goTo(0),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                      tr('Посмотреть ещё раз'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'JetBrainsMono',
                        fontSize: 10.5,
                        color: muted,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _editionTab(
    String label,
    bool active,
    Color ink,
    VoidCallback onTap,
  ) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.only(bottom: 3),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: active ? ink : Colors.transparent,
              width: 1.6,
            ),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'JetBrainsMono',
            fontSize: 10,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
            letterSpacing: 1.4,
            color: active ? ink : ink.withValues(alpha: 0.44),
          ),
        ),
      ),
    );
  }

  Widget _plateBackground(String assetPath, {Color fallback = Colors.black}) {
    return Image.asset(
      assetPath,
      fit: BoxFit.cover,
      width: double.infinity,
      height: double.infinity,
      errorBuilder: (_, _, _) => ColoredBox(color: fallback),
    );
  }

  Widget _buildPosterSlide(BuildContext context, int idx, YearReviewData d) {
    switch (idx) {
      case 0:
        return _buildSlide0Cover(d);
      case 1:
        return _buildSlide1Time(d);
      case 2:
        return _buildSlide2Artists(d);
      case 3:
        return _buildSlide3Tracks(d);
      case 4:
        return _buildSlide4Archetype(d);
      case 5:
        return _buildSlide5Collection(d);
      default:
        return _buildSlide6CollectorShare(d);
    }
  }

  // ===========================================================================
  // SLIDE 001 — COVER POSTER (Horizon 079 Fluted Optical Glass · ZERO BOXES!)
  // ===========================================================================
  Widget _buildSlide0Cover(YearReviewData d) {
    return Stack(
      fit: StackFit.expand,
      children: [
        _plateBackground(_kPlateCover),
        // Subtle bottom-only vignette so bottom metadata stays crisp without dimming the glass
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.black.withValues(alpha: 0.25),
                Colors.transparent,
                Colors.transparent,
                Colors.black.withValues(alpha: 0.86),
              ],
              stops: const [0.0, 0.16, 0.72, 1.0],
            ),
          ),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 56, 20, 58),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Minimal Horizon-style top corner micro-metadata
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    _mono('POLY MUSIC', Colors.white.withValues(alpha: 0.68)),
                    _mono('ARCHIVE ${d.year}', Colors.white.withValues(alpha: 0.68)),
                  ],
                ),
                // Let the real fluted optical glass & refracted orbs shine UNOBSTRUCTED!
                const Spacer(flex: 6),
                // Monumental wide Unbounded year bleeding edge-to-edge
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    '${d.year}',
                    style: TextStyle(
                      fontFamily: 'Unbounded',
                      fontSize: 108,
                      fontWeight: FontWeight.w900,
                      height: 0.88,
                      letterSpacing: -5.0,
                      color: Colors.white,
                      shadows: [
                        Shadow(
                          color: Colors.black.withValues(alpha: 0.82),
                          blurRadius: 30,
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Container(
                  height: 0.7,
                  color: Colors.white.withValues(alpha: 0.26),
                ),
                const SizedBox(height: 12),
                // Horizon Tunes signature bottom-left / bottom-right gallery credit row
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _mono(
                            tr('ИТОГИ 2026').toUpperCase(),
                            Colors.white.withValues(alpha: 0.56),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            d.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontFamily: 'Unbounded',
                              fontSize: 22,
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.6,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    const PolyStarburstMark(size: 28, color: Colors.white),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  // ===========================================================================
  // SLIDE 002 — TIME IN MUSIC (1-to-1 SOUL × LIFE MOVES PRETTY Kinetic Paper!)
  // ===========================================================================
  Widget _buildSlide1Time(YearReviewData d) {
    final hoursStr = d.totalHours >= 10
        ? '${d.totalHours.round()}'
        : decimal(d.totalHours, 1);
    final unit = plural(
      d.totalHours.round(),
      'час',
      'часа',
      'часов',
      'hr',
      'hrs',
    ).toUpperCase();
    const ink = Color(0xFF0B0B0D);
    final inkMuted = ink.withValues(alpha: 0.62);

    return Stack(
      fit: StackFit.expand,
      children: [
        _plateBackground(_kPlateTime, fallback: const Color(0xFFECEBE4)),
        const IgnorePointer(
          child: CustomPaint(painter: _SoulBinderMarksPainter()),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(30, 56, 20, 58),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Exact LIFE MOVES PRETTY asymmetric top corner layout:
                // Bold stacked year left, delicate tiny editorial note right!
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      '${d.year ~/ 100}\n${d.year % 100}',
                      style: const TextStyle(
                        fontFamily: 'Unbounded',
                        fontSize: 16,
                        fontWeight: FontWeight.w900,
                        height: 0.96,
                        letterSpacing: -0.6,
                        color: ink,
                      ),
                    ),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          tr('ВРЕМЯ В МУЗЫКЕ').toUpperCase(),
                          style: const TextStyle(
                            fontFamily: 'JetBrainsMono',
                            fontSize: 9.5,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 1.4,
                            color: ink,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'POLY ARCHIVE // CHRONO',
                          style: TextStyle(
                            fontFamily: 'JetBrainsMono',
                            fontSize: 8.5,
                            letterSpacing: 1.0,
                            color: inkMuted,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),

                const Spacer(flex: 2),

                // SIGNATURE LIFE MOVES PRETTY: Giant condensed Oswald stacked block
                // with REAL optical horizontal ImageFilter.blur motion smear!
                _OpticalMotionBlurWord(
                  text: hoursStr,
                  fontSize: 146,
                  color: ink,
                  sigmaX: 18.0,
                ),
                const SizedBox(height: 6),
                _OpticalMotionBlurWord(
                  text: unit,
                  fontSize: 74,
                  color: ink,
                  sigmaX: 12.0,
                ),
                const SizedBox(height: 4),
                _OpticalMotionBlurWord(
                  text: 'В МУЗЫКЕ',
                  fontSize: 52,
                  color: ink.withValues(alpha: 0.88),
                  sigmaX: 10.0,
                ),

                const Spacer(flex: 2),

                // ZERO BOXES! Pure SOUL editorial hairline bracket ledger directly on cotton paper
                Container(
                  padding: const EdgeInsets.only(top: 12),
                  decoration: BoxDecoration(
                    border: Border(
                      top: BorderSide(color: ink.withValues(alpha: 0.42), width: 0.9),
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: _barePaperMetric(
                          '${d.totalMinutes}',
                          plural(d.totalMinutes, 'мин', 'мин', 'мин', 'min', 'min'),
                          ink,
                          inkMuted,
                        ),
                      ),
                      Expanded(
                        child: _barePaperMetric(
                          '${d.totalPlays}',
                          plural(d.totalPlays, 'трек', 'трека', 'треков', 'play', 'plays'),
                          ink,
                          inkMuted,
                        ),
                      ),
                      if (d.longestStreakDays >= 2)
                        Expanded(
                          child: _barePaperMetric(
                            '${d.longestStreakDays}',
                            tr('Серия'),
                            ink,
                            inkMuted,
                          ),
                        ),
                      if (d.peakMonth != null)
                        Expanded(
                          child: _barePaperMetric(
                            yearReviewMonthName(d.peakMonth!).toUpperCase(),
                            'PEAK',
                            ink,
                            inkMuted,
                            compactValue: true,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _barePaperMetric(
    String value,
    String label,
    Color ink,
    Color muted, {
    bool compactValue = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              style: TextStyle(
                fontFamily: 'Oswald',
                fontSize: compactValue ? 19 : 27,
                fontWeight: FontWeight.w700,
                height: 1.0,
                color: ink,
              ),
            ),
          ),
          const SizedBox(height: 3),
          Text(
            label.toUpperCase(),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontFamily: 'JetBrainsMono',
              fontSize: 8.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 1.0,
              color: muted,
            ),
          ),
        ],
      ),
    );
  }

  // ===========================================================================
  // SLIDE 003 — ARTIST OF THE YEAR (Horizon 003 Hand-Painted Cobalt Iris!)
  // ===========================================================================
  Widget _buildSlide2Artists(YearReviewData d) {
    final top = d.topArtists;
    final hasTop = top.isNotEmpty;

    return Stack(
      fit: StackFit.expand,
      children: [
        _plateBackground(_kPlateArtist, fallback: const Color(0xFF0A143A)),
        // Subtle bottom-only readability fade over dark navy base (iris stays 100% crisp!)
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.transparent,
                Colors.transparent,
                const Color(0xFF050814).withValues(alpha: 0.72),
                const Color(0xFF04060E).withValues(alpha: 0.94),
              ],
              stops: const [0.0, 0.50, 0.74, 1.0],
            ),
          ),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(22, 56, 22, 58),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    _mono(
                      tr('АРТИСТ ГОДА').toUpperCase(),
                      Colors.white.withValues(alpha: 0.84),
                    ),
                    _mono(
                      hasTop ? '${d.topArtistSharePct.round()}% // ${d.year}' : '${d.year}',
                      const Color(0xFFFFD066),
                    ),
                  ],
                ),

                // Center window aligned right over the painted iris aperture:
                // Shows artist photo tucked circularly INSIDE the iris hole when available;
                // otherwise leaves the hand-painted iris completely raw and unobstructed!
                Expanded(
                  flex: 6,
                  child: Center(
                    child: FutureBuilder<String?>(
                      future: _topArtistAvatarFuture,
                      builder: (_, snap) {
                        final url = snap.data;
                        if (url == null || url.isEmpty) {
                          return const SizedBox.shrink();
                        }
                        return Container(
                          width: 96,
                          height: 96,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.78),
                              width: 1.5,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.65),
                                blurRadius: 24,
                              ),
                            ],
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: artImage(url, size: 220),
                        );
                      },
                    ),
                  ),
                ),

                // Giant Unbounded #1 artist display directly on the deep cobalt-navy canvas (ZERO boxes!)
                Text(
                  hasTop ? top.first.$1.toUpperCase() : '—',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'Unbounded',
                    fontSize: 34,
                    fontWeight: FontWeight.w900,
                    letterSpacing: -1.4,
                    height: 0.98,
                    color: Colors.white,
                  ),
                ),
                if (hasTop) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Text(
                        '${top.first.$2} ${plural(top.first.$2, 'раз', 'раза', 'раз', 'play', 'plays').toUpperCase()}',
                        style: const TextStyle(
                          fontFamily: 'JetBrainsMono',
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 1.4,
                          color: Color(0xFFFFD066),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Container(
                          height: 0.7,
                          color: Colors.white.withValues(alpha: 0.24),
                        ),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 16),

                // Borderless gallery credits for runners-up #02 .. #05
                if (top.length > 1)
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 1; i < top.length && i < 5; i++) ...[
                        if (i > 1)
                          Container(
                            height: 0.5,
                            color: Colors.white.withValues(alpha: 0.12),
                          ),
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Row(
                            children: [
                              SizedBox(
                                width: 28,
                                child: Text(
                                  '0${i + 1}',
                                  style: TextStyle(
                                    fontFamily: 'JetBrainsMono',
                                    fontSize: 10.5,
                                    color: Colors.white.withValues(alpha: 0.48),
                                  ),
                                ),
                              ),
                              Expanded(
                                child: Text(
                                  top[i].$1,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: -0.2,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Text(
                                '${top[i].$2}',
                                style: TextStyle(
                                  fontFamily: 'JetBrainsMono',
                                  fontSize: 11.5,
                                  color: Colors.white.withValues(alpha: 0.68),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  // ===========================================================================
  // SLIDE 004 — TOP TRACKS (Horizon 095 Incandescent Neon Portal · ZERO BOXES!)
  // ===========================================================================
  Widget _buildSlide3Tracks(YearReviewData d) {
    final tracks = d.topTracks;

    return Stack(
      fit: StackFit.expand,
      children: [
        _plateBackground(_kPlateTracks),
        // Subtle radial darkening inside the lower arch interior so white text gleams cleanly
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.black.withValues(alpha: 0.30),
                Colors.transparent,
                Colors.black.withValues(alpha: 0.62),
                Colors.black.withValues(alpha: 0.88),
              ],
              stops: const [0.0, 0.30, 0.66, 1.0],
            ),
          ),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(22, 56, 22, 58),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    _mono('PORTAL // TOP 05', Colors.white.withValues(alpha: 0.72)),
                    _mono('TAP TO PLAY', const Color(0xFFFF86C2)),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  tr('ГЛАВНЫЕ ТРЕКИ 2026').toUpperCase(),
                  style: const TextStyle(
                    fontFamily: 'Oswald',
                    fontSize: 30,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.6,
                    height: 1.0,
                    color: Colors.white,
                  ),
                ),

                // Open upper portal glow window!
                const Spacer(flex: 3),

                if (tracks.isEmpty)
                  const Center(
                    child: Icon(
                      Icons.music_note_rounded,
                      size: 44,
                      color: Colors.white54,
                    ),
                  )
                else ...[
                  // #01 Track — Monumental Borderless Editorial Feature
                  _buildBorderlessHeroTrack(tracks, 0),
                  const SizedBox(height: 14),
                  Container(
                    height: 0.8,
                    color: Colors.white.withValues(alpha: 0.34),
                  ),
                  // #02 .. #05 — Clean Transparent Hairline Liner-Notes Rows
                  for (var i = 1; i < tracks.length && i < 5; i++) ...[
                    if (i > 1)
                      Container(
                        height: 0.5,
                        color: Colors.white.withValues(alpha: 0.14),
                      ),
                    _buildBorderlessTrackRow(tracks, i),
                  ],
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  void _playReviewTrack(List<(Track, int)> tracks, int index) {
    setState(() => _playingTrackIdx = index);
    final list = [for (final (t, _) in tracks) t];
    try {
      unawaited(audio.playList(list, index));
    } catch (_) {}
  }

  Widget _buildBorderlessHeroTrack(List<(Track, int)> tracks, int index) {
    final (track, plays) = tracks[index];
    final active = _playingTrackIdx == index;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _playReviewTrack(tracks, index),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (track.artwork != null && track.artwork!.isNotEmpty) ...[
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.38),
                  width: 0.9,
                ),
              ),
              child: artImage(track.artwork!, size: 160),
            ),
            const SizedBox(width: 14),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Text(
                      '#01',
                      style: TextStyle(
                        fontFamily: 'JetBrainsMono',
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: active ? const Color(0xFFFF86C2) : Colors.white,
                      ),
                    ),
                    if (plays > 1) ...[
                      const SizedBox(width: 10),
                      Text(
                        '$plays× PLAYS',
                        style: const TextStyle(
                          fontFamily: 'JetBrainsMono',
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 1.0,
                          color: Color(0xFFFF86C2),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  track.title.toUpperCase(),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'Oswald',
                    fontSize: 29,
                    fontWeight: FontWeight.w700,
                    height: 1.02,
                    letterSpacing: 0.2,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  track.artist,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: Colors.white.withValues(alpha: 0.76),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: active
                    ? const Color(0xFFFF86C2)
                    : Colors.white.withValues(alpha: 0.65),
                width: 1.2,
              ),
              color: active ? const Color(0xFFFF86C2) : Colors.transparent,
            ),
            child: Icon(
              active ? Icons.graphic_eq_rounded : Icons.play_arrow_rounded,
              size: 20,
              color: active ? Colors.black : Colors.white,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBorderlessTrackRow(List<(Track, int)> tracks, int index) {
    final (track, plays) = tracks[index];
    final active = _playingTrackIdx == index;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _playReviewTrack(tracks, index),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          children: [
            SizedBox(
              width: 26,
              child: Text(
                '0${index + 1}',
                style: TextStyle(
                  fontFamily: 'JetBrainsMono',
                  fontSize: 10.5,
                  color: active
                      ? const Color(0xFFFF86C2)
                      : Colors.white.withValues(alpha: 0.48),
                ),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    track.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700,
                      color: active ? const Color(0xFFFF86C2) : Colors.white,
                    ),
                  ),
                  Text(
                    track.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: Colors.white.withValues(alpha: 0.58),
                    ),
                  ),
                ],
              ),
            ),
            if (plays > 1) ...[
              const SizedBox(width: 8),
              Text(
                '$plays×',
                style: TextStyle(
                  fontFamily: 'JetBrainsMono',
                  fontSize: 10.5,
                  color: Colors.white.withValues(alpha: 0.62),
                ),
              ),
            ],
            const SizedBox(width: 8),
            Icon(
              active ? Icons.graphic_eq_rounded : Icons.play_arrow_rounded,
              size: 16,
              color: active
                  ? const Color(0xFFFF86C2)
                  : Colors.white.withValues(alpha: 0.64),
            ),
          ],
        ),
      ),
    );
  }

  // ===========================================================================
  // SLIDE 005 — ARCHETYPE (Horizon 121 Liquid Mercury Chrome · ZERO BOXES!)
  // ===========================================================================
  String _archetypeCode(String id) => switch (id) {
        'night_owl' => 'NIGHT_OWL',
        'loyalist' => 'REPEAT_LOOP',
        'curator' => 'ARCHITECT',
        'audiophile' => 'PULSE_CORE',
        'sunrise' => 'SUNRISE_SIGNAL',
        _ => 'SOUND_NOMAD',
      };

  Widget _buildSlide4Archetype(YearReviewData d) {
    final parts = d.dayParts;
    final labels = [tr('Ночь'), tr('Утро'), tr('День'), tr('Вечер')];

    return Stack(
      fit: StackFit.expand,
      children: [
        _plateBackground(_kPlateArchetype, fallback: const Color(0xFF07091C)),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(22, 56, 22, 58),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    _mono(
                      tr('ТВОЙ МУЗЫКАЛЬНЫЙ АРХЕТИП').toUpperCase(),
                      Colors.white.withValues(alpha: 0.70),
                    ),
                    _mono(
                      _archetypeCode(d.archetype.id),
                      const Color(0xFFB4D6FF),
                    ),
                  ],
                ),

                // Leave the entire upper 56% open so the hyper-detailed liquid-chrome sculpture shines!
                const Spacer(flex: 6),

                // Monumental borderless Oswald uppercase archetype headline directly on velvety midnight indigo
                Text(
                  d.archetype.title.toUpperCase(),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'Oswald',
                    fontSize: 48,
                    fontWeight: FontWeight.w700,
                    height: 0.94,
                    letterSpacing: -0.4,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  d.archetype.subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    height: 1.38,
                    color: Colors.white.withValues(alpha: 0.72),
                  ),
                ),

                if (parts != null && parts.length == 4) ...[
                  const SizedBox(height: 20),
                  Container(
                    height: 0.7,
                    color: Colors.white.withValues(alpha: 0.22),
                  ),
                  const SizedBox(height: 12),
                  // Borderless 4-column editorial rhythm strip with sharp chrome underline on dominant time
                  Row(
                    children: [
                      for (var i = 0; i < 4; i++)
                        Expanded(
                          child: Container(
                            padding: const EdgeInsets.only(bottom: 6),
                            margin: EdgeInsets.only(right: i < 3 ? 10 : 0),
                            decoration: BoxDecoration(
                              border: Border(
                                bottom: BorderSide(
                                  color: i == d.dominantDayPartIndex
                                      ? const Color(0xFFC8E2FF)
                                      : Colors.white.withValues(alpha: 0.14),
                                  width: i == d.dominantDayPartIndex ? 2.2 : 0.7,
                                ),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '${(parts[i] * 100).round()}%',
                                  style: TextStyle(
                                    fontFamily: 'Oswald',
                                    fontSize: 22,
                                    fontWeight: FontWeight.w700,
                                    height: 1.0,
                                    color: i == d.dominantDayPartIndex
                                        ? Colors.white
                                        : Colors.white.withValues(alpha: 0.56),
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  labels[i].toUpperCase(),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontFamily: 'JetBrainsMono',
                                    fontSize: 8.5,
                                    letterSpacing: 0.9,
                                    color: i == d.dominantDayPartIndex
                                        ? const Color(0xFFB4D6FF)
                                        : Colors.white.withValues(alpha: 0.45),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  // ===========================================================================
  // SLIDE 006 — YOUR COLLECTION (Ref 1 THE DEATH OF PERFECT DESIGN Brutalist Zine!)
  // ===========================================================================
  Widget _buildSlide5Collection(YearReviewData d) {
    final arts = d.collageArtworks;
    const ink = Color(0xFF0A0A0C);
    final inkMuted = ink.withValues(alpha: 0.58);

    return Stack(
      fit: StackFit.expand,
      children: [
        _plateBackground(_kPlateCollection, fallback: const Color(0xFFE7E5DF)),
        const IgnorePointer(
          child: CustomPaint(painter: _ZineCropCrossesPainter()),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(22, 56, 22, 58),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    _mono('FORM / SOUND / ${d.year}', inkMuted),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      color: ink,
                      child: const Text(
                        'ARCHIVE',
                        style: TextStyle(
                          fontFamily: 'JetBrainsMono',
                          fontSize: 9,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.4,
                          color: Color(0xFFE7E5DF),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),

                // Brutalist stacked punk-zine headline (THE DEATH OF PERFECT DESIGN spirit!)
                Text(
                  tr('ТВОЯ КОЛЛЕКЦИЯ').toUpperCase(),
                  maxLines: 2,
                  style: const TextStyle(
                    fontFamily: 'Oswald',
                    fontSize: 52,
                    fontWeight: FontWeight.w700,
                    height: 0.90,
                    letterSpacing: -0.8,
                    color: ink,
                  ),
                ),

                // Only show raw pinned album contact-sheet when real covers exist (ZERO fake placeholder boxes!)
                if (arts.isNotEmpty) ...[
                  const SizedBox(height: 18),
                  SizedBox(
                    height: 76,
                    child: Row(
                      children: [
                        for (var i = 0; i < arts.length && i < 4; i++) ...[
                          if (i > 0) const SizedBox(width: 8),
                          Expanded(
                            child: Container(
                              decoration: BoxDecoration(
                                border: Border.all(color: ink, width: 1.2),
                              ),
                              child: artImage(arts[i], size: 160),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],

                const Spacer(flex: 2),

                // Monumental raw zine numerals directly on torn newsprint + Klein cobalt!
                Padding(
                  padding: const EdgeInsets.only(left: 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _zineStatRow(
                        '01',
                        '${d.likesCount}',
                        tr('Любимых'),
                        ink,
                        inkMuted,
                      ),
                      _zineStatRow(
                        '02',
                        '${d.playlistsCount}',
                        tr('Плейлистов'),
                        ink,
                        inkMuted,
                      ),
                      _zineStatRow(
                        '03',
                        '${d.followedCount}',
                        tr('Артистов'),
                        ink,
                        inkMuted,
                        last: true,
                      ),
                    ],
                  ),
                ),
                const Spacer(flex: 1),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _zineStatRow(
    String idx,
    String value,
    String label,
    Color ink,
    Color muted, {
    bool last = false,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 12),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: ink.withValues(alpha: 0.45), width: 1.0),
          bottom: last
              ? BorderSide(color: ink.withValues(alpha: 0.45), width: 1.0)
              : BorderSide.none,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          SizedBox(
            width: 30,
            child: Text(
              idx,
              style: TextStyle(
                fontFamily: 'JetBrainsMono',
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: muted,
              ),
            ),
          ),
          Expanded(
            child: Text(
              label.toUpperCase(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'JetBrainsMono',
                fontSize: 12,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.5,
                color: ink,
              ),
            ),
          ),
          Text(
            value,
            style: TextStyle(
              fontFamily: 'Oswald',
              fontSize: 58,
              fontWeight: FontWeight.w700,
              height: 0.90,
              letterSpacing: -1.2,
              color: ink,
            ),
          ),
        ],
      ),
    );
  }

  // ===========================================================================
  // SLIDE 007 — COLLECTIBLE 9:16 EXHIBITION SHARE POSTER (MATRIX <-> PAPER)
  // ===========================================================================
  Widget _buildSlide6CollectorShare(YearReviewData d) {
    final isPaper = _sharePosterPaper;
    final ink = isPaper ? const Color(0xFF0E0E10) : Colors.white;
    final ink2 = isPaper
        ? const Color(0xFF0E0E10).withValues(alpha: 0.58)
        : Colors.white.withValues(alpha: 0.58);
    final hairline = ink.withValues(alpha: isPaper ? 0.22 : 0.20);
    final hoursStr = d.totalHours >= 10
        ? '${d.totalHours.round()}'
        : decimal(d.totalHours, 1);
    final unit = plural(
      d.totalHours.round(),
      'час',
      'часа',
      'часов',
      'hr',
      'hrs',
    ).toUpperCase();

    return ColoredBox(
      color: isPaper ? const Color(0xFFF2F0EA) : Colors.black,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 48, 16, 92),
          child: RepaintBoundary(
            key: _shareCardKey,
            child: Container(
              width: double.infinity,
              decoration: BoxDecoration(
                color: isPaper ? const Color(0xFFF2F0EA) : const Color(0xFF040507),
                border: Border.all(color: ink.withValues(alpha: 0.28), width: 1.0),
              ),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _plateBackground(
                    isPaper ? _kPlateCollectorPaper : _kPlateCollectorDark,
                    fallback:
                        isPaper ? const Color(0xFFF2F0EA) : const Color(0xFF040507),
                  ),
                  // Subtle ghost sculptural `2026` print watermark filling lower-middle editorial space
                  Positioned(
                    left: -6,
                    right: -6,
                    bottom: 84,
                    child: IgnorePointer(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          '${d.year}',
                          style: TextStyle(
                            fontFamily: 'Unbounded',
                            fontSize: 124,
                            fontWeight: FontWeight.w900,
                            letterSpacing: -6.0,
                            height: 0.85,
                            color: ink.withValues(alpha: isPaper ? 0.065 : 0.075),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // Exhibition Header
                        Row(
                          children: [
                            PolyStarburstMark(size: 16, color: ink),
                            const SizedBox(width: 8),
                            Text(
                              'POLY MUSIC',
                              style: TextStyle(
                                fontFamily: 'Unbounded',
                                fontSize: 10.5,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 1.0,
                                color: ink,
                              ),
                            ),
                            const Spacer(),
                            _mono('${d.year} // EDITION', ink2),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Container(height: 0.8, color: hairline),
                        const SizedBox(height: 14),

                        // Asymmetric Hero Sculpture: Huge Oswald Hours + Unbounded Listener Name
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  _mono('LISTENER', ink2),
                                  const SizedBox(height: 3),
                                  Text(
                                    d.displayName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontFamily: 'Unbounded',
                                      fontSize: 21,
                                      fontWeight: FontWeight.w800,
                                      letterSpacing: -0.7,
                                      color: ink,
                                    ),
                                  ),
                                  const SizedBox(height: 5),
                                  Text(
                                    '${d.totalPlays} ${plural(d.totalPlays, 'трек', 'трека', 'треков', 'play', 'plays')} · ${d.totalMinutes} ${plural(d.totalMinutes, 'мин', 'мин', 'мин', 'min', 'min')}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontFamily: 'JetBrainsMono',
                                      fontSize: 10,
                                      color: ink2,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.baseline,
                              textBaseline: TextBaseline.alphabetic,
                              children: [
                                Text(
                                  hoursStr,
                                  style: TextStyle(
                                    fontFamily: 'Oswald',
                                    fontSize: 64,
                                    fontWeight: FontWeight.w700,
                                    height: 0.84,
                                    letterSpacing: -2.0,
                                    color: ink,
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  unit,
                                  style: TextStyle(
                                    fontFamily: 'JetBrainsMono',
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    color: ink2,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),

                        const SizedBox(height: 16),

                        // Stark Inverted Tape Strip for Archetype
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 7,
                          ),
                          color: ink,
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  d.archetype.title.toUpperCase(),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontFamily: 'Oswald',
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 1.0,
                                    color: isPaper ? Colors.white : Colors.black,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                _archetypeCode(d.archetype.id),
                                style: TextStyle(
                                  fontFamily: 'JetBrainsMono',
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w600,
                                  letterSpacing: 1.0,
                                  color: (isPaper ? Colors.white : Colors.black)
                                      .withValues(alpha: 0.70),
                                ),
                              ),
                            ],
                          ),
                        ),

                        const SizedBox(height: 16),

                        // Borderless Vinyl Back-Cover Credits (NO grey box!)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: _vinylCreditColumn(
                                title: tr('АРТИСТ ГОДА').toUpperCase(),
                                items: [
                                  for (final a in d.topArtists.take(5)) a.$1,
                                ],
                                ink: ink,
                                ink2: ink2,
                              ),
                            ),
                            Container(
                              width: 0.7,
                              height: 138,
                              margin: const EdgeInsets.symmetric(horizontal: 12),
                              color: hairline,
                            ),
                            Expanded(
                              child: _vinylCreditColumn(
                                title: tr('ГЛАВНЫЕ ТРЕКИ 2026').toUpperCase(),
                                items: [
                                  for (final t in d.topTracks.take(5)) t.$1.title,
                                ],
                                ink: ink,
                                ink2: ink2,
                              ),
                            ),
                          ],
                        ),

                        const Spacer(),

                        // Crisp bare hairline stats strip
                        Container(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          decoration: BoxDecoration(
                            border: Border(
                              top: BorderSide(color: hairline, width: 0.7),
                              bottom: BorderSide(color: hairline, width: 0.7),
                            ),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              _inlinePosterStat(
                                '${d.likesCount}',
                                tr('Любимых'),
                                ink,
                                ink2,
                              ),
                              _inlinePosterStat(
                                '${d.playlistsCount}',
                                tr('Плейлистов'),
                                ink,
                                ink2,
                              ),
                              _inlinePosterStat(
                                d.longestStreakDays >= 2
                                    ? '${d.longestStreakDays}'
                                    : '${d.followedCount}',
                                d.longestStreakDays >= 2
                                    ? tr('Серия')
                                    : tr('Артистов'),
                                ink,
                                ink2,
                              ),
                            ],
                          ),
                        ),

                        const SizedBox(height: 12),

                        // Colophon
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const _PolyPrismDots(size: 5.0),
                            _mono('POLYHROME.ONLINE · ${d.year}', ink2),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _vinylCreditColumn({
    required String title,
    required List<String> items,
    required Color ink,
    required Color ink2,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontFamily: 'JetBrainsMono',
            fontSize: 8.5,
            fontWeight: FontWeight.w700,
            letterSpacing: 1.2,
            color: ink2,
          ),
        ),
        const SizedBox(height: 8),
        if (items.isEmpty)
          Text('—', style: TextStyle(color: ink2, fontSize: 12))
        else
          for (var i = 0; i < items.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 7),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Text(
                    '0${i + 1} ',
                    style: TextStyle(
                      fontFamily: 'JetBrainsMono',
                      fontSize: 9,
                      color: ink2,
                    ),
                  ),
                  Expanded(
                    child: Text(
                      items[i],
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: i == 0 ? 13 : 11.5,
                        fontWeight: i == 0 ? FontWeight.w800 : FontWeight.w500,
                        color: ink,
                      ),
                    ),
                  ),
                ],
              ),
            ),
      ],
    );
  }

  Widget _inlinePosterStat(
    String value,
    String label,
    Color ink,
    Color ink2,
  ) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Text(
          value,
          style: TextStyle(
            fontFamily: 'Oswald',
            fontSize: 22,
            fontWeight: FontWeight.w700,
            height: 1.0,
            color: ink,
          ),
        ),
        const SizedBox(width: 5),
        Text(
          label.toUpperCase(),
          style: TextStyle(
            fontFamily: 'JetBrainsMono',
            fontSize: 8.5,
            letterSpacing: 0.8,
            color: ink2,
          ),
        ),
      ],
    );
  }

  Widget _mono(String text, Color color) {
    return Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontFamily: 'JetBrainsMono',
        fontSize: 9.5,
        fontWeight: FontWeight.w600,
        letterSpacing: 1.4,
        color: color,
      ),
    );
  }
}

/// Real optical horizontal directional motion-blur word (`LIFE MOVES PRETTY` technique)
/// using `ImageFiltered(ui.ImageFilter.blur(sigmaX: ..., sigmaY: 0.4))` behind sharp condensed ink!
class _OpticalMotionBlurWord extends StatelessWidget {
  const _OpticalMotionBlurWord({
    required this.text,
    required this.fontSize,
    required this.color,
    this.sigmaX = 18.0,
  });

  final String text;
  final double fontSize;
  final Color color;
  final double sigmaX;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      fontFamily: 'Oswald',
      fontSize: fontSize,
      fontWeight: FontWeight.w700,
      height: 0.86,
      letterSpacing: -1.5,
      color: color,
    );

    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerLeft,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          ImageFiltered(
            imageFilter: ui.ImageFilter.blur(
              sigmaX: sigmaX,
              sigmaY: 0.4,
              tileMode: TileMode.decal,
            ),
            child: Text(
              text,
              style: style.copyWith(color: color.withValues(alpha: 0.65)),
            ),
          ),
          ImageFiltered(
            imageFilter: ui.ImageFilter.blur(
              sigmaX: sigmaX * 0.36,
              sigmaY: 0.2,
              tileMode: TileMode.decal,
            ),
            child: Text(
              text,
              style: style.copyWith(color: color.withValues(alpha: 0.45)),
            ),
          ),
          Text(text, style: style),
        ],
      ),
    );
  }
}

/// Ref 1 (`SOUL`) delicate left-margin binder punch circles + vertical hairline arrow.
class _SoulBinderMarksPainter extends CustomPainter {
  const _SoulBinderMarksPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = const Color(0xFF0E0E10).withValues(alpha: 0.30)
      ..strokeWidth = 0.85
      ..style = PaintingStyle.stroke;

    for (var i = 0; i < 6; i++) {
      final y = size.height * (0.14 + i * 0.145);
      canvas.drawCircle(Offset(13, y), 3.4, p);
    }

    // Minimalist downward editorial arrow on right edge
    final ax = size.width - 15;
    final y0 = size.height * 0.30;
    final y1 = size.height * 0.48;
    canvas.drawLine(Offset(ax, y0), Offset(ax, y1), p);
    canvas.drawLine(Offset(ax - 3.5, y1 - 4.5), Offset(ax, y1), p);
    canvas.drawLine(Offset(ax + 3.5, y1 - 4.5), Offset(ax, y1), p);
  }

  @override
  bool shouldRepaint(covariant _SoulBinderMarksPainter oldDelegate) => false;
}

/// Ref 1 (`THE DEATH OF PERFECT DESIGN`) razor-thin registration crop crosses `+`.
class _ZineCropCrossesPainter extends CustomPainter {
  const _ZineCropCrossesPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = const Color(0xFF0A0A0C).withValues(alpha: 0.35)
      ..strokeWidth = 0.9;
    void cross(Offset c) {
      canvas.drawLine(c - const Offset(5, 0), c + const Offset(5, 0), p);
      canvas.drawLine(c - const Offset(0, 5), c + const Offset(0, 5), p);
    }

    cross(Offset(14, size.height * 0.14));
    cross(Offset(size.width - 14, size.height * 0.14));
    cross(Offset(14, size.height * 0.86));
    cross(Offset(size.width - 14, size.height * 0.86));
  }

  @override
  bool shouldRepaint(covariant _ZineCropCrossesPainter oldDelegate) => false;
}

class _PolyPrismDots extends StatelessWidget {
  const _PolyPrismDots({this.size = 5.0});
  final double size;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _dot(const Color(0xFF2EA8FF)),
        SizedBox(width: size * 0.7),
        _dot(const Color(0xFFF5C438)),
        SizedBox(width: size * 0.7),
        _dot(const Color(0xFFFF4D2E)),
      ],
    );
  }

  Widget _dot(Color c) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(color: c, shape: BoxShape.circle),
      );
}

class _DesktopNavCircle extends StatelessWidget {
  const _DesktopNavCircle({required this.icon, required this.onPressed});
  final IconData icon;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      style: IconButton.styleFrom(
        backgroundColor: const Color(0xFF0A0B0E),
        foregroundColor: Colors.white,
        disabledForegroundColor: Colors.white24,
        side: BorderSide(
          color: Colors.white.withValues(alpha: 0.16),
          width: 1.0,
        ),
        fixedSize: const Size.square(44),
      ),
      onPressed: onPressed,
      icon: Icon(icon, size: 24),
    );
  }
}

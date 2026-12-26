// Poly Music — «Итоги года 2026» (Underground Editorial Zine × Darkroom Optics)
// Seven distinct, asymmetric full-bleed art posters printed over bespoke analog
// darkroom & risograph plates (`assets/year_review/*.webp`), pairing raw Cyrillic
// display typography (`Oswald`, `Unbounded`) with poetic italic serif
// (`CormorantItalic`) and natural human copy — zero boxes, zero tech-slop tags.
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

/// Flow-native entry banner shown automatically Dec 31 – Jan 15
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
                    Text(
                      tr('Итоги года 2026'),
                      style: TextStyle(
                        fontFamily: 'CormorantItalic',
                        fontStyle: FontStyle.italic,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: ink2,
                        height: 1.0,
                      ),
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

  String _formatSpacedInt(int n) {
    final s = '$n';
    if (s.length <= 3) return s;
    final buf = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      final rem = s.length - i;
      if (i > 0 && rem % 3 == 0) buf.write(' ');
      buf.write(s[i]);
    }
    return buf.toString();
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
                          borderRadius: BorderRadius.circular(20),
                          child: Container(
                            decoration: BoxDecoration(
                              color: Colors.black,
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.15),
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
                  borderRadius: BorderRadius.circular(12),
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
                    letterSpacing: 1.0,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  tr('Послушай несколько треков — и здесь появятся твои персональные итоги 2026 года!'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13.5,
                    color: Colors.white.withValues(alpha: 0.64),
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
    final chromeInk = isLight ? const Color(0xFF0D0D0F) : Colors.white;
    final chromeMuted = isLight
        ? const Color(0xFF0D0D0F).withValues(alpha: 0.56)
        : Colors.white.withValues(alpha: 0.56);
    final chromeTrack = isLight
        ? const Color(0xFF0D0D0F).withValues(alpha: 0.16)
        : Colors.white.withValues(alpha: 0.20);

    return ColoredBox(
      color: isLight ? const Color(0xFFE9E8E2) : Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          PageView.builder(
            controller: _pageCtrl,
            itemCount: _slideCount,
            onPageChanged: _handlePageChanged,
            physics: const BouncingScrollPhysics(),
            itemBuilder: (context, idx) => _buildPosterSlide(context, idx, d),
          ),

          // Left / Right tap zones behind interactive controls
          if (_index != 3 && _index < _slideCount - 1)
            Positioned.fill(
              child: Padding(
                padding: const EdgeInsets.only(top: 64, bottom: 56),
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

          // Ultra-quiet top progress ticks + discreet pause/close (ZERO robotic counter clutter!)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 10, 0),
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
                    const SizedBox(height: 4),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        // On Slide 6 (torn zine), top-right sits over matte black torn paper -> use white icons there!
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
                                color: (_index == 5 ? Colors.white : chromeInk)
                                    .withValues(alpha: 0.78),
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
                              color: (_index == 5 ? Colors.white : chromeInk)
                                  .withValues(alpha: 0.78),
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

          // Minimal human bottom controls
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: SafeArea(
              top: false,
              child: _index < _slideCount - 1
                  ? _buildSlideFooter(chromeInk)
                  : _buildShareFooter(d, chromeInk, chromeMuted),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSlideFooter(Color ink) {
    final onTornZine = _index == 5;
    final bg = onTornZine
        ? const Color(0xFFE5E2DB).withValues(alpha: 0.92)
        : Colors.transparent;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 16, 12),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          InkWell(
            onTap: _next,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: bg,
                border: Border(
                  bottom: BorderSide(
                    color: ink.withValues(alpha: 0.72),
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
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.2,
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
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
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
                        fontSize: 12.5,
                        fontWeight: FontWeight.w800,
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
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _editionTab(
                    tr('Тёмный'),
                    !_sharePosterPaper,
                    ink,
                    () => setState(() => _sharePosterPaper = false),
                  ),
                  const SizedBox(width: 14),
                  _editionTab(
                    tr('Светлый'),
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
                        fontSize: 11.5,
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
            fontSize: 11.5,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
            color: active ? ink : ink.withValues(alpha: 0.45),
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
  // SLIDE 1 — COVER (`SOUL` top-bleed wide headline × `Horizon 079` dusty reeded glass)
  // ===========================================================================
  Widget _buildSlide0Cover(YearReviewData d) {
    return Stack(
      fit: StackFit.expand,
      children: [
        _plateBackground(_kPlateCover),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.black.withValues(alpha: 0.54),
                Colors.transparent,
                Colors.transparent,
                Colors.black.withValues(alpha: 0.78),
              ],
              stops: const [0.0, 0.24, 0.70, 1.0],
            ),
          ),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 42, 18, 52),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Like `SOUL` in Ref 1: massive ultra-wide headline anchored bold at the TOP!
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    '${d.year}',
                    style: TextStyle(
                      fontFamily: 'Unbounded',
                      fontSize: 112,
                      fontWeight: FontWeight.w900,
                      height: 0.86,
                      letterSpacing: -5.5,
                      color: Colors.white,
                      shadows: [
                        Shadow(
                          color: Colors.black.withValues(alpha: 0.75),
                          blurRadius: 28,
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      tr('Итоги года').toLowerCase(),
                      style: TextStyle(
                        fontFamily: 'CormorantItalic',
                        fontStyle: FontStyle.italic,
                        fontSize: 20,
                        fontWeight: FontWeight.w600,
                        color: Colors.white.withValues(alpha: 0.88),
                      ),
                    ),
                    const PolyStarburstMark(size: 20, color: Colors.white),
                    Text(
                      'Poly Music',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.4,
                        color: Colors.white.withValues(alpha: 0.74),
                      ),
                    ),
                  ],
                ),

                // Pure unobstructed full-bleed darkroom reeded glass in the heart of the poster!
                const Spacer(),

                // Quiet asymmetric listener signature in bottom-left
                Align(
                  alignment: Alignment.bottomLeft,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        d.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontFamily: 'Unbounded',
                          fontSize: 26,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.9,
                          color: Colors.white,
                          height: 1.0,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        tr('Твой звук за весь год'),
                        style: TextStyle(
                          fontFamily: 'CormorantItalic',
                          fontStyle: FontStyle.italic,
                          fontSize: 17,
                          color: Colors.white.withValues(alpha: 0.74),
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

  // ===========================================================================
  // SLIDE 2 — TIME IN MUSIC (1-to-1 `LIFE MOVES PRETTY` × `SOUL` raw acid paper!)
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
    const ink = Color(0xFF0A0A0C);

    final lines = <String>[
      '${_formatSpacedInt(d.totalMinutes)} ${plural(d.totalMinutes, 'минута', 'минуты', 'минут', 'min', 'min')}',
      '${_formatSpacedInt(d.totalPlays)} ${plural(d.totalPlays, 'прослушивание', 'прослушивания', 'прослушиваний', 'play', 'plays')}',
      if (d.longestStreakDays >= 2)
        '${d.longestStreakDays} ${plural(d.longestStreakDays, 'день', 'дня', 'дней', 'day', 'days')} ${tr('подряд')}',
      if (d.peakMonth != null)
        '${tr('пик')} — ${yearReviewMonthName(d.peakMonth!).toLowerCase()}',
    ];

    return Stack(
      fit: StackFit.expand,
      children: [
        _plateBackground(_kPlateTime, fallback: const Color(0xFFE9E8E2)),
        const IgnorePointer(
          child: CustomPaint(painter: _SoulBinderMarksPainter()),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(28, 42, 20, 52),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Like `LIFE MOVES PRETTY`: tiny stacked year left, poetic whisper note right!
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      '${d.year ~/ 100}\n${d.year % 100}',
                      style: const TextStyle(
                        fontFamily: 'Unbounded',
                        fontSize: 15,
                        fontWeight: FontWeight.w900,
                        height: 0.94,
                        letterSpacing: -0.6,
                        color: ink,
                      ),
                    ),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 190),
                      child: Text(
                        tr('Столько времени ты прожил под музыку в этом году.'),
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          fontFamily: 'CormorantItalic',
                          fontStyle: FontStyle.italic,
                          fontSize: 15.5,
                          fontWeight: FontWeight.w600,
                          height: 1.18,
                          color: ink.withValues(alpha: 0.82),
                        ),
                      ),
                    ),
                  ],
                ),

                const Spacer(flex: 2),

                // Monumental stacked kinetic motion-blur type dominating the canvas!
                _OpticalMotionBlurWord(
                  text: hoursStr,
                  fontSize: 168,
                  color: ink,
                  sigmaX: 22.0,
                ),
                const SizedBox(height: 2),
                _OpticalMotionBlurWord(
                  text: unit,
                  fontSize: 88,
                  color: ink,
                  sigmaX: 15.0,
                ),
                const SizedBox(height: 2),
                Padding(
                  padding: const EdgeInsets.only(left: 26),
                  child: _OpticalMotionBlurWord(
                    text: tr('В МУЗЫКЕ').toUpperCase(),
                    fontSize: 56,
                    color: ink.withValues(alpha: 0.90),
                    sigmaX: 12.0,
                  ),
                ),

                const Spacer(flex: 3),

                // SOUL-inspired asymmetric bracketed editorial column (ZERO spreadsheet table!)
                Align(
                  alignment: Alignment.bottomLeft,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(12, 8, 14, 8),
                    decoration: BoxDecoration(
                      border: Border(
                        left: BorderSide(color: ink.withValues(alpha: 0.65), width: 1.2),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final line in lines)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 3),
                            child: Text(
                              line,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                height: 1.22,
                                letterSpacing: -0.2,
                                color: ink.withValues(alpha: 0.88),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  // ===========================================================================
  // SLIDE 3 — ARTIST OF THE YEAR (`READ MY EYES` staggered type × `003` impasto iris)
  // ===========================================================================
  Widget _buildSlide2Artists(YearReviewData d) {
    final top = d.topArtists;
    final hasTop = top.isNotEmpty;

    return Stack(
      fit: StackFit.expand,
      children: [
        _plateBackground(_kPlateArtist, fallback: const Color(0xFF0A143A)),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.black.withValues(alpha: 0.16),
                Colors.transparent,
                const Color(0xFF050814).withValues(alpha: 0.68),
                const Color(0xFF04060E).withValues(alpha: 0.95),
              ],
              stops: const [0.0, 0.46, 0.72, 1.0],
            ),
          ),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 46, 20, 52),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Align(
                  alignment: Alignment.topLeft,
                  child: Text(
                    tr('артист года'),
                    style: TextStyle(
                      fontFamily: 'CormorantItalic',
                      fontStyle: FontStyle.italic,
                      fontSize: 21,
                      fontWeight: FontWeight.w600,
                      color: const Color(0xFFF6EFE0).withValues(alpha: 0.92),
                    ),
                  ),
                ),

                // Iris aperture window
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
                          width: 94,
                          height: 94,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.78),
                              width: 1.4,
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

                // Asymmetric dramatic artist display + poetic italic count tucked right
                Text(
                  hasTop ? top.first.$1.toUpperCase() : '—',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'Unbounded',
                    fontSize: 36,
                    fontWeight: FontWeight.w900,
                    letterSpacing: -1.6,
                    height: 0.96,
                    color: Colors.white,
                  ),
                ),
                if (hasTop) ...[
                  const SizedBox(height: 6),
                  Align(
                    alignment: Alignment.centerRight,
                    child: Text(
                      '${top.first.$2} ${plural(top.first.$2, 'раз', 'раза', 'раз', 'play', 'plays')} — ${d.topArtistSharePct.round()}% ${tr('всего года')}',
                      style: const TextStyle(
                        fontFamily: 'CormorantItalic',
                        fontStyle: FontStyle.italic,
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFFFFD67A),
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 16),

                // Raw quiet footnote list for runners-up (ZERO dashboard chrome)
                if (top.length > 1) ...[
                  Container(
                    height: 0.6,
                    color: Colors.white.withValues(alpha: 0.22),
                  ),
                  const SizedBox(height: 8),
                  for (var i = 1; i < top.length && i < 5; i++)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 22,
                            child: Text(
                              '${i + 1}',
                              style: TextStyle(
                                fontFamily: 'CormorantItalic',
                                fontStyle: FontStyle.italic,
                                fontSize: 16,
                                color: Colors.white.withValues(alpha: 0.54),
                              ),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              top[i].$1,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 15,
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
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color: Colors.white.withValues(alpha: 0.58),
                              fontFeatures: const [ui.FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                      ),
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
  // SLIDE 4 — TOP TRACKS (`095` lo-fi darkroom portal · pure interactive poster)
  // ===========================================================================
  Widget _buildSlide3Tracks(YearReviewData d) {
    final tracks = d.topTracks;

    return Stack(
      fit: StackFit.expand,
      children: [
        _plateBackground(_kPlateTracks),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.black.withValues(alpha: 0.36),
                Colors.transparent,
                Colors.black.withValues(alpha: 0.58),
                Colors.black.withValues(alpha: 0.88),
              ],
              stops: const [0.0, 0.28, 0.64, 1.0],
            ),
          ),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 46, 20, 52),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      tr('ТРЕКИ ГОДА').toUpperCase(),
                      style: const TextStyle(
                        fontFamily: 'Oswald',
                        fontSize: 34,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.4,
                        height: 0.96,
                        color: Colors.white,
                      ),
                    ),
                    Text(
                      tr('нажми, чтобы включить'),
                      style: TextStyle(
                        fontFamily: 'CormorantItalic',
                        fontStyle: FontStyle.italic,
                        fontSize: 15,
                        color: const Color(0xFFFFA6D4).withValues(alpha: 0.90),
                      ),
                    ),
                  ],
                ),

                // Open glowing portal arch!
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
                  _buildHeroTrack(tracks, 0),
                  const SizedBox(height: 14),
                  Container(
                    height: 0.7,
                    color: Colors.white.withValues(alpha: 0.30),
                  ),
                  for (var i = 1; i < tracks.length && i < 5; i++) ...[
                    if (i > 1)
                      Container(
                        height: 0.5,
                        color: Colors.white.withValues(alpha: 0.14),
                      ),
                    _buildTrackLine(tracks, i),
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

  Widget _buildHeroTrack(List<(Track, int)> tracks, int index) {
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
              width: 62,
              height: 62,
              decoration: BoxDecoration(
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.36),
                  width: 0.8,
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
                if (plays > 1)
                  Text(
                    '${tr('главный трек')} · $plays ${plural(plays, 'раз', 'раза', 'раз', 'play', 'plays')}',
                    style: const TextStyle(
                      fontFamily: 'CormorantItalic',
                      fontStyle: FontStyle.italic,
                      fontSize: 16.5,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFFFFA6D4),
                    ),
                  ),
                const SizedBox(height: 2),
                Text(
                  track.title.toUpperCase(),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'Oswald',
                    fontSize: 30,
                    fontWeight: FontWeight.w700,
                    height: 1.0,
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
                    color: Colors.white.withValues(alpha: 0.78),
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
                    ? const Color(0xFFFF90CA)
                    : Colors.white.withValues(alpha: 0.65),
                width: 1.2,
              ),
              color: active ? const Color(0xFFFF90CA) : Colors.transparent,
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

  Widget _buildTrackLine(List<(Track, int)> tracks, int index) {
    final (track, plays) = tracks[index];
    final active = _playingTrackIdx == index;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _playReviewTrack(tracks, index),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 9),
        child: Row(
          children: [
            SizedBox(
              width: 22,
              child: Text(
                '${index + 1}',
                style: TextStyle(
                  fontFamily: 'CormorantItalic',
                  fontStyle: FontStyle.italic,
                  fontSize: 16,
                  color: active
                      ? const Color(0xFFFFA6D4)
                      : Colors.white.withValues(alpha: 0.50),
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
                      color: active ? const Color(0xFFFFA6D4) : Colors.white,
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
                '$plays',
                style: TextStyle(
                  fontSize: 12,
                  color: Colors.white.withValues(alpha: 0.56),
                  fontFeatures: const [ui.FontFeature.tabularFigures()],
                ),
              ),
            ],
            const SizedBox(width: 8),
            Icon(
              active ? Icons.graphic_eq_rounded : Icons.play_arrow_rounded,
              size: 16,
              color: active
                  ? const Color(0xFFFFA6D4)
                  : Colors.white.withValues(alpha: 0.64),
            ),
          ],
        ),
      ),
    );
  }

  // ===========================================================================
  // SLIDE 5 — ARCHETYPE (`012 ECHOES OF TIME` darkroom moiré × `READ MY EYES`!)
  // ===========================================================================
  Widget _buildSlide4Archetype(YearReviewData d) {
    final parts = d.dayParts;
    final labels = [tr('Ночь'), tr('Утро'), tr('День'), tr('Вечер')];
    final words = d.archetype.title.trim().split(RegExp(r'\s+'));
    final firstWord = words.isNotEmpty ? words.first.toUpperCase() : '';
    final restWords =
        words.length > 1 ? words.sublist(1).join(' ').toUpperCase() : '';

    return Stack(
      fit: StackFit.expand,
      children: [
        _plateBackground(_kPlateArchetype, fallback: const Color(0xFF080B0D)),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(22, 46, 22, 52),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Align(
                  alignment: Alignment.topRight,
                  child: Text(
                    tr('твой характер звука'),
                    style: TextStyle(
                      fontFamily: 'CormorantItalic',
                      fontStyle: FontStyle.italic,
                      fontSize: 19,
                      fontWeight: FontWeight.w600,
                      color: const Color(0xFFC8CFFF).withValues(alpha: 0.86),
                    ),
                  ),
                ),

                // Pure unobstructed dusty darkroom moiré wave sculpture!
                const Spacer(flex: 6),

                // Staggered asymmetric `READ / MY / EYES` typography — first word left, second stepped right!
                Text(
                  firstWord,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'Oswald',
                    fontSize: 56,
                    fontWeight: FontWeight.w700,
                    height: 0.90,
                    letterSpacing: -0.6,
                    color: Colors.white,
                  ),
                ),
                if (restWords.isNotEmpty)
                  Align(
                    alignment: Alignment.centerRight,
                    child: Text(
                      restWords,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontFamily: 'Oswald',
                        fontSize: 56,
                        fontWeight: FontWeight.w700,
                        height: 0.94,
                        letterSpacing: -0.6,
                        color: Colors.white,
                      ),
                    ),
                  ),
                const SizedBox(height: 10),
                Text(
                  d.archetype.subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: 'CormorantItalic',
                    fontStyle: FontStyle.italic,
                    fontSize: 18,
                    height: 1.22,
                    color: Colors.white.withValues(alpha: 0.80),
                  ),
                ),

                if (parts != null && parts.length == 4) ...[
                  const SizedBox(height: 18),
                  Row(
                    children: [
                      for (var i = 0; i < 4; i++)
                        Expanded(
                          child: Container(
                            padding: const EdgeInsets.only(bottom: 5),
                            margin: EdgeInsets.only(right: i < 3 ? 10 : 0),
                            decoration: BoxDecoration(
                              border: Border(
                                bottom: BorderSide(
                                  color: i == d.dominantDayPartIndex
                                      ? const Color(0xFFC4CCFF)
                                      : Colors.white.withValues(alpha: 0.16),
                                  width: i == d.dominantDayPartIndex ? 2.0 : 0.6,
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
                                    fontSize: 21,
                                    fontWeight: FontWeight.w700,
                                    height: 1.0,
                                    color: i == d.dominantDayPartIndex
                                        ? Colors.white
                                        : Colors.white.withValues(alpha: 0.50),
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  labels[i].toLowerCase(),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    color: i == d.dominantDayPartIndex
                                        ? const Color(0xFFC4CCFF)
                                        : Colors.white.withValues(alpha: 0.44),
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
  // SLIDE 6 — YOUR COLLECTION (`THE DEATH OF PERFECT DESIGN` raw punk zine!)
  // ===========================================================================
  Widget _buildSlide5Collection(YearReviewData d) {
    final arts = d.collageArtworks;
    const ink = Color(0xFF0A0A0C);

    return Stack(
      fit: StackFit.expand,
      children: [
        _plateBackground(_kPlateCollection, fallback: const Color(0xFFE5E2DB)),
        const IgnorePointer(
          child: CustomPaint(painter: _ZineCropCrossesPainter()),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 44, 20, 52),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Leave top xerox halftone photo strip breathing!
                const Spacer(flex: 3),

                // Staggered raw brutalist punk-zine composition (NO symmetrical 3-row table!)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Text(
                      '${d.likesCount}',
                      style: const TextStyle(
                        fontFamily: 'Oswald',
                        fontSize: 96,
                        fontWeight: FontWeight.w700,
                        height: 0.84,
                        letterSpacing: -3.0,
                        color: ink,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        tr('В ЛЮБИМОМ').toUpperCase(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontFamily: 'Oswald',
                          fontSize: 34,
                          fontWeight: FontWeight.w700,
                          height: 0.92,
                          color: ink,
                        ),
                      ),
                    ),
                  ],
                ),

                const SizedBox(height: 14),

                // Stepped right: playlists
                Align(
                  alignment: Alignment.centerRight,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Text(
                        '${d.playlistsCount}',
                        style: const TextStyle(
                          fontFamily: 'Oswald',
                          fontSize: 78,
                          fontWeight: FontWeight.w700,
                          height: 0.86,
                          letterSpacing: -2.0,
                          color: ink,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        plural(
                          d.playlistsCount,
                          'плейлист',
                          'плейлиста',
                          'плейлистов',
                          'playlist',
                          'playlists',
                        ).toUpperCase(),
                        style: const TextStyle(
                          fontFamily: 'Oswald',
                          fontSize: 30,
                          fontWeight: FontWeight.w700,
                          height: 0.94,
                          color: ink,
                        ),
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 14),

                // Stepped center-left: artists
                Padding(
                  padding: const EdgeInsets.only(left: 30),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Text(
                        '${d.followedCount}',
                        style: const TextStyle(
                          fontFamily: 'Oswald',
                          fontSize: 78,
                          fontWeight: FontWeight.w700,
                          height: 0.86,
                          letterSpacing: -2.0,
                          color: ink,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Flexible(
                        child: Text(
                          plural(
                            d.followedCount,
                            'артист',
                            'артиста',
                            'артистов',
                            'artist',
                            'artists',
                          ).toUpperCase(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontFamily: 'Oswald',
                            fontSize: 30,
                            fontWeight: FontWeight.w700,
                            height: 0.94,
                            color: ink,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 18),

                // Exact `THE DEATH OF PERFECT DESIGN` italic serif aside ("Maybe the mistake is the point.")
                Center(
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                    color: const Color(0xFFE5E2DB).withValues(alpha: 0.82),
                    child: Text(
                      tr('Всё, что осталось с тобой в этом году.'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontFamily: 'CormorantItalic',
                        fontStyle: FontStyle.italic,
                        fontSize: 19,
                        fontWeight: FontWeight.w600,
                        color: ink.withValues(alpha: 0.88),
                      ),
                    ),
                  ),
                ),

                if (arts.isNotEmpty) ...[
                  const SizedBox(height: 18),
                  SizedBox(
                    height: 68,
                    child: Row(
                      children: [
                        for (var i = 0; i < arts.length && i < 4; i++) ...[
                          if (i > 0) const SizedBox(width: 8),
                          Expanded(
                            child: Container(
                              decoration: BoxDecoration(
                                border: Border.all(color: ink, width: 1.2),
                              ),
                              child: artImage(arts[i], size: 150),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],

                const Spacer(flex: 2),
              ],
            ),
          ),
        ),
      ],
    );
  }

  // ===========================================================================
  // SLIDE 7 — COLLECTIBLE CONCERT/ZINE SHARE POSTER (Тёмный ↔ Светлый)
  // ===========================================================================
  Widget _buildSlide6CollectorShare(YearReviewData d) {
    final isPaper = _sharePosterPaper;
    final ink = isPaper ? const Color(0xFF0C0C0E) : Colors.white;
    final ink2 = isPaper
        ? const Color(0xFF0C0C0E).withValues(alpha: 0.62)
        : Colors.white.withValues(alpha: 0.62);
    final hairline = ink.withValues(alpha: isPaper ? 0.24 : 0.22);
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
    );

    return ColoredBox(
      color: isPaper ? const Color(0xFFF2F0EA) : Colors.black,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 44, 16, 92),
          child: RepaintBoundary(
            key: _shareCardKey,
            child: Container(
              width: double.infinity,
              decoration: BoxDecoration(
                color: isPaper ? const Color(0xFFF2F0EA) : const Color(0xFF040507),
                border: Border.all(color: ink.withValues(alpha: 0.26), width: 1.0),
              ),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _plateBackground(
                    isPaper ? _kPlateCollectorPaper : _kPlateCollectorDark,
                    fallback: isPaper
                        ? const Color(0xFFF2F0EA)
                        : const Color(0xFF040507),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // Monumental proud top 2026 + Poly Eye-Star (festival/exhibition poster top!)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              '${d.year}',
                              style: TextStyle(
                                fontFamily: 'Unbounded',
                                fontSize: 44,
                                fontWeight: FontWeight.w900,
                                height: 0.88,
                                letterSpacing: -2.4,
                                color: ink,
                              ),
                            ),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                PolyStarburstMark(size: 22, color: ink),
                                const SizedBox(height: 4),
                                Text(
                                  'Poly Music',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: ink2,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),

                        const SizedBox(height: 12),

                        // Human listener line — NO `LISTENER` robot tag!
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.baseline,
                          textBaseline: TextBaseline.alphabetic,
                          children: [
                            Expanded(
                              child: Text(
                                d.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: 'Unbounded',
                                  fontSize: 20,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -0.6,
                                  color: ink,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '$hoursStr $unit',
                              style: TextStyle(
                                fontFamily: 'Oswald',
                                fontSize: 30,
                                fontWeight: FontWeight.w700,
                                height: 0.92,
                                color: ink,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          d.archetype.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: 'CormorantItalic',
                            fontStyle: FontStyle.italic,
                            fontSize: 20,
                            fontWeight: FontWeight.w600,
                            color: ink.withValues(alpha: 0.86),
                          ),
                        ),

                        const SizedBox(height: 14),
                        Container(height: 0.8, color: hairline),
                        const SizedBox(height: 14),

                        // Asymmetric Festival Lineup Billing: #1 Artist BIG + runners-up
                        if (d.topArtists.isNotEmpty) ...[
                          Text(
                            tr('главные артисты'),
                            style: TextStyle(
                              fontFamily: 'CormorantItalic',
                              fontStyle: FontStyle.italic,
                              fontSize: 15,
                              color: ink2,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            d.topArtists.first.$1.toUpperCase(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: 'Oswald',
                              fontSize: 34,
                              fontWeight: FontWeight.w700,
                              height: 0.98,
                              letterSpacing: -0.4,
                              color: ink,
                            ),
                          ),
                          if (d.topArtists.length > 1) ...[
                            const SizedBox(height: 4),
                            Text(
                              d.topArtists
                                  .skip(1)
                                  .take(4)
                                  .map((e) => e.$1)
                                  .join('  ·  '),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                height: 1.35,
                                color: ink.withValues(alpha: 0.78),
                              ),
                            ),
                          ],
                        ],

                        const SizedBox(height: 18),

                        // #1 Track BIG + runners-up
                        if (d.topTracks.isNotEmpty) ...[
                          Text(
                            tr('главные треки'),
                            style: TextStyle(
                              fontFamily: 'CormorantItalic',
                              fontStyle: FontStyle.italic,
                              fontSize: 15,
                              color: ink2,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            d.topTracks.first.$1.title.toUpperCase(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: 'Oswald',
                              fontSize: 28,
                              fontWeight: FontWeight.w700,
                              height: 1.0,
                              letterSpacing: -0.2,
                              color: ink,
                            ),
                          ),
                          if (d.topTracks.length > 1) ...[
                            const SizedBox(height: 4),
                            for (var i = 1; i < d.topTracks.length && i < 5; i++)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 2),
                                child: Text(
                                  '${d.topTracks[i].$1.title} — ${d.topTracks[i].$1.artist}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w500,
                                    color: ink.withValues(alpha: 0.74),
                                  ),
                                ),
                              ),
                          ],
                        ],

                        const Spacer(),

                        // Natural human footer summary + site
                        Container(height: 0.7, color: hairline),
                        const SizedBox(height: 10),
                        Text(
                          [
                            '${_formatSpacedInt(d.totalPlays)} ${plural(d.totalPlays, 'трек', 'трека', 'треков', 'play', 'plays')}',
                            '${d.likesCount} ${tr('в любимом')}',
                            if (d.longestStreakDays >= 2)
                              '${d.longestStreakDays} ${plural(d.longestStreakDays, 'день', 'дня', 'дней', 'day', 'days')} ${tr('подряд')}',
                          ].join('  ·  '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: ink.withValues(alpha: 0.80),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const _PolyPrismDots(size: 5.0),
                            Text(
                              'polyhrome.online',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                letterSpacing: 0.4,
                                color: ink2,
                              ),
                            ),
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
}

/// Real optical horizontal directional motion-blur display word (`LIFE MOVES PRETTY`)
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
      height: 0.84,
      letterSpacing: -1.6,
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
              style: style.copyWith(color: color.withValues(alpha: 0.68)),
            ),
          ),
          ImageFiltered(
            imageFilter: ui.ImageFilter.blur(
              sigmaX: sigmaX * 0.38,
              sigmaY: 0.2,
              tileMode: TileMode.decal,
            ),
            child: Text(
              text,
              style: style.copyWith(color: color.withValues(alpha: 0.46)),
            ),
          ),
          Text(text, style: style),
        ],
      ),
    );
  }
}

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
      canvas.drawCircle(Offset(12, y), 3.2, p);
    }

    final ax = size.width - 14;
    final y0 = size.height * 0.32;
    final y1 = size.height * 0.48;
    canvas.drawLine(Offset(ax, y0), Offset(ax, y1), p);
    canvas.drawLine(Offset(ax - 3.2, y1 - 4.2), Offset(ax, y1), p);
    canvas.drawLine(Offset(ax + 3.2, y1 - 4.2), Offset(ax, y1), p);
  }

  @override
  bool shouldRepaint(covariant _SoulBinderMarksPainter oldDelegate) => false;
}

class _ZineCropCrossesPainter extends CustomPainter {
  const _ZineCropCrossesPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = const Color(0xFF0A0A0C).withValues(alpha: 0.38)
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

// Poly Music — «Итоги года 2026» (Pure 1-to-1 BLACK HOLE Coll. 01: pitch-black void,
// centered horizontal stadium-pill portals with liquid metaball bridge, vertical hairlines,
// and all stats living directly inside the portals themselves).
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'art.dart' show artImage;
import 'artist_avatars.dart' show lookupArtistAvatar;
import 'avatar.dart' show PolyStarburstMark;
import 'i18n.dart' show appLang, decimal, plural, tr;
import 'main.dart' show audio;
import 'stats_tiles.dart' show artistAvatarLookup;
import 'year_review_data.dart';

/// Opens the fullscreen «Итоги года 2026» Stories experience.
Future<void> openYearReview(
  BuildContext context, {
  YearReviewData? initialData,
}) async {
  unawaited(markYearReview2026Seen());
  await Navigator.of(context, rootNavigator: true).push(
    PageRouteBuilder<void>(
      opaque: true,
      transitionDuration: const Duration(milliseconds: 320),
      reverseTransitionDuration: const Duration(milliseconds: 220),
      pageBuilder: (_, _, _) => YearReviewPage(initialData: initialData),
      transitionsBuilder: (_, anim, _, child) => FadeTransition(
        opacity: CurvedAnimation(parent: anim, curve: Curves.easeOutCubic),
        child: child,
      ),
    ),
  );
}

/// Editorial pitch-black entry banner with stadium-pill signal-orange portal
/// shown automatically from Dec 31 to Jan 15 (on both Mobile and Desktop).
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
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(20),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap ?? () => openYearReview(context),
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 14 : 18,
            vertical: compact ? 12 : 16,
          ),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            color: const Color(0xFF060608),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.14),
              width: 0.9,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.55),
                blurRadius: 22,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: Row(
            children: [
              Container(
                width: compact ? 52 : 62,
                height: compact ? 34 : 38,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(999),
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Color(0xFFF46B1E),
                      Color(0xFF8F3E14),
                      Color(0xFF1A110C),
                    ],
                  ),
                ),
                child: Center(
                  child: PolyStarburstMark(
                    size: compact ? 20 : 22,
                    color: const Color(0xFFF5F3EE),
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
                      'CH 01 · 2026',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: Colors.white.withValues(alpha: 0.52),
                        letterSpacing: 1.3,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      tr('Твои итоги года готовы!'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                        color: Colors.white,
                        letterSpacing: -0.2,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      tr('Любимые артисты, часы музыки и твоя музыкальная карточка 2026'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.white.withValues(alpha: 0.58),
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
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.20),
                    width: 0.9,
                  ),
                ),
                child: const Icon(
                  Icons.arrow_forward_rounded,
                  size: 17,
                  color: Colors.white,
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
  static const Duration _slideDuration = Duration(seconds: 7);

  late Future<YearReviewData> _dataFuture;
  late final AnimationController _progress;
  late final AnimationController _portalCtrl;
  Animation<double>? _portalAnim;
  double _portalPos = 0.0;

  final FocusNode _focusNode = FocusNode();
  final GlobalKey _shareCardKey = GlobalKey();

  int _index = 0;
  bool _paused = false;
  bool _sharing = false;
  String? _topArtistAvatarName;
  Future<String?>? _topArtistAvatarFuture;

  bool get _isDesktop =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS);

  @override
  void initState() {
    super.initState();
    _dataFuture = widget.initialData != null
        ? Future<YearReviewData>.value(widget.initialData!)
        : loadYearReviewData();
    _progress = AnimationController(vsync: this, duration: _slideDuration)
      ..addStatusListener((status) {
        if (status == AnimationStatus.completed && mounted) {
          if (_index < _slideCount - 1) {
            _goTo(_index + 1);
          }
        }
      });
    _portalCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 580),
    )..addListener(() {
        final anim = _portalAnim;
        if (anim != null && mounted) {
          setState(() => _portalPos = anim.value);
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
    _portalCtrl.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _animatePortalTo(double target) {
    _portalAnim = Tween<double>(
      begin: _portalPos,
      end: target,
    ).animate(
      CurvedAnimation(
        parent: _portalCtrl,
        curve: const Cubic(0.22, 1.0, 0.36, 1.0),
      ),
    );
    _portalCtrl.forward(from: 0.0);
  }

  void _goTo(int next) {
    final clamped = next.clamp(0, _slideCount - 1);
    setState(() => _index = clamped);
    _animatePortalTo(clamped.toDouble());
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
    if (_index < _slideCount - 1) {
      _goTo(_index + 1);
    }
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
    final image = await boundary.toImage(pixelRatio: 2.5);
    try {
      final bd = await image.toByteData(format: ui.ImageByteFormat.png);
      return bd?.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }

  Future<void> _saveOrShare({required bool saveOnly, required YearReviewData d}) async {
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
        final file = File('${tmp.path}${Platform.pathSeparator}poly-music-2026.png');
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

  String _chapterCaption(int idx) => switch (idx) {
        0 => appLang.value == 'ru' ? 'ИТОГИ 2026' : 'YEAR 2026',
        1 => tr('ВРЕМЯ В МУЗЫКЕ'),
        2 => tr('АРТИСТ ГОДА'),
        3 => tr('ГЛАВНЫЕ ТРЕКИ 2026'),
        4 => tr('ТВОЙ МУЗЫКАЛЬНЫЙ АРХЕТИП'),
        5 => tr('ТВОЯ КОЛЛЕКЦИЯ'),
        _ => tr('МОЙ 2026'),
      };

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
            if (snap.hasError) {
              return SafeArea(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.error_outline_rounded,
                          size: 44,
                          color: Colors.white.withValues(alpha: 0.72),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          tr('Не удалось загрузить статистику'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.76),
                            fontSize: 14,
                          ),
                        ),
                        const SizedBox(height: 16),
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
                            const SizedBox(width: 8),
                            FilledButton(
                              style: FilledButton.styleFrom(
                                backgroundColor: Colors.white,
                                foregroundColor: Colors.black,
                              ),
                              onPressed: () {
                                setState(() {
                                  _dataFuture = loadYearReviewData();
                                });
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
            if (!snap.hasData) {
              return const Center(
                child: PolyLiquidLoader(color: Colors.white),
              );
            }
            final data = snap.data!;
            if (!data.hasEnoughData) {
              return _buildEmptyState(context);
            }
            if (data.topArtists.isNotEmpty && _topArtistAvatarName == null) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) _ensureArtistAvatar(data.topArtists.first.$1);
              });
            }

            final stage = _buildStoryStage(context, data);
            if (!wideStage) return stage;

            // Desktop / Tablet: centered pure-black gallery frame with hairline borders
            return Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton(
                      style: IconButton.styleFrom(
                        backgroundColor: const Color(0xFF0A0A0C),
                        foregroundColor: Colors.white,
                        side: BorderSide(
                          color: Colors.white.withValues(alpha: 0.14),
                          width: 0.85,
                        ),
                        fixedSize: const Size.square(44),
                      ),
                      onPressed: _index > 0 ? _prev : null,
                      icon: const Icon(Icons.chevron_left_rounded, size: 24),
                    ),
                    const SizedBox(width: 22),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: 460,
                        maxHeight: math.min(760.0, mq.height - 40),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(28),
                        child: Container(
                          decoration: BoxDecoration(
                            color: Colors.black,
                            borderRadius: BorderRadius.circular(28),
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.12),
                              width: 0.85,
                            ),
                          ),
                          child: stage,
                        ),
                      ),
                    ),
                    const SizedBox(width: 22),
                    IconButton(
                      style: IconButton.styleFrom(
                        backgroundColor: const Color(0xFF0A0A0C),
                        foregroundColor: Colors.white,
                        side: BorderSide(
                          color: Colors.white.withValues(alpha: 0.14),
                          width: 0.85,
                        ),
                        fixedSize: const Size.square(44),
                      ),
                      onPressed: _index < _slideCount - 1 ? _next : null,
                      icon: const Icon(Icons.chevron_right_rounded, size: 24),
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

  Widget _buildEmptyState(BuildContext context) {
    return SafeArea(
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 150,
                  height: 92,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(999),
                    gradient: const LinearGradient(
                      colors: [Color(0xFF8F531D), Color(0xFF1A1410)],
                    ),
                  ),
                  child: const Center(
                    child: PolyStarburstMark(size: 38, color: Colors.white),
                  ),
                ),
                const SizedBox(height: 22),
                Text(
                  tr('Итоги года 2026').toUpperCase(),
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 2.0,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  tr('Послушай несколько треков — и здесь появятся твои персональные итоги 2026 года!'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13.5,
                    color: Colors.white.withValues(alpha: 0.56),
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 24),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: BorderSide(color: Colors.white.withValues(alpha: 0.24)),
                    shape: const StadiumBorder(),
                    padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 11),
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
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragUpdate: (details) {
        final w = math.max(240.0, MediaQuery.sizeOf(context).width);
        _portalCtrl.stop();
        setState(() {
          _portalPos = (_portalPos - details.delta.dx / (w * 0.72))
              .clamp(0.0, (_slideCount - 1).toDouble());
        });
      },
      onHorizontalDragEnd: (details) {
        final v = details.primaryVelocity ?? 0;
        int target = _portalPos.round();
        if (v < -240) {
          target = math.min(_slideCount - 1, _index + 1);
        } else if (v > 240) {
          target = math.max(0, _index - 1);
        }
        _goTo(target);
      },
      onHorizontalDragCancel: () => _animatePortalTo(_index.toDouble()),
      child: ColoredBox(
        color: Colors.black,
        child: SafeArea(
          child: Stack(
            children: [
              // Left / Right tap zones behind interactive controls on slides 0..5
              if (_index < _slideCount - 1)
                Positioned.fill(
                  child: Row(
                    children: [
                      Expanded(
                        flex: 30,
                        child: GestureDetector(
                          behavior: HitTestBehavior.translucent,
                          onTap: _prev,
                          child: const SizedBox.expand(),
                        ),
                      ),
                      Expanded(
                        flex: 70,
                        child: GestureDetector(
                          behavior: HitTestBehavior.translucent,
                          onTap: _next,
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ],
                  ),
                ),

              Column(
                children: [
                  // Ultra-minimal top hairline progress + discreet controls
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 10, 14, 0),
                    child: Column(
                      children: [
                        Row(
                          children: [
                            for (var i = 0; i < _slideCount; i++) ...[
                              if (i > 0) const SizedBox(width: 4),
                              Expanded(
                                child: SizedBox(
                                  height: 1.8,
                                  child: AnimatedBuilder(
                                    animation: _progress,
                                    builder: (_, _) {
                                      final val = i < _index
                                          ? 1.0
                                          : (i == _index ? _progress.value : 0.0);
                                      return LinearProgressIndicator(
                                        value: val,
                                        backgroundColor:
                                            Colors.white.withValues(alpha: 0.14),
                                        valueColor: const AlwaysStoppedAnimation(
                                          Colors.white,
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            const PolyStarburstMark(size: 14, color: Colors.white),
                            const SizedBox(width: 7),
                            Text(
                              'POLY MUSIC · ${d.year}',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                letterSpacing: 1.5,
                                color: Colors.white.withValues(alpha: 0.54),
                              ),
                            ),
                            const Spacer(),
                            if (_index < _slideCount - 1)
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                padding: EdgeInsets.zero,
                                constraints:
                                    const BoxConstraints.tightFor(width: 30, height: 30),
                                onPressed: _togglePause,
                                icon: Icon(
                                  _paused
                                      ? Icons.play_arrow_rounded
                                      : Icons.pause_rounded,
                                  color: Colors.white.withValues(alpha: 0.65),
                                  size: 18,
                                ),
                              ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints:
                                  const BoxConstraints.tightFor(width: 30, height: 30),
                              onPressed: () => Navigator.of(context).maybePop(),
                              icon: Icon(
                                Icons.close_rounded,
                                color: Colors.white.withValues(alpha: 0.65),
                                size: 18,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),

                  // PURE CENTERED BLACK HOLE COLL. 01 PORTAL STAGE — ALL INFO INSIDE THE PILLS!
                  Expanded(
                    child: Center(
                      child: _BlackHolePortalCarousel(
                        position: _portalPos.clamp(0.0, (_slideCount - 1).toDouble()),
                        chapterCount: _slideCount,
                        captionBuilder: _chapterCaption,
                        portalContentBuilder: (idx) => _buildPortalContent(idx, d),
                      ),
                    ),
                  ),

                  // Clean minimalist footer: either discreet "Дальше" or Share buttons on Slide 7
                  if (_index < _slideCount - 1)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(22, 0, 22, 16),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            '0${_index + 1} / 0$_slideCount',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                              letterSpacing: 1.4,
                              color: Colors.white.withValues(alpha: 0.36),
                            ),
                          ),
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              foregroundColor: Colors.white.withValues(alpha: 0.88),
                              backgroundColor: Colors.white.withValues(alpha: 0.06),
                              side: BorderSide(
                                color: Colors.white.withValues(alpha: 0.14),
                                width: 0.8,
                              ),
                              shape: const StadiumBorder(),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 7,
                              ),
                            ),
                            onPressed: _next,
                            icon: Text(
                              tr('Дальше'),
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                letterSpacing: 0.3,
                              ),
                            ),
                            label: const Icon(Icons.arrow_forward_rounded, size: 14),
                          ),
                        ],
                      ),
                    )
                  else
                    Padding(
                      padding: const EdgeInsets.fromLTRB(22, 0, 22, 14),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: FilledButton.tonalIcon(
                                  style: FilledButton.styleFrom(
                                    backgroundColor: const Color(0xFF141418),
                                    foregroundColor: Colors.white,
                                    side: BorderSide(
                                      color: Colors.white.withValues(alpha: 0.16),
                                      width: 0.85,
                                    ),
                                    shape: const StadiumBorder(),
                                    padding: const EdgeInsets.symmetric(vertical: 12),
                                  ),
                                  onPressed: _sharing
                                      ? null
                                      : () => _saveOrShare(saveOnly: true, d: d),
                                  icon: const Icon(Icons.download_rounded, size: 17),
                                  label: Text(
                                    tr('Сохранить PNG'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: FilledButton.icon(
                                  style: FilledButton.styleFrom(
                                    backgroundColor: Colors.white,
                                    foregroundColor: Colors.black,
                                    shape: const StadiumBorder(),
                                    padding: const EdgeInsets.symmetric(vertical: 12),
                                  ),
                                  onPressed: _sharing
                                      ? null
                                      : () => _saveOrShare(saveOnly: false, d: d),
                                  icon: const Icon(Icons.ios_share_rounded, size: 17),
                                  label: Text(
                                    tr('Поделиться'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontWeight: FontWeight.w800),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          TextButton(
                            style: TextButton.styleFrom(
                              foregroundColor: Colors.white.withValues(alpha: 0.48),
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: () => _goTo(0),
                            child: Text(
                              tr('Посмотреть ещё раз'),
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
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

  /// ALL user stats live cleanly & dramatically INSIDE each stadium-pill portal
  /// (zero clutter below the portal — pure BLACK HOLE Coll. 01 composition).
  Widget _buildPortalContent(int idx, YearReviewData d) {
    final hoursStr = d.totalHours >= 10
        ? '${d.totalHours.round()}'
        : decimal(d.totalHours, 1);

    switch (idx) {
      case 0:
        // CH 01 — GARGANTUA: warm amber studio + sculptural 2026 + user name
        return Stack(
          fit: StackFit.expand,
          children: [
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topRight,
                  end: Alignment.bottomLeft,
                  stops: [0.0, 0.48, 0.84, 1.0],
                  colors: [
                    Color(0xFF9C5B21),
                    Color(0xFF5D3413),
                    Color(0xFF1F1A17),
                    Color(0xFF141414),
                  ],
                ),
              ),
            ),
            CustomPaint(
              painter: _ArchitecturalSlatsPainter(
                color: Colors.black.withValues(alpha: 0.24),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const PolyStarburstMark(size: 34, color: Color(0xFFF3EFE8)),
                  const SizedBox(height: 8),
                  Text(
                    '${d.year}',
                    style: const TextStyle(
                      fontSize: 54,
                      fontWeight: FontWeight.w900,
                      color: Color(0xFFF3EFE8),
                      height: 0.92,
                      letterSpacing: -2.0,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    d.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.4,
                      color: const Color(0xFFF3EFE8).withValues(alpha: 0.88),
                    ),
                  ),
                ],
              ),
            ),
          ],
        );

      case 1:
        // CH 02 — ACCRETION DISK: saturated signal orange + total hours, minutes, plays, streak
        return Stack(
          fit: StackFit.expand,
          children: [
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: Alignment(0.32, -0.18),
                  radius: 1.08,
                  colors: [
                    Color(0xFFF77829),
                    Color(0xFFF26518),
                    Color(0xFF963408),
                    Color(0xFF18140E),
                  ],
                  stops: [0.0, 0.50, 0.84, 1.0],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Text(
                        hoursStr,
                        style: const TextStyle(
                          fontSize: 64,
                          fontWeight: FontWeight.w900,
                          color: Color(0xFFF7F2E4),
                          height: 0.90,
                          letterSpacing: -2.6,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        plural(
                          d.totalHours.round(),
                          'час',
                          'часа',
                          'часов',
                          'hr',
                          'hrs',
                        ),
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                          color: const Color(0xFFF7F2E4).withValues(alpha: 0.84),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '${d.totalMinutes} ${plural(d.totalMinutes, 'мин', 'мин', 'мин', 'min', 'min')} · ${d.totalPlays} ${plural(d.totalPlays, 'трек', 'трека', 'треков', 'play', 'plays')}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: const Color(0xFF15140C).withValues(alpha: 0.86),
                    ),
                  ),
                  if (d.activeDays > 0 || d.longestStreakDays >= 2) ...[
                    const SizedBox(height: 4),
                    Text(
                      [
                        if (d.activeDays > 0)
                          '${d.activeDays} ${plural(d.activeDays, 'день', 'дня', 'дней', 'day', 'days')}',
                        if (d.longestStreakDays >= 2)
                          '${tr('Серия')} ${d.longestStreakDays}',
                        if (d.peakMonth != null) yearReviewMonthName(d.peakMonth!),
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: const Color(0xFFF7F2E4).withValues(alpha: 0.78),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        );

      case 2:
        // CH 03 — SINGULARITY: stark monochrome studio + top artist portrait & top 3 inside pill
        final top = d.topArtists;
        return Stack(
          fit: StackFit.expand,
          children: [
            const ColoredBox(color: Color(0xFFECEAE6)),
            FutureBuilder<String?>(
              future: _topArtistAvatarFuture,
              builder: (_, snap) {
                final url = snap.data;
                if (url != null && url.isNotEmpty) {
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      artImage(url, size: 320),
                      DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.black.withValues(alpha: 0.22),
                              Colors.black.withValues(alpha: 0.82),
                            ],
                          ),
                        ),
                      ),
                    ],
                  );
                }
                return DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        const Color(0xFF28282C),
                        const Color(0xFF101012),
                      ],
                    ),
                  ),
                );
              },
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 18),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (top.isNotEmpty) ...[
                    Text(
                      top.first.$1,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.w900,
                        color: Colors.white,
                        letterSpacing: -0.5,
                        shadows: [Shadow(color: Colors.black87, blurRadius: 12)],
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${top.first.$2} ${plural(top.first.$2, 'раз', 'раза', 'раз', 'play', 'plays')} · ${d.topArtistSharePct.round()}%',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: Colors.white.withValues(alpha: 0.78),
                      ),
                    ),
                    if (top.length > 1) ...[
                      const SizedBox(height: 12),
                      for (var i = 1; i < top.length && i < 4; i++)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 2),
                          child: Text(
                            '0${i + 1}  ${top[i].$1} · ${top[i].$2}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: Colors.white.withValues(alpha: 0.72),
                            ),
                          ),
                        ),
                    ],
                  ] else
                    Text(
                      '—',
                      style: TextStyle(
                        fontSize: 28,
                        color: Colors.white.withValues(alpha: 0.6),
                      ),
                    ),
                ],
              ),
            ),
          ],
        );

      case 3:
        // CH 04 — SPACETIME: deep oxblood/crimson + #1 track art + tap-to-play top 3 inside pill
        final tracks = d.topTracks;
        final art = tracks.isNotEmpty ? tracks.first.$1.artwork : null;
        return Stack(
          fit: StackFit.expand,
          children: [
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    Color(0xFF9C201C),
                    Color(0xFF6B1312),
                    Color(0xFF280606),
                  ],
                ),
              ),
            ),
            if (art != null && art.isNotEmpty) ...[
              artImage(art, size: 320),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      const Color(0xFF5C0E0D).withValues(alpha: 0.45),
                      const Color(0xFF1A0404).withValues(alpha: 0.88),
                    ],
                  ),
                ),
              ),
            ],
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 16),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (tracks.isEmpty)
                    const Icon(Icons.music_note_rounded, size: 42, color: Colors.white70)
                  else
                    for (var i = 0; i < tracks.length && i < 3; i++)
                      Padding(
                        padding: EdgeInsets.only(bottom: i < 2 ? 7 : 0),
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            final list = [for (final (t, _) in tracks) t];
                            unawaited(audio.playList(list, i));
                          },
                          child: Row(
                            children: [
                              Text(
                                '0${i + 1}',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w800,
                                  color: i == 0
                                      ? const Color(0xFFFFB088)
                                      : Colors.white.withValues(alpha: 0.50),
                                ),
                              ),
                              const SizedBox(width: 9),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      tracks[i].$1.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: i == 0 ? 15 : 13,
                                        fontWeight: i == 0
                                            ? FontWeight.w800
                                            : FontWeight.w600,
                                        color: Colors.white,
                                      ),
                                    ),
                                    Text(
                                      tracks[i].$1.artist,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: Colors.white.withValues(alpha: 0.68),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Icon(
                                Icons.play_arrow_rounded,
                                size: 18,
                                color: Colors.white.withValues(alpha: 0.78),
                              ),
                            ],
                          ),
                        ),
                      ),
                ],
              ),
            ),
          ],
        );

      case 4:
        // CH 05 — EVENT HORIZON: Japandi sandstone ceramic + archetype & day-parts inside pill
        final parts = d.dayParts;
        final labels = [tr('Ночь'), tr('Утро'), tr('День'), tr('Вечер')];
        return Stack(
          fit: StackFit.expand,
          children: [
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    Color(0xFFE5E1DC),
                    Color(0xFFC8BEB2),
                    Color(0xFF8E857B),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(d.archetype.emoji, style: const TextStyle(fontSize: 34)),
                  const SizedBox(height: 6),
                  Text(
                    d.archetype.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.w900,
                      color: Color(0xFF171513),
                      letterSpacing: -0.3,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    d.archetype.subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.25,
                      color: const Color(0xFF171513).withValues(alpha: 0.72),
                    ),
                  ),
                  if (parts != null && parts.length == 4) ...[
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        for (var i = 0; i < 4; i++)
                          Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                '${(parts[i] * 100).round()}%',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: i == d.dominantDayPartIndex
                                      ? FontWeight.w900
                                      : FontWeight.w600,
                                  color: const Color(0xFF171513),
                                ),
                              ),
                              Text(
                                labels[i],
                                style: TextStyle(
                                  fontSize: 9.5,
                                  color: const Color(0xFF171513)
                                      .withValues(alpha: 0.65),
                                ),
                              ),
                            ],
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        );

      case 5:
        // CH 06 — COLLECTION: 4-cover mosaic backdrop + likes / playlists / artists inside pill
        return Stack(
          fit: StackFit.expand,
          children: [
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFF5D3413), Color(0xFF1C1917), Color(0xFF0E0E10)],
                ),
              ),
            ),
            if (d.collageArtworks.length >= 4) ...[
              Row(
                children: [
                  for (final u in d.collageArtworks.take(4))
                    Expanded(child: artImage(u, size: 160)),
                ],
              ),
              ColoredBox(color: Colors.black.withValues(alpha: 0.56)),
            ] else if (d.collageArtworks.isNotEmpty) ...[
              artImage(d.collageArtworks.first, size: 320),
              ColoredBox(color: Colors.black.withValues(alpha: 0.56)),
            ],
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  _portalMetric('${d.likesCount}', tr('Любимых')),
                  _portalMetric('${d.playlistsCount}', tr('Плейлистов')),
                  _portalMetric('${d.followedCount}', tr('Артистов')),
                ],
              ),
            ),
          ],
        );

      default:
        // CH 07 — COLLECTOR'S SHAREABLE PORTAL CARD (captured via RepaintBoundary)
        return RepaintBoundary(
          key: _shareCardKey,
          child: Stack(
            fit: StackFit.expand,
            children: [
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Color(0xFF1A1614),
                      Color(0xFF0D0D10),
                      Color(0xFF2B140C),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 16),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const PolyStarburstMark(size: 16, color: Color(0xFFF46B1E)),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            '${d.year} · ${d.displayName}'.toUpperCase(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 1.4,
                              color: Colors.white.withValues(alpha: 0.72),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '$hoursStr ${plural(d.totalHours.round(), 'час', 'часа', 'часов', 'hr', 'hrs')} · ${d.totalPlays} ${plural(d.totalPlays, 'трек', 'трека', 'треков', 'play', 'plays')}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.w900,
                        color: Colors.white,
                        letterSpacing: -0.4,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '${d.archetype.emoji} ${d.archetype.title}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: const Color(0xFFF46B1E).withValues(alpha: 0.95),
                      ),
                    ),
                    if (d.topArtists.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        d.topArtists.take(3).map((e) => e.$1).join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: Colors.white.withValues(alpha: 0.74),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
    }
  }

  Widget _portalMetric(String value, String label) {
    return Flexible(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            value,
            style: const TextStyle(
              fontSize: 28,
              fontWeight: FontWeight.w900,
              color: Colors.white,
              height: 1.0,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            label.toUpperCase(),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 1.0,
              color: Colors.white.withValues(alpha: 0.72),
            ),
          ),
        ],
      ),
    );
  }
}

/// Pure centered horizontal stadium-pill portal carousel with vertical 1px
/// hairline column dividers, uppercase `01..07` chapter indices, centered fading
/// editorial caption, and a concave liquid metaball bridge during chapter slides
/// (1-to-1 Rico Supply — Jitter BLACK HOLE Coll. 01).
class _BlackHolePortalCarousel extends StatelessWidget {
  const _BlackHolePortalCarousel({
    required this.position,
    required this.chapterCount,
    required this.captionBuilder,
    required this.portalContentBuilder,
  });

  final double position;
  final int chapterCount;
  final String Function(int index) captionBuilder;
  final Widget Function(int index) portalContentBuilder;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final portalW = (w * 0.72).clamp(240.0, 340.0);
        final portalH = (portalW * 0.66).clamp(172.0, 224.0);
        final gap = (w * 0.11).clamp(32.0, 56.0);
        final stride = portalW + gap;
        final centerX = w / 2;
        const topLabelH = 38.0;
        const bottomCaptionH = 44.0;
        final totalH = topLabelH + portalH + bottomCaptionH;

        final frac = position - position.floor();
        final gooStrength = math.sin(math.pi * frac.clamp(0.0, 1.0));
        final activeFloor = position.floor().clamp(0, chapterCount - 1);
        final activeCeil = position.ceil().clamp(0, chapterCount - 1);

        final minIdx = math.max(0, position.floor() - 1);
        final maxIdx = math.min(chapterCount - 1, position.ceil() + 1);

        return SizedBox(
          height: totalH,
          width: w,
          child: Stack(
            clipBehavior: Clip.hardEdge,
            children: [
              // 1. Vertical 1px hairline column dividers + tiny `01..07` labels above
              for (var i = minIdx; i <= maxIdx; i++)
                _buildDivider(
                  x: centerX + (i - position) * stride - stride / 2,
                  label: '0${i + 1}',
                  totalH: topLabelH + portalH + 10,
                ),
              if (maxIdx == chapterCount - 1)
                _buildDivider(
                  x: centerX + (chapterCount - position) * stride - stride / 2,
                  label: '',
                  totalH: topLabelH + portalH + 10,
                ),

              // 2. Liquid concave metaball necking bridge between adjacent portals mid-slide
              if (gooStrength > 0.04 && activeFloor != activeCeil)
                Positioned(
                  top: topLabelH,
                  left: 0,
                  right: 0,
                  height: portalH,
                  child: IgnorePointer(
                    child: CustomPaint(
                      painter: _GooeyBridgePainter(
                        leftCenterX: centerX + (activeFloor - position) * stride,
                        rightCenterX: centerX + (activeCeil - position) * stride,
                        portalW: portalW,
                        portalH: portalH,
                        strength: gooStrength,
                        leftColor: _chapterBridgeTint(activeFloor),
                        rightColor: _chapterBridgeTint(activeCeil),
                      ),
                    ),
                  ),
                ),

              // 3. Large horizontal stadium-pill portals sliding across pitch-black void
              for (var i = minIdx; i <= maxIdx; i++)
                Positioned(
                  top: topLabelH,
                  left: centerX + (i - position) * stride - portalW / 2,
                  width: portalW,
                  height: portalH,
                  child: _buildPortalItem(
                    index: i,
                    distance: (i - position).abs(),
                    goo: gooStrength,
                    portalH: portalH,
                  ),
                ),

              // 4. Single centered neo-grotesque uppercase caption below active portal
              for (var i = minIdx; i <= maxIdx; i++)
                Positioned(
                  top: topLabelH + portalH + 18,
                  left: centerX + (i - position) * stride - portalW / 2,
                  width: portalW,
                  child: Opacity(
                    opacity: (1.0 - (i - position).abs() * 0.85).clamp(0.16, 0.94),
                    child: Text(
                      captionBuilder(i).toUpperCase(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 2.2,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Color _chapterBridgeTint(int idx) => switch (idx) {
        0 => const Color(0xFF7A4519),
        1 => const Color(0xFFF26518),
        2 => const Color(0xFFD8D6D2),
        3 => const Color(0xFF7E1916),
        4 => const Color(0xFFC8BEB2),
        5 => const Color(0xFF5D3413),
        _ => const Color(0xFF281812),
      };

  Widget _buildDivider({
    required double x,
    required String label,
    required double totalH,
  }) {
    return Positioned(
      left: x - 20,
      top: 0,
      width: 40,
      height: totalH,
      child: IgnorePointer(
        child: Column(
          children: [
            SizedBox(
              height: 18,
              child: Center(
                child: label.isEmpty
                    ? null
                    : Text(
                        label,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w500,
                          letterSpacing: 1.2,
                          color: Colors.white.withValues(alpha: 0.56),
                        ),
                      ),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: Container(
                width: 0.85,
                color: Colors.white.withValues(alpha: 0.16),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPortalItem({
    required int index,
    required double distance,
    required double goo,
    required double portalH,
  }) {
    final scaleX = 1.0 + 0.045 * goo * (1.0 - distance.clamp(0.0, 1.0));
    final scaleY = 1.0 - 0.03 * goo * (1.0 - distance.clamp(0.0, 1.0));
    return Transform.scale(
      scaleX: scaleX,
      scaleY: scaleY,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(portalH / 2),
        child: portalContentBuilder(index),
      ),
    );
  }
}

class _GooeyBridgePainter extends CustomPainter {
  const _GooeyBridgePainter({
    required this.leftCenterX,
    required this.rightCenterX,
    required this.portalW,
    required this.portalH,
    required this.strength,
    required this.leftColor,
    required this.rightColor,
  });

  final double leftCenterX;
  final double rightCenterX;
  final double portalW;
  final double portalH;
  final double strength;
  final Color leftColor;
  final Color rightColor;

  @override
  void paint(Canvas canvas, Size size) {
    final leftEdge = leftCenterX + portalW / 2 - portalH * 0.24;
    final rightEdge = rightCenterX - portalW / 2 + portalH * 0.24;
    if (rightEdge <= leftEdge) return;

    final midX = (leftEdge + rightEdge) / 2;
    final cy = size.height / 2;
    final halfEnd = (portalH * 0.42) * strength;
    final halfWaist = (portalH * 0.16) * strength;

    final path = Path()
      ..moveTo(leftEdge, cy - halfEnd)
      ..quadraticBezierTo(midX, cy - halfWaist, rightEdge, cy - halfEnd)
      ..lineTo(rightEdge, cy + halfEnd)
      ..quadraticBezierTo(midX, cy + halfWaist, leftEdge, cy + halfEnd)
      ..close();

    final paint = Paint()
      ..shader = ui.Gradient.linear(
        Offset(leftEdge, cy),
        Offset(rightEdge, cy),
        [leftColor, rightColor],
      );
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _GooeyBridgePainter oldDelegate) =>
      oldDelegate.leftCenterX != leftCenterX ||
      oldDelegate.rightCenterX != rightCenterX ||
      oldDelegate.strength != strength;
}

class _ArchitecturalSlatsPainter extends CustomPainter {
  const _ArchitecturalSlatsPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = color
      ..strokeWidth = 1.0;
    const count = 8;
    for (var i = 1; i < count; i++) {
      final x = size.width * (i / count);
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), p);
    }
    canvas.drawLine(
      Offset(0, size.height * 0.56),
      Offset(size.width, size.height * 0.56),
      p,
    );
  }

  @override
  bool shouldRepaint(covariant _ArchitecturalSlatsPainter oldDelegate) =>
      oldDelegate.color != color;
}

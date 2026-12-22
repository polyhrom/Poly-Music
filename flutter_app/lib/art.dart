// Artwork everywhere goes through here: `file://` covers (imported tracks, the profile
// banner) load from disk; network covers are downloaded ONCE and then always served
// from the disk cache — cover URLs never change, so there is nothing to re-check.
// The cache is trimmed to [_maxBytes] (oldest first) once per app start.
//
// Speed: all downloads share one keep-alive HTTP client (no TLS handshake per cover),
// a [size] hint asks the CDN for a small variant and decodes to the on-screen pixel
// size (a 52 px row no longer decodes a 500×500 bitmap), so far more covers stay in
// Flutter's memory cache and scrolling back never blinks.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path_provider/path_provider.dart';

import 'anim_settings.dart' show AnimationQuality, animQuality;

const _maxBytes = 300 * 1024 * 1024;
const _origin = 'https://music.polyhrome.online';

String _resolveArtUrl(String url) {
  if (!kIsWeb && url.startsWith('/')) return '$_origin$url';
  if (url.startsWith('https://i.scdn.co/image/')) {
    return 'https://image-cdn-ak.spotifycdn.com/image/${url.substring('https://i.scdn.co/image/'.length)}';
  }
  return url;
}

bool get _isDesktopNative =>
    !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

bool get _isInWidgetTest {
  try {
    return WidgetsBinding.instance.runtimeType.toString().contains('Test');
  } catch (_) {
    return false;
  }
}

/// Returns the desktop Skia GPU resource cache cap (bytes) matched to [quality].
/// Kept compact (~20 MB) because Windows integrated GPUs (512 MB UMA) share
/// dedicated VRAM with DWM and must maintain headroom to avoid paging stalls.
int desktopSkiaCacheBytesForQuality([AnimationQuality? quality]) =>
    switch (quality ?? animQuality.value) {
      AnimationQuality.smooth => 20 * 1024 * 1024,
      AnimationQuality.reduced => 14 * 1024 * 1024,
      AnimationQuality.off => 10 * 1024 * 1024,
    };

/// Call once at start and on motion-quality changes: balances decoded artwork
/// retention with GPU backing-surface cache headroom for high-refresh and
/// 512 MB shared-VRAM integrated displays.
void configureArtCache([AnimationQuality? quality]) {
  final c = PaintingBinding.instance.imageCache;
  if (_isDesktopNative) {
    final q = quality ?? animQuality.value;
    final linuxRuntime = !_isInWidgetTest && Platform.isLinux;
    final (maxCount, maxImgBytes, skiaBytes) = switch (q) {
      AnimationQuality.smooth => (
        linuxRuntime ? 480 : 360,
        linuxRuntime ? (80 << 20) : (56 << 20),
        linuxRuntime
            ? (48 * 1024 * 1024)
            : desktopSkiaCacheBytesForQuality(AnimationQuality.smooth),
      ),
      AnimationQuality.reduced => (
        linuxRuntime ? 300 : 240,
        linuxRuntime ? (48 << 20) : (36 << 20),
        linuxRuntime
            ? (28 * 1024 * 1024)
            : desktopSkiaCacheBytesForQuality(AnimationQuality.reduced),
      ),
      AnimationQuality.off => (
        180,
        24 << 20,
        desktopSkiaCacheBytesForQuality(AnimationQuality.off),
      ),
    };
    c.maximumSize = maxCount;
    c.maximumSizeBytes = maxImgBytes;
    if (!_isInWidgetTest) {
      unawaited(
        SystemChannels.skia
            .invokeMethod<void>('Skia.setResourceCacheMaxBytes', skiaBytes)
            .catchError((_) {}),
      );
    }
  } else {
    c.maximumSize = 1500;
    c.maximumSizeBytes = 120 << 20;
  }
}

/// Low-overhead blurred cover background: blurs a small `120x120` offscreen
/// layer inside a [RepaintBoundary] and upscales it smoothly via [FittedBox],
/// avoiding multi-megabyte full-screen Gaussian FBO allocations.
class SoftBlurredCover extends StatelessWidget {
  const SoftBlurredCover({
    super.key,
    required this.url,
    this.blurSigma = 16.0,
    this.fit = BoxFit.cover,
    this.opacity = 1.0,
  });

  final String url;
  final double blurSigma;
  final BoxFit fit;
  final double opacity;

  @override
  Widget build(BuildContext context) {
    final a = opacity.clamp(0.0, 1.0);
    return ClipRect(
      child: FittedBox(
        fit: fit,
        child: RepaintBoundary(
          child: SizedBox(
            width: 120,
            height: 120,
            child: ImageFiltered(
              imageFilter: ui.ImageFilter.blur(
                sigmaX: blurSigma,
                sigmaY: blurSigma,
                tileMode: ui.TileMode.clamp,
              ),
              child: Image(
                image: artProvider(url, size: 64),
                width: 120,
                height: 120,
                fit: BoxFit.cover,
                color: a < 1.0 ? Color.fromRGBO(255, 255, 255, a) : null,
                colorBlendMode: a < 1.0 ? BlendMode.modulate : null,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<Directory>? _dirFuture;

Future<Directory> _cacheDir() => _dirFuture ??= () async {
      final base = await getTemporaryDirectory(); // Android may clear it when space is low — fine
      final dir = Directory('${base.path}/covers');
      await dir.create(recursive: true);
      if (!_isInWidgetTest) {
        Timer(const Duration(seconds: 15), () => unawaited(_trim(dir)));
      } else {
        unawaited(_trim(dir));
      }
      return dir;
    }();

/// Keeps the cache under [_maxBytes]: deletes the least recently used files.
Future<void> _trim(Directory dir) async {
  try {
    final files = <(File, FileStat)>[];
    var total = 0;
    await for (final e in dir.list()) {
      if (e is! File) continue;
      final st = await e.stat();
      files.add((e, st));
      total += st.size;
    }
    if (total <= _maxBytes) return;
    files.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
    for (final (f, st) in files) {
      if (total <= _maxBytes * .8) break;
      try {
        await f.delete();
        total -= st.size;
      } catch (_) {}
    }
  } catch (_) {}
}

String _name(String url) {
  // FNV-1a 64 over the URL: a stable file name.
  var h = 0xcbf29ce484222325;
  for (final b in url.codeUnits) {
    h ^= b;
    h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
  }
  return h.toUnsigned(64).toRadixString(16);
}

/// One keep-alive client for every cover: connections to the same CDN are reused.
final http.Client _client = IOClient(HttpClient()
  ..maxConnectionsPerHost = 6
  ..idleTimeout = const Duration(seconds: 90)
  ..connectionTimeout = const Duration(seconds: 10));

/// One download per URL at a time, however many widgets ask for it.
final _inflight = <String, Future<Uint8List>>{};

Future<Uint8List> _fetch(String url) async {
  final file = File('${(await _cacheDir()).path}/${_name(url)}');
  try {
    final b = await file.readAsBytes();
    if (b.isNotEmpty) {
      // Mark as recently used for the trim (best effort).
      unawaited(file.setLastModified(DateTime.now()).catchError((_) {}));
      return b;
    }
  } catch (_) {} // not cached yet
  return _inflight[url] ??= () async {
    try {
      final r = await _client.get(Uri.parse(url)).timeout(const Duration(seconds: 20));
      if (r.statusCode != 200 || r.bodyBytes.isEmpty) throw Exception('cover http ${r.statusCode}');
      // Write to a temp name first so a half-written file is never served.
      final tmp = File('${file.path}.${r.hashCode}.part');
      await tmp.writeAsBytes(r.bodyBytes, flush: true);
      await tmp.rename(file.path);
      return r.bodyBytes;
    } finally {
      _inflight.remove(url);
    }
  }();
}

/// The small CDN variant first, the original as a fallback (not every size exists).
Future<Uint8List> _bytes(String rawUrl, int? px) async {
  if (rawUrl.startsWith('file://')) return File(Uri.parse(rawUrl).toFilePath()).readAsBytes();
  final url = _resolveArtUrl(rawUrl);
  // Full size: YouTube's big thumbnails still get the bar-free 16:9 one.
  final small = px == null ? (url.contains('ytimg.com/') ? sizedArtUrl(url, 1280) : url) : sizedArtUrl(url, px);
  if (small == url) {
    if (url.startsWith('https://image-cdn-ak.spotifycdn.com/image/')) {
      try {
        return await _fetch(url);
      } catch (_) {
        final mirror =
            'https://image-cdn-fa.spotifycdn.com/image/${url.substring('https://image-cdn-ak.spotifycdn.com/image/'.length)}';
        return _fetch(mirror);
      }
    }
    return _fetch(url);
  }
  try {
    return await _fetch(small);
  } catch (_) {
    return _fetch(url);
  }
}

const _buckets = [64, 128, 192, 256, 384, 512, 768, 1024];

/// Device pixels for [logical] points, rounded up to a few buckets so equal-ish sizes
/// share one cache entry. On desktop, unsized artwork is bounded to avoid
/// blowing the integrated GPU VRAM budget; `infinity` caps at 1024 px.
int? _px(double? logical) {
  if (_isDesktopNative) {
    if (logical == double.infinity) return 1024;
    if (logical == null || !logical.isFinite || logical <= 0) return 512;
  } else {
    if (logical == null || !logical.isFinite || logical <= 0) return null;
  }
  final views = ui.PlatformDispatcher.instance.views;
  final dpr = views.isEmpty ? 3.0 : views.first.devicePixelRatio;
  final need = (logical * dpr).ceil();
  for (final b in _buckets) {
    if (need <= b) return b;
  }
  return _isDesktopNative ? 1024 : null;
}

final _gHost = RegExp(r'=w\d+-h\d+');

/// Asks each CDN for the smallest variant that still covers [px] device pixels.
/// Unknown hosts are returned unchanged.
@visibleForTesting
String sizedArtUrl(String url, int px) {
  final u = Uri.tryParse(url);
  if (u == null) return url;
  final host = u.host;
  bool on(String d) => host == d || host.endsWith('.$d');
  if (on('sndcdn.com') && url.contains('-t500x500.')) {
    if (px <= 100) return url.replaceFirst('-t500x500.', '-large.');
    if (px <= 300) return url.replaceFirst('-t500x500.', '-t300x300.');
    return url;
  }
  // hq/sd thumbnails are 4:3 with black bars baked in for 16:9 videos; mq and
  // maxres are bar-free 16:9 (the square frame crops their sides).
  if (on('ytimg.com')) {
    return url.replaceFirst(RegExp(r'/(hq|sd|mq|maxres)default\.'), px <= 320 ? '/mqdefault.' : '/maxresdefault.');
  }
  if ((on('googleusercontent.com') || on('ggpht.com')) && _gHost.hasMatch(url)) {
    return url.replaceFirst(_gHost, '=w$px-h$px');
  }
  if (on('bcbits.com')) {
    if (px <= 160) return url.replaceFirst(RegExp(r'_(16|10|5|2)\.jpg$'), '_7.jpg');
    if (px <= 350) return url.replaceFirst(RegExp(r'_(16|10|5)\.jpg$'), '_2.jpg');
    return url;
  }
  if (u.path.startsWith('/avatars/')) {
    // Our server keeps a 192 px thumbnail of every avatar.
    final q = Map.of(u.queryParameters)..remove('size');
    if (px <= 192) q['size'] = '192';
    return u.replace(queryParameters: q.isEmpty ? null : q).toString();
  }
  return url;
}

/// A cover backed by the disk cache, decoded at [px] (short side) when given. Equal
/// URL+size are equal providers, so Flutter's memory cache is reused across screens.
@immutable
class CachedCover extends ImageProvider<CachedCover> {
  const CachedCover(this.url, [this.px]);
  final String url;
  final int? px;

  @override
  Future<CachedCover> obtainKey(ImageConfiguration configuration) => SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(CachedCover key, ImageDecoderCallback decode) =>
      MultiFrameImageStreamCompleter(codec: _load(decode), scale: 1, debugLabel: url);

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    final bytes = await _bytes(url, px);
    final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
    final p = px;
    if (p == null) return decode(buf);
    return decode(buf, getTargetSize: (w, h) {
      final short = w < h ? w : h;
      if (short <= p) return ui.TargetImageSize(width: w, height: h);
      final k = p / short;
      return ui.TargetImageSize(width: (w * k).round(), height: (h * k).round());
    });
  }

  @override
  bool operator ==(Object other) => other is CachedCover && other.url == url && other.px == px;

  @override
  int get hashCode => Object.hash(url, px);
}

/// [size] = the widget's on-screen size in logical px (its larger side); omit for
/// full resolution (the big player cover, crops).
ImageProvider artProvider(String url, {double? size}) {
  final px = _px(size);
  if (kIsWeb) return NetworkImage(px == null ? url : sizedArtUrl(url, px));
  return CachedCover(url, px);
}

/// Kept for older call sites — same as [artProvider].
ImageProvider artProviderSync(String url, {double? size}) => artProvider(url, size: size);

/// Downloads a cover into the disk cache ahead of time (no decoding).
void prefetchArt(String? url, {double? size}) {
  if (url == null || url.isEmpty || kIsWeb) return;
  unawaited(_bytes(url, _px(size)).then((_) {}, onError: (_) {}));
}

/// A cover image. Sizes itself from the layout (or [size], logical px; infinity = full
/// resolution). Fades in only the first time: when a tile resizes (the home carousel)
/// the old picture stays up until the new size is decoded, and the decode size only
/// ever grows, so expanding/collapsing tiles never blink or re-decode back and forth.
Widget artImage(String url, {BoxFit fit = BoxFit.cover, double? size}) => _ArtImage(url, fit, size);

class _ArtImage extends StatefulWidget {
  const _ArtImage(this.url, this.fit, this.size);
  final String url;
  final BoxFit fit;
  final double? size;

  @override
  State<_ArtImage> createState() => _ArtImageState();
}

class _ArtImageState extends State<_ArtImage>
    with SingleTickerProviderStateMixin {
  AnimationController? _fadeCtrl;
  bool _settled = false;
  double _side = 0;

  @override
  void didUpdateWidget(_ArtImage old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url) _side = 0;
  }

  @override
  void dispose() {
    _fadeCtrl?.dispose();
    super.dispose();
  }

  AnimationController _ensureFadeCtrl() {
    return _fadeCtrl ??= AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 140),
      value: 0.0,
    )..addStatusListener((s) {
        if (s == AnimationStatus.completed && mounted && !_settled) {
          setState(() => _settled = true);
        }
      });
  }

  Widget _image(double? side, {double? width, double? height}) => Image(
        image: artProvider(widget.url, size: side),
        width: width,
        height: height,
        fit: widget.fit,
        // Covers are already decoded to exact bucketed pixel dimensions;
        // FilterQuality.low avoids Skia OpenGL glGenerateMipmap stalls and
        // saves ~33% GPU texture VRAM during high-Hz scrolling.
        filterQuality: FilterQuality.low,
        gaplessPlayback: true,
        frameBuilder: (_, child, frame, sync) {
          if (sync || _settled) {
            _settled = true;
            return child;
          }
          if (frame == null) {
            return SizedBox(width: width, height: height);
          }
          final ctrl = _ensureFadeCtrl();
          if (!ctrl.isAnimating && ctrl.value < 1.0) {
            ctrl.forward();
          }
          return FadeTransition(opacity: ctrl, child: child);
        },
        errorBuilder: (_, _, _) => const SizedBox(),
      );

  @override
  Widget build(BuildContext context) {
    final fixed = widget.size;
    if (fixed != null && fixed.isFinite && fixed > 0) {
      return _image(fixed);
    }
    return LayoutBuilder(builder: (context, c) {
      if (widget.size == null) {
        for (final v in [c.maxWidth, c.maxHeight]) {
          if (v.isFinite && v > _side) _side = v;
        }
      }
      final decodeSide = fixed != null
          ? (fixed.isFinite ? fixed : null)
          : (_side > 0 ? _side : null);
      return _image(
        decodeSide,
        width: c.hasBoundedWidth ? c.maxWidth : null,
        height: c.hasBoundedHeight ? c.maxHeight : null,
      );
    });
  }
}

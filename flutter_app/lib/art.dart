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
import 'dart:typed_data' show BytesBuilder;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path_provider/path_provider.dart';

import 'anim_settings.dart' show AnimationQuality, animQuality;

const _maxBytes = 300 * 1024 * 1024;
const _maxNetworkArtBytes = 10 * 1024 * 1024; // 10 MB cap for remote covers/avatars
const _maxLocalArtBytes = 15 * 1024 * 1024; // 15 MB cap for local file:// covers
const _origin = 'https://music.polyhrome.online';

const List<String> _allowedRemoteArtHosts = <String>[
  'music.polyhrome.online',
  'ytimg.com',
  'sndcdn.com',
  'spotifycdn.com',
  'scdn.co',
  'bcbits.com',
  'googleusercontent.com',
  'ggpht.com',
  'mzstatic.com',
  'deezer.com',
  'dzcdn.net',
  'yandex.net',
  'archive.org',
  'audius.co',
  'hearthis.at',
  'hearthis.app',
  'hdslb.com',
  'bilivideo.com',
];

// Curated Piped proxy hosts matching Rust `core.rs:4224-4230` (exact match only).
const Set<String> _exactAllowedRemoteArtHosts = <String>{
  'pipedproxy.kavin.rocks',
  'pipedproxy.adminforge.de',
  'proxy.piped.private.coffee',
  'pipedproxy.private.coffee',
  'pipedproxy.drgns.space',
};

bool _isAllowedRemoteArtHost(String rawHost) {
  final host = rawHost.trim().toLowerCase();
  if (host.isEmpty ||
      host.endsWith('.') ||
      host.contains(':') ||
      host == 'localhost' ||
      host.endsWith('.localhost') ||
      host.endsWith('.local') ||
      host.endsWith('.internal') ||
      host.endsWith('.arpa')) {
    return false;
  }
  // Reject IPv4 (including octal/hex/short forms like 127.1, 0x7f.0.0.1) and bracketed hosts.
  if (host.startsWith('[') || host.endsWith(']')) return false;
  final labels = host.split('.');
  if (labels.every((l) =>
      l.isNotEmpty &&
      (RegExp(r'^\d+$').hasMatch(l) || RegExp(r'^0x[0-9a-f]+$').hasMatch(l)))) {
    return false;
  }
  if (_exactAllowedRemoteArtHosts.contains(host)) return true;
  for (final allowed in _allowedRemoteArtHosts) {
    if (host == allowed || host.endsWith('.$allowed')) return true;
  }
  return false;
}

/// Validates and normalizes an untrusted remote artwork/avatar URL.
/// Returns `null` for `file://`, `http://`, IP literals, loopback/private hosts,
/// non-443 ports, credentials, or any host outside the CDN/origin allowlist.
String? sanitizeRemoteArtUrl(String? raw) {
  if (raw == null) return null;
  var s = raw.trim();
  if (s.isEmpty || s.length > 2048) return null;
  for (final cu in s.codeUnits) {
    if (cu <= 0x20 || cu == 0x7F) return null;
  }
  if (s.startsWith('/')) {
    if (s.startsWith('//') || s.contains('\\') || s.contains('..')) return null;
    s = '$_origin$s';
  }
  final uri = Uri.tryParse(s);
  if (uri == null || uri.scheme.toLowerCase() != 'https') return null;
  if (uri.userInfo.isNotEmpty) return null;
  if (uri.hasPort && uri.port != 443) return null;
  if (!_isAllowedRemoteArtHost(uri.host)) return null;
  final normalized = uri.toString();
  if (normalized.startsWith('https://i.scdn.co/image/')) {
    return 'https://image-cdn-ak.spotifycdn.com/image/${normalized.substring('https://i.scdn.co/image/'.length)}';
  }
  return normalized;
}

bool isSafeRemoteArtUrl(String? raw) => sanitizeRemoteArtUrl(raw) != null;

/// Injectable test hooks for deterministic artwork security unit tests.
@visibleForTesting
List<String>? debugAllowedFileRootsOverride;

@visibleForTesting
http.Client? debugArtHttpClientOverride;

@visibleForTesting
Future<Uint8List> debugLoadArtBytes(String rawUrl, {int? px}) =>
    _bytes(rawUrl, px);

bool _isPathInsideDir(String canonicalFile, String canonicalDir) {
  final sep = Platform.pathSeparator;
  var base = canonicalDir;
  while (base.length > 1 && base.endsWith(sep)) {
    base = base.substring(0, base.length - 1);
  }
  final prefix = base.endsWith(sep) ? base : '$base$sep';
  if (Platform.isWindows) {
    return canonicalFile.toLowerCase().startsWith(prefix.toLowerCase());
  }
  return canonicalFile.startsWith(prefix);
}

Future<List<String>> _resolveAllowedLocalArtRoots() async {
  final rawDirs = <String>[];
  final override = debugAllowedFileRootsOverride;
  if (override != null) {
    rawDirs.addAll(override);
  } else {
    for (final getter in <Future<Directory> Function()>[
      getApplicationSupportDirectory,
      getTemporaryDirectory,
      getApplicationCacheDirectory,
    ]) {
      try {
        final d = await getter();
        rawDirs.add(d.path);
      } catch (_) {}
    }
  }
  final out = <String>[];
  for (final d in rawDirs) {
    try {
      final dir = Directory(d);
      if (await dir.exists()) {
        out.add(await dir.resolveSymbolicLinks());
      }
    } catch (_) {}
  }
  return out;
}

final RegExp _legacyWinFileUriRe =
    RegExp(r'^file://([A-Za-z]:[/\\].*)$', caseSensitive: false);
final RegExp _winDrivePrefixRe = RegExp(r'^[A-Za-z]:[/\\]');

String? _extractLocalFilePath(String rawUrl) {
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty) return null;
  for (final cu in trimmed.codeUnits) {
    if (cu < 0x20 || cu == 0x7F) return null;
  }
  if (!trimmed.toLowerCase().startsWith('file:')) return null;

  // Legacy pre-Pass-1 Windows cover URIs stored as `file://C:\Users\...` or
  // `file://C:/Users/...` (never matches UNC `file://host/share` because `X:`
  // cannot be a UNC hostname).
  final legacyWin = _legacyWinFileUriRe.firstMatch(trimmed);
  if (legacyWin != null) {
    var path = legacyWin.group(1)!;
    if (path.startsWith(r'\\') || path.startsWith('//')) return null;
    if (!File(path).existsSync() && path.contains('%')) {
      try {
        final decoded = Uri.decodeFull(path);
        if (File(decoded).existsSync()) path = decoded;
      } catch (_) {}
    }
    return path;
  }

  // Standard `file:///` URIs (may contain unencoded `#` or `%` in legacy entries).
  if (trimmed.toLowerCase().startsWith('file:///')) {
    final uri = Uri.tryParse(trimmed);
    if (uri != null &&
        uri.scheme.toLowerCase() == 'file' &&
        uri.host.isEmpty &&
        !trimmed.contains('#')) {
      try {
        final parsed = uri.toFilePath(windows: Platform.isWindows);
        if (parsed.isNotEmpty &&
            !parsed.startsWith(r'\\') &&
            !parsed.startsWith('//')) {
          if (File(parsed).existsSync()) return parsed;
          // Fall through to check unencoded `%` raw path if decoded path doesn't exist.
          final rawAfter = trimmed.substring(7); // keeps leading '/'
          final candidate = (Platform.isWindows &&
                  rawAfter.length >= 3 &&
                  _winDrivePrefixRe.hasMatch(rawAfter.substring(1)))
              ? rawAfter.substring(1)
              : rawAfter;
          if (!candidate.startsWith(r'\\') &&
              !candidate.startsWith('//') &&
              File(candidate).existsSync()) {
            return candidate;
          }
          return parsed;
        }
      } catch (_) {}
    }
    final rawAfter = trimmed.substring(7); // keeps leading '/'
    if (rawAfter.startsWith('//') || rawAfter.startsWith(r'/\\')) return null;
    if (Platform.isWindows) {
      if (rawAfter.length < 3 || !_winDrivePrefixRe.hasMatch(rawAfter.substring(1))) {
        return null;
      }
      var path = rawAfter.substring(1);
      if (!File(path).existsSync() && path.contains('%')) {
        try {
          final decoded = Uri.decodeFull(path);
          if (File(decoded).existsSync()) path = decoded;
        } catch (_) {}
      }
      return path;
    }
    var path = rawAfter;
    if (!File(path).existsSync() && path.contains('%')) {
      try {
        final decoded = Uri.decodeFull(path);
        if (File(decoded).existsSync()) path = decoded;
      } catch (_) {}
    }
    return path;
  }

  // Reject any other `file://host/...` (e.g. SMB/UNC `file://server/share`)
  // before touching the filesystem.
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.scheme.toLowerCase() != 'file' || uri.host.isNotEmpty) {
    return null;
  }
  try {
    final localPath = uri.toFilePath(windows: Platform.isWindows);
    if (localPath.isEmpty ||
        localPath.startsWith(r'\\') ||
        localPath.startsWith('//')) {
      return null;
    }
    return localPath;
  } catch (_) {
    return null;
  }
}

/// Resolves a `file:` URI to a canonical local file path ONLY if it is a safe
/// non-UNC regular file residing inside the app's allowed directories.
/// Returns `null` if blocked or missing.
Future<String?> resolveAllowedLocalArtFilePath(String rawUrl) async {
  try {
    final localPath = _extractLocalFilePath(rawUrl);
    if (localPath == null ||
        localPath.isEmpty ||
        localPath.startsWith(r'\\') ||
        localPath.startsWith('//')) {
      return null;
    }
    final canonicalPath = await File(localPath).resolveSymbolicLinks();
    final roots = await _resolveAllowedLocalArtRoots();
    final allowed = roots.any((root) => _isPathInsideDir(canonicalPath, root));
    if (!allowed) return null;
    final stat = await File(canonicalPath).stat();
    if (stat.type != FileSystemEntityType.file) return null;
    if (stat.size <= 0 || stat.size > _maxLocalArtBytes) return null;
    return canonicalPath;
  } catch (_) {
    return null;
  }
}

Future<Uint8List> _readAllowedLocalArtBytes(String rawUrl) async {
  final localPath = _extractLocalFilePath(rawUrl);
  if (localPath == null) {
    throw const FileSystemException('Blocked invalid or remote file URI');
  }
  if (localPath.isEmpty ||
      localPath.startsWith(r'\\') ||
      localPath.startsWith('//')) {
    throw const FileSystemException('Blocked UNC file path');
  }
  final canonicalPath = await File(localPath).resolveSymbolicLinks();
  final roots = await _resolveAllowedLocalArtRoots();
  final allowed = roots.any((root) => _isPathInsideDir(canonicalPath, root));
  if (!allowed) {
    throw const FileSystemException('Blocked file path outside app directories');
  }
  final f = File(canonicalPath);
  final stat = await f.stat();
  if (stat.type != FileSystemEntityType.file) {
    throw const FileSystemException('Blocked non-regular file');
  }
  if (stat.size <= 0 || stat.size > _maxLocalArtBytes) {
    throw const FileSystemException('Local artwork exceeds size limit');
  }
  final bytes = await f.readAsBytes();
  if (bytes.isEmpty || bytes.length > _maxLocalArtBytes) {
    throw const FileSystemException('Local artwork exceeds size limit');
  }
  return bytes;
}

String _resolveArtUrl(String url) => sanitizeRemoteArtUrl(url) ?? '';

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

Future<Uint8List> _downloadBoundedArt(String initialUrl) async {
  final client = debugArtHttpClientOverride ?? _client;
  var currentUrl = sanitizeRemoteArtUrl(initialUrl);
  if (currentUrl == null) {
    throw Exception('Blocked artwork URL');
  }
  for (var hop = 0; hop < 4; hop++) {
    final uri = Uri.parse(currentUrl!);
    final req = http.Request('GET', uri)..followRedirects = false;
    final res = await client.send(req).timeout(const Duration(seconds: 20));
    final status = res.statusCode;
    if (status == 301 ||
        status == 302 ||
        status == 303 ||
        status == 307 ||
        status == 308) {
      unawaited(res.stream.drain<void>().catchError((_) {}));
      final loc = res.headers['location']?.trim();
      if (loc == null || loc.isEmpty) {
        throw Exception('cover redirect missing location');
      }
      final nextUri = uri.resolve(loc);
      currentUrl = sanitizeRemoteArtUrl(nextUri.toString());
      if (currentUrl == null) {
        throw Exception('Blocked artwork redirect URL');
      }
      continue;
    }
    if (status != 200) {
      unawaited(res.stream.drain<void>().catchError((_) {}));
      throw Exception('cover http $status');
    }
    final contentLength = res.contentLength;
    if (contentLength != null && contentLength > _maxNetworkArtBytes) {
      unawaited(res.stream.drain<void>().catchError((_) {}));
      throw Exception('cover too large');
    }
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in res.stream.timeout(const Duration(seconds: 20))) {
      total += chunk.length;
      if (total > _maxNetworkArtBytes) {
        throw Exception('cover too large');
      }
      builder.add(chunk);
    }
    final bytes = builder.takeBytes();
    if (bytes.isEmpty) throw Exception('cover empty');
    return bytes;
  }
  throw Exception('cover too many redirects');
}

Future<Uint8List> _fetch(String url) async {
  final safeUrl = sanitizeRemoteArtUrl(url);
  if (safeUrl == null) throw Exception('Blocked artwork URL');
  final useDiskCache = debugArtHttpClientOverride == null;
  File? file;
  if (useDiskCache) {
    file = File('${(await _cacheDir()).path}/${_name(safeUrl)}');
    try {
      final stat = await file.stat();
      if (stat.type == FileSystemEntityType.file &&
          stat.size > 0 &&
          stat.size <= _maxNetworkArtBytes) {
        final b = await file.readAsBytes();
        if (b.isNotEmpty) {
          // Mark as recently used for the trim (best effort).
          unawaited(file.setLastModified(DateTime.now()).catchError((_) {}));
          return b;
        }
      }
    } catch (_) {} // not cached yet
  }
  final cacheFile = file;
  return _inflight[safeUrl] ??= () async {
    try {
      final bytes = await _downloadBoundedArt(safeUrl);
      if (cacheFile != null) {
        // Write to a temp name first so a half-written file is never served.
        final tmp = File(
          '${cacheFile.path}.${DateTime.now().microsecondsSinceEpoch}.part',
        );
        try {
          await tmp.writeAsBytes(bytes, flush: true);
          await tmp.rename(cacheFile.path);
        } catch (_) {
          try {
            if (await tmp.exists()) await tmp.delete();
          } catch (_) {}
        }
      }
      return bytes;
    } finally {
      _inflight.remove(safeUrl);
    }
  }();
}

/// The small CDN variant first, the original as a fallback (not every size exists).
Future<Uint8List> _bytes(String rawUrl, int? px) async {
  final trimmed = rawUrl.trim();
  if (trimmed.toLowerCase().startsWith('file:')) {
    return _readAllowedLocalArtBytes(trimmed);
  }
  final url = _resolveArtUrl(trimmed);
  if (url.isEmpty) throw Exception('Blocked artwork URL');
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
  if (kIsWeb) {
    final safe = sanitizeRemoteArtUrl(url) ?? '';
    return NetworkImage(px == null || safe.isEmpty ? safe : sizedArtUrl(safe, px));
  }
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
    return LayoutBuilder(builder: (context, c) {
      if (fixed == null) {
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

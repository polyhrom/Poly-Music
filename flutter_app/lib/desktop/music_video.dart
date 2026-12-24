import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'motion_catalog.dart' show cleanTitle;

final _id = RegExp(r'^[a-zA-Z0-9_-]{11}$');
final _label = RegExp(
  r'\s*[\[(]?(?:official (?:music )?video|music video|премьера (?:видео)?клипа|официальный (?:видео)?клип|видеоклип|клип)(?:[, ]+\d{4})?[\])]?$',
  caseSensitive: false,
);
String _key(String value) => value
    .toLowerCase()
    .replaceAll('ё', 'е')
    .replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '');

typedef _Match = ({String id, int score, double delta});

int? _score(
  Map row,
  String artist,
  String title,
  double seconds, {
  bool official = false,
}) {
  final raw = row['title'];
  if (raw is! String || row['live_status'] == 'is_live') return null;
  final a = _key(artist), t = _key(cleanTitle(title));
  if (a.isEmpty || t.isEmpty) return null;
  final name = _key(cleanTitle(raw.trim().replaceFirst(_label, '')));
  final by = _key((row['channel'] ?? row['uploader'] ?? '').toString());
  final own = by == a || by == '${a}vevo' || by == '${a}official';
  if (!(name == a + t || (name == t && own))) return null;
  final nonVideo = RegExp(
    r'\b(?:lyrics?|visualizer|audio)\b',
    caseSensitive: false,
  );
  if (by.endsWith('topic') ||
      (nonVideo.hasMatch(raw) && !nonVideo.hasMatch(title))) {
    return null;
  }
  final label = official || _label.hasMatch(raw.trim());
  final duration = row['duration'];
  final delta = seconds > 0 && duration is num ? (seconds - duration).abs() : 0;
  if (delta > (label && own ? (seconds / 7).clamp(35, 60) : 35)) return null;
  if (!label && (!own || delta > 8)) return null;
  return (own ? 4 : 0) +
      (label ? 2 : 0) +
      (row['channel_is_verified'] == true ? 1 : 0);
}

bool matchesClip(Map row, String artist, String title, double seconds) =>
    _score(row, artist, title, seconds) != null;

Iterable<Map> _rows(dynamic value) sync* {
  if (value is List) {
    for (final item in value) {
      yield* _rows(item);
    }
  } else if (value is Map) {
    final row = value['musicResponsiveListItemRenderer'];
    if (row is Map) {
      yield row;
    } else {
      for (final item in value.values) {
        yield* _rows(item);
      }
    }
  }
}

Iterable<Map> musicVideoRows(dynamic data) sync* {
  for (final row in _rows(data)) {
    if (row['musicItemRendererDisplayPolicy'] ==
        'MUSIC_ITEM_RENDERER_DISPLAY_POLICY_GREY_OUT') {
      continue;
    }
    final columns = row['flexColumns'];
    if (columns is! List || columns.length < 2) continue;
    List runs(int i) =>
        columns[i]['musicResponsiveListItemFlexColumnRenderer']?['text']?['runs']
            as List? ??
        const [];
    final first = runs(0);
    if (first.isEmpty) continue;
    final watch =
        row['overlay']?['musicItemThumbnailOverlayRenderer']?['content']?['musicPlayButtonRenderer']?['playNavigationEndpoint']?['watchEndpoint'] ??
        first.first['navigationEndpoint']?['watchEndpoint'];
    final type =
        watch?['watchEndpointMusicSupportedConfigs']?['watchEndpointMusicConfig']?['musicVideoType'];
    if (type != 'MUSIC_VIDEO_TYPE_OMV' &&
        type != 'MUSIC_VIDEO_TYPE_OFFICIAL_SOURCE_MUSIC') {
      continue;
    }
    final byline = runs(1).map((e) => e['text'].toString().trim()).toList();
    final credits = byline
        .where((e) => e.isNotEmpty && e != '•' && e != 'Video')
        .toList();
    if (credits.isEmpty) continue;
    final length = byline
        .where((e) => RegExp(r'^\d{1,3}:\d\d$').hasMatch(e))
        .firstOrNull;
    yield {
      'id': watch?['videoId'] ?? row['playlistItemData']?['videoId'],
      'title': first.map((e) => e['text']).join(),
      'channel': credits.first,
      if (length != null)
        'duration':
            int.parse(length.split(':').first) * 60 +
            int.parse(length.split(':').last),
    };
  }
}

List<String> rankClips(
  Iterable<Map> rows,
  String artist,
  String title,
  double duration, {
  bool official = false,
}) {
  final matches = <_Match>[];
  for (final row in rows) {
    final id = row['id'];
    if (id is! String || !_id.hasMatch(id)) continue;
    final score = _score(row, artist, title, duration, official: official);
    if (score == null) continue;
    final seconds = row['duration'];
    matches.add((
      id: id,
      score: score,
      delta: seconds is num ? (seconds - duration).abs() : double.infinity,
    ));
  }
  matches.sort(
    (a, b) => a.score == b.score
        ? a.delta.compareTo(b.delta)
        : b.score.compareTo(a.score),
  );
  return matches.map((e) => e.id).toSet().toList();
}

enum ClipMotion { moving, still, unknown }

ClipMotion compareFrames(List<Uint8List> frames) {
  if (frames.length < 2) return ClipMotion.unknown;
  for (var i = 1; i < frames.length; i++) {
    final a = frames.first, b = frames[i];
    if (a.isEmpty || a.length != b.length) return ClipMotion.unknown;
    var difference = 0;
    for (var j = 0; j < a.length; j += 4) {
      difference +=
          (a[j] - b[j]).abs() +
          (a[j + 1] - b[j + 1]).abs() +
          (a[j + 2] - b[j + 2]).abs();
    }
    if (difference > a.length * 6) return ClipMotion.moving;
  }
  return frames.length == 3 ? ClipMotion.still : ClipMotion.unknown;
}

class ClipSignInRequired implements Exception {
  const ClipSignInRequired();
}

class MusicVideoCatalog {
  MusicVideoCatalog({
    http.Client? client,
    Directory? directory,
    this.preview,
    this.tool,
  }) : _client = client ?? http.Client(),
       _directory = directory;
  final http.Client _client;
  final Future<ClipMotion> Function(String)? preview;
  final String? tool;
  Directory? _directory;
  bool _closed = false;
  final _processes = <Process>{};
  void close() {
    _closed = true;
    _client.close();
    for (final p in _processes) {
      p.kill();
    }
  }

  static String? _tool(String name) {
    if (Platform.isMacOS) {
      for (final base in ['/opt/homebrew/bin', '/usr/local/bin']) {
        final file = File('$base/$name');
        if (file.existsSync()) return file.path;
      }
    }
    return null;
  }

  Future<String> _run(List<String> args, Duration timeout) async {
    if (_closed) throw StateError('closed');
    final p = await Process.start(
      tool ?? _tool('yt-dlp') ?? (Platform.isWindows ? 'yt-dlp.exe' : 'yt-dlp'),
      [
        '--ignore-config',
        '--no-playlist',
        '--no-warnings',
        '--no-progress',
        '--socket-timeout',
        '6',
        '--retries',
        '1',
        for (final name in ['deno', 'node'])
          if (_tool(name) case final path?) ...['--js-runtimes', '$name:$path'],
        ...args,
      ],
    );
    _processes.add(p);
    if (_closed) p.kill();
    try {
      final result = await Future.wait<Object>([
        p.exitCode,
        p.stdout.transform(utf8.decoder).join(),
        p.stderr.transform(const Utf8Decoder(allowMalformed: true)).join(),
      ]).timeout(timeout);
      if (result.first != 0 && (result[1] as String).trim().isEmpty) {
        final err = result.last as String;
        if (err.contains('Sign in to confirm') ||
            err.contains('Sign in to view')) {
          throw const ClipSignInRequired();
        }
        throw ProcessException(
          'yt-dlp',
          const [],
          'Video unavailable',
          result.first as int,
        );
      }
      return result[1] as String;
    } finally {
      _processes.remove(p);
      p.kill();
    }
  }

  Future<Uint8List> _bytes(http.Request request, int limit) async {
    if (_closed) throw StateError('closed');
    request.followRedirects = false;
    final response = await _client.send(request);
    if (response.statusCode != 200) {
      throw HttpException('HTTP ${response.statusCode}');
    }
    final result = BytesBuilder(copy: false);
    await for (final part in response.stream) {
      if (result.length + part.length > limit) throw const FormatException();
      result.add(part);
    }
    return result.takeBytes();
  }

  Future<Uint8List?> _frame(String id, int index) async {
    try {
      final data = await _bytes(
        http.Request('GET', Uri.https('i.ytimg.com', '/vi/$id/$index.jpg')),
        512 * 1024,
      );
      final codec = await ui.instantiateImageCodec(
        data,
        targetWidth: 32,
        targetHeight: 18,
      );
      try {
        final frame = await codec.getNextFrame();
        try {
          return (await frame.image.toByteData())?.buffer.asUint8List();
        } finally {
          frame.image.dispose();
        }
      } finally {
        codec.dispose();
      }
    } catch (_) {
      return null;
    }
  }

  Future<ClipMotion> _check(String id) async {
    if (preview != null) return preview!(id);
    final frames = await Future.wait([
      for (var i = 1; i <= 3; i++) _frame(id, i),
    ]);
    return compareFrames(frames.whereType<Uint8List>().toList());
  }

  Future<String?> _choose(List<String> ids) async {
    final results = await Future.wait(
      ids
          .take(3)
          .map(
            (id) => _check(id).timeout(
              const Duration(seconds: 5),
              onTimeout: () => ClipMotion.unknown,
            ),
          ),
    );
    for (final motion in [ClipMotion.moving, ClipMotion.unknown]) {
      final i = results.indexOf(motion);
      if (i >= 0) return ids[i];
    }
    return null;
  }

  Future<List<String>> _music(
    String artist,
    String title,
    double duration,
  ) async {
    final request =
        http.Request(
            'POST',
            Uri.https('music.youtube.com', '/youtubei/v1/search', {
              'prettyPrint': 'false',
            }),
          )
          ..headers.addAll({
            'Content-Type': 'application/json',
            'Origin': 'https://music.youtube.com',
          })
          ..body = jsonEncode({
            'context': {
              'client': {
                'clientName': 'WEB_REMIX',
                'clientVersion': '1.20250115.01.00',
                'hl': 'en',
              },
            },
            'query': '$artist $title',
            'params': 'EgWKAQIQAWoMEA4QChADEAQQCRAF',
          });
    final data = jsonDecode(
      utf8.decode(await _bytes(request, 4 * 1024 * 1024)),
    );
    return rankClips(
      musicVideoRows(data['contents']),
      artist,
      title,
      duration,
      official: true,
    );
  }

  Future<String?> find(String artist, String title, double duration) async {
    title = cleanTitle(title);
    if (_key(artist).isEmpty || _key(title).isEmpty) return null;
    File? index;
    try {
      final dir = await _cache();
      index = File(
        '${dir.path}/${sha256.convert(utf8.encode('${_key(artist)}:${_key(title)}'))}.id',
      );
      if (await index.exists()) {
        final id = (await index.readAsString()).trim();
        if (_id.hasMatch(id) && await _cached(dir, id) != null) return id;
      }
    } catch (_) {
      // Look up metadata even when the cache directory is unavailable.
    }
    String? id;
    final checked = <String>{};
    try {
      final ids = await _music(
        artist,
        title,
        duration,
      ).timeout(const Duration(seconds: 8));
      checked.addAll(ids.take(3));
      id = await _choose(ids);
    } catch (_) {
      // Continue with the flat search when Music is unavailable.
    }
    if (id == null && !_closed) {
      final query = '$artist $title';
      final output = await _run([
        '--flat-playlist',
        '--skip-download',
        '-j',
        '--',
        'ytsearch8:$query music video',
        'ytsearch12:$query',
        'ytsearch8:$query клип',
      ], const Duration(seconds: 23));
      final rows = const LineSplitter()
          .convert(output)
          .where((s) => s.trim().isNotEmpty)
          .map(jsonDecode)
          .whereType<Map>();
      id = await _choose(
        rankClips(
          rows,
          artist,
          title,
          duration,
        ).where((e) => !checked.contains(e)).toList(),
      );
    }
    if (id != null && index != null && !_closed) {
      try {
        await index.writeAsString(id);
      } on FileSystemException {
        // Cache maintenance must not interrupt playback.
      }
    }
    return _closed ? null : id;
  }

  Future<Directory> _cache() async {
    final dir = _directory ??= Directory(
      '${(await getApplicationCacheDirectory()).path}/silent-clips-v1',
    );
    return dir.create(recursive: true);
  }

  Future<Uri?> _cached(Directory dir, String id) async {
    final file = File('${dir.path}/$id.mp4');
    if (await file.exists() && await file.length() > 0) return file.uri;
    return null;
  }

  Future<Uri> prepare(String id, {bool refresh = false}) async {
    if (!_id.hasMatch(id)) throw const FormatException();
    final dir = await _cache();
    final cached = await _cached(dir, id);
    if (cached != null && !refresh) return cached;
    final temp = await dir.createTemp('loading-');
    try {
      final part = File('${temp.path}/video.mp4');
      // Never select a combined stream or an audio fallback.
      await _run([
        '--max-filesize',
        '100M',
        '-f',
        'bestvideo[ext=mp4][acodec=none][height<=1080]',
        '-o',
        part.path,
        '--',
        'https://www.youtube.com/watch?v=$id',
      ], const Duration(seconds: 90));
      if (_closed ||
          !await part.exists() ||
          await part.length() == 0 ||
          await part.length() > 100 * 1024 * 1024) {
        throw StateError('No silent video');
      }
      final saved = await part.rename('${dir.path}/$id.mp4');
      await _trim(dir, saved);
      return saved.uri;
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  }

  Future<void> _trim(Directory dir, File saved) async {
    try {
      final files = await dir
          .list(followLinks: false)
          .where(
            (e) => e is File && e.path.endsWith('.mp4') && e.path != saved.path,
          )
          .cast<File>()
          .toList();
      files.sort(
        (a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()),
      );
      var bytes = await saved.length();
      for (final f in files) {
        bytes += await f.length();
        if (bytes > 512 * 1024 * 1024) await f.delete();
      }
    } on FileSystemException {
      // Cache maintenance must not interrupt playback.
    }
  }
}

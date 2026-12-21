import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'src/rust/api/core.dart' show Track;

const MethodChannel _musicCh = MethodChannel('poly/install');

/// Matches Rust's `hex(&format!("{source}:{id}"))` in `core.rs`.
@visibleForTesting
String offlineHexKey(String source, String id) {
  final bytes = utf8.encode('$source:$id');
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

/// Reverses [offlineHexKey] back into `(source, id)` so offline `.audio` files
/// on disk can always be recovered even after logout / re-registration clears
/// account-scoped settings (`flutter_downloads_v1`).
@visibleForTesting
({String source, String id})? decodeOfflineHexKey(String hex) {
  if (hex.isEmpty || hex.length.isOdd) return null;
  final bytes = <int>[];
  for (var i = 0; i < hex.length; i += 2) {
    final v = int.tryParse(hex.substring(i, i + 2), radix: 16);
    if (v == null) return null;
    bytes.add(v);
  }
  try {
    final raw = utf8.decode(bytes);
    final sep = raw.indexOf(':');
    if (sep <= 0 || sep >= raw.length - 1) return null;
    return (source: raw.substring(0, sep), id: raw.substring(sep + 1));
  } catch (_) {
    return null;
  }
}

/// Detects the real audio container extension from the first header bytes.
@visibleForTesting
String detectAudioExtension(List<int> head) {
  if (head.length >= 8 &&
      head[4] == 0x66 && // f
      head[5] == 0x74 && // t
      head[6] == 0x79 && // y
      head[7] == 0x70) { // p
    return 'm4a';
  }
  if (head.length >= 3 &&
      head[0] == 0x49 && // I
      head[1] == 0x44 && // D
      head[2] == 0x33) { // 3
    return 'mp3';
  }
  if (head.length >= 2 &&
      head[0] == 0xFF &&
      (head[1] & 0xE0) == 0xE0) {
    return 'mp3';
  }
  if (head.length >= 4 &&
      head[0] == 0x4F && // O
      head[1] == 0x67 && // g
      head[2] == 0x67 && // g
      head[3] == 0x53) { // S
    return 'ogg';
  }
  if (head.length >= 4 &&
      head[0] == 0x66 && // f
      head[1] == 0x4C && // L
      head[2] == 0x61 && // a
      head[3] == 0x43) { // C
    return 'flac';
  }
  if (head.length >= 4 &&
      head[0] == 0x1A &&
      head[1] == 0x45 &&
      head[2] == 0xDF &&
      head[3] == 0xA3) {
    return 'webm';
  }
  if (head.length >= 4 &&
      head[0] == 0x52 && // R
      head[1] == 0x49 && // I
      head[2] == 0x46 && // F
      head[3] == 0x46) { // F
    return 'wav';
  }
  return 'm4a';
}

String _mimeForExt(String ext) => switch (ext) {
      'mp3' => 'audio/mpeg',
      'ogg' => 'audio/ogg',
      'flac' => 'audio/flac',
      'webm' => 'audio/webm',
      'wav' => 'audio/wav',
      _ => 'audio/mp4',
    };

const _winReservedNames = <String>{
  'CON', 'PRN', 'AUX', 'NUL',
  'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
  'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
};

/// Produces a clean, cross-platform filename like `Artist - Title.m4a`.
@visibleForTesting
String buildSafeTrackFilename({
  required String artist,
  required String title,
  required String ext,
  String fallbackId = 'track',
}) {
  final a = artist.trim();
  final t = title.trim();
  var base = (a.isNotEmpty && t.isNotEmpty)
      ? '$a - $t'
      : (t.isNotEmpty ? t : (a.isNotEmpty ? a : fallbackId));
  base = base
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim()
      .replaceAll(RegExp(r'^[.\s]+|[.\s]+$'), '');
  if (base.isEmpty) base = fallbackId;
  if (_winReservedNames.contains(base.toUpperCase())) {
    base = '${base}_track';
  }
  if (base.length > 110) {
    base = base.substring(0, 110).trimRight().replaceAll(RegExp(r'[.\s]+$'), '');
  }
  final cleanExt = ext.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '').toLowerCase();
  return '$base.${cleanExt.isEmpty ? 'm4a' : cleanExt}';
}

Future<Directory?> _resolveDesktopMusicDir() async {
  if (Platform.isWindows) {
    final profile = Platform.environment['USERPROFILE'];
    if (profile != null && profile.trim().isNotEmpty) {
      final dir = Directory('$profile\\Music\\Poly Music');
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    }
  } else if (Platform.isLinux || Platform.isMacOS) {
    final home = Platform.environment['HOME'];
    if (home != null && home.trim().isNotEmpty) {
      final dir = Directory('$home/Music/Poly Music');
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    }
  }
  try {
    final docs = await getApplicationDocumentsDirectory();
    final sep = Platform.pathSeparator;
    final dir = Directory('${docs.path}${sep}Poly Music');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  } catch (_) {
    return null;
  }
}

Future<String> getMusicFolderDisplayPath() async {
  if (Platform.isAndroid) {
    return 'Music/Poly Music';
  }
  final dir = await _resolveDesktopMusicDir();
  if (dir != null) return dir.path;
  return Platform.isWindows ? r'Music\Poly Music' : 'Music/Poly Music';
}

Future<File?> _offlineFileFor(Track track) async {
  try {
    final support = (await getApplicationSupportDirectory()).path;
    final sep = Platform.pathSeparator;
    final hex = offlineHexKey(track.source, track.id);
    final f = File('$support${sep}offline$sep$hex.audio');
    if (await f.exists() && await f.length() > 0) return f;
  } catch (_) {}
  return null;
}

Future<String> _detectFileExt(File file) async {
  try {
    final raf = await file.open();
    try {
      final head = await raf.read(16);
      return detectAudioExtension(head);
    } finally {
      await raf.close();
    }
  } catch (_) {
    return 'm4a';
  }
}

/// Mirrors a downloaded offline track into the user-visible `Music/Poly Music` folder.
Future<bool> mirrorTrackToMusicFolder(
  Track track, {
  bool skipIfExists = false,
}) async {
  if (track.source == 'local') return false;
  final src = await _offlineFileFor(track);
  if (src == null) return false;
  final ext = await _detectFileExt(src);
  final fileName = buildSafeTrackFilename(
    artist: track.artist,
    title: track.title,
    ext: ext,
    fallbackId: track.id,
  );
  if (Platform.isAndroid) {
    try {
      final ok = await _musicCh.invokeMethod<bool>('saveToMusicFolder', {
        'sourcePath': src.path,
        'fileName': fileName,
        'mimeType': _mimeForExt(ext),
        'skipIfExists': skipIfExists,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }
  final dir = await _resolveDesktopMusicDir();
  if (dir == null) return false;
  try {
    final dst = File('${dir.path}${Platform.pathSeparator}$fileName');
    if (skipIfExists && await dst.exists() && await dst.length() > 0) {
      return true;
    }
    await src.copy(dst.path);
    return true;
  } catch (_) {
    return false;
  }
}

/// Removes the mirrored file for [track] from `Music/Poly Music` (best effort).
Future<void> removeTrackFromMusicFolder(Track track) async {
  if (track.source == 'local') return;
  const exts = ['m4a', 'mp3', 'ogg', 'webm', 'flac', 'wav'];
  if (Platform.isAndroid) {
    try {
      final candidates = [
        for (final ext in exts)
          buildSafeTrackFilename(
            artist: track.artist,
            title: track.title,
            ext: ext,
            fallbackId: track.id,
          ),
      ];
      await _musicCh.invokeMethod<void>('removeFromMusicFolder', {
        'fileNames': candidates,
      });
    } catch (_) {}
    return;
  }
  final dir = await _resolveDesktopMusicDir();
  if (dir == null) return;
  for (final ext in exts) {
    final name = buildSafeTrackFilename(
      artist: track.artist,
      title: track.title,
      ext: ext,
      fallbackId: track.id,
    );
    final f = File('${dir.path}${Platform.pathSeparator}$name');
    try {
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }
}

/// Clears all mirrored files inside `Music/Poly Music` when user clears all downloads.
Future<void> clearMusicFolder() async {
  if (Platform.isAndroid) {
    try {
      await _musicCh.invokeMethod<void>('clearMusicFolder');
    } catch (_) {}
    return;
  }
  final dir = await _resolveDesktopMusicDir();
  if (dir == null) return;
  try {
    if (await dir.exists()) {
      await for (final entity in dir.list()) {
        if (entity is File) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    }
  } catch (_) {}
}

/// Ensures every downloaded track in [tracks] has a readable copy in `Music/Poly Music`.
Future<int> syncTracksToMusicFolder(
  List<Track> tracks, {
  bool skipIfExists = true,
}) async {
  var synced = 0;
  for (final t in tracks) {
    if (t.source == 'local') continue;
    if (await mirrorTrackToMusicFolder(t, skipIfExists: skipIfExists)) synced++;
  }
  return synced;
}

/// Syncs missing downloads to `Music/Poly Music` and opens the folder in the OS file manager
/// (Windows Explorer / Linux xdg-open / Android Files). Returns the opened path on success.
Future<String?> openMusicFolder(List<Track> tracks) async {
  await syncTracksToMusicFolder(tracks, skipIfExists: true);
  if (Platform.isAndroid) {
    try {
      final ok = await _musicCh.invokeMethod<bool>('openMusicFolder') == true;
      return ok ? 'Music/Poly Music' : null;
    } catch (_) {
      return null;
    }
  }
  final dir = await _resolveDesktopMusicDir();
  if (dir == null) return null;
  try {
    if (Platform.isWindows) {
      await Process.start('explorer.exe', [dir.path], mode: ProcessStartMode.detached);
    } else if (Platform.isLinux) {
      await Process.start('xdg-open', [dir.path], mode: ProcessStartMode.detached);
    } else if (Platform.isMacOS) {
      await Process.start('open', [dir.path], mode: ProcessStartMode.detached);
    }
    return dir.path;
  } catch (_) {
    return dir.path;
  }
}

/// Reads real format (`M4A`, `MP3`, etc.) and file size in bytes for downloaded tracks.
Future<Map<String, ({String format, int bytes})>> inspectOfflineTracksMeta(
  List<Track> tracks,
) async {
  if (tracks.isEmpty) return const {};
  try {
    final support = (await getApplicationSupportDirectory()).path;
    final sep = Platform.pathSeparator;
    final out = <String, ({String format, int bytes})>{};
    for (final t in tracks) {
      if (t.source == 'local') continue;
      final key = '${t.source}:${t.id}';
      final hex = offlineHexKey(t.source, t.id);
      final f = File('$support${sep}offline$sep$hex.audio');
      try {
        final stat = f.statSync();
        if (stat.type != FileSystemEntityType.file || stat.size <= 0) continue;
        final raf = f.openSync();
        String ext;
        try {
          ext = detectAudioExtension(raf.readSync(16));
        } finally {
          raf.closeSync();
        }
        out[key] = (format: ext.toUpperCase(), bytes: stat.size);
      } catch (_) {}
    }
    return out;
  } catch (_) {
    return const {};
  }
}

Future<File?> _offlineIndexFile() async {
  try {
    final support = (await getApplicationSupportDirectory()).path;
    final sep = Platform.pathSeparator;
    final dir = Directory('$support${sep}offline');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return File('${dir.path}${sep}_index.json');
  } catch (_) {
    return null;
  }
}

Future<Map<String, Map<String, dynamic>>> _readOfflineIndexMap() async {
  final file = await _offlineIndexFile();
  if (file == null || !file.existsSync()) return {};
  try {
    final raw = jsonDecode(file.readAsStringSync());
    if (raw is! Map) return {};
    final out = <String, Map<String, dynamic>>{};
    raw.forEach((k, v) {
      if (k is String && v is Map) {
        out[k] = Map<String, dynamic>.from(v);
      }
    });
    return out;
  } catch (_) {
    return {};
  }
}

Future<void> _writeOfflineIndexMap(Map<String, Map<String, dynamic>> map) async {
  final file = await _offlineIndexFile();
  if (file == null) return;
  try {
    final tmp = File('${file.path}.tmp');
    tmp.writeAsStringSync(jsonEncode(map));
    tmp.renameSync(file.path);
  } catch (_) {}
}

/// Persists device-local track metadata in `<support>/offline/_index.json` so
/// downloaded tracks stay visible even after account logout / re-registration.
Future<void> saveOfflineIndexEntry(Track track) =>
    saveOfflineIndexEntries([track]);

const _placeholderSources = <String>{'soundcloud', 'youtube', 'bandcamp', 'local'};

/// True when [artist] is a raw provider name or offline fallback stub that must
/// never pollute listening stats, Week summary, or Year in Review.
bool isPlaceholderArtistName(String artist) {
  final a = artist.trim().toLowerCase();
  return a.isEmpty ||
      _placeholderSources.contains(a) ||
      a == 'скачанный трек' ||
      a == 'downloaded track';
}

/// True when a track carries only offline-recovery placeholder metadata.
bool isPlaceholderOfflineTrack(String title, String artist) {
  final t = title.trim().toLowerCase();
  final a = artist.trim().toLowerCase();
  if (t.isEmpty || t == 'скачанный трек' || t == 'downloaded track') {
    return true;
  }
  if (_placeholderSources.contains(a)) {
    return true;
  }
  return false;
}

/// Atomically merges multiple tracks into `<support>/offline/_index.json` in one write.
Future<void> saveOfflineIndexEntries(List<Track> tracks) async {
  final remote = [
    for (final t in tracks)
      if (t.source != 'local' && !isPlaceholderOfflineTrack(t.title, t.artist)) t,
  ];
  if (remote.isEmpty) return;
  final map = await _readOfflineIndexMap();
  final now = DateTime.now().millisecondsSinceEpoch;
  for (final track in remote) {
    final key = '${track.source}:${track.id}';
    map[key] = <String, dynamic>{
      'source': track.source,
      'id': track.id,
      'title': track.title,
      'artist': track.artist,
      'artwork': track.artwork ?? '',
      'durationSec': track.durationSec,
      'savedAt': (map[key]?['savedAt'] as num?)?.toInt() ?? now,
    };
  }
  await _writeOfflineIndexMap(map);
}

Future<void> removeOfflineIndexEntry(String source, String id) async {
  final map = await _readOfflineIndexMap();
  if (map.remove('$source:$id') != null) {
    await _writeOfflineIndexMap(map);
  }
}

Future<void> clearOfflineIndex() async {
  final file = await _offlineIndexFile();
  if (file == null) return;
  try {
    if (file.existsSync()) file.deleteSync();
  } catch (_) {}
}

/// Parses `Artist - Title.ext` from a mirrored file in `Music/Poly Music`.
({String artist, String title})? parseMirroredTrackFilename(String fileName) {
  final dot = fileName.lastIndexOf('.');
  final base = (dot > 0 ? fileName.substring(0, dot) : fileName).trim();
  if (base.isEmpty) return null;
  final sep = base.indexOf(' - ');
  if (sep > 0 && sep + 3 < base.length) {
    final artist = base.substring(0, sep).trim();
    final title = base.substring(sep + 3).trim();
    if (title.isNotEmpty && !isPlaceholderOfflineTrack(title, artist)) {
      return (artist: artist, title: title);
    }
  }
  if (!isPlaceholderOfflineTrack(base, '')) {
    return (artist: '', title: base);
  }
  return null;
}

Future<Map<int, ({String artist, String title})>> _scanMusicFolderBySize() async {
  if (Platform.isAndroid) return const {};
  final dir = await _resolveDesktopMusicDir();
  if (dir == null || !dir.existsSync()) return const {};
  final bySize = <int, ({String artist, String title})>{};
  try {
    for (final entity in dir.listSync()) {
      if (entity is! File) continue;
      final stat = entity.statSync();
      if (stat.size <= 0) continue;
      final name = entity.uri.pathSegments.isEmpty
          ? ''
          : Uri.decodeComponent(entity.uri.pathSegments.last);
      final parsed = parseMirroredTrackFilename(name);
      if (parsed != null) {
        bySize.putIfAbsent(stat.size, () => parsed);
      }
    }
  } catch (_) {}
  return bySize;
}

/// Scans `<support>/offline/*.audio` on disk and merges with `_index.json`.
/// Guarantees every downloaded audio file on disk is discoverable even if
/// `flutter_downloads_v1` was wiped by logout / re-registration.
Future<List<Map<String, dynamic>>> scanDiskOfflineTracks() async {
  try {
    final support = (await getApplicationSupportDirectory()).path;
    final sep = Platform.pathSeparator;
    final dir = Directory('$support${sep}offline');
    if (!dir.existsSync()) return const [];
    final index = await _readOfflineIndexMap();
    Map<int, ({String artist, String title})>? musicBySize;
    final found = <(int, Map<String, dynamic>)>[];
    for (final entity in dir.listSync()) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.isEmpty ? '' : entity.uri.pathSegments.last;
      if (!name.endsWith('.audio')) continue;
      final stat = entity.statSync();
      if (stat.size <= 0) continue;
      final hex = name.substring(0, name.length - 6);
      final decoded = decodeOfflineHexKey(hex);
      if (decoded == null) continue;
      final key = '${decoded.source}:${decoded.id}';
      final meta = index[key];
      var title = ((meta?['title'] as String?) ?? '').trim();
      var artist = ((meta?['artist'] as String?) ?? '').trim();
      if (isPlaceholderOfflineTrack(title, artist)) {
        title = '';
        artist = '';
      }
      if (title.isEmpty) {
        musicBySize ??= await _scanMusicFolderBySize();
        final matched = musicBySize[stat.size];
        if (matched != null) {
          title = matched.title;
          artist = matched.artist;
        }
      }
      final ts = (meta?['savedAt'] as num?)?.toInt() ?? stat.modified.millisecondsSinceEpoch;
      found.add((
        ts,
        <String, dynamic>{
          'source': decoded.source,
          'id': decoded.id,
          'title': title,
          'artist': artist,
          'artwork': (meta?['artwork'] as String?) ?? '',
          'durationSec': (meta?['durationSec'] as num?)?.toDouble() ?? 0.0,
        },
      ));
    }
    found.sort((a, b) => b.$1.compareTo(a.$1));
    return [for (final item in found) item.$2];
  } catch (_) {
    return const [];
  }
}

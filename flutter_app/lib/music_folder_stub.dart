import 'src/rust/api/core.dart' show Track;

Future<String> getMusicFolderDisplayPath() async => 'Music/Poly Music';

Future<bool> mirrorTrackToMusicFolder(
  Track track, {
  bool skipIfExists = false,
}) async =>
    false;

Future<void> removeTrackFromMusicFolder(Track track) async {}

Future<void> clearMusicFolder() async {}

Future<int> syncTracksToMusicFolder(
  List<Track> tracks, {
  bool skipIfExists = true,
}) async =>
    0;

Future<String?> openMusicFolder(List<Track> tracks) async => null;

Future<Map<String, ({String format, int bytes})>> inspectOfflineTracksMeta(
  List<Track> tracks,
) async =>
    const {};

Future<void> saveOfflineIndexEntry(Track track) async {}

Future<void> saveOfflineIndexEntries(List<Track> tracks) async {}

Future<void> removeOfflineIndexEntry(String source, String id) async {}

Future<void> clearOfflineIndex() async {}

bool isPlaceholderArtistName(String artist) {
  final a = artist.trim().toLowerCase();
  return a.isEmpty ||
      a == 'soundcloud' ||
      a == 'youtube' ||
      a == 'bandcamp' ||
      a == 'local' ||
      a == 'скачанный трек' ||
      a == 'downloaded track';
}

bool isPlaceholderOfflineTrack(String title, String artist) {
  final t = title.trim().toLowerCase();
  final a = artist.trim().toLowerCase();
  if (t.isEmpty || t == 'скачанный трек' || t == 'downloaded track') return true;
  return a == 'soundcloud' || a == 'youtube' || a == 'bandcamp' || a == 'local';
}

Future<List<Map<String, dynamic>>> scanDiskOfflineTracks() async => const [];

class OfflineTrackBackup {
  const OfflineTrackBackup({
    required this.originalPath,
    required this.backupPath,
  });

  final String originalPath;
  final String backupPath;
}

Future<OfflineTrackBackup?> backupOfflineTrackFile(
  String source,
  String id,
) async =>
    null;

Future<bool> restoreOfflineTrackBackup(OfflineTrackBackup? backup) async =>
    false;

Future<void> discardOfflineTrackBackup(OfflineTrackBackup? backup) async {}

Future<void> cleanupStaleOfflineBackups({
  Duration minAge = const Duration(minutes: 5),
}) async {}

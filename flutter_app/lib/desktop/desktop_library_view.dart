// Desktop Library, Favorites, and Minimalist Playlist views (matching /desktop redesign).
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import '../poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../api.dart';
import '../art.dart';
import '../artist_page.dart';
import '../confirm_dialog.dart';
import '../crop_page.dart';
import '../downloads_page.dart';
import '../flow_surface.dart' show FlowTextVeil, FlowTrackRowHighlight;
import '../i18n.dart';
import '../import_page.dart' show openImport;
import '../library_page.dart';
import '../main.dart' show audio;
import '../offline_manager.dart';
import '../player_extras.dart' show favoritesVersion;
import '../poly_settings_controls.dart' show PolySettingsSwitch;
import '../profile_page.dart' show profileVersion;
import '../settings_page.dart' show tick;
import '../silk_wave.dart' show PolySilkWave;
import '../shared_playlist_page.dart' show sharePlaylist;
import '../smart_wave.dart' show toggleTrackFavoriteWithWave;
import '../src/rust/api/core.dart';
import '../src/rust/api/library.dart';
import '../sync.dart' show scheduleSync, syncVersion;
import '../tile_order.dart';
import '../year_review_data.dart' show shouldShowPublicYearReviewBanner;
import '../year_review_page.dart' show YearReviewBannerCard;
import 'desktop_motion.dart'
    show DesktopCascadeItem, DesktopSmoothScrollWrapper;
import 'desktop_theme_tokens.dart' show DesktopNavController, DesktopNavTab;

/// Safely renames a playlist on desktop while preserving all `source == 'local'`
/// tracks across every playlist (even across `sync_import` local-track filters).
Future<bool> renameDesktopPlaylistSafely(
  String playlistId,
  String cleanName,
) async {
  final before = await playlists();
  final localTracksByPl = <String, List<Track>>{
    for (final pl in before)
      if (pl.tracks.any((t) => t.source == 'local'))
        pl.id: List<Track>.of(pl.tracks),
  };

  final raw = await syncExport(key: 'playlists');
  final lines = <String>[];
  var replaced = false;
  for (final line in raw.split('\n')) {
    if (line.isEmpty) continue;
    final parts = line.split('\x1e');
    if (parts.length >= 2 && parts[0] == playlistId) {
      parts[1] = cleanName;
      lines.add(parts.join('\x1e'));
      replaced = true;
    } else {
      lines.add(line);
    }
  }
  if (!replaced) {
    final existed = before.any((pl) => pl.id == playlistId);
    if (!existed) return false;
    lines.add('$playlistId\x1e$cleanName\x1e');
  }
  await syncImport(key: 'playlists', value: lines.join('\n'));

  if (localTracksByPl.isNotEmpty) {
    final after = await playlists();
    final afterById = {for (final pl in after) pl.id: pl};
    for (final entry in localTracksByPl.entries) {
      final afterPl = afterById[entry.key];
      if (afterPl == null) continue;
      final afterLocalKeys = {
        for (final t in afterPl.tracks)
          if (t.source == 'local') '${t.source}:${t.id}',
      };
      final missingLocal = entry.value.any(
        (t) => t.source == 'local' && !afterLocalKeys.contains('${t.source}:${t.id}'),
      );
      if (missingLocal) {
        await reorderPlaylistTracks(id: entry.key, tracks: entry.value);
      }
    }
  }
  return true;
}

/// Shows a playlist create/rename dialog whose [TextEditingController] is owned
/// by a stateful dialog body and disposed cleanly after route exit completes.
Future<String?> showDesktopPlaylistNameDialog(
  BuildContext context, {
  required String title,
  required String confirmLabel,
  String initialValue = '',
  int maxLength = 120,
  bool trimResult = false,
  ThemeData? dialogTheme,
  Color? backgroundColor,
  ShapeBorder? shape,
}) {
  return showDialog<String>(
    context: context,
    builder: (ctx) => _DesktopPlaylistNameDialog(
      title: title,
      confirmLabel: confirmLabel,
      initialValue: initialValue,
      maxLength: maxLength,
      trimResult: trimResult,
      dialogTheme: dialogTheme,
      backgroundColor: backgroundColor,
      shape: shape,
    ),
  );
}

class _DesktopPlaylistNameDialog extends StatefulWidget {
  const _DesktopPlaylistNameDialog({
    required this.title,
    required this.confirmLabel,
    required this.initialValue,
    required this.maxLength,
    required this.trimResult,
    this.dialogTheme,
    this.backgroundColor,
    this.shape,
  });

  final String title;
  final String confirmLabel;
  final String initialValue;
  final int maxLength;
  final bool trimResult;
  final ThemeData? dialogTheme;
  final Color? backgroundColor;
  final ShapeBorder? shape;

  @override
  State<_DesktopPlaylistNameDialog> createState() =>
      _DesktopPlaylistNameDialogState();
}

class _DesktopPlaylistNameDialogState
    extends State<_DesktopPlaylistNameDialog> {
  late final TextEditingController _ctrl =
      TextEditingController(text: widget.initialValue);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit(String raw) {
    Navigator.of(context).pop(widget.trimResult ? raw.trim() : raw);
  }

  @override
  Widget build(BuildContext context) {
    final dialog = AlertDialog(
      backgroundColor: widget.backgroundColor,
      surfaceTintColor: Colors.transparent,
      shape: widget.shape ??
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
      title: Text(widget.title),
      content: TextField(
        controller: _ctrl,
        autofocus: true,
        maxLength: widget.maxLength,
        decoration: InputDecoration(
          hintText: tr('Название плейлиста'),
          counterText: '',
        ),
        onSubmitted: _submit,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(tr('Отмена')),
        ),
        FilledButton(
          onPressed: () => _submit(_ctrl.text),
          child: Text(widget.confirmLabel),
        ),
      ],
    );
    if (widget.dialogTheme != null) {
      return Theme(data: widget.dialogTheme!, child: dialog);
    }
    return dialog;
  }
}

class DesktopLibraryView extends StatefulWidget {
  const DesktopLibraryView({
    super.key,
    required this.nav,
    this.favoritesOnly = false,
    this.playlistId,
  });

  final DesktopNavController nav;
  final bool favoritesOnly;
  final String? playlistId;

  @override
  State<DesktopLibraryView> createState() => _DesktopLibraryViewState();
}

/// Clears static desktop library caches on sign-out or account switch.
void resetDesktopLibraryMemoryCache() {
  _DesktopLibraryViewState._cachedPlaylists = {};
  _DesktopLibraryViewState._cachedPlaylistOrder = const [];
  _DesktopLibraryViewState._cachedFavorites = const [];
}

class _DesktopLibraryViewState extends State<DesktopLibraryView> {
  static Map<String, PlaylistInfo> _cachedPlaylists = {};
  static List<PlaylistInfo> _cachedPlaylistOrder = const [];
  static List<Track> _cachedFavorites = const [];

  final _order = TileOrder.instance;
  Map<String, PlaylistInfo> _playlistsById = _cachedPlaylists;
  List<PlaylistInfo> _playlistList = _cachedPlaylistOrder;
  List<Track> _favorites = _cachedFavorites;
  List<String> _orderedTileIds = const [];
  Set<String> _favoriteKeys = {
    for (final t in _cachedFavorites) '${t.source}:${t.id}',
  };
  Set<String> _downloadedTiles = const {};
  Set<String> _downloadedTrackKeys = const {};

  bool _loaded = _cachedFavorites.isNotEmpty || _cachedPlaylistOrder.isNotEmpty;
  bool _loading = false;
  bool _reloadPending = false;
  Timer? _reloadDebounce;
  Timer? _dlDebounce;

  final ScrollController _detailScrollCtrl = ScrollController();
  final ValueNotifier<bool> _heroWaveVisible = ValueNotifier<bool>(true);
  late String _lastSearchQuery = widget.nav.searchQuery;

  StreamSubscription<MediaItem?>? _mediaSub;
  StreamSubscription<bool>? _playingSub;
  String? _playingUrl;
  bool _isPlaying = false;

  void _onDetailScroll() {
    if (!_detailScrollCtrl.hasClients) return;
    final visible = _detailScrollCtrl.offset < 300.0;
    if (_heroWaveVisible.value != visible) {
      _heroWaveVisible.value = visible;
    }
  }

  @override
  void initState() {
    super.initState();
    _detailScrollCtrl.addListener(_onDetailScroll);
    widget.nav.addListener(_onNavChanged);
    favoritesVersion.addListener(_scheduleReload);
    playlistsVersion.addListener(_scheduleReload);
    syncVersion.addListener(_scheduleReload);
    downloadsVersion.addListener(_scheduleRefreshDownloads);
    _syncAudioState();
    _hookAudio();
    _loadData();
  }

  @override
  void didUpdateWidget(covariant DesktopLibraryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.nav != widget.nav) {
      oldWidget.nav.removeListener(_onNavChanged);
      _lastSearchQuery = widget.nav.searchQuery;
      widget.nav.addListener(_onNavChanged);
    }
    if (oldWidget.favoritesOnly != widget.favoritesOnly ||
        oldWidget.playlistId != widget.playlistId) {
      if (_detailScrollCtrl.hasClients && _detailScrollCtrl.offset != 0.0) {
        _detailScrollCtrl.jumpTo(0.0);
      }
      _heroWaveVisible.value = true;
      _scheduleRefreshDownloads();
    }
  }

  @override
  void dispose() {
    _reloadDebounce?.cancel();
    _dlDebounce?.cancel();
    _detailScrollCtrl.removeListener(_onDetailScroll);
    _detailScrollCtrl.dispose();
    _heroWaveVisible.dispose();
    widget.nav.removeListener(_onNavChanged);
    favoritesVersion.removeListener(_scheduleReload);
    playlistsVersion.removeListener(_scheduleReload);
    syncVersion.removeListener(_scheduleReload);
    downloadsVersion.removeListener(_scheduleRefreshDownloads);
    _mediaSub?.cancel();
    _playingSub?.cancel();
    super.dispose();
  }

  void _onNavChanged() {
    final next = widget.nav.searchQuery;
    if (next == _lastSearchQuery) return;
    _lastSearchQuery = next;
    if (mounted) setState(() {});
  }

  Track? _safeCurrent() {
    try {
      return audio.current;
    } catch (_) {
      return null;
    }
  }

  bool _safePlaying() {
    try {
      return audio.player.playing;
    } catch (_) {
      return false;
    }
  }

  void _syncAudioState() {
    _playingUrl = _safeCurrent()?.url;
    _isPlaying = _safePlaying();
  }

  void _hookAudio() {
    try {
      _mediaSub = audio.mediaItem.listen((_) {
        if (!mounted) return;
        setState(_syncAudioState);
      });
      _playingSub = audio.player.playingStream.listen((_) {
        if (!mounted) return;
        setState(_syncAudioState);
      });
    } catch (_) {
      // Headless widget test without initialized audio handler.
    }
  }

  void _scheduleReload() {
    _reloadDebounce?.cancel();
    _reloadDebounce = Timer(const Duration(milliseconds: 80), _loadData);
  }

  void _scheduleRefreshDownloads() {
    _dlDebounce?.cancel();
    _dlDebounce = Timer(const Duration(milliseconds: 140), _refreshDownloads);
  }

  Future<void> _loadData() async {
    if (_loading) {
      _reloadPending = true;
      return;
    }
    _loading = true;
    final gen = Api.instance.sessionGeneration;
    try {
      await _order.load().catchError((_) {});
      final r = await Future.wait([
        playlists().catchError((_) => <PlaylistInfo>[]),
        favorites().catchError((_) => <Track>[]),
      ]);
      if (gen != Api.instance.sessionGeneration) return;
      final pls = r[0] as List<PlaylistInfo>;
      final favs = r[1] as List<Track>;
      final byId = {for (final p in pls) p.id: p};
      final counts = <String, int>{
        favTileId: favs.length,
        for (final p in pls) p.id: p.tracks.length,
      };
      final arranged = List<String>.of(_order.arrange(counts));
      _cachedPlaylists = byId;
      _cachedPlaylistOrder = pls;
      _cachedFavorites = favs;

      if (!mounted) return;
      setState(() {
        _playlistsById = byId;
        _playlistList = pls;
        _favorites = favs;
        _favoriteKeys = {for (final t in favs) '${t.source}:${t.id}'};
        _orderedTileIds = arranged;
        _loaded = true;
      });
      _scheduleRefreshDownloads();
    } catch (_) {
      if (mounted && gen == Api.instance.sessionGeneration && !_loaded) {
        setState(() => _loaded = true);
      }
    } finally {
      _loading = false;
      if (_reloadPending && mounted) {
        _reloadPending = false;
        unawaited(_loadData());
      }
    }
  }

  Future<void> _refreshDownloads() async {
    if (kIsWeb) return;
    try {
      final dlTrackSet = await OfflineManager.instance.getDownloadedKeys();
      bool allIn(List<Track> list) {
        var hasRemote = false;
        for (final t in list) {
          if (t.source == 'local') continue;
          hasRemote = true;
          if (!dlTrackSet.contains('${t.source}:${t.id}')) return false;
        }
        return hasRemote;
      }

      final tileSet = <String>{};
      if (allIn(_favorites)) {
        tileSet.add(favTileId);
      }
      for (final p in _playlistList) {
        if (allIn(p.tracks)) {
          tileSet.add(p.id);
        }
      }

      if (!mounted) return;
      setState(() {
        _downloadedTiles = tileSet;
        _downloadedTrackKeys = dlTrackSet;
      });
    } catch (_) {}
  }

  Future<String?> _pickCropAndSaveCover() async {
    if (kIsWeb) {
      final res = await FilePicker.pickFiles(type: FileType.image);
      if (res.isEmpty) return null;
      final bytes = await res.first.readAsBytes();
      return Api.instance.uploadCover(bytes);
    }
    final croppedPath = await pickAndCrop(
      context,
      shape: CropShape.rect,
      aspectRatio: 1.0,
      maxWidth: 512,
      maxHeight: 512,
    );
    if (croppedPath == null) return null;
    try {
      if (Api.instance.signedIn) {
        final bytes = await File(croppedPath).readAsBytes();
        return await Api.instance.uploadCover(bytes);
      }
      final dir = await getApplicationSupportDirectory();
      final dst = '${dir.path}/tile_cover_${DateTime.now().millisecondsSinceEpoch}.jpg';
      await File(croppedPath).copy(dst);
      return Uri.file(dst).toString();
    } finally {
      await cleanupTempCropFile(croppedPath);
    }
  }

  Future<void> _changePlaylistCover(PlaylistInfo p) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final url = await _pickCropAndSaveCover();
      if (url == null) return;
      await _order.setPlaylistCover(p.id, url);
      playlistsVersion.value++;
      profileVersion.value++;
      if (mounted) {
        setState(() {});
        messenger.showSnackBar(SnackBar(content: Text(tr('Обложка обновлена'))));
      }
    } catch (_) {
      if (mounted) {
        messenger.showSnackBar(SnackBar(content: Text(tr('Не удалось загрузить обложку'))));
      }
    }
  }

  Future<void> _resetPlaylistCover(PlaylistInfo p) async {
    final messenger = ScaffoldMessenger.of(context);
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Сбросить обложку?'),
      message: tr('Своя обложка плейлиста «{n}» будет удалена.').replaceAll('{n}', p.name),
    )) {
      return;
    }
    if (!mounted) return;
    try {
      await _order.setPlaylistCover(p.id, null);
      playlistsVersion.value++;
      profileVersion.value++;
      if (mounted) {
        setState(() {});
        messenger.showSnackBar(SnackBar(content: Text(tr('Обложка сброшена'))));
      }
    } catch (_) {
      if (mounted) {
        messenger.showSnackBar(
          SnackBar(content: Text(tr('Не получилось'))),
        );
      }
    }
  }

  Future<void> _changeFavoritesCover() async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final url = await _pickCropAndSaveCover();
      if (url == null) return;
      await _order.setFavVisual(cover: url);
      favoritesVersion.value++;
      playlistsVersion.value++;
      profileVersion.value++;
      if (mounted) {
        setState(() {});
        messenger.showSnackBar(SnackBar(content: Text(tr('Обложка обновлена'))));
      }
    } catch (_) {
      if (mounted) {
        messenger.showSnackBar(SnackBar(content: Text(tr('Не удалось загрузить обложку'))));
      }
    }
  }

  Future<void> _promptRenamePlaylist(PlaylistInfo p) async {
    final nextName = await showDesktopPlaylistNameDialog(
      context,
      title: tr('Переименовать'),
      confirmLabel: tr('Сохранить'),
      initialValue: p.name,
      maxLength: 120,
    );
    if (nextName == null || !mounted) return;
    final clean = nextName.replaceAll(RegExp(r'[\x1f\x1e\r\n]'), ' ').trim();
    if (clean.isEmpty || clean == p.name) return;

    try {
      final ok = await renameDesktopPlaylistSafely(p.id, clean);
      if (!ok) return;
      playlistsVersion.value++;
      profileVersion.value++;
      scheduleSync();
      if (mounted) {
        await _loadData();
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Сохранено'))),
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Не получилось'))),
        );
      }
    }
  }

  Future<void> _sharePlaylistLink(PlaylistInfo p) async {
    final messenger = ScaffoldMessenger.of(context);
    if (p.tracks.isEmpty) {
      messenger.showSnackBar(SnackBar(content: Text(tr('В плейлисте пока нет треков'))));
      return;
    }
    try {
      final url = await Api.instance.sharePlaylist(p.id, p.name, p.tracks);
      await Clipboard.setData(ClipboardData(text: url));
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text('${tr('Ссылка скопирована')}: $url'),
          action: SnackBarAction(
            label: tr('Поделиться'),
            onPressed: () {
              if (mounted) sharePlaylist(context, p);
            },
          ),
        ),
      );
    } on ApiException catch (e) {
      if (mounted) messenger.showSnackBar(SnackBar(content: Text(e.message)));
    } catch (_) {
      if (mounted) {
        messenger.showSnackBar(SnackBar(content: Text(tr('Не получилось — проверь интернет'))));
      }
    }
  }

  Future<void> _deletePlaylistConfirm(PlaylistInfo p) async {
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Удалить «{n}»?').replaceAll('{n}', p.name),
      message: tr('Плейлист будет удалён безвозвратно.'),
    )) {
      return;
    }
    if (!mounted) return;
    try {
      await deletePlaylist(id: p.id);
      unawaited(OfflineManager.instance.removePlaylistAutoDownloadId(p.id));
      await _order.removeTile(p.id);
      playlistsVersion.value++;
      profileVersion.value++;
      if (mounted && widget.playlistId == p.id) {
        widget.nav.selectTab(DesktopNavTab.library);
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Не получилось'))),
        );
      }
    }
  }

  Future<void> _togglePinTile(String id) async {
    tick();
    await _order.togglePin(id);
    playlistsVersion.value++;
    if (mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _order.isPinned(id)
                ? tr('Плитка закреплена на своём месте')
                : tr('Плитка откреплена'),
          ),
        ),
      );
    }
  }

  Future<void> _toggleFavForTrack(Track t) async {
    tick();
    final key = '${t.source}:${t.id}';
    final wasLiked = _favoriteKeys.contains(key);
    setState(() {
      if (wasLiked) {
        _favoriteKeys.remove(key);
      } else {
        _favoriteKeys.add(key);
      }
    });
    try {
      final liked = await toggleTrackFavoriteWithWave(t);
      favoritesVersion.value++;
      if (liked) {
        unawaited(OfflineManager.instance.onTrackAddedToFavorites(t));
      }
      if (mounted) {
        setState(() {
          if (liked) {
            _favoriteKeys.add(key);
          } else {
            _favoriteKeys.remove(key);
          }
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          if (wasLiked) {
            _favoriteKeys.add(key);
          } else {
            _favoriteKeys.remove(key);
          }
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.playlistId == downloadsTileId) {
      return DesktopDownloadsView(nav: widget.nav);
    }
    if (widget.favoritesOnly || widget.playlistId != null) {
      return _buildCollectionView(context);
    }
    return _buildLibraryView(context);
  }

  Widget _monoLibCircle({
    required BuildContext context,
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final canvasBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    return Tooltip(
      message: tooltip,
      child: Material(
        color: canvasBg.withValues(alpha: isDark ? 0.64 : 0.78),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: ink.withValues(alpha: isDark ? 0.18 : 0.16),
                width: 1,
              ),
            ),
            alignment: Alignment.center,
            child: Icon(icon, size: 17, color: ink),
          ),
        ),
      ),
    );
  }

  Widget _monoLibPill({
    required BuildContext context,
    required String label,
    IconData? icon,
    required VoidCallback? onTap,
    bool primary = true,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final canvasBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final bg = primary ? ink : canvasBg.withValues(alpha: isDark ? 0.64 : 0.78);
    final fg = primary ? (isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE)) : ink;
    return Opacity(
      opacity: onTap == null ? 0.38 : 1.0,
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Container(
            height: 34,
            padding: const EdgeInsets.symmetric(horizontal: 15),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              border: primary
                  ? null
                  : Border.all(
                      color: ink.withValues(alpha: isDark ? 0.20 : 0.18),
                      width: 1,
                    ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 16, color: fg),
                  const SizedBox(width: 6),
                ],
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: fg,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ─────────────────────────────────── Mode 1: Медиатека (V7 Fashion-Minimalism)
  Widget _buildLibraryView(BuildContext context) {
    final t = Theme.of(context);
    final isDark = t.brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.11);
    final rawQ = widget.nav.searchQuery.trim();
    final qLower = rawQ.toLowerCase();

    final ids = _orderedTileIds.isNotEmpty
        ? _orderedTileIds
        : <String>[favTileId, for (final p in _playlistList) p.id];

    bool tileMatches(String id) {
      if (qLower.isEmpty) return true;
      if (id == favTileId) {
        if (tr('Любимые треки').toLowerCase().contains(qLower) ||
            'любимое'.contains(qLower) ||
            'favorites'.contains(qLower)) {
          return true;
        }
        return _favorites.any((trk) => trackMatchesQuery(trk, qLower));
      }
      final p = _playlistsById[id];
      if (p == null) return false;
      if (p.name.toLowerCase().contains(qLower)) return true;
      return p.tracks.any((trk) => trackMatchesQuery(trk, qLower));
    }

    final visibleIds = [
      for (final id in ids)
        if ((id == favTileId || _playlistsById.containsKey(id)) && tileMatches(id)) id,
    ];

    final allLibTracks = <Track>[];
    if (qLower.isNotEmpty) {
      final seen = <String>{};
      for (final trk in [..._favorites, for (final p in _playlistList) ...p.tracks]) {
        if (trackMatchesQuery(trk, qLower) && seen.add('${trk.source}:${trk.id}')) {
          allLibTracks.add(trk);
        }
      }
    }

    final totalTracks = _favorites.length +
        _playlistList.fold<int>(0, (acc, p) => acc + p.tracks.length);
    final searchMatchCount = visibleIds.length + allLibTracks.length;
    final isList = _order.isListView;

    return LayoutBuilder(
      builder: (context, constraints) {
        final compactHeader = constraints.maxWidth < 680;
        final hPad = compactHeader ? 22.0 : 34.0;
        const crossSpacing = 18.0;
        const maxTileW = 196.0;
        final availW = math.max(120.0, constraints.maxWidth - hPad * 2);
        final cols = ((availW + crossSpacing) / (maxTileW + crossSpacing))
            .ceil()
            .clamp(2, 10);
        final tileW = (availW - crossSpacing * (cols - 1)) / cols;
        final textAllow = 8.0 + MediaQuery.textScalerOf(context).scale(40.0) + 6.0;
        final tileH = tileW + textAllow;

        final collWord = plural(
          visibleIds.length,
          'КОЛЛЕКЦИЯ',
          'КОЛЛЕКЦИИ',
          'КОЛЛЕКЦИЙ',
          'COLLECTION',
          'COLLECTIONS',
        );
        final trkWord = plural(
          totalTracks,
          'ТРЕК',
          'ТРЕКА',
          'ТРЕКОВ',
          'TRACK',
          'TRACKS',
        );

        return CustomScrollView(
          scrollCacheExtent: const ScrollCacheExtent.pixels(900.0),
          slivers: [
            SliverPadding(
              padding: EdgeInsets.fromLTRB(hPad, 14, hPad, 22),
              sliver: SliverToBoxAdapter(
                child: DesktopCascadeItem(
                  index: 0,
                  child: Container(
                    padding: const EdgeInsets.only(bottom: 18),
                    decoration: BoxDecoration(
                      border: Border(bottom: BorderSide(color: hairline, width: 1)),
                    ),
                    child: Wrap(
                      spacing: 12,
                      runSpacing: 12,
                      crossAxisAlignment: WrapCrossAlignment.end,
                      alignment: WrapAlignment.spaceBetween,
                      children: [
                        FlowTextVeil(
                          padX: 28,
                          padY: 14,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                rawQ.isNotEmpty
                                    ? '${tr('РЕЗУЛЬТАТЫ').toUpperCase()} · $searchMatchCount'
                                    : '${visibleIds.length} $collWord · $totalTracks $trkWord',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  letterSpacing: 1.35,
                                  color: ink3,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                tr('Медиатека'),
                                style: TextStyle(
                                  fontSize: compactHeader ? 26 : 32,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -1.0,
                                  height: 1.06,
                                  color: ink,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            if (!compactHeader)
                              _monoLibPill(
                                context: context,
                                label: tr('Новый плейлист'),
                                icon: Icons.add_rounded,
                                onTap: () => newPlaylistDialog(context),
                                primary: true,
                              )
                            else
                              _monoLibCircle(
                                context: context,
                                icon: Icons.add_rounded,
                                tooltip: tr('Новый плейлист'),
                                onTap: () => newPlaylistDialog(context),
                              ),
                            _monoLibCircle(
                              context: context,
                              icon: isList
                                  ? Icons.grid_view_outlined
                                  : Icons.format_list_bulleted_rounded,
                              tooltip: isList ? tr('Вид плитками') : tr('Вид списка'),
                              onTap: () async {
                                tick();
                                await _order.toggleView();
                                playlistsVersion.value++;
                                if (mounted) setState(() {});
                              },
                            ),
                            if (!kIsWeb)
                              _monoLibCircle(
                                context: context,
                                icon: Icons.download_done_rounded,
                                tooltip: _downloadedTrackKeys.isEmpty
                                    ? tr('Скачанное')
                                    : '${tr('Скачанное')} (${_downloadedTrackKeys.length})',
                                onTap: () {
                                  tick();
                                  widget.nav.openPlaylist(downloadsTileId);
                                },
                              ),
                            _monoLibCircle(
                              context: context,
                              icon: Icons.move_to_inbox_outlined,
                              tooltip: tr('Импорт'),
                              onTap: () {
                                tick();
                                unawaited(openImport(context));
                              },
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (shouldShowPublicYearReviewBanner())
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 16),
                  child: const YearReviewBannerCard(),
                ),
              ),
            if (!_loaded)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: SizedBox.square(
                    dimension: 40,
                    child: PolyLiquidLoader(),
                  ),
                ),
              )
            else if (visibleIds.isEmpty && allLibTracks.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.search_off_rounded, size: 40, color: ink3),
                      const SizedBox(height: 10),
                      Text(
                        tr('Ничего не найдено'),
                        style: TextStyle(
                          fontSize: 14,
                          color: ink2,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              )
            else ...[
              if (visibleIds.isNotEmpty)
                SliverPadding(
                  padding: EdgeInsets.symmetric(horizontal: hPad),
                  sliver: isList
                      ? SliverList.separated(
                          itemCount: visibleIds.length,
                          separatorBuilder: (_, _) =>
                              Divider(height: 1, thickness: 1, color: hairline),
                          itemBuilder: (context, idx) =>
                              _buildLibraryListItem(context, visibleIds[idx]),
                        )
                      : SliverGrid(
                          delegate: SliverChildBuilderDelegate(
                            (context, idx) =>
                                _buildLibraryGridTile(context, visibleIds[idx]),
                            childCount: visibleIds.length,
                          ),
                          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: cols,
                            mainAxisSpacing: 22,
                            crossAxisSpacing: crossSpacing,
                            mainAxisExtent: tileH,
                          ),
                        ),
                ),
              if (qLower.isNotEmpty && allLibTracks.isNotEmpty) ...[
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(hPad, 26, hPad, 10),
                  sliver: SliverToBoxAdapter(
                    child: Text(
                      '${tr('Треки')} · ${allLibTracks.length}',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: ink,
                      ),
                    ),
                  ),
                ),
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 32),
                  sliver: SliverList.builder(
                    itemCount: allLibTracks.length,
                    addAutomaticKeepAlives: false,
                    itemBuilder: (context, i) {
                      final isCur = _playingUrl != null &&
                          _playingUrl == allLibTracks[i].url;
                      return _DesktopTrackTableRow(
                        index: i,
                        displayNumber: i + 1,
                        track: allLibTracks[i],
                        isCurrent: isCur,
                        isPlaying: isCur && _isPlaying,
                        isLiked: _favoriteKeys.contains(
                          '${allLibTracks[i].source}:${allLibTracks[i].id}',
                        ),
                        onPlay: () {
                          tick();
                          audio.playList(allLibTracks, i);
                        },
                        onPlayPause: () {
                          if (isCur) {
                            _isPlaying ? audio.pause() : audio.play();
                          } else {
                            audio.playList(allLibTracks, i);
                          }
                        },
                        onToggleLike: () => _toggleFavForTrack(allLibTracks[i]),
                        onArtistTap: () => openArtist(context, allLibTracks[i]),
                        onContextMenu: (pos) =>
                            _showTrackContextMenu(context, allLibTracks[i], pos),
                      );
                    },
                  ),
                ),
              ] else
                const SliverToBoxAdapter(child: SizedBox(height: 36)),
            ],
          ],
        );
      },
    );
  }

  Widget _buildLibraryGridTile(BuildContext context, String id) {
    final isFav = id == favTileId;
    final p = isFav ? null : _playlistsById[id];
    if (!isFav && p == null) return const SizedBox.shrink();

    final tracks = isFav ? _favorites : p!.tracks;
    final title = isFav ? tr('Любимые треки') : p!.name;
    final sub = tracksWord(tracks.length);
    final pinned = _order.isPinned(id);
    final downloaded = _downloadedTiles.contains(id);

    return _DesktopLibraryTileCard(
      title: title,
      subtitle: sub,
      cover: isFav ? favTileCoverWidget(context) : playlistCoverWidget(context, p!),
      pinned: pinned,
      downloaded: downloaded,
      canPlay: tracks.isNotEmpty,
      onTap: () {
        tick();
        if (isFav) {
          widget.nav.selectTab(DesktopNavTab.favorites);
        } else {
          widget.nav.openPlaylist(p!.id);
        }
      },
      onPlay: () {
        tick();
        if (tracks.isNotEmpty) {
          audio.playList(tracks, 0, shuffle: false);
        } else if (isFav) {
          widget.nav.selectTab(DesktopNavTab.favorites);
        } else {
          widget.nav.openPlaylist(p!.id);
        }
      },
      onContextMenu: (pos) => _showTileContextMenu(context, id, pos),
    );
  }

  Widget _buildLibraryListItem(BuildContext context, String id) {
    final isFav = id == favTileId;
    final p = isFav ? null : _playlistsById[id];
    if (!isFav && p == null) return const SizedBox.shrink();

    final tracks = isFav ? _favorites : p!.tracks;
    final title = isFav ? tr('Любимые треки') : p!.name;
    final sub = isFav
        ? '${tr('Избранное')} · ${tracksWord(tracks.length)}'
        : '${tr('Плейлист')} · ${tracksWord(tracks.length)}';
    final pinned = _order.isPinned(id);
    final downloaded = _downloadedTiles.contains(id);

    return _DesktopLibraryListRow(
      title: title,
      subtitle: sub,
      cover: isFav
          ? favTileCoverWidget(context, iconSize: 24)
          : playlistCoverWidget(context, p!, emptyIconSize: 24),
      pinned: pinned,
      downloaded: downloaded,
      canPlay: tracks.isNotEmpty,
      onTap: () {
        tick();
        if (isFav) {
          widget.nav.selectTab(DesktopNavTab.favorites);
        } else {
          widget.nav.openPlaylist(p!.id);
        }
      },
      onPlay: () {
        tick();
        if (tracks.isNotEmpty) {
          audio.playList(tracks, 0, shuffle: false);
        } else if (isFav) {
          widget.nav.selectTab(DesktopNavTab.favorites);
        } else {
          widget.nav.openPlaylist(p!.id);
        }
      },
      onTogglePin: () => _togglePinTile(id),
      onContextMenu: (pos) => _showTileContextMenu(context, id, pos),
    );
  }

  Future<void> _showTileContextMenu(
    BuildContext context,
    String id,
    Offset globalPos,
  ) async {
    tick();
    final isFav = id == favTileId;
    final p = isFav ? null : _playlistsById[id];
    if (!isFav && p == null) return;

    final tracks = isFav ? _favorites : p!.tracks;
    final pinned = _order.isPinned(id);
    final cs = Theme.of(context).colorScheme;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    final size = overlay?.size ?? MediaQuery.sizeOf(context);
    final pos = RelativeRect.fromRect(
      Rect.fromLTWH(globalPos.dx, globalPos.dy, 1, 1),
      Offset.zero & size,
    );

    final action = await showMenu<String>(
      context: context,
      position: pos,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      items: [
        if (tracks.isNotEmpty) ...[
          PopupMenuItem(
            value: 'play',
            child: Row(children: [
              const Icon(Icons.play_arrow_rounded, size: 20),
              const SizedBox(width: 12),
              Text(tr('Слушать')),
            ]),
          ),
          PopupMenuItem(
            value: 'shuffle',
            child: Row(children: [
              const Icon(Icons.shuffle_rounded, size: 20),
              const SizedBox(width: 12),
              Text(tr('Перемешать')),
            ]),
          ),
          const PopupMenuDivider(),
        ],
        PopupMenuItem(
          value: 'pin',
          child: Row(children: [
            Icon(
              pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
              size: 20,
              color: pinned ? cs.primary : null,
            ),
            const SizedBox(width: 12),
            Text(pinned ? tr('Открепить') : tr('Закрепить')),
          ]),
        ),
        if (!isFav)
          PopupMenuItem(
            value: 'rename',
            child: Row(children: [
              const Icon(Icons.edit_rounded, size: 20),
              const SizedBox(width: 12),
              Text(tr('Переименовать')),
            ]),
          ),
        PopupMenuItem(
          value: 'cover',
          child: Row(children: [
            const Icon(Icons.photo_camera_outlined, size: 20),
            const SizedBox(width: 12),
            Text(tr('Сменить обложку')),
          ]),
        ),
        if (isFav)
          PopupMenuItem(
            value: 'style',
            child: Row(children: [
              const Icon(Icons.palette_outlined, size: 20),
              const SizedBox(width: 12),
              Text(tr('Оформление плитки')),
            ]),
          ),
        if (!isFav && _order.playlistCover(p!.id) != null)
          PopupMenuItem(
            value: 'reset_cover',
            child: Row(children: [
              const Icon(Icons.restart_alt_rounded, size: 20),
              const SizedBox(width: 12),
              Text(tr('Сбросить обложку')),
            ]),
          ),
        if (!isFav) ...[
          PopupMenuItem(
            value: 'share',
            child: Row(children: [
              const Icon(Icons.share_rounded, size: 20),
              const SizedBox(width: 12),
              Text(tr('Поделиться')),
            ]),
          ),
          const PopupMenuDivider(),
          PopupMenuItem(
            value: 'delete',
            child: Row(children: [
              Icon(Icons.delete_outline_rounded, size: 20, color: cs.error),
              const SizedBox(width: 12),
              Text(
                tr('Удалить плейлист'),
                style: TextStyle(color: cs.error),
              ),
            ]),
          ),
        ],
      ],
    );
    if (!context.mounted || action == null) return;
    switch (action) {
      case 'play':
        await audio.playList(tracks, 0, shuffle: false);
      case 'shuffle':
        await audio.playList(tracks, 0, shuffle: true);
      case 'pin':
        await _togglePinTile(id);
      case 'rename':
        if (p != null) await _promptRenamePlaylist(p);
      case 'cover':
        if (isFav) {
          await _changeFavoritesCover();
        } else if (p != null) {
          await _changePlaylistCover(p);
        }
      case 'style':
        await showCustomizeFavoritesSheet(context);
      case 'reset_cover':
        if (p != null) await _resetPlaylistCover(p);
      case 'share':
        if (p != null) await _sharePlaylistLink(p);
      case 'delete':
        if (p != null) await _deletePlaylistConfirm(p);
    }
  }

  // ─────────────────────────────── Mode 2: Favorites / Playlist View
  Widget _buildCollectionView(BuildContext context) {
    final t = Theme.of(context);
    final cs = t.colorScheme;
    final isFav = widget.favoritesOnly;
    final p = isFav ? null : _playlistsById[widget.playlistId];

    if (!isFav && _loaded && p == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.queue_music_rounded, size: 54, color: cs.onSurfaceVariant),
              const SizedBox(height: 12),
              Text(
                tr('Плейлист не найден или удалён'),
                style: t.textTheme.titleMedium?.copyWith(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 16),
              FilledButton.tonalIcon(
                onPressed: () => widget.nav.selectTab(DesktopNavTab.library),
                icon: const Icon(Icons.arrow_back_rounded),
                label: Text(tr('Медиатека')),
              ),
            ],
          ),
        ),
      );
    }

    final allTracks = isFav ? _favorites : (p?.tracks ?? const <Track>[]);
    final rawQ = widget.nav.searchQuery.trim();
    final qLower = rawQ.toLowerCase();
    final pairs = <(int, Track)>[
      for (var i = 0; i < allTracks.length; i++)
        if (qLower.isEmpty || trackMatchesQuery(allTracks[i], qLower)) (i, allTracks[i]),
    ];

    final tileId = isFav ? favTileId : (p?.id ?? widget.playlistId ?? '');
    final pinned = tileId.isNotEmpty && _order.isPinned(tileId);
    final title = isFav ? tr('Любимые треки') : (p?.name ?? '');
    final totalDur = _formatTotalDuration(allTracks);
    final subtitle = '${tracksWord(allTracks.length)} · $totalDur';
    final heroTag = isFav ? 'desktop_col_hero_fav' : 'desktop_col_hero_pl_$tileId';

    return CustomScrollView(
      controller: _detailScrollCtrl,
      scrollCacheExtent: const ScrollCacheExtent.pixels(900.0),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(22, 12, 22, 14),
          sliver: SliverToBoxAdapter(
            child: DesktopCascadeItem(
              index: 0,
              child: LayoutBuilder(
                builder: (context, c) {
                  final compact = c.maxWidth < 600;
                  final coverDim = compact ? 148.0 : 210.0;

                  final heroCover = Hero(
                    tag: heroTag,
                    child: _CollectionHeroCover(
                      dimension: coverDim,
                      cover: isFav
                          ? favTileCoverWidget(context, iconSize: coverDim * 0.4)
                          : (p != null
                              ? playlistCoverWidget(
                                  context,
                                  p,
                                  emptyIconSize: coverDim * 0.36,
                                )
                              : const SizedBox.shrink()),
                      editTooltip:
                          isFav ? tr('Оформить плитку') : tr('Сменить обложку'),
                      onEdit: () {
                        tick();
                        if (isFav) {
                          showCustomizeFavoritesSheet(context);
                        } else if (p != null) {
                          _changePlaylistCover(p);
                        }
                      },
                    ),
                  );

                  final isDark = Theme.of(context).brightness == Brightness.dark;
                  final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
                  final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
                  final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.46);

                  final metaBlock = Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FlowTextVeil(
                        padX: 26,
                        padY: 14,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  (isFav ? tr('Избранное') : tr('Плейлист')).toUpperCase(),
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: 1.35,
                                    color: ink3,
                                  ),
                                ),
                                if (pinned) ...[
                                  const SizedBox(width: 10),
                                  Icon(Icons.push_pin_rounded, size: 12, color: ink2),
                                  const SizedBox(width: 4),
                                  Text(
                                    tr('ЗАКРЕПЛЁН').toUpperCase(),
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                      letterSpacing: 1.15,
                                      color: ink2,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: compact ? 26 : 34,
                                fontWeight: FontWeight.w800,
                                letterSpacing: -1.0,
                                height: 1.06,
                                color: ink,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              subtitle,
                              style: TextStyle(
                                fontSize: 13.2,
                                color: ink2,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 18),
                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          _monoLibPill(
                            context: context,
                            label: tr('Играть'),
                            icon: Icons.play_arrow_rounded,
                            primary: true,
                            onTap: allTracks.isEmpty
                                ? null
                                : () {
                                    tick();
                                    final startIdx =
                                        pairs.isNotEmpty ? pairs.first.$1 : 0;
                                    audio.playList(allTracks, startIdx, shuffle: false);
                                  },
                          ),
                          _monoLibPill(
                            context: context,
                            label: tr('Перемешать'),
                            icon: Icons.shuffle_rounded,
                            primary: false,
                            onTap: allTracks.isEmpty
                                ? null
                                : () {
                                    tick();
                                    audio.playList(allTracks, 0, shuffle: true);
                                  },
                          ),
                          KeyedSubtree(
                            key: const ValueKey('desktop_collection_more_btn'),
                            child: Builder(
                              builder: (btnCtx) => _monoLibCircle(
                                context: context,
                                icon: Icons.more_horiz_rounded,
                                tooltip: tr('Ещё'),
                                onTap: () {
                                  final box =
                                      btnCtx.findRenderObject() as RenderBox?;
                                  final offset = box != null
                                      ? box.localToGlobal(Offset(0, box.size.height + 6))
                                      : Offset.zero;
                                  _showCollectionMenu(
                                    context,
                                    offset,
                                    isFav: isFav,
                                    playlist: p,
                                    tracks: allTracks,
                                  );
                                },
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  );

                  return Stack(
                    children: [
                      Positioned.fill(
                        child: IgnorePointer(
                          child: PolySilkWave(
                            showGlow: false,
                            intensity: 0.56,
                            amplitudeScale: 0.90,
                            verticalCenter: 0.76,
                            visibleListenable: _heroWaveVisible,
                            pauseOnDesktopScroll: true,
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.only(bottom: 20),
                        decoration: BoxDecoration(
                          border: Border(
                            bottom: BorderSide(
                              color: cs.outlineVariant.withValues(alpha: 0.25),
                            ),
                          ),
                        ),
                        child: compact
                            ? Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  heroCover,
                                  const SizedBox(height: 16),
                                  metaBlock,
                                ],
                              )
                            : Row(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  heroCover,
                                  const SizedBox(width: 26),
                                  Expanded(child: metaBlock),
                                ],
                              ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
        if (!_loaded)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: SizedBox.square(dimension: 40, child: PolyLiquidLoader()),
            ),
          )
        else if (allTracks.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                  isFav
                      ? tr('Жми ♥ в плеере — трек появится здесь.')
                      : tr('Пусто. Добавляй треки через ⋮ → «В плейлист…»'),
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 15, color: cs.onSurfaceVariant),
                ),
              ),
            ),
          )
        else if (pairs.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                  tr('Ничего не найдено'),
                  style: TextStyle(fontSize: 15, color: cs.onSurfaceVariant),
                ),
              ),
            ),
          )
        else ...[
          if (rawQ.isNotEmpty)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(22, 0, 22, 10),
              sliver: SliverToBoxAdapter(
                child: Text(
                  '${tr('Результаты')}: ${pairs.length} / ${allTracks.length}',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: cs.primary,
                  ),
                ),
              ),
            ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(22, 0, 22, 6),
            sliver: SliverToBoxAdapter(
              child: _TrackTableHeader(cs: cs),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(22, 0, 22, 32),
            sliver: SliverList.builder(
              itemCount: pairs.length,
              addAutomaticKeepAlives: false,
              itemBuilder: (context, idx) {
                final (realIdx, trk) = pairs[idx];
                final isCur = _playingUrl != null && _playingUrl == trk.url;
                final row = _DesktopTrackTableRow(
                  index: idx,
                  displayNumber: realIdx + 1,
                  track: trk,
                  isCurrent: isCur,
                  isPlaying: isCur && _isPlaying,
                  isLiked: _favoriteKeys.contains('${trk.source}:${trk.id}'),
                  onPlay: () {
                    tick();
                    audio.playList(allTracks, realIdx);
                  },
                  onPlayPause: () {
                    tick();
                    if (isCur) {
                      _isPlaying ? audio.pause() : audio.play();
                    } else {
                      audio.playList(allTracks, realIdx);
                    }
                  },
                  onToggleLike: () => _toggleFavForTrack(trk),
                  onArtistTap: () => openArtist(context, trk),
                  onContextMenu: (pos) => _showTrackContextMenu(
                    context,
                    trk,
                    pos,
                    playlistId: isFav ? null : p?.id,
                    isFavoritesList: isFav,
                  ),
                );
                return idx < 12
                    ? DesktopCascadeItem(index: 1 + idx, child: row)
                    : row;
              },
            ),
          ),
        ],
      ],
    );
  }

  Future<void> _showCollectionMenu(
    BuildContext context,
    Offset globalPos, {
    required bool isFav,
    required PlaylistInfo? playlist,
    required List<Track> tracks,
  }) async {
    tick();
    final id = isFav ? favTileId : playlist?.id;
    if (id == null) return;
    final pinned = _order.isPinned(id);
    final cs = Theme.of(context).colorScheme;
    final hasRemote = !kIsWeb && tracks.any((t) => t.source != 'local');
    final allDone = hasRemote && _downloadedTiles.contains(id);
    final autoDlOn = !kIsWeb &&
        (isFav
            ? OfflineManager.instance.autoOfflineFavs.value
            : (playlist != null &&
                OfflineManager.instance.isPlaylistAutoDownloadEnabled(playlist.id)));

    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    final size = overlay?.size ?? MediaQuery.sizeOf(context);
    final pos = RelativeRect.fromRect(
      Rect.fromLTWH(globalPos.dx, globalPos.dy, 1, 1),
      Offset.zero & size,
    );

    final action = await showMenu<String>(
      context: context,
      position: pos,
      constraints: const BoxConstraints(minWidth: 256, maxWidth: 360),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      items: [
        PopupMenuItem(
          value: 'pin',
          child: Row(children: [
            Icon(
              pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
              size: 20,
              color: pinned ? cs.primary : null,
            ),
            const SizedBox(width: 12),
            Flexible(child: Text(pinned ? tr('Открепить') : tr('Закрепить'), maxLines: 1, overflow: TextOverflow.ellipsis)),
          ]),
        ),
        if (!isFav && playlist != null) ...[
          PopupMenuItem(
            value: 'rename',
            child: Row(children: [
              const Icon(Icons.edit_rounded, size: 20),
              const SizedBox(width: 12),
              Flexible(child: Text(tr('Переименовать'), maxLines: 1, overflow: TextOverflow.ellipsis)),
            ]),
          ),
          PopupMenuItem(
            value: 'cover',
            child: Row(children: [
              const Icon(Icons.photo_camera_outlined, size: 20),
              const SizedBox(width: 12),
              Flexible(child: Text(tr('Сменить обложку'), maxLines: 1, overflow: TextOverflow.ellipsis)),
            ]),
          ),
          if (_order.playlistCover(playlist.id) != null)
            PopupMenuItem(
              value: 'reset_cover',
              child: Row(children: [
                const Icon(Icons.restart_alt_rounded, size: 20),
                const SizedBox(width: 12),
                Flexible(child: Text(tr('Сбросить обложку'), maxLines: 1, overflow: TextOverflow.ellipsis)),
              ]),
            ),
          PopupMenuItem(
            value: 'share',
            child: Row(children: [
              const Icon(Icons.share_rounded, size: 20),
              const SizedBox(width: 12),
              Flexible(child: Text(tr('Поделиться'), maxLines: 1, overflow: TextOverflow.ellipsis)),
            ]),
          ),
        ],
        if (isFav) ...[
          PopupMenuItem(
            value: 'cover',
            child: Row(children: [
              const Icon(Icons.photo_camera_outlined, size: 20),
              const SizedBox(width: 12),
              Flexible(child: Text(tr('Сменить обложку'), maxLines: 1, overflow: TextOverflow.ellipsis)),
            ]),
          ),
          PopupMenuItem(
            value: 'style',
            child: Row(children: [
              const Icon(Icons.palette_outlined, size: 20),
              const SizedBox(width: 12),
              Flexible(child: Text(tr('Оформление плитки'), maxLines: 1, overflow: TextOverflow.ellipsis)),
            ]),
          ),
        ],
        if (!kIsWeb)
          PopupMenuItem(
            key: const ValueKey('desktop_collection_menu_auto_dl'),
            value: 'toggle_auto_dl',
            child: Row(children: [
              Icon(
                autoDlOn ? Icons.download_done_rounded : Icons.download_for_offline_outlined,
                size: 20,
                color: autoDlOn ? cs.primary : null,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  isFav
                      ? tr('Автоскачивание Любимого')
                      : tr('Автоскачивание этого плейлиста'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 10),
              IgnorePointer(
                child: Transform.scale(
                  scale: 0.78,
                  alignment: Alignment.centerRight,
                  child: PolySettingsSwitch(
                    value: autoDlOn,
                    onChanged: (_) {},
                  ),
                ),
              ),
            ]),
          ),
        if (hasRemote)
          PopupMenuItem(
            value: allDone ? 'remove_dl' : 'dl_all',
            child: Row(children: [
              Icon(
                allDone ? Icons.download_done_rounded : Icons.download_rounded,
                size: 20,
                color: allDone ? cs.primary : null,
              ),
              const SizedBox(width: 12),
              Flexible(
                child: Text(
                  allDone
                      ? tr('Удалить из офлайна')
                      : (isFav
                          ? tr('Скачать всё любимое')
                          : tr('Скачать весь плейлист')),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ]),
          ),
        if (!isFav && playlist != null) ...[
          PopupMenuItem(
            value: 'import',
            child: Row(children: [
              const Icon(Icons.move_to_inbox_rounded, size: 20),
              const SizedBox(width: 12),
              Flexible(child: Text(tr('Перенос музыки'), maxLines: 1, overflow: TextOverflow.ellipsis)),
            ]),
          ),
          const PopupMenuDivider(),
          PopupMenuItem(
            value: 'delete',
            child: Row(children: [
              Icon(Icons.delete_outline_rounded, size: 20, color: cs.error),
              const SizedBox(width: 12),
              Flexible(child: Text(tr('Удалить плейлист'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: cs.error))),
            ]),
          ),
        ],
      ],
    );
    if (!context.mounted || action == null) return;
    switch (action) {
      case 'pin':
        await _togglePinTile(id);
      case 'rename':
        if (playlist != null) await _promptRenamePlaylist(playlist);
      case 'cover':
        if (isFav) {
          await _changeFavoritesCover();
        } else if (playlist != null) {
          await _changePlaylistCover(playlist);
        }
      case 'reset_cover':
        if (playlist != null) await _resetPlaylistCover(playlist);
      case 'style':
        await showCustomizeFavoritesSheet(context);
      case 'share':
        if (playlist != null) await _sharePlaylistLink(playlist);
      case 'toggle_auto_dl':
        if (isFav) {
          await OfflineManager.instance.setAutoOfflineFavs(!autoDlOn);
        } else if (playlist != null) {
          await OfflineManager.instance.setPlaylistAutoDownload(
            playlist.id,
            !autoDlOn,
            allPlaylistIds: _playlistsById.keys,
          );
        }
      case 'dl_all':
        await OfflineManager.instance.downloadBatch(
          context,
          targetId: id,
          label: isFav ? tr('Любимое') : (playlist?.name ?? ''),
          tracks: tracks,
        );
      case 'remove_dl':
        if (await showPolyConfirmDialog(
          context,
          title: tr('Удалить загрузки?'),
          message: tr('Треки из «{n}» останутся в медиатеке, но без интернета играть не будут.')
              .replaceAll('{n}', isFav ? tr('Любимое') : (playlist?.name ?? '')),
        )) {
          await OfflineManager.instance.removeDownloads(tracks);
        }
      case 'import':
        await openImport(context);
      case 'delete':
        if (playlist != null) await _deletePlaylistConfirm(playlist);
    }
  }

  Future<void> _showTrackContextMenu(
    BuildContext context,
    Track t,
    Offset globalPos, {
    String? playlistId,
    bool isFavoritesList = false,
  }) async {
    tick();
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    final size = overlay?.size ?? MediaQuery.sizeOf(context);
    final key = '${t.source}:${t.id}';
    final liked = _favoriteKeys.contains(key);
    final canDownload = !kIsWeb && t.source != 'local';
    final downloaded = canDownload &&
        (_downloadedTrackKeys.contains(key) ||
            await isDownloaded(source: t.source, id: t.id).catchError((_) => false));
    if (!context.mounted) return;

    final cs = Theme.of(context).colorScheme;
    final pos = RelativeRect.fromRect(
      Rect.fromLTWH(globalPos.dx, globalPos.dy, 1, 1),
      Offset.zero & size,
    );

    final action = await showMenu<String>(
      context: context,
      position: pos,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      items: [
        PopupMenuItem(
          value: 'next',
          child: Row(children: [
            const Icon(Icons.queue_play_next_rounded, size: 20),
            const SizedBox(width: 12),
            Text(tr('Играть следующим')),
          ]),
        ),
        PopupMenuItem(
          value: 'queue',
          child: Row(children: [
            const Icon(Icons.add_to_queue_rounded, size: 20),
            const SizedBox(width: 12),
            Text(tr('Добавить в очередь')),
          ]),
        ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: 'playlist',
          child: Row(children: [
            const Icon(Icons.playlist_add_rounded, size: 20),
            const SizedBox(width: 12),
            Text(tr('В плейлист…')),
          ]),
        ),
        if (!isFavoritesList)
          PopupMenuItem(
            value: 'like',
            child: Row(children: [
              Icon(
                liked ? Icons.heart_broken_rounded : Icons.favorite_rounded,
                size: 20,
                color: liked ? cs.primary : null,
              ),
              const SizedBox(width: 12),
              Text(liked ? tr('Убрать из любимого') : tr('В любимые')),
            ]),
          ),
        if (t.artist.trim().isNotEmpty)
          PopupMenuItem(
            value: 'artist',
            child: Row(children: [
              const Icon(Icons.person_rounded, size: 20),
              const SizedBox(width: 12),
              Text(tr('Исполнитель')),
            ]),
          ),
        if (canDownload && downloaded)
          PopupMenuItem(
            value: 'redl',
            child: Row(children: [
              const Icon(Icons.refresh_rounded, size: 20),
              const SizedBox(width: 12),
              Text(tr('Перекачать')),
            ]),
          ),
        if (canDownload)
          PopupMenuItem(
            value: downloaded ? 'undl' : 'dl',
            child: Row(children: [
              Icon(
                downloaded ? Icons.download_done_rounded : Icons.download_rounded,
                size: 20,
                color: downloaded ? cs.primary : null,
              ),
              const SizedBox(width: 12),
              Text(downloaded ? tr('Удалить из офлайна') : tr('Скачать')),
            ]),
          ),
        if (trackLink(t) != null)
          PopupMenuItem(
            value: 'copy',
            child: Row(children: [
              const Icon(Icons.link_rounded, size: 20),
              const SizedBox(width: 12),
              Text(tr('Скопировать ссылку')),
            ]),
          ),
        if (playlistId != null || isFavoritesList) ...[
          const PopupMenuDivider(),
          PopupMenuItem(
            value: 'remove',
            child: Row(children: [
              Icon(Icons.playlist_remove_rounded, size: 20, color: cs.error),
              const SizedBox(width: 12),
              Text(
                isFavoritesList
                    ? tr('Убрать из любимого')
                    : tr('Убрать из плейлиста'),
                style: TextStyle(color: cs.error),
              ),
            ]),
          ),
        ],
      ],
    );
    if (!context.mounted || action == null) return;
    final messenger = ScaffoldMessenger.of(context);
    switch (action) {
      case 'next':
        await audio.playNext([t]);
        messenger.showSnackBar(
          SnackBar(content: Text(tr('Включится следующим: «{t}»').replaceAll('{t}', t.title))),
        );
      case 'queue':
        await audio.addToQueue([t]);
        messenger.showSnackBar(
          SnackBar(content: Text(tr('Добавлено в очередь: «{t}»').replaceAll('{t}', t.title))),
        );
      case 'playlist':
        await addToPlaylistSheet(context, t);
      case 'like':
        await _toggleFavForTrack(t);
      case 'artist':
        openArtist(context, t);
      case 'dl':
        await downloadTrack(context, t);
      case 'redl':
        await OfflineManager.instance.redownloadTrack(context, t);
      case 'undl':
        if (await showPolyConfirmDialog(
          context,
          title: tr('Удалить загрузку?'),
          message: tr('Трек «{t}» останется в медиатеке, но без интернета играть не будет.')
              .replaceAll('{t}', t.title),
        )) {
          await removeTrackDownload(t);
        }
      case 'copy':
        final link = await shareLink(t);
        if (link != null) {
          await Clipboard.setData(ClipboardData(text: link));
          messenger.showSnackBar(SnackBar(content: Text(tr('Ссылка скопирована'))));
        }
      case 'remove':
        if (isFavoritesList) {
          if (await showPolyConfirmDialog(
            context,
            title: tr('Удалить трек?'),
            message: tr('Убрать «{t}» из любимого?').replaceAll('{t}', t.title),
          )) {
            await toggleTrackFavoriteWithWave(t);
            favoritesVersion.value++;
          }
        } else if (playlistId != null) {
          if (await showPolyConfirmDialog(
            context,
            title: tr('Удалить трек?'),
            message: tr('Убрать «{t}» из плейлиста?').replaceAll('{t}', t.title),
          )) {
            await removeFromPlaylist(
              id: playlistId,
              source: t.source,
              trackId: t.id,
            );
            playlistsVersion.value++;
          }
        }
    }
  }

  static String _formatTotalDuration(List<Track> list) {
    final totalSec = list
        .fold<double>(0.0, (sum, t) => sum + (t.durationSec > 0 ? t.durationSec : 0.0))
        .round();
    final totalMin = totalSec ~/ 60;
    final h = totalMin ~/ 60;
    final m = totalMin % 60;
    if (h > 0) {
      return tr('{h} ч {m} мин')
          .replaceAll('{h}', '$h')
          .replaceAll('{m}', '$m');
    }
    return tr('{m} мин').replaceAll('{m}', '$m');
  }
}

class _DesktopLibraryTileCard extends StatefulWidget {
  const _DesktopLibraryTileCard({
    required this.title,
    required this.subtitle,
    required this.cover,
    required this.pinned,
    required this.downloaded,
    required this.canPlay,
    required this.onTap,
    required this.onPlay,
    required this.onContextMenu,
  });

  final String title;
  final String subtitle;
  final Widget cover;
  final bool pinned;
  final bool downloaded;
  final bool canPlay;
  final VoidCallback onTap;
  final VoidCallback onPlay;
  final void Function(Offset globalPos) onContextMenu;

  @override
  State<_DesktopLibraryTileCard> createState() =>
      _DesktopLibraryTileCardState();
}

class _DesktopLibraryTileCardState extends State<_DesktopLibraryTileCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final canvasBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ctaBg = ink;
    final ctaFg = isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE);
    final coverRadius = BorderRadius.circular(6);

    return RepaintBoundary(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) {
          if (!DesktopSmoothScrollWrapper.isScrolling && !_hovered) {
            setState(() => _hovered = true);
          }
        },
        onExit: (_) {
          if (_hovered) setState(() => _hovered = false);
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          onSecondaryTapDown: (d) => widget.onContextMenu(d.globalPosition),
          child: AnimatedSlide(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            offset: _hovered ? const Offset(0, -0.012) : Offset.zero,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AspectRatio(
                  aspectRatio: 1,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Container(
                        decoration: BoxDecoration(
                          borderRadius: coverRadius,
                        ),
                        foregroundDecoration: BoxDecoration(
                          borderRadius: coverRadius,
                          border: Border.all(
                            color: ink.withValues(alpha: _hovered ? 0.22 : 0.08),
                            width: 1.0,
                          ),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: ClipRRect(
                          borderRadius: coverRadius,
                          child: SizedBox.expand(child: widget.cover),
                        ),
                      ),
                      if (widget.pinned)
                        Positioned(
                          top: 8,
                          left: 8,
                          child: Container(
                            width: 24,
                            height: 24,
                            decoration: BoxDecoration(
                              color: canvasBg.withValues(alpha: 0.84),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: ink.withValues(alpha: 0.16),
                                width: 1,
                              ),
                            ),
                            child: Icon(Icons.push_pin_rounded, size: 12, color: ink),
                          ),
                        ),
                      if (widget.downloaded)
                        Positioned(
                          bottom: 8,
                          left: 8,
                          child: Container(
                            width: 24,
                            height: 24,
                            decoration: BoxDecoration(
                              color: canvasBg.withValues(alpha: 0.84),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: ink.withValues(alpha: 0.16),
                                width: 1,
                              ),
                            ),
                            child: Icon(Icons.download_done_rounded, size: 12, color: ink),
                          ),
                        ),
                      if (_hovered)
                        Positioned(
                          top: 8,
                          right: 8,
                          child: Builder(
                            builder: (btnCtx) => Material(
                              color: Colors.black.withValues(alpha: 0.68),
                              shape: const CircleBorder(),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                customBorder: const CircleBorder(),
                                onTap: () {
                                  final box =
                                      btnCtx.findRenderObject() as RenderBox?;
                                  final pos = box != null
                                      ? box.localToGlobal(
                                          Offset(0, box.size.height + 4),
                                        )
                                      : Offset.zero;
                                  widget.onContextMenu(pos);
                                },
                                child: const SizedBox.square(
                                  dimension: 28,
                                  child: Center(
                                    child: Icon(
                                      Icons.more_horiz_rounded,
                                      size: 16,
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (widget.canPlay && _hovered)
                        Positioned(
                          right: 8,
                          bottom: 8,
                          child: Material(
                            color: ctaBg,
                            elevation: 2,
                            shape: const CircleBorder(),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              customBorder: const CircleBorder(),
                              onTap: widget.onPlay,
                              child: SizedBox.square(
                                dimension: 38,
                                child: Center(
                                  child: Icon(
                                    Icons.play_arrow_rounded,
                                    size: 21,
                                    color: ctaFg,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 13.2,
                    color: ink,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  widget.subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: ink2),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DesktopLibraryListRow extends StatefulWidget {
  const _DesktopLibraryListRow({
    required this.title,
    required this.subtitle,
    required this.cover,
    required this.pinned,
    required this.downloaded,
    required this.canPlay,
    required this.onTap,
    required this.onPlay,
    required this.onTogglePin,
    required this.onContextMenu,
  });

  final String title;
  final String subtitle;
  final Widget cover;
  final bool pinned;
  final bool downloaded;
  final bool canPlay;
  final VoidCallback onTap;
  final VoidCallback onPlay;
  final VoidCallback onTogglePin;
  final void Function(Offset globalPos) onContextMenu;

  @override
  State<_DesktopLibraryListRow> createState() => _DesktopLibraryListRowState();
}

class _DesktopLibraryListRowState extends State<_DesktopLibraryListRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    return RepaintBoundary(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) {
          if (!DesktopSmoothScrollWrapper.isScrolling && !_hovered) {
            setState(() => _hovered = true);
          }
        },
        onExit: (_) {
          if (_hovered) setState(() => _hovered = false);
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          onSecondaryTapDown: (d) => widget.onContextMenu(d.globalPosition),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            color: _hovered ? ink.withValues(alpha: 0.035) : Colors.transparent,
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 9),
            child: Row(
              children: [
                SizedBox.square(
                  dimension: 48,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: widget.cover,
                      ),
                      if (widget.canPlay && _hovered)
                        Material(
                          color: Colors.black.withValues(alpha: 0.56),
                          borderRadius: BorderRadius.circular(4),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(4),
                            onTap: widget.onPlay,
                            child: const Center(
                              child: Icon(
                                Icons.play_arrow_rounded,
                                color: Colors.white,
                                size: 22,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 14),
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
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: ink,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          if (widget.pinned) ...[
                            Icon(Icons.push_pin_rounded, size: 12, color: ink2),
                            const SizedBox(width: 4),
                          ],
                          if (widget.downloaded) ...[
                            Icon(Icons.download_done_rounded, size: 12, color: ink2),
                            const SizedBox(width: 4),
                          ],
                          Expanded(
                            child: Text(
                              widget.subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: ink2),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (_hovered || widget.pinned)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: widget.pinned ? tr('Открепить') : tr('Закрепить'),
                    onPressed: widget.onTogglePin,
                    icon: Icon(
                      widget.pinned
                          ? Icons.push_pin_rounded
                          : Icons.push_pin_outlined,
                      size: 16,
                      color: widget.pinned ? ink : ink2,
                    ),
                  ),
                Builder(
                  builder: (btnCtx) => IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: tr('Ещё'),
                    onPressed: () {
                      final box = btnCtx.findRenderObject() as RenderBox?;
                      final pos = box != null
                          ? box.localToGlobal(Offset(0, box.size.height + 4))
                          : Offset.zero;
                      widget.onContextMenu(pos);
                    },
                    icon: Icon(Icons.more_horiz_rounded, size: 18, color: ink2),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CollectionHeroCover extends StatefulWidget {
  const _CollectionHeroCover({
    required this.dimension,
    required this.cover,
    required this.editTooltip,
    required this.onEdit,
  });

  final double dimension;
  final Widget cover;
  final String editTooltip;
  final VoidCallback onEdit;

  @override
  State<_CollectionHeroCover> createState() => _CollectionHeroCoverState();
}

class _CollectionHeroCoverState extends State<_CollectionHeroCover> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: SizedBox.square(
        dimension: widget.dimension,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(6),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.28),
                    blurRadius: 22,
                    offset: const Offset(0, 10),
                  ),
                ],
              ),
              clipBehavior: Clip.antiAlias,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: SizedBox.expand(child: widget.cover),
              ),
            ),
            Positioned(
              right: 10,
              bottom: 10,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 140),
                opacity: _hovered ? 1.0 : 0.0,
                child: IgnorePointer(
                  ignoring: !_hovered,
                  child: Tooltip(
                    message: widget.editTooltip,
                    child: Material(
                      color: Colors.black.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(999),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: widget.onEdit,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 7,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.photo_camera_outlined,
                                size: 16,
                                color: Colors.white,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                tr('Обложка'),
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.white,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TrackTableHeader extends StatelessWidget {
  const _TrackTableHeader({required this.cs});

  final ColorScheme cs;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      fontSize: 11.5,
      fontWeight: FontWeight.w700,
      letterSpacing: 0.8,
      color: cs.onSurfaceVariant.withValues(alpha: 0.72),
    );
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 8),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.20)),
        ),
      ),
      child: Row(
        children: [
          SizedBox(width: 34, child: Text('#', textAlign: TextAlign.center, style: style)),
          const SizedBox(width: 10),
          Expanded(child: Text(tr('Название').toUpperCase(), style: style)),
          const SizedBox(width: 40),
          SizedBox(
            width: 52,
            child: Align(
              alignment: Alignment.centerRight,
              child: Icon(
                Icons.schedule_rounded,
                size: 15,
                color: cs.onSurfaceVariant.withValues(alpha: 0.72),
              ),
            ),
          ),
          const SizedBox(width: 38),
        ],
      ),
    );
  }
}

class _DesktopTrackTableRow extends StatefulWidget {
  const _DesktopTrackTableRow({
    required this.index,
    required this.displayNumber,
    required this.track,
    required this.isCurrent,
    required this.isPlaying,
    required this.isLiked,
    required this.onPlay,
    required this.onPlayPause,
    required this.onToggleLike,
    required this.onArtistTap,
    required this.onContextMenu,
  });

  final int index;
  final int displayNumber;
  final Track track;
  final bool isCurrent;
  final bool isPlaying;
  final bool isLiked;
  final VoidCallback onPlay;
  final VoidCallback onPlayPause;
  final VoidCallback onToggleLike;
  final VoidCallback onArtistTap;
  final void Function(Offset globalPos) onContextMenu;

  @override
  State<_DesktopTrackTableRow> createState() => _DesktopTrackTableRowState();
}

class _DesktopTrackTableRowState extends State<_DesktopTrackTableRow> {
  bool _hovered = false;
  bool _artistHovered = false;

  static String _fmtDur(double sec) {
    final total = sec.round();
    if (total <= 0) return '';
    return '${total ~/ 60}:${(total % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final t = widget.track;
    final durStr = _fmtDur(t.durationSec);
    final hasArtist = t.artist.trim().isNotEmpty;

    return RepaintBoundary(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) {
          if (!DesktopSmoothScrollWrapper.isScrolling && !_hovered) {
            setState(() => _hovered = true);
          }
        },
        onExit: (_) {
          if (_hovered) setState(() => _hovered = false);
        },
        child: GestureDetector(
        onSecondaryTapDown: (d) => widget.onContextMenu(d.globalPosition),
        child: FlowTrackRowHighlight(
          active: widget.isCurrent,
          hovered: _hovered,
          showBottomHairline: true,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: widget.onPlay,
              hoverColor: Colors.transparent,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Row(
                children: [
                  SizedBox(
                    width: 34,
                    height: 34,
                    child: Center(
                      child: _hovered
                          ? IconButton(
                              style: IconButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                fixedSize: const Size.square(32),
                                minimumSize: const Size.square(32),
                                padding: EdgeInsets.zero,
                              ),
                              onPressed: widget.onPlayPause,
                              icon: Icon(
                                widget.isPlaying
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                size: 20,
                                color: widget.isCurrent ? cs.primary : cs.onSurface,
                              ),
                            )
                          : widget.isCurrent
                              ? Icon(
                                  widget.isPlaying
                                      ? Icons.graphic_eq_rounded
                                      : Icons.pause_rounded,
                                  size: 18,
                                  color: cs.primary,
                                )
                              : Text(
                                  '${widget.displayNumber}',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurfaceVariant,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: SizedBox.square(
                      dimension: 44,
                      child: t.artwork != null && t.artwork!.isNotEmpty
                          ? artImage(t.artwork!, size: 44)
                          : ColoredBox(
                              color: cs.surfaceContainerHigh,
                              child: Icon(
                                Icons.music_note_rounded,
                                size: 20,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          t.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight:
                                widget.isCurrent ? FontWeight.w800 : FontWeight.w600,
                            color: widget.isCurrent ? cs.primary : cs.onSurface,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            if (!kIsWeb)
                              TrackDownloadBadge(
                                track: t,
                                color: ink.withValues(alpha: 0.68),
                                progressColor: ink.withValues(alpha: 0.78),
                                size: 13.5,
                                progressSize: 13.0,
                                rightGap: 5.0,
                              ),
                            Expanded(
                              child: hasArtist
                                  ? Align(
                                      alignment: Alignment.centerLeft,
                                      child: MouseRegion(
                                        cursor: SystemMouseCursors.click,
                                        onEnter: (_) =>
                                            setState(() => _artistHovered = true),
                                        onExit: (_) =>
                                            setState(() => _artistHovered = false),
                                        child: GestureDetector(
                                          onTap: widget.onArtistTap,
                                          child: Text(
                                            t.artist,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              color: _artistHovered
                                                  ? cs.onSurface
                                                  : cs.onSurfaceVariant,
                                              decoration: _artistHovered
                                                  ? TextDecoration.underline
                                                  : TextDecoration.none,
                                            ),
                                          ),
                                        ),
                                      ),
                                    )
                                  : Text(
                                      tr('Неизвестный'),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        color: cs.onSurfaceVariant,
                                      ),
                                    ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  SizedBox(
                    width: 40,
                    child: AnimatedOpacity(
                      duration: const Duration(milliseconds: 120),
                      opacity: (widget.isLiked || _hovered) ? 1.0 : 0.0,
                      child: IconButton(
                        style: IconButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          fixedSize: const Size.square(34),
                          minimumSize: const Size.square(34),
                          padding: EdgeInsets.zero,
                        ),
                        tooltip: widget.isLiked
                            ? tr('Убрать из любимого')
                            : tr('В любимые'),
                        onPressed: widget.onToggleLike,
                        icon: Icon(
                          widget.isLiked
                              ? Icons.favorite_rounded
                              : Icons.favorite_border_rounded,
                          size: 18,
                          color: widget.isLiked
                              ? cs.primary
                              : cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 52,
                    child: Text(
                      durStr,
                      textAlign: TextAlign.right,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: widget.isCurrent
                            ? cs.primary
                            : cs.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  SizedBox(
                    width: 34,
                    child: Builder(
                      builder: (btnCtx) => IconButton(
                        style: IconButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          fixedSize: const Size.square(32),
                          minimumSize: const Size.square(32),
                          padding: EdgeInsets.zero,
                        ),
                        tooltip: tr('Ещё'),
                        onPressed: () {
                          final box = btnCtx.findRenderObject() as RenderBox?;
                          final pos = box != null
                              ? box.localToGlobal(Offset(0, box.size.height + 4))
                              : Offset.zero;
                          widget.onContextMenu(pos);
                        },
                        icon: Icon(
                          Icons.more_horiz_rounded,
                          size: 19,
                          color: cs.onSurfaceVariant.withValues(
                            alpha: _hovered ? 1.0 : 0.45,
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
      ),
    );
  }
}

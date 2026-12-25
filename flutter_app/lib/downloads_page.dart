import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;

import 'art.dart';
import 'artist_page.dart' show downloadsVersion, removeTrackDownload, showTrackMenu;
import 'audio.dart' show opaqueTrackMediaId;
import 'confirm_dialog.dart';
import 'desktop/desktop_theme_tokens.dart'
    show DesktopNavController, DesktopNavScope, DesktopNavTab;
import 'desktop/desktop_window_chrome.dart';
import 'flow_surface.dart'
    show FlowPlasmaTarget, FlowSurfaceCanvas, FlowSurfaceMode, FlowTrackRowHighlight;
import 'i18n.dart';
import 'library_page.dart' show playlistsVersion;
import 'main.dart' show audio;
import 'music_folder.dart';
import 'offline_manager.dart';
import 'poly_settings_controls.dart' show PolySettingsSwitch;
import 'settings_page.dart' show tick;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart' show PlaylistInfo, playlists, setSetting;
import 'theme.dart' show isFlowSurfacePreset;
import 'tile_order.dart' show TileOrder;

/// Virtual playlist ID used by `DesktopNavController.openPlaylist` so Desktop
/// opens «Скачанное» inline inside the center pane (keeping sidebar + player bar).
const String downloadsTileId = '__downloads__';

/// Scope for [AutoDownloadPlaque].
enum AutoDownloadPlaqueScope { favorites, playlists }

bool _isMobilePlatformForWifiGate() =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS);

/// Builds the dynamic subtitle for "Автоскачивание плейлистов" across Settings & Downloads.
String formatAutoDownloadPlaylistsSubtitle(List<PlaylistInfo> allPlaylists) {
  final mgr = OfflineManager.instance;
  if (mgr.autoOfflinePlaylists.value) {
    return tr('Все плейлисты · при добавлении');
  }
  final ids = mgr.autoOfflinePlaylistIds.value;
  if (ids.isEmpty) {
    return tr('Скачивать треки при добавлении в плейлист');
  }
  final matchedNames = <String>[
    for (final p in allPlaylists)
      if (ids.contains(p.id)) p.name,
  ];
  if (matchedNames.isNotEmpty && matchedNames.length <= 2) {
    return tr('Выбрано: {n}').replaceAll('{n}', matchedNames.join(', '));
  }
  final count = matchedNames.isNotEmpty ? matchedNames.length : ids.length;
  return tr('Выбрано плейлистов: {c}').replaceAll('{c}', '$count');
}

/// Builds the compact status badge text for the "Выбрать плейлисты" row (empty when none active).
String formatAutoDownloadPlaylistsBadge(List<PlaylistInfo> allPlaylists) {
  final mgr = OfflineManager.instance;
  if (mgr.autoOfflinePlaylists.value) {
    return tr('Все плейлисты');
  }
  final ids = mgr.autoOfflinePlaylistIds.value;
  if (ids.isEmpty) return '';
  final matchedCount = allPlaylists.isEmpty
      ? ids.length
      : allPlaylists.where((p) => ids.contains(p.id)).length;
  final count = matchedCount > 0 ? matchedCount : ids.length;
  return '$count';
}

/// Opens the responsive Playlist Auto-Download Picker:
/// - Crisp modal dialog on Desktop / wide layouts
/// - Sleek bottom sheet on Mobile
Future<void> showAutoDownloadPlaylistsPicker(BuildContext context) async {
  if (kIsWeb) return;
  final isDesktop = DesktopNavScope.peek(context) != null ||
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux ||
      defaultTargetPlatform == TargetPlatform.macOS ||
      MediaQuery.of(context).size.width >= 720;

  if (isDesktop) {
    await showDialog<void>(
      context: context,
      builder: (ctx) => const _AutoDownloadPlaylistsDialog(),
    );
    return;
  }

  final isFlow = isFlowSurfacePreset();
  final isDarkOuter = Theme.of(context).brightness == Brightness.dark;
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: isFlow
        ? (isDarkOuter ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
        : null,
    showDragHandle: true,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (ctx) => const _AutoDownloadPlaylistsPickerBody(isDialog: false),
  );
}

class _AutoDownloadPlaylistsDialog extends StatelessWidget {
  const _AutoDownloadPlaylistsDialog();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final isFlow = isFlowSurfacePreset();
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final bg = isFlow
        ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
        : cs.surfaceContainerHigh;
    final border = isFlow
        ? ink.withValues(alpha: isDark ? 0.18 : 0.16)
        : cs.outlineVariant.withValues(alpha: 0.55);

    return Dialog(
      backgroundColor: bg,
      surfaceTintColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: border, width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460, maxHeight: 580),
        child: const _AutoDownloadPlaylistsPickerBody(isDialog: true),
      ),
    );
  }
}

class _AutoDownloadPlaylistsPickerBody extends StatefulWidget {
  const _AutoDownloadPlaylistsPickerBody({required this.isDialog});

  final bool isDialog;

  @override
  State<_AutoDownloadPlaylistsPickerBody> createState() =>
      _AutoDownloadPlaylistsPickerBodyState();
}

class _AutoDownloadPlaylistsPickerBodyState
    extends State<_AutoDownloadPlaylistsPickerBody> {
  final TextEditingController _searchCtrl = TextEditingController();
  List<PlaylistInfo> _playlists = const [];
  bool _loading = true;
  String _query = '';

  @override
  void initState() {
    super.initState();
    playlistsVersion.addListener(_reload);
    _reload();
  }

  @override
  void dispose() {
    playlistsVersion.removeListener(_reload);
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    try {
      final list = await playlists();
      if (!mounted) return;
      setState(() {
        _playlists = list;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Widget _playlistThumb(
    PlaylistInfo p,
    ColorScheme cs,
    bool isFlow,
    bool isDark,
    Color ink,
  ) {
    final customCover = TileOrder.instance.playlistCover(p.id);
    String? art = (customCover != null && customCover.isNotEmpty) ? customCover : null;
    if (art == null) {
      for (final t in p.tracks) {
        if (t.artwork != null && t.artwork!.isNotEmpty) {
          art = t.artwork;
          break;
        }
      }
    }
    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isFlow
              ? ink.withValues(alpha: isDark ? 0.14 : 0.14)
              : cs.outlineVariant.withValues(alpha: 0.45),
          width: 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: art != null
          ? artImage(art, size: 40)
          : ColoredBox(
              color: isFlow
                  ? (isDark ? const Color(0xFF0E0E12) : const Color(0xFFE6E4DD))
                  : cs.surfaceContainerHighest,
              child: Icon(
                Icons.queue_music_rounded,
                size: 19,
                color: isFlow ? ink.withValues(alpha: 0.50) : cs.onSurfaceVariant,
              ),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final isFlow = isFlowSurfacePreset();
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    final cardBg = isFlow
        ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
        : cs.surfaceContainerHighest.withValues(alpha: isDark ? 0.34 : 0.50);
    final borderColor = isFlow
        ? ink.withValues(alpha: isDark ? 0.18 : 0.18)
        : cs.outlineVariant.withValues(alpha: 0.55);
    final dividerColor = isFlow
        ? ink.withValues(alpha: isDark ? 0.10 : 0.11)
        : cs.outlineVariant.withValues(alpha: 0.35);
    final titleColor = isFlow ? ink : cs.onSurface;
    final subtitleColor = isFlow ? inkSoft : cs.onSurfaceVariant;
    final priFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);

    final mgr = OfflineManager.instance;
    final allIds = [for (final p in _playlists) p.id];
    final qLower = _query.trim().toLowerCase();
    final shown = qLower.isEmpty
        ? _playlists
        : [
            for (final p in _playlists)
              if (p.name.toLowerCase().contains(qLower)) p,
          ];

    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: widget.isDialog
                ? 580
                : MediaQuery.of(context).size.height * 0.82,
          ),
          child: ListenableBuilder(
            listenable: Listenable.merge([
              mgr.autoOfflinePlaylists,
              mgr.autoOfflinePlaylistIds,
            ]),
            builder: (context, _) {
              final allOn = mgr.autoOfflinePlaylists.value;
              return Padding(
                padding: EdgeInsets.fromLTRB(
                  18,
                  widget.isDialog ? 18 : 4,
                  18,
                  widget.isDialog ? 16 : 18,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                tr('Автоскачивание плейлистов'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -0.3,
                                  color: titleColor,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                tr('Выберите все или отдельные плейлисты'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: subtitleColor,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (widget.isDialog)
                          IconButton(
                            tooltip: tr('Закрыть'),
                            onPressed: () => Navigator.of(context).pop(),
                            icon: Icon(
                              Icons.close_rounded,
                              size: 20,
                              color: subtitleColor,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    // Top toggle card: «Все плейлисты»
                    Container(
                      decoration: BoxDecoration(
                        color: cardBg,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: allOn
                              ? (isFlow
                                  ? ink.withValues(alpha: isDark ? 0.30 : 0.28)
                                  : cs.primary.withValues(alpha: 0.55))
                              : borderColor,
                          width: 1,
                        ),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: () {
                            tick();
                            unawaited(mgr.setAutoOfflinePlaylists(!allOn));
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 13,
                              vertical: 11,
                            ),
                            child: Row(
                              children: [
                                Container(
                                  width: 30,
                                  height: 30,
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(9),
                                    border: Border.all(
                                      color: isFlow
                                          ? ink.withValues(alpha: allOn ? 0.28 : 0.14)
                                          : cs.outlineVariant.withValues(alpha: 0.55),
                                      width: 1,
                                    ),
                                  ),
                                  alignment: Alignment.center,
                                  child: Icon(
                                    Icons.playlist_add_check_rounded,
                                    size: 16,
                                    color: isFlow
                                        ? (allOn ? ink : inkSoft)
                                        : (allOn ? cs.primary : cs.onSurfaceVariant),
                                  ),
                                ),
                                const SizedBox(width: 11),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        tr('Все плейлисты'),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13.4,
                                          fontWeight: FontWeight.w700,
                                          color: titleColor,
                                        ),
                                      ),
                                      const SizedBox(height: 1),
                                      Text(
                                        tr('Скачивать треки при добавлении в любой плейлист'),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11.2,
                                          color: subtitleColor,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                PolySettingsSwitch(
                                  key: const ValueKey('auto_dl_picker_all_switch'),
                                  value: allOn,
                                  onChanged: (v) {
                                    tick();
                                    unawaited(mgr.setAutoOfflinePlaylists(v));
                                  },
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (_playlists.length >= 6) ...[
                      const SizedBox(height: 10),
                      SizedBox(
                        height: 40,
                        child: TextField(
                          controller: _searchCtrl,
                          onChanged: (v) => setState(() => _query = v),
                          style: TextStyle(fontSize: 13.5, color: titleColor),
                          decoration: InputDecoration(
                            isDense: true,
                            hintText: tr('Поиск по плейлистам'),
                            hintStyle: TextStyle(
                              fontSize: 13.5,
                              color: subtitleColor,
                            ),
                            filled: true,
                            fillColor: isFlow
                                ? ink.withValues(alpha: isDark ? 0.045 : 0.045)
                                : cs.surfaceContainerHighest.withValues(alpha: 0.55),
                            prefixIcon: Icon(
                              Icons.search_rounded,
                              size: 18,
                              color: subtitleColor,
                            ),
                            suffixIcon: _query.isEmpty
                                ? null
                                : IconButton(
                                    tooltip: tr('Очистить'),
                                    iconSize: 16,
                                    onPressed: () {
                                      _searchCtrl.clear();
                                      setState(() => _query = '');
                                    },
                                    icon: Icon(
                                      Icons.close_rounded,
                                      color: subtitleColor,
                                    ),
                                  ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12),
                              borderSide: BorderSide(color: dividerColor, width: 1),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12),
                              borderSide: BorderSide(color: borderColor, width: 1.2),
                            ),
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    Flexible(
                      child: _loading
                          ? const Padding(
                              padding: EdgeInsets.symmetric(vertical: 28),
                              child: Center(
                                child: SizedBox(
                                  width: 24,
                                  height: 24,
                                  child: PolyLiquidLoader(strokeWidth: 2),
                                ),
                              ),
                            )
                          : _playlists.isEmpty
                              ? Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 16,
                                    vertical: 28,
                                  ),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.queue_music_rounded,
                                        size: 32,
                                        color: subtitleColor,
                                      ),
                                      const SizedBox(height: 8),
                                      Text(
                                        tr('Пока нет плейлистов'),
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          fontSize: 13.2,
                                          color: subtitleColor,
                                        ),
                                      ),
                                    ],
                                  ),
                                )
                              : shown.isEmpty
                                  ? Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 16,
                                        vertical: 24,
                                      ),
                                      child: Text(
                                        tr('Ничего не найдено'),
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          fontSize: 13.2,
                                          color: subtitleColor,
                                        ),
                                      ),
                                    )
                                  : Container(
                                      decoration: BoxDecoration(
                                        color: cardBg,
                                        borderRadius: BorderRadius.circular(14),
                                        border: Border.all(
                                          color: borderColor,
                                          width: 1,
                                        ),
                                      ),
                                      clipBehavior: Clip.antiAlias,
                                      child: Material(
                                        color: Colors.transparent,
                                        child: ListView.separated(
                                          shrinkWrap: true,
                                          padding: EdgeInsets.zero,
                                          itemCount: shown.length,
                                          separatorBuilder: (_, _) => Divider(
                                            height: 1,
                                            thickness: 1,
                                            color: dividerColor,
                                          ),
                                          itemBuilder: (context, index) {
                                            final p = shown[index];
                                            final enabled =
                                                mgr.isPlaylistAutoDownloadEnabled(
                                              p.id,
                                            );
                                            final trackCountText =
                                                '${p.tracks.length} ${plural(p.tracks.length, 'трек', 'трека', 'треков', 'track', 'tracks')}';
                                            void toggleItem(bool next) {
                                              tick();
                                              unawaited(
                                                mgr.setPlaylistAutoDownload(
                                                  p.id,
                                                  next,
                                                  allPlaylistIds: allIds,
                                                ),
                                              );
                                            }

                                            return InkWell(
                                              key: ValueKey('auto_dl_picker_row_${p.id}'),
                                              onTap: () => toggleItem(!enabled),
                                              child: Padding(
                                                padding: const EdgeInsets.symmetric(
                                                  horizontal: 12,
                                                  vertical: 9,
                                                ),
                                                child: Row(
                                                  children: [
                                                    _playlistThumb(
                                                      p,
                                                      cs,
                                                      isFlow,
                                                      isDark,
                                                      ink,
                                                    ),
                                                    const SizedBox(width: 11),
                                                    Expanded(
                                                      child: Column(
                                                        crossAxisAlignment:
                                                            CrossAxisAlignment.start,
                                                        mainAxisSize:
                                                            MainAxisSize.min,
                                                        children: [
                                                          Text(
                                                            p.name,
                                                            maxLines: 1,
                                                            overflow:
                                                                TextOverflow.ellipsis,
                                                            style: TextStyle(
                                                              fontSize: 13.2,
                                                              fontWeight:
                                                                  FontWeight.w600,
                                                              color: titleColor,
                                                            ),
                                                          ),
                                                          const SizedBox(height: 1),
                                                          Text(
                                                            trackCountText,
                                                            maxLines: 1,
                                                            overflow:
                                                                TextOverflow.ellipsis,
                                                            style: TextStyle(
                                                              fontSize: 11.2,
                                                              color: subtitleColor,
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                    const SizedBox(width: 8),
                                                    PolySettingsSwitch(
                                                      key: ValueKey(
                                                        'auto_dl_picker_item_${p.id}',
                                                      ),
                                                      value: enabled,
                                                      onChanged: toggleItem,
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            );
                                          },
                                        ),
                                      ),
                                    ),
                    ),
                    const SizedBox(height: 14),
                    SizedBox(
                      height: 42,
                      child: FilledButton(
                        style: isFlow
                            ? FilledButton.styleFrom(
                                backgroundColor: ink,
                                foregroundColor: priFg,
                                elevation: 0,
                                shape: const StadiumBorder(),
                              )
                            : FilledButton.styleFrom(
                                shape: const StadiumBorder(),
                              ),
                        onPressed: () {
                          tick();
                          Navigator.of(context).pop();
                        },
                        child: Text(
                          tr('Готово'),
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Sleek, compact hairline toggle bar («плашка») rendered inside «Любимое» and
/// Playlist views on both Mobile and Desktop. Adapts to Flow Matrix (pure OLED),
/// Flow Paper (warm paper), and legacy M3 themes.
class AutoDownloadPlaque extends StatelessWidget {
  const AutoDownloadPlaque({
    super.key,
    required this.scope,
    this.playlistId,
    this.playlistName,
    this.allPlaylistIds,
    this.compact = false,
  });

  final AutoDownloadPlaqueScope scope;
  final String? playlistId;
  final String? playlistName;
  final Iterable<String>? allPlaylistIds;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    if (kIsWeb) return const SizedBox.shrink();
    final mgr = OfflineManager.instance;
    final isFav = scope == AutoDownloadPlaqueScope.favorites;
    final cleanPlId = playlistId?.trim() ?? '';
    final isSinglePlaylist = !isFav && cleanPlId.isNotEmpty;
    final listenable = Listenable.merge([
      if (isFav) mgr.autoOfflineFavs else mgr.autoOfflinePlaylists,
      if (!isFav) mgr.autoOfflinePlaylistIds,
      mgr.autoOfflineWifiOnly,
      mgr.batch,
    ]);
    return ListenableBuilder(
      listenable: listenable,
      builder: (context, _) {
        final enabled = isFav
            ? mgr.autoOfflineFavs.value
            : (isSinglePlaylist
                ? mgr.isPlaylistAutoDownloadEnabled(cleanPlId)
                : mgr.autoOfflinePlaylists.value);
        final wifiOnly =
            mgr.autoOfflineWifiOnly.value && _isMobilePlatformForWifiGate();
        final activeBatch = mgr.batch.value;
        final expectedTargetId = isFav ? '__auto_fav__' : '__auto_playlists__';
        final syncing = activeBatch != null &&
            activeBatch.targetId == expectedTargetId &&
            (!isSinglePlaylist || enabled);

        final theme = Theme.of(context);
        final cs = theme.colorScheme;
        final isDark = theme.brightness == Brightness.dark;
        final isFlow = isFlowSurfacePreset();
        final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
        final inkSoft = ink.withValues(alpha: isDark ? 0.54 : 0.60);
        final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
        final surface = isFlow
            ? (enabled
                ? Color.alphaBlend(
                    ink.withValues(alpha: isDark ? 0.045 : 0.035),
                    flowBg,
                  )
                : flowBg)
            : cs.surfaceContainerHighest.withValues(alpha: isDark ? 0.34 : 0.50);
        final borderColor = isFlow
            ? ink.withValues(alpha: enabled ? (isDark ? 0.26 : 0.24) : (isDark ? 0.14 : 0.14))
            : cs.outlineVariant.withValues(alpha: enabled ? 0.72 : 0.45);
        final titleColor = isFlow ? ink : cs.onSurface;
        final subtitleColor = isFlow ? inkSoft : cs.onSurfaceVariant;
        final accentIconColor = isFlow
            ? (enabled ? ink : inkSoft)
            : (enabled ? cs.primary : cs.onSurfaceVariant);

        final titleText = isFav
            ? tr('Автоскачивание Любимого')
            : (isSinglePlaylist
                ? tr('Автоскачивание этого плейлиста')
                : tr('Автоскачивание плейлистов'));
        final baseSub = isFav
            ? tr('Скачивать треки при добавлении в Любимое')
            : (isSinglePlaylist
                ? tr('Скачивать треки при добавлении в этот плейлист')
                : tr('Скачивать треки при добавлении в плейлист'));
        final subtitleText = syncing
            ? '${tr('Скачиваю…')} ${activeBatch.done}/${activeBatch.total}'
            : (wifiOnly ? '$baseSub · Wi-Fi' : baseSub);

        void toggle(bool next) {
          tick();
          if (isFav) {
            unawaited(mgr.setAutoOfflineFavs(next));
          } else if (isSinglePlaylist) {
            unawaited(
              mgr.setPlaylistAutoDownload(
                cleanPlId,
                next,
                allPlaylistIds: allPlaylistIds,
              ),
            );
          } else {
            unawaited(mgr.setAutoOfflinePlaylists(next));
          }
        }

        return Material(
          key: ValueKey(
            isFav ? 'auto_download_plaque_favorites' : 'auto_download_plaque_playlists',
          ),
          color: surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: borderColor, width: 1),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => toggle(!enabled),
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: compact ? 11 : 13,
                vertical: compact ? 7.5 : 9,
              ),
              child: Row(
                children: [
                  Container(
                    width: compact ? 26 : 28,
                    height: compact ? 26 : 28,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: isFlow
                            ? ink.withValues(alpha: enabled ? 0.24 : 0.14)
                            : cs.outlineVariant.withValues(alpha: 0.55),
                        width: 1,
                      ),
                    ),
                    alignment: Alignment.center,
                    child: syncing
                        ? SizedBox(
                            width: 13,
                            height: 13,
                            child: PolyLiquidLoader(strokeWidth: 1.8),
                          )
                        : Icon(
                            enabled
                                ? Icons.download_done_rounded
                                : Icons.download_for_offline_outlined,
                            size: compact ? 14.5 : 15.5,
                            color: accentIconColor,
                          ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          titleText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: compact ? 12.2 : 12.6,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.1,
                            color: titleColor,
                          ),
                        ),
                        const SizedBox(height: 1),
                        Text(
                          subtitleText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: compact ? 10.8 : 11.2,
                            color: subtitleColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  PolySettingsSwitch(
                    key: ValueKey(
                      isFav
                          ? 'auto_download_switch_favorites'
                          : 'auto_download_switch_playlists',
                    ),
                    value: enabled,
                    onChanged: toggle,
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Unified hairline auto-download control card for Downloads screens (Desktop & Mobile).
/// Exposes Favorites, Playlists (with per-playlist picker sub-row), and
/// (on Mobile when either is active) Wi-Fi-only switches.
class AutoDownloadControlPanel extends StatefulWidget {
  const AutoDownloadControlPanel({super.key});

  @override
  State<AutoDownloadControlPanel> createState() =>
      _AutoDownloadControlPanelState();
}

class _AutoDownloadControlPanelState extends State<AutoDownloadControlPanel> {
  List<PlaylistInfo> _playlists = const [];

  @override
  void initState() {
    super.initState();
    playlistsVersion.addListener(_reloadPlaylists);
    _reloadPlaylists();
  }

  @override
  void dispose() {
    playlistsVersion.removeListener(_reloadPlaylists);
    super.dispose();
  }

  Future<void> _reloadPlaylists() async {
    if (kIsWeb) return;
    try {
      final list = await playlists();
      if (mounted) setState(() => _playlists = list);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb) return const SizedBox.shrink();
    final mgr = OfflineManager.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([
        mgr.autoOfflineFavs,
        mgr.autoOfflinePlaylists,
        mgr.autoOfflinePlaylistIds,
        mgr.autoOfflineWifiOnly,
      ]),
      builder: (context, _) {
        final favOn = mgr.autoOfflineFavs.value;
        final plAnyOn = mgr.hasAnyPlaylistAutoDownload;
        final wifiOnly = mgr.autoOfflineWifiOnly.value;
        final showWifiRow = _isMobilePlatformForWifiGate() && (favOn || plAnyOn);
        final plSubtitle = formatAutoDownloadPlaylistsSubtitle(_playlists);
        final plBadge = formatAutoDownloadPlaylistsBadge(_playlists);

        final theme = Theme.of(context);
        final cs = theme.colorScheme;
        final isDark = theme.brightness == Brightness.dark;
        final isFlow = isFlowSurfacePreset();
        final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
        final inkSoft = ink.withValues(alpha: isDark ? 0.56 : 0.60);
        final flowSurface =
            isDark ? const Color(0xFF0A0B0E) : const Color(0xFFECEAE3);
        final borderColor = isFlow
            ? ink.withValues(alpha: isDark ? 0.12 : 0.12)
            : cs.outlineVariant.withValues(alpha: 0.55);
        final dividerColor = isFlow
            ? ink.withValues(alpha: isDark ? 0.08 : 0.09)
            : cs.outlineVariant.withValues(alpha: 0.35);
        final titleColor = isFlow ? ink : cs.onSurface;
        final subtitleColor = isFlow ? inkSoft : cs.onSurfaceVariant;

        Widget buildRow({
          required Key switchKey,
          required IconData icon,
          required String title,
          required String subtitle,
          required bool value,
          required ValueChanged<bool> onChanged,
        }) {
          return InkWell(
            onTap: () {
              tick();
              onChanged(!value);
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
              child: Row(
                children: [
                  Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: isFlow
                            ? ink.withValues(alpha: value ? 0.24 : 0.14)
                            : cs.outlineVariant.withValues(alpha: 0.55),
                        width: 1,
                      ),
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      icon,
                      size: 15,
                      color: isFlow
                          ? (value ? ink : inkSoft)
                          : (value ? cs.primary : cs.onSurfaceVariant),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.6,
                            fontWeight: FontWeight.w700,
                            color: titleColor,
                          ),
                        ),
                        const SizedBox(height: 1),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: subtitleColor),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  PolySettingsSwitch(
                    key: switchKey,
                    value: value,
                    onChanged: (v) {
                      tick();
                      onChanged(v);
                    },
                  ),
                ],
              ),
            ),
          );
        }

        return Container(
          key: const ValueKey('auto_download_control_panel'),
          decoration: BoxDecoration(
            color: isFlow
                ? flowSurface
                : cs.surfaceContainerHighest.withValues(alpha: isDark ? 0.32 : 0.48),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: borderColor, width: 1),
          ),
          clipBehavior: Clip.antiAlias,
          child: Material(
            color: Colors.transparent,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                buildRow(
                  switchKey: const ValueKey('auto_download_panel_fav_switch'),
                  icon: favOn
                      ? Icons.favorite_rounded
                      : Icons.favorite_border_rounded,
                  title: tr('Автоскачивание Любимого'),
                  subtitle: tr('Скачивать треки при добавлении в Любимое'),
                  value: favOn,
                  onChanged: (v) => unawaited(mgr.setAutoOfflineFavs(v)),
                ),
                Divider(height: 1, thickness: 1, color: dividerColor),
                buildRow(
                  switchKey: const ValueKey('auto_download_panel_playlists_switch'),
                  icon: Icons.playlist_add_check_rounded,
                  title: tr('Автоскачивание плейлистов'),
                  subtitle: plSubtitle,
                  value: plAnyOn,
                  onChanged: (v) => unawaited(mgr.setAutoOfflinePlaylists(v)),
                ),
                Divider(height: 1, thickness: 1, color: dividerColor),
                InkWell(
                  key: const ValueKey('auto_download_panel_pick_playlists'),
                  onTap: () {
                    tick();
                    unawaited(showAutoDownloadPlaylistsPicker(context));
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9.5),
                    child: Row(
                      children: [
                        Container(
                          width: 28,
                          height: 28,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: isFlow
                                  ? ink.withValues(alpha: plAnyOn ? 0.22 : 0.14)
                                  : cs.outlineVariant.withValues(alpha: 0.55),
                              width: 1,
                            ),
                          ),
                          alignment: Alignment.center,
                          child: Icon(
                            Icons.checklist_rounded,
                            size: 15,
                            color: isFlow
                                ? (plAnyOn ? ink : inkSoft)
                                : (plAnyOn ? cs.primary : cs.onSurfaceVariant),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            tr('Выбрать плейлисты'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.4,
                              fontWeight: FontWeight.w600,
                              color: titleColor,
                            ),
                          ),
                        ),
                        if (plBadge.isNotEmpty) ...[
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2.5,
                            ),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: isFlow
                                    ? ink.withValues(alpha: 0.22)
                                    : cs.outlineVariant.withValues(alpha: 0.65),
                                width: 1,
                              ),
                              color: isFlow
                                  ? ink.withValues(alpha: isDark ? 0.06 : 0.05)
                                  : cs.primaryContainer.withValues(alpha: 0.55),
                            ),
                            child: Text(
                              plBadge,
                              style: TextStyle(
                                fontSize: 10.6,
                                fontWeight: FontWeight.w700,
                                color: isFlow ? ink : cs.onPrimaryContainer,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 4),
                        Icon(
                          Icons.chevron_right_rounded,
                          size: 18,
                          color: subtitleColor,
                        ),
                      ],
                    ),
                  ),
                ),
                AnimatedSize(
                  duration: const Duration(milliseconds: 180),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.topCenter,
                  child: !showWifiRow
                      ? const SizedBox.shrink()
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Divider(height: 1, thickness: 1, color: dividerColor),
                            buildRow(
                              switchKey:
                                  const ValueKey('auto_download_panel_wifi_switch'),
                              icon: Icons.wifi_rounded,
                              title: tr('Только по Wi-Fi'),
                              subtitle: tr(
                                'Скачивать автоматически только при подключении к Wi-Fi',
                              ),
                              value: wifiOnly,
                              onChanged: (v) =>
                                  unawaited(mgr.setAutoOfflineWifiOnly(v)),
                            ),
                          ],
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

String _fmtTrackDur(double sec) {
  final s = sec.round();
  if (s <= 0) return '';
  final m = s ~/ 60;
  final rem = s % 60;
  return '$m:${rem.toString().padLeft(2, '0')}';
}

String _fmtBytesMb(int bytes) {
  final mb = bytes / (1024 * 1024);
  return '${decimal(mb, mb < 10 ? 1 : 0)} ${tr('МБ')}';
}

Widget _trackCoverThumb(
  Track t,
  ColorScheme cs, {
  double size = 44,
  double radius = 10,
  bool isFlow = false,
  bool isDark = true,
}) {
  final flowSurface =
      isDark ? const Color(0xFF0A0B0E) : const Color(0xFFECEAE3);
  final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
  final thumb = ClipRRect(
    borderRadius: BorderRadius.circular(radius),
    child: SizedBox.square(
      dimension: size,
      child: (t.artwork != null && t.artwork!.isNotEmpty)
          ? artImage(t.artwork!, size: size)
          : ColoredBox(
              color: isFlow ? flowSurface : cs.surfaceContainerHighest,
              child: Icon(
                Icons.music_note_rounded,
                color: isFlow
                    ? flowInk.withValues(alpha: isDark ? 0.42 : 0.48)
                    : cs.onSurfaceVariant,
                size: size * 0.46,
              ),
            ),
    ),
  );
  if (!isFlow) return thumb;
  return Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(radius),
      border: Border.all(
        color: flowInk.withValues(alpha: isDark ? 0.10 : 0.11),
        width: 1,
      ),
    ),
    clipBehavior: Clip.antiAlias,
    child: thumb,
  );
}

String _downloadsEyebrow(String formatsSummary) {
  final fmt = formatsSummary.toUpperCase();
  return tr('ОФЛАЙН-МЕДИАТЕКА · ФОРМАТ {fmt}').replaceAll('{fmt}', fmt);
}

String _clearCacheLabel() => tr('Очистить кеш');

class _FlowFolderLink extends StatefulWidget {
  const _FlowFolderLink({
    required this.path,
    required this.onTap,
    required this.ink,
    required this.inkSoft,
  });

  final String path;
  final VoidCallback? onTap;
  final Color ink;
  final Color inkSoft;

  @override
  State<_FlowFolderLink> createState() => _FlowFolderLinkState();
}

class _FlowFolderLinkState extends State<_FlowFolderLink> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final fg = _hovered && enabled ? widget.ink : widget.inkSoft;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  widget.path,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.2,
                    fontWeight: FontWeight.w500,
                    color: fg,
                    decoration: _hovered && enabled
                        ? TextDecoration.underline
                        : TextDecoration.none,
                    decorationColor: fg.withValues(alpha: 0.72),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.north_east_rounded,
                size: 12.5,
                color: fg.withValues(alpha: 0.85),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FlowTextActionLink extends StatefulWidget {
  const _FlowTextActionLink({
    super.key,
    required this.label,
    required this.onTap,
    required this.ink,
    required this.inkSoft,
  });

  final String label;
  final VoidCallback onTap;
  final Color ink;
  final Color inkSoft;

  @override
  State<_FlowTextActionLink> createState() => _FlowTextActionLinkState();
}

class _FlowTextActionLinkState extends State<_FlowTextActionLink> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final fg = _hovered ? widget.ink : widget.inkSoft;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Text(
            widget.label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: fg,
              decoration:
                  _hovered ? TextDecoration.underline : TextDecoration.none,
              decorationColor: fg.withValues(alpha: 0.72),
            ),
          ),
        ),
      ),
    );
  }
}

class _FlowPrimaryPillButton extends StatefulWidget {
  const _FlowPrimaryPillButton({
    super.key,
    required this.label,
    required this.icon,
    required this.onTap,
    required this.isDark,
  });

  final String label;
  final IconData icon;
  final VoidCallback? onTap;
  final bool isDark;

  @override
  State<_FlowPrimaryPillButton> createState() => _FlowPrimaryPillButtonState();
}

class _FlowPrimaryPillButtonState extends State<_FlowPrimaryPillButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final bg = widget.isDark
        ? (_hovered ? const Color(0xFFEBEBF0) : const Color(0xFFFFFFFF))
        : (_hovered ? const Color(0xFF232328) : const Color(0xFF141416));
    final fg =
        widget.isDark ? const Color(0xFF000000) : const Color(0xFFFFFFFF);
    return MouseRegion(
      cursor: widget.onTap != null
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: Opacity(
        opacity: widget.onTap == null ? 0.38 : 1.0,
        child: Material(
          color: bg,
          borderRadius: BorderRadius.circular(999),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: widget.onTap,
            child: SizedBox(
              height: 36,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(widget.icon, size: 18, color: fg),
                    const SizedBox(width: 6),
                    Text(
                      widget.label,
                      style: TextStyle(
                        fontSize: 12.8,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.1,
                        color: fg,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FlowGhostIconButton extends StatefulWidget {
  const _FlowGhostIconButton({
    super.key,
    required this.tooltip,
    required this.onTap,
    required this.isDark,
    this.icon,
    this.child,
    this.size = 36,
    this.iconSize = 17.5,
  });

  final String tooltip;
  final VoidCallback? onTap;
  final bool isDark;
  final IconData? icon;
  final Widget? child;
  final double size;
  final double iconSize;

  @override
  State<_FlowGhostIconButton> createState() => _FlowGhostIconButtonState();
}

class _FlowGhostIconButtonState extends State<_FlowGhostIconButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final ink =
        widget.isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final enabled = widget.onTap != null;
    final fill = _hovered && enabled
        ? ink.withValues(alpha: widget.isDark ? 0.10 : 0.08)
        : Colors.transparent;
    final border = ink.withValues(
      alpha: _hovered && enabled
          ? (widget.isDark ? 0.30 : 0.28)
          : (widget.isDark ? 0.18 : 0.16),
    );
    final fg = enabled ? ink : ink.withValues(alpha: 0.38);

    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) {
          if (!_hovered) setState(() => _hovered = true);
        },
        onExit: (_) {
          if (_hovered) setState(() => _hovered = false);
        },
        child: Material(
          color: fill,
          shape: CircleBorder(side: BorderSide(color: border, width: 1)),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: widget.onTap,
            child: SizedBox.square(
              dimension: widget.size,
              child: Center(
                child: widget.child ??
                    Icon(widget.icon, size: widget.iconSize, color: fg),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FlowStorageMeter extends StatelessWidget {
  const _FlowStorageMeter({
    required this.isDark,
    required this.dlMb,
    required this.cacheMb,
    required this.dlFrac,
    required this.cacheFrac,
    required this.formatsSummary,
    required this.onClearCache,
    this.batch,
  });

  final bool isDark;
  final double dlMb;
  final double cacheMb;
  final double dlFrac;
  final double cacheFrac;
  final String formatsSummary;
  final VoidCallback onClearCache;
  final BatchDownloadState? batch;

  @override
  Widget build(BuildContext context) {
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final inkSoft = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    final inkMute = ink.withValues(alpha: isDark ? 0.40 : 0.46);
    final trackColor = ink.withValues(alpha: 0.08);
    final dlColor = ink;
    final cacheColor = ink.withValues(alpha: isDark ? 0.34 : 0.28);
    final hairline = ink.withValues(alpha: isDark ? 0.10 : 0.11);
    final showBatch =
        batch != null && batch!.targetId == '__redownload_all__';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          key: const ValueKey('flow_storage_bar_track'),
          height: 4,
          decoration: BoxDecoration(
            color: trackColor,
            borderRadius: BorderRadius.circular(999),
          ),
          clipBehavior: Clip.antiAlias,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (dlFrac > 0)
                Expanded(
                  flex: (dlFrac * 1000).round().clamp(1, 1000),
                  child: ColoredBox(
                    key: const ValueKey('flow_storage_bar_dl_segment'),
                    color: dlColor,
                  ),
                ),
              if (cacheFrac > 0)
                Expanded(
                  flex: (cacheFrac * 1000).round().clamp(1, 1000),
                  child: ColoredBox(
                    key: const ValueKey('flow_storage_bar_cache_segment'),
                    color: cacheColor,
                  ),
                ),
              if (1.0 - dlFrac - cacheFrac > 0.002)
                Expanded(
                  flex: ((1.0 - dlFrac - cacheFrac) * 1000)
                      .round()
                      .clamp(1, 1000),
                  child: const SizedBox.shrink(),
                ),
            ],
          ),
        ),
        const SizedBox(height: 9),
        Wrap(
          spacing: 14,
          runSpacing: 6,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Wrap(
              spacing: 16,
              runSpacing: 4,
              children: [
                _StorageDotLabel(
                  color: dlColor,
                  label:
                      '${tr('Скачано')}: ${decimal(dlMb, dlMb < 10 ? 1 : 0)} ${tr('МБ')}',
                  isFlow: true,
                  isDark: isDark,
                ),
                _StorageDotLabel(
                  color: cacheColor,
                  label:
                      '${tr('Кеш')}: ${decimal(cacheMb, cacheMb < 10 ? 1 : 0)} ${tr('МБ')}',
                  isFlow: true,
                  isDark: isDark,
                ),
              ],
            ),
            if (cacheMb > 0)
              _FlowTextActionLink(
                key: const ValueKey('flow_downloads_clear_cache'),
                label: _clearCacheLabel(),
                onTap: onClearCache,
                ink: ink,
                inkSoft: inkSoft,
              )
            else
              Text(
                '${tr('Формат')}: $formatsSummary',
                style: TextStyle(
                  fontSize: 11.5,
                  color: inkMute,
                  fontWeight: FontWeight.w500,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
          ],
        ),
        if (showBatch) ...[
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Text(
                  '${tr('Перекачиваю…')} ${batch!.done}/${batch!.total}',
                  style: TextStyle(
                    fontSize: 11.8,
                    color: ink,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              const SizedBox(
                width: 16,
                height: 16,
                child: PolyLiquidLoader(size: 16),
              ),
            ],
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              value: batch!.progress,
              minHeight: 4,
              backgroundColor: trackColor,
              valueColor: AlwaysStoppedAnimation<Color>(ink),
            ),
          ),
        ],
        const SizedBox(height: 16),
        Divider(height: 1, thickness: 1, color: hairline),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Desktop Variant 2: «Storage Deck + Форматы» (inline inside DesktopShell pane)
// ─────────────────────────────────────────────────────────────────────────────

class DesktopDownloadsView extends StatefulWidget {
  const DesktopDownloadsView({super.key, this.nav});

  final DesktopNavController? nav;

  @override
  State<DesktopDownloadsView> createState() => _DesktopDownloadsViewState();
}

class _DesktopDownloadsViewState extends State<DesktopDownloadsView> {
  List<Track> _tracks = const [];
  Map<String, ({String format, int bytes})> _meta = const {};
  bool _loading = true;
  bool _syncingFolder = false;
  int _dlCount = 0;
  double _dlMb = 0.0;
  double _cacheMb = 0.0;
  String _folderPath = 'Music/Poly Music';
  final Set<String> _redownloadingKeys = <String>{};

  StreamSubscription<MediaItem?>? _mediaSub;
  String? _playingUrl;

  @override
  void initState() {
    super.initState();
    downloadsVersion.addListener(_reload);
    widget.nav?.addListener(_onNavChanged);
    _bindAudio();
    _loadPath();
    _reload();
  }

  void _bindAudio() {
    try {
      _playingUrl = audio.mediaItem.valueOrNull?.id;
      _mediaSub = audio.mediaItem.listen((item) {
        if (!mounted) return;
        final next = item?.id;
        if (next != _playingUrl) setState(() => _playingUrl = next);
      });
    } catch (_) {}
  }

  void _onNavChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    downloadsVersion.removeListener(_reload);
    widget.nav?.removeListener(_onNavChanged);
    _mediaSub?.cancel();
    super.dispose();
  }

  Future<void> _loadPath() async {
    final p = await getMusicFolderDisplayPath();
    if (mounted) setState(() => _folderPath = p);
  }

  Future<void> _reload() async {
    try {
      final results = await Future.wait<dynamic>([
        OfflineManager.instance.getDownloadedTracks(),
        downloadsSize(),
        cacheSize(),
      ]);
      final list = results[0] as List<Track>;
      final (dn, dmb) = results[1] as (int, double);
      final (_, cmb) = results[2] as (int, double);
      final meta = await inspectOfflineTracksMeta(list);
      if (!mounted) return;
      setState(() {
        _tracks = list;
        _meta = meta;
        _dlCount = list.isNotEmpty ? list.length : dn;
        _dlMb = dmb;
        _cacheMb = cmb;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _openFolder() async {
    if (_syncingFolder) return;
    setState(() => _syncingFolder = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final opened = await openMusicFolder(_tracks);
      if (mounted && opened != null) {
        messenger.showSnackBar(
          SnackBar(content: Text(tr('Открыта папка: {p}').replaceAll('{p}', opened))),
        );
      }
    } finally {
      if (mounted) setState(() => _syncingFolder = false);
    }
  }

  Future<void> _redownloadOne(Track t) async {
    final key = '${t.source}:${t.id}';
    if (!_redownloadingKeys.add(key)) return;
    setState(() {});
    try {
      await OfflineManager.instance.redownloadTrack(context, t);
    } finally {
      _redownloadingKeys.remove(key);
      if (mounted) setState(() {});
    }
  }

  Future<void> _removeOne(Track t) async {
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Удалить загрузку?'),
      message: tr('Трек «{t}» останется в медиатеке, но без интернета играть не будет.')
          .replaceAll('{t}', t.title),
    )) {
      return;
    }
    try {
      await removeTrackDownload(t);
    } catch (_) {
    } finally {
      downloadsVersion.value++;
    }
  }

  Future<void> _clearAll() async {
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Удалить все скачанные треки?'),
      message: tr('Треки останутся в любимом и плейлистах, но без интернета играть не будут.'),
    )) {
      return;
    }
    try {
      await clearDownloads();
    } catch (_) {}
    try {
      await clearOfflineIndex();
    } catch (_) {}
    try {
      await clearMusicFolder();
    } catch (_) {}
    try {
      await setSetting(key: 'flutter_downloads_v1', value: '');
    } catch (_) {}
    OfflineManager.instance.resetForAccountSwitch();
    downloadsVersion.value++;
  }

  Future<void> _clearCache() async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Очистить кеш?'),
      message: tr('Сохранённые в кеше прослушанные треки будут удалены с устройства.'),
    )) {
      return;
    }
    try {
      await clearCache();
    } catch (_) {}
    await _reload();
    if (mounted) {
      messenger?.showSnackBar(SnackBar(content: Text(tr('Кеш очищен'))));
    }
  }

  String _formatsSummary() {
    final fmts = <String>{
      for (final m in _meta.values) m.format,
    }.toList()
      ..sort();
    if (fmts.isEmpty) return 'M4A / MP3';
    return fmts.join(' / ');
  }

  Widget _buildFlowDesktopDownloads(
    BuildContext context, {
    required List<Track> filtered,
    required double dlFrac,
    required double cacheFrac,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final inkSoft = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    final inkMute = ink.withValues(alpha: isDark ? 0.40 : 0.46);
    final hairline = ink.withValues(alpha: isDark ? 0.12 : 0.12);
    final formats = _formatsSummary();
    final trackCountLabel =
        '$_dlCount ${plural(_dlCount, 'трек', 'трека', 'треков', 'track', 'tracks')}';

    return LayoutBuilder(
      builder: (context, constraints) {
        final compactHeader = constraints.maxWidth < 680;
        final hPad = compactHeader ? 22.0 : 34.0;

        return CustomScrollView(
          slivers: [
            SliverPadding(
              padding: EdgeInsets.fromLTRB(hPad, 14, hPad, 16),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (widget.nav != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 14),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(999),
                            hoverColor: ink.withValues(alpha: 0.06),
                            onTap: () {
                              tick();
                              widget.nav!.selectTab(DesktopNavTab.library);
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 5,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.arrow_back_rounded,
                                    size: 16,
                                    color: inkSoft,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    tr('Медиатека'),
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      color: inkSoft,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),

                    // Unboxed Editorial Flow Header (Matrix #000000 / Paper #F4F3EE)
                    Wrap(
                      key: const ValueKey('flow_desktop_downloads_header'),
                      spacing: 16,
                      runSpacing: 14,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.end,
                      children: [
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: compactHeader
                                ? constraints.maxWidth - hPad * 2
                                : (constraints.maxWidth - hPad * 2 - 260)
                                    .clamp(240.0, 760.0),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                _downloadsEyebrow(formats),
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 1.45,
                                  color: inkMute,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 5),
                              Wrap(
                                spacing: 10,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.end,
                                children: [
                                  Text(
                                    tr('Скачанное'),
                                    style: TextStyle(
                                      fontSize: compactHeader ? 26 : 32,
                                      fontWeight: FontWeight.w800,
                                      letterSpacing: -1.0,
                                      height: 1.06,
                                      color: ink,
                                    ),
                                  ),
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 3),
                                    child: Text(
                                      trackCountLabel,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                        color: inkSoft,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              _FlowFolderLink(
                                path: _folderPath,
                                onTap: _syncingFolder ? null : _openFolder,
                                ink: ink,
                                inkSoft: inkSoft,
                              ),
                            ],
                          ),
                        ),
                        ValueListenableBuilder<BatchDownloadState?>(
                          valueListenable: OfflineManager.instance.batch,
                          builder: (_, batch, _) {
                            final running = batch != null &&
                                batch.targetId == '__redownload_all__';
                            return Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                if (_tracks.isNotEmpty) ...[
                                  _FlowPrimaryPillButton(
                                    key: const ValueKey(
                                      'flow_downloads_play_btn',
                                    ),
                                    label: tr('Слушать'),
                                    icon: Icons.play_arrow_rounded,
                                    isDark: isDark,
                                    onTap: () {
                                      tick();
                                      audio.playList(_tracks, 0, shuffle: false);
                                    },
                                  ),
                                  _FlowGhostIconButton(
                                    key: const ValueKey(
                                      'flow_downloads_shuffle_btn',
                                    ),
                                    tooltip: tr('Перемешать'),
                                    icon: Icons.shuffle_rounded,
                                    isDark: isDark,
                                    onTap: () {
                                      tick();
                                      audio.playList(_tracks, 0, shuffle: true);
                                    },
                                  ),
                                ],
                                _FlowGhostIconButton(
                                  key: const ValueKey(
                                    'flow_downloads_folder_btn',
                                  ),
                                  tooltip: tr('Открыть папку'),
                                  isDark: isDark,
                                  onTap: _syncingFolder ? null : _openFolder,
                                  icon: _syncingFolder
                                      ? null
                                      : Icons.folder_open_rounded,
                                  child: _syncingFolder
                                      ? const SizedBox(
                                          width: 15,
                                          height: 15,
                                          child: PolyLiquidLoader(
                                            strokeWidth: 2,
                                          ),
                                        )
                                      : null,
                                ),
                                if (_tracks.isNotEmpty) ...[
                                  _FlowGhostIconButton(
                                    key: const ValueKey(
                                      'flow_downloads_redownload_btn',
                                    ),
                                    tooltip: running
                                        ? '${tr('Отмена')} (${batch.done}/${batch.total})'
                                        : tr('Перекачать всё'),
                                    icon: running
                                        ? Icons.close_rounded
                                        : Icons.refresh_rounded,
                                    isDark: isDark,
                                    onTap: running
                                        ? () => OfflineManager.instance
                                            .cancelBatch()
                                        : () => OfflineManager.instance
                                            .redownloadAll(context),
                                  ),
                                  _FlowGhostIconButton(
                                    key: const ValueKey(
                                      'flow_downloads_clear_btn',
                                    ),
                                    tooltip: tr('Удалить всё'),
                                    icon: Icons.delete_outline_rounded,
                                    isDark: isDark,
                                    onTap: _clearAll,
                                  ),
                                ],
                              ],
                            );
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 18),

                    // Sleek 4px Monochrome Storage Bar + Tabular Legend + 1px Hairline Divider
                    ValueListenableBuilder<BatchDownloadState?>(
                      valueListenable: OfflineManager.instance.batch,
                      builder: (_, batch, _) => _FlowStorageMeter(
                        isDark: isDark,
                        dlMb: _dlMb,
                        cacheMb: _cacheMb,
                        dlFrac: dlFrac,
                        cacheFrac: cacheFrac,
                        formatsSummary: formats,
                        onClearCache: _clearCache,
                        batch: batch,
                      ),
                    ),
                    if (!kIsWeb) ...[
                      const SizedBox(height: 14),
                      const AutoDownloadControlPanel(),
                    ],
                  ],
                ),
              ),
            ),

            if (_loading)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: SizedBox.square(
                    dimension: 34,
                    child: PolyLiquidLoader(size: 34),
                  ),
                ),
              )
            else if (filtered.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(28),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 52,
                          height: 52,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(color: hairline, width: 1),
                          ),
                          alignment: Alignment.center,
                          child: Icon(
                            _tracks.isEmpty
                                ? Icons.download_for_offline_outlined
                                : Icons.search_off_rounded,
                            size: 24,
                            color: inkMute,
                          ),
                        ),
                        const SizedBox(height: 14),
                        Text(
                          _tracks.isEmpty
                              ? tr('Пока нет скачанных треков')
                              : tr('Ничего не найдено'),
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.25,
                            color: ink,
                          ),
                        ),
                        if (_tracks.isEmpty) ...[
                          const SizedBox(height: 6),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 420),
                            child: Text(
                              tr('Нажми «Скачать» в меню любого трека или плейлиста — файлы появятся здесь и в папке Music/Poly Music'),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12.4,
                                height: 1.45,
                                color: inkSoft,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 28),
                sliver: SliverList.builder(
                  itemCount: filtered.length,
                  itemBuilder: (context, i) {
                    final t = filtered[i];
                    final key = '${t.source}:${t.id}';
                    final meta = _meta[key];
                    final active = _playingUrl != null &&
                        (_playingUrl == opaqueTrackMediaId(t) ||
                            (t.url.isNotEmpty && _playingUrl == t.url));
                    final busy = _redownloadingKeys.contains(key);
                    return _DesktopDownloadTrackRow(
                      index: i,
                      track: t,
                      meta: meta,
                      active: active,
                      busy: busy,
                      isFlow: true,
                      showBottomHairline: i < filtered.length - 1,
                      onPlay: () => audio.playList(filtered, i, shuffle: false),
                      onRedownload: () => _redownloadOne(t),
                      onRemove: () => _removeOne(t),
                    );
                  },
                ),
              ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ts = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final rawQ = widget.nav?.searchQuery.trim() ?? '';
    final q = rawQ.toLowerCase();
    final filtered = q.isEmpty
        ? _tracks
        : [
            for (final t in _tracks)
              if (t.title.toLowerCase().contains(q) || t.artist.toLowerCase().contains(q)) t,
          ];

    final totalUsed = (_dlMb + _cacheMb).clamp(0.01, double.infinity);
    final budget = totalUsed > 512 ? totalUsed * 1.15 : 512.0;
    var dlFrac = (_dlMb / budget).clamp(0.0, 1.0);
    if (_dlMb > 0 && dlFrac < 0.03) dlFrac = 0.03;
    var cacheFrac = (_cacheMb / budget).clamp(0.0, (1.0 - dlFrac).clamp(0.0, 1.0));
    if (_cacheMb > 0 && cacheFrac < 0.03 && dlFrac < 0.94) cacheFrac = 0.03;

    if (isFlowSurfacePreset()) {
      return _buildFlowDesktopDownloads(
        context,
        filtered: filtered,
        dlFrac: dlFrac,
        cacheFrac: cacheFrac,
      );
    }

    final deckGradient = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: isDark
          ? [
              Color.lerp(
                cs.surfaceContainerHighest.withValues(alpha: 0.56),
                cs.primary.withValues(alpha: 0.22),
                0.32,
              )!,
              cs.surfaceContainerHigh.withValues(alpha: 0.48),
              cs.surfaceContainer.withValues(alpha: 0.44),
            ]
          : [
              Color.lerp(cs.surfaceContainerHigh, cs.primaryContainer, 0.26)!,
              cs.surfaceContainerHigh,
              cs.surfaceContainer,
            ],
    );
    final deckBorder = isDark
        ? Colors.white.withValues(alpha: 0.14)
        : cs.outlineVariant.withValues(alpha: 0.65);

    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(22, 12, 22, 16),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (widget.nav != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: () => widget.nav!.selectTab(DesktopNavTab.library),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.arrow_back_rounded, size: 18, color: cs.onSurfaceVariant),
                              const SizedBox(width: 6),
                              Text(
                                tr('Медиатека'),
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),

                // Storage Deck Glass Card (Variant 2 — elevated luminous surface)
                Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(22),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: isDark ? 0.20 : 0.08),
                        blurRadius: 22,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(22),
                    child: BackdropFilter(
                      filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                      child: Container(
                        padding: const EdgeInsets.all(18),
                        decoration: BoxDecoration(
                          gradient: deckGradient,
                          borderRadius: BorderRadius.circular(22),
                          border: Border.all(color: deckBorder, width: 1),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Container(
                                  width: 48,
                                  height: 48,
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(15),
                                    color: cs.primary.withValues(alpha: isDark ? 0.16 : 0.14),
                                    border: Border.all(
                                      color: cs.primary.withValues(alpha: isDark ? 0.30 : 0.24),
                                    ),
                                  ),
                                  child: Icon(
                                    Icons.folder_special_rounded,
                                    color: cs.primary,
                                    size: 24,
                                  ),
                                ),
                                const SizedBox(width: 14),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        '${tr('Скачанное')} · $_dlCount ${plural(_dlCount, 'трек', 'трека', 'треков', 'track', 'tracks')}',
                                        style: ts.titleLarge?.copyWith(
                                          fontWeight: FontWeight.w800,
                                          letterSpacing: -0.3,
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      const SizedBox(height: 3),
                                      InkWell(
                                        borderRadius: BorderRadius.circular(6),
                                        onTap: _syncingFolder ? null : _openFolder,
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Flexible(
                                              child: Text(
                                                _folderPath,
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  color: cs.primary.withValues(alpha: 0.92),
                                                  fontWeight: FontWeight.w500,
                                                ),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                            Icon(
                                              Icons.open_in_new_rounded,
                                              size: 13,
                                              color: cs.primary.withValues(alpha: 0.85),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 12),
                                ValueListenableBuilder<BatchDownloadState?>(
                                  valueListenable: OfflineManager.instance.batch,
                                  builder: (_, batch, _) {
                                    final running = batch != null &&
                                        batch.targetId == '__redownload_all__';
                                    return Wrap(
                                      spacing: 6,
                                      runSpacing: 6,
                                      crossAxisAlignment: WrapCrossAlignment.center,
                                      children: [
                                        if (_tracks.isNotEmpty) ...[
                                          Tooltip(
                                            message: tr('Слушать'),
                                            child: IconButton.filled(
                                              onPressed: () =>
                                                  audio.playList(_tracks, 0, shuffle: false),
                                              icon: const Icon(Icons.play_arrow_rounded, size: 22),
                                            ),
                                          ),
                                          Tooltip(
                                            message: tr('Перемешать'),
                                            child: IconButton.filledTonal(
                                              onPressed: () =>
                                                  audio.playList(_tracks, 0, shuffle: true),
                                              icon: const Icon(Icons.shuffle_rounded, size: 19),
                                            ),
                                          ),
                                        ],
                                        Tooltip(
                                          message: tr('Открыть папку'),
                                          child: IconButton.filledTonal(
                                            onPressed: _syncingFolder ? null : _openFolder,
                                            icon: _syncingFolder
                                                ? const SizedBox(
                                                    width: 16,
                                                    height: 16,
                                                    child: PolyLiquidLoader(strokeWidth: 2),
                                                  )
                                                : const Icon(Icons.folder_open_rounded, size: 19),
                                          ),
                                        ),
                                        if (_tracks.isNotEmpty) ...[
                                          Tooltip(
                                            message: running
                                                ? '${tr('Отмена')} (${batch.done}/${batch.total})'
                                                : tr('Перекачать всё'),
                                            child: IconButton.filledTonal(
                                              onPressed: running
                                                  ? () => OfflineManager.instance.cancelBatch()
                                                  : () => OfflineManager.instance.redownloadAll(context),
                                              icon: Icon(
                                                running ? Icons.close_rounded : Icons.refresh_rounded,
                                                size: 19,
                                              ),
                                            ),
                                          ),
                                          Tooltip(
                                            message: tr('Удалить всё'),
                                            child: IconButton.filledTonal(
                                              onPressed: _clearAll,
                                              icon: const Icon(Icons.delete_sweep_outlined, size: 19),
                                            ),
                                          ),
                                        ],
                                      ],
                                    );
                                  },
                                ),
                              ],
                            ),
                            const SizedBox(height: 14),

                            // Dual-segment storage visualization bar
                            Container(
                              height: 8,
                              decoration: BoxDecoration(
                                color: cs.onSurface.withValues(alpha: isDark ? 0.11 : 0.09),
                                borderRadius: BorderRadius.circular(999),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (dlFrac > 0)
                                    Expanded(
                                      flex: (dlFrac * 1000).round().clamp(1, 1000),
                                      child: ColoredBox(color: cs.primary),
                                    ),
                                  if (cacheFrac > 0)
                                    Expanded(
                                      flex: (cacheFrac * 1000).round().clamp(1, 1000),
                                      child: ColoredBox(
                                        color: cs.tertiary.withValues(alpha: 0.72),
                                      ),
                                    ),
                                  if (1.0 - dlFrac - cacheFrac > 0.002)
                                    Expanded(
                                      flex: ((1.0 - dlFrac - cacheFrac) * 1000)
                                          .round()
                                          .clamp(1, 1000),
                                      child: const SizedBox.shrink(),
                                    ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 9),
                            Wrap(
                              spacing: 14,
                              runSpacing: 4,
                              alignment: WrapAlignment.spaceBetween,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Wrap(
                                  spacing: 14,
                                  runSpacing: 4,
                                  children: [
                                    _StorageDotLabel(
                                      color: cs.primary,
                                      label:
                                          '${tr('Скачано')}: ${decimal(_dlMb, _dlMb < 10 ? 1 : 0)} ${tr('МБ')}',
                                    ),
                                    _StorageDotLabel(
                                      color: cs.tertiary.withValues(alpha: 0.75),
                                      label:
                                          '${tr('Кеш')}: ${decimal(_cacheMb, _cacheMb < 10 ? 1 : 0)} ${tr('МБ')}',
                                    ),
                                  ],
                                ),
                                Text(
                                  '${tr('Формат')}: ${_formatsSummary()}',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: cs.onSurfaceVariant.withValues(alpha: 0.8),
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ],
                            ),

                            // Live batch redownload progress bar
                            ValueListenableBuilder<BatchDownloadState?>(
                              valueListenable: OfflineManager.instance.batch,
                              builder: (_, batch, _) {
                                if (batch == null ||
                                    batch.targetId != '__redownload_all__') {
                                  return const SizedBox.shrink();
                                }
                                return Padding(
                                  padding: const EdgeInsets.only(top: 12),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        '${tr('Перекачиваю…')} ${batch.done}/${batch.total}',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: cs.primary,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      const SizedBox(height: 6),
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(999),
                                        child: LinearProgressIndicator(value: batch.progress),
                                      ),
                                    ],
                                  ),
                                );
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                if (!kIsWeb) ...[
                  const SizedBox(height: 12),
                  const AutoDownloadControlPanel(),
                ],
              ],
            ),
          ),
        ),

        if (_loading)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: SizedBox.square(
                dimension: 34,
                child: PolyLiquidLoader(size: 34),
              ),
            ),
          )
        else if (filtered.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(28),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _tracks.isEmpty
                          ? Icons.download_for_offline_outlined
                          : Icons.search_off_rounded,
                      size: 48,
                      color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      _tracks.isEmpty
                          ? tr('Пока нет скачанных треков')
                          : tr('Ничего не найдено'),
                      style: ts.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    if (_tracks.isEmpty) ...[
                      const SizedBox(height: 6),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 420),
                        child: Text(
                          tr('Нажми «Скачать» в меню любого трека или плейлиста — файлы появятся здесь и в папке Music/Poly Music'),
                          textAlign: TextAlign.center,
                          style: ts.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 28),
            sliver: SliverList.builder(
              itemCount: filtered.length,
              itemBuilder: (context, i) {
                final t = filtered[i];
                final key = '${t.source}:${t.id}';
                final meta = _meta[key];
                final active = _playingUrl != null &&
                    (_playingUrl == opaqueTrackMediaId(t) ||
                        (t.url.isNotEmpty && _playingUrl == t.url));
                final busy = _redownloadingKeys.contains(key);
                return _DesktopDownloadTrackRow(
                  index: i,
                  track: t,
                  meta: meta,
                  active: active,
                  busy: busy,
                  onPlay: () => audio.playList(filtered, i, shuffle: false),
                  onRedownload: () => _redownloadOne(t),
                  onRemove: () => _removeOne(t),
                );
              },
            ),
          ),
      ],
    );
  }
}

class _StorageDotLabel extends StatelessWidget {
  const _StorageDotLabel({
    required this.color,
    required this.label,
    this.isFlow = false,
    this.isDark = true,
  });

  final Color color;
  final String label;
  final bool isFlow;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final textColor = isFlow
        ? ink.withValues(alpha: isDark ? 0.60 : 0.64)
        : cs.onSurfaceVariant.withValues(alpha: 0.85);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: isFlow ? 7 : 8,
          height: isFlow ? 7 : 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            color: textColor,
            fontWeight: FontWeight.w500,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }
}

class _DesktopDownloadTrackRow extends StatefulWidget {
  const _DesktopDownloadTrackRow({
    required this.index,
    required this.track,
    required this.meta,
    required this.active,
    required this.busy,
    required this.onPlay,
    required this.onRedownload,
    required this.onRemove,
    this.isFlow = false,
    this.showBottomHairline = false,
  });

  final int index;
  final Track track;
  final ({String format, int bytes})? meta;
  final bool active;
  final bool busy;
  final VoidCallback onPlay;
  final VoidCallback onRedownload;
  final VoidCallback onRemove;
  final bool isFlow;
  final bool showBottomHairline;

  @override
  State<_DesktopDownloadTrackRow> createState() => _DesktopDownloadTrackRowState();
}

class _DesktopDownloadTrackRowState extends State<_DesktopDownloadTrackRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final dur = _fmtTrackDur(widget.track.durationSec);

    if (widget.isFlow) {
      final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
      final inkSoft = ink.withValues(alpha: isDark ? 0.56 : 0.60);
      final inkMute = ink.withValues(alpha: isDark ? 0.40 : 0.46);
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: FlowTrackRowHighlight(
          active: widget.active,
          hovered: _hovered,
          radius: 8,
          showBottomHairline: widget.showBottomHairline,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              hoverColor: Colors.transparent,
              onTap: widget.onPlay,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                child: Row(
                  children: [
                    SizedBox(
                      width: 28,
                      child: Center(
                        child: _hovered
                            ? Icon(
                                Icons.play_arrow_rounded,
                                size: 18,
                                color: ink,
                              )
                            : widget.active
                                ? Icon(
                                    Icons.graphic_eq_rounded,
                                    size: 16,
                                    color: ink,
                                  )
                                : Text(
                                    '${widget.index + 1}',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w500,
                                      color: inkMute,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    _trackCoverThumb(
                      widget.track,
                      cs,
                      size: 42,
                      radius: 7,
                      isFlow: true,
                      isDark: isDark,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            widget.track.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.6,
                              fontWeight: widget.active
                                  ? FontWeight.w800
                                  : FontWeight.w600,
                              color: ink,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            widget.track.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: inkSoft,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (widget.meta != null) ...[
                      const SizedBox(width: 10),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2.5,
                        ),
                        decoration: BoxDecoration(
                          color: ink.withValues(alpha: isDark ? 0.035 : 0.03),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: ink.withValues(alpha: isDark ? 0.14 : 0.14),
                            width: 1,
                          ),
                        ),
                        child: Text(
                          '${widget.meta!.format} · ${_fmtBytesMb(widget.meta!.bytes)}',
                          style: TextStyle(
                            fontSize: 10.8,
                            fontWeight: FontWeight.w600,
                            color: inkSoft,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                    if (dur.isNotEmpty) ...[
                      const SizedBox(width: 12),
                      SizedBox(
                        width: 42,
                        child: Text(
                          dur,
                          textAlign: TextAlign.right,
                          style: TextStyle(
                            fontSize: 12,
                            color: widget.active ? ink : inkSoft,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(width: 8),
                    AnimatedOpacity(
                      duration: const Duration(milliseconds: 130),
                      opacity: (_hovered || widget.busy) ? 1.0 : 0.42,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: tr('Перекачать'),
                            visualDensity: VisualDensity.compact,
                            style: IconButton.styleFrom(
                              foregroundColor: inkSoft,
                              hoverColor: ink.withValues(alpha: 0.07),
                            ),
                            onPressed: widget.busy ? null : widget.onRedownload,
                            icon: widget.busy
                                ? const SizedBox(
                                    width: 15,
                                    height: 15,
                                    child: PolyLiquidLoader(strokeWidth: 2),
                                  )
                                : Icon(
                                    Icons.refresh_rounded,
                                    size: 17,
                                    color: inkSoft,
                                  ),
                          ),
                          IconButton(
                            tooltip: tr('Удалить загрузку'),
                            visualDensity: VisualDensity.compact,
                            style: IconButton.styleFrom(
                              foregroundColor: inkMute,
                              hoverColor: ink.withValues(alpha: 0.07),
                            ),
                            onPressed: widget.busy ? null : widget.onRemove,
                            icon: Icon(
                              Icons.delete_outline_rounded,
                              size: 17,
                              color: inkMute,
                            ),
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

    final bg = widget.active
        ? cs.primary.withValues(alpha: 0.12)
        : (_hovered ? cs.onSurface.withValues(alpha: 0.055) : Colors.transparent);

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(13),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: widget.onPlay,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            child: Row(
              children: [
                SizedBox(
                  width: 28,
                  child: Center(
                    child: (widget.active || _hovered)
                        ? Icon(Icons.play_arrow_rounded, size: 18, color: cs.primary)
                        : Text(
                            '${widget.index + 1}',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: cs.onSurfaceVariant.withValues(alpha: 0.65),
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                  ),
                ),
                const SizedBox(width: 8),
                _trackCoverThumb(widget.track, cs, size: 42, radius: 9),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        widget.track.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: widget.active ? cs.primary : cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        widget.track.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant.withValues(alpha: 0.8),
                        ),
                      ),
                    ],
                  ),
                ),
                if (widget.meta != null) ...[
                  const SizedBox(width: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                    decoration: BoxDecoration(
                      color: cs.onSurface.withValues(alpha: 0.06),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: cs.onSurface.withValues(alpha: 0.07)),
                    ),
                    child: Text(
                      '${widget.meta!.format} · ${_fmtBytesMb(widget.meta!.bytes)}',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
                if (dur.isNotEmpty) ...[
                  const SizedBox(width: 12),
                  SizedBox(
                    width: 42,
                    child: Text(
                      dur,
                      textAlign: TextAlign.right,
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant.withValues(alpha: 0.72),
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 8),
                AnimatedOpacity(
                  duration: const Duration(milliseconds: 130),
                  opacity: (_hovered || widget.busy) ? 1.0 : 0.45,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: tr('Перекачать'),
                        visualDensity: VisualDensity.compact,
                        onPressed: widget.busy ? null : widget.onRedownload,
                        icon: widget.busy
                            ? const SizedBox(
                                width: 15,
                                height: 15,
                                child: PolyLiquidLoader(strokeWidth: 2),
                              )
                            : const Icon(Icons.refresh_rounded, size: 18),
                      ),
                      IconButton(
                        tooltip: tr('Удалить загрузку'),
                        visualDensity: VisualDensity.compact,
                        onPressed: widget.busy ? null : widget.onRemove,
                        icon: Icon(
                          Icons.delete_outline_rounded,
                          size: 18,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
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

// ─────────────────────────────────────────────────────────────────────────────
// Mobile Variant 1: «Native Playlist Hero» (and standalone fallback route)
// ─────────────────────────────────────────────────────────────────────────────

class DownloadsPage extends StatefulWidget {
  const DownloadsPage({super.key});

  @override
  State<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends State<DownloadsPage> {
  final TextEditingController _searchCtrl = TextEditingController();
  List<Track> _tracks = const [];
  Map<String, ({String format, int bytes})> _meta = const {};
  bool _loading = true;
  bool _syncingFolder = false;
  int _count = 0;
  double _mb = 0.0;
  double _cacheMb = 0.0;
  String _folderPath = 'Music/Poly Music';
  String _query = '';
  final Set<String> _redownloadingKeys = <String>{};
  StreamSubscription<MediaItem?>? _mediaSub;
  String? _playingUrl;

  bool get _isDesktopNative =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS);

  @override
  void initState() {
    super.initState();
    // On desktop native, build() delegates directly to DesktopDownloadsView which owns its own load/listeners.
    if (_isDesktopNative) return;
    downloadsVersion.addListener(_reload);
    try {
      _playingUrl = audio.mediaItem.valueOrNull?.id;
      _mediaSub = audio.mediaItem.listen((item) {
        if (!mounted) return;
        final next = item?.id;
        if (next != _playingUrl) setState(() => _playingUrl = next);
      });
    } catch (_) {}
    _loadPath();
    _reload();
  }

  @override
  void dispose() {
    if (!_isDesktopNative) {
      downloadsVersion.removeListener(_reload);
    }
    _mediaSub?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadPath() async {
    final p = await getMusicFolderDisplayPath();
    if (mounted) setState(() => _folderPath = p);
  }

  Future<void> _reload() async {
    try {
      final results = await Future.wait<dynamic>([
        OfflineManager.instance.getDownloadedTracks(),
        downloadsSize(),
        cacheSize(),
      ]);
      final list = results[0] as List<Track>;
      final (n, mb) = results[1] as (int, double);
      final (_, cmb) = results[2] as (int, double);
      final meta = await inspectOfflineTracksMeta(list);
      if (!mounted) return;
      setState(() {
        _tracks = list;
        _meta = meta;
        _count = list.isNotEmpty ? list.length : n;
        _mb = mb;
        _cacheMb = cmb;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _formatsSummary() {
    final fmts = <String>{
      for (final m in _meta.values) m.format,
    }.toList()
      ..sort();
    if (fmts.isEmpty) return 'M4A / MP3';
    return fmts.join(' / ');
  }

  Future<void> _removeOne(Track t) async {
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Удалить загрузку?'),
      message: tr('Трек «{t}» останется в медиатеке, но без интернета играть не будет.')
          .replaceAll('{t}', t.title),
    )) {
      return;
    }
    try {
      await removeTrackDownload(t);
    } catch (_) {
    } finally {
      downloadsVersion.value++;
    }
  }

  Future<void> _openOrExportFolder() async {
    if (_syncingFolder) return;
    setState(() => _syncingFolder = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final opened = await openMusicFolder(_tracks);
      if (!mounted) return;
      if (_isDesktopNative) {
        if (opened != null) {
          messenger.showSnackBar(
            SnackBar(content: Text(tr('Открыта папка: {p}').replaceAll('{p}', opened))),
          );
        }
      } else if (opened == null) {
        messenger.showSnackBar(
          SnackBar(content: Text(tr('Файлы сохранены в папке Music/Poly Music'))),
        );
      }
    } finally {
      if (mounted) setState(() => _syncingFolder = false);
    }
  }

  Future<void> _redownloadOne(Track t) async {
    final key = '${t.source}:${t.id}';
    if (!_redownloadingKeys.add(key)) return;
    setState(() {});
    try {
      await OfflineManager.instance.redownloadTrack(context, t);
    } finally {
      _redownloadingKeys.remove(key);
      if (mounted) setState(() {});
    }
  }

  Future<void> _clearAll() async {
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Удалить все скачанные треки?'),
      message: tr('Треки останутся в любимом и плейлистах, но без интернета играть не будут.'),
    )) {
      return;
    }
    try {
      await clearDownloads();
    } catch (_) {}
    try {
      await clearOfflineIndex();
    } catch (_) {}
    try {
      await clearMusicFolder();
    } catch (_) {}
    try {
      await setSetting(key: 'flutter_downloads_v1', value: '');
    } catch (_) {}
    OfflineManager.instance.resetForAccountSwitch();
    downloadsVersion.value++;
  }

  Future<void> _clearCache() async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Очистить кеш?'),
      message: tr('Сохранённые в кеше прослушанные треки будут удалены с устройства.'),
    )) {
      return;
    }
    try {
      await clearCache();
    } catch (_) {}
    await _reload();
    if (mounted) {
      messenger?.showSnackBar(SnackBar(content: Text(tr('Кеш очищен'))));
    }
  }

  @override
  Widget build(BuildContext context) {
    // Standalone desktop fallback route uses Desktop Variant 2 too.
    if (_isDesktopNative) {
      final hasWinChrome = isDesktopWindowChromeSupported;
      final isFlow = isFlowSurfacePreset();
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
      final scaffold = Scaffold(
        backgroundColor: isFlow ? flowBg : null,
        appBar: AppBar(
          backgroundColor: isFlow ? flowBg : null,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
          toolbarHeight: hasWinChrome ? 56 : kToolbarHeight,
          title: Text(tr('Скачанное')),
          actions: [if (hasWinChrome) const SizedBox(width: 138)],
        ),
        body: const DesktopDownloadsView(),
      );
      return hasWinChrome ? DesktopWindowFrame(child: scaffold) : scaffold;
    }

    // Mobile Flow Surface Parity (pure OLED #000000 / Flow Paper #F4F3EE)
    if (isFlowSurfacePreset()) {
      return _buildFlowMobileDownloads(context);
    }

    // Mobile Variant 1: Native Playlist Hero (legacy themes)
    final cs = Theme.of(context).colorScheme;
    final ts = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final q = _query.trim().toLowerCase();
    final filtered = q.isEmpty
        ? _tracks
        : [
            for (final t in _tracks)
              if (t.title.toLowerCase().contains(q) || t.artist.toLowerCase().contains(q)) t,
          ];

    return Scaffold(
      backgroundColor: isDark ? const Color(0xFF0C1020) : cs.surface,
      body: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: const [0.0, 0.42, 1.0],
            colors: isDark
                ? [
                    Color.lerp(const Color(0xFF141C3B), cs.primary, 0.22)!,
                    const Color(0xFF0E1324),
                    const Color(0xFF0C101D),
                  ]
                : [
                    Color.lerp(cs.surface, cs.primaryContainer, 0.42)!,
                    cs.surface,
                    cs.surface,
                  ],
          ),
        ),
        child: SafeArea(
          child: CustomScrollView(
            slivers: [
              // Transparent top bar with back + quick actions
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                  child: Row(
                    children: [
                      IconButton.filledTonal(
                        style: IconButton.styleFrom(
                          backgroundColor: cs.onSurface.withValues(alpha: 0.08),
                        ),
                        onPressed: () => Navigator.of(context).maybePop(),
                        icon: const Icon(Icons.arrow_back_rounded, size: 20),
                      ),
                      Expanded(
                        child: Text(
                          tr('Скачанное'),
                          textAlign: TextAlign.center,
                          style: ts.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                      if (_tracks.isNotEmpty)
                        ValueListenableBuilder<BatchDownloadState?>(
                          valueListenable: OfflineManager.instance.batch,
                          builder: (_, batch, _) {
                            final running = batch != null &&
                                batch.targetId == '__redownload_all__';
                            return Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton.filledTonal(
                                  tooltip: running ? tr('Отмена') : tr('Перекачать всё'),
                                  style: IconButton.styleFrom(
                                    backgroundColor: cs.onSurface.withValues(alpha: 0.08),
                                  ),
                                  onPressed: running
                                      ? () => OfflineManager.instance.cancelBatch()
                                      : () => OfflineManager.instance.redownloadAll(context),
                                  icon: Icon(
                                    running ? Icons.close_rounded : Icons.refresh_rounded,
                                    size: 20,
                                  ),
                                ),
                                const SizedBox(width: 4),
                                IconButton.filledTonal(
                                  tooltip: tr('Удалить всё'),
                                  style: IconButton.styleFrom(
                                    backgroundColor: cs.onSurface.withValues(alpha: 0.08),
                                  ),
                                  onPressed: _clearAll,
                                  icon: const Icon(Icons.delete_sweep_outlined, size: 20),
                                ),
                              ],
                            );
                          },
                        )
                      else
                        const SizedBox(width: 40),
                    ],
                  ),
                ),
              ),

              // Centered Native Playlist Hero (Variant 1 — spacious mobile layout)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 10, 20, 18),
                  child: Column(
                    children: [
                      Container(
                        width: 112,
                        height: 112,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(24),
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [
                              Color.lerp(cs.primaryContainer, cs.primary, 0.35)!,
                              Color.lerp(cs.primaryContainer, cs.tertiaryContainer, 0.55)!,
                            ],
                          ),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: isDark ? 0.14 : 0.45),
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: isDark ? 0.34 : 0.12),
                              blurRadius: 24,
                              offset: const Offset(0, 10),
                            ),
                          ],
                        ),
                        child: Stack(
                          children: [
                            Center(
                              child: Icon(
                                Icons.download_done_rounded,
                                size: 46,
                                color: cs.onPrimaryContainer,
                              ),
                            ),
                            Positioned(
                              right: 8,
                              bottom: 8,
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: Colors.black.withValues(alpha: 0.34),
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: const Text(
                                  'OFFLINE',
                                  style: TextStyle(
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w800,
                                    color: Colors.white,
                                    letterSpacing: 0.6,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        tr('Скачанное'),
                        style: ts.headlineSmall?.copyWith(
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.3,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '$_count ${plural(_count, 'трек', 'трека', 'треков', 'track', 'tracks')} · ${decimal(_mb, _mb < 10 ? 1 : 0)} ${tr('МБ')}',
                        style: ts.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant.withValues(alpha: 0.88),
                        ),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 8),
                      InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: _syncingFolder ? null : _openOrExportFolder,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                          decoration: BoxDecoration(
                            color: cs.onSurface.withValues(alpha: 0.07),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: cs.onSurface.withValues(alpha: 0.09),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.folder_outlined, size: 14, color: cs.primary),
                              const SizedBox(width: 6),
                              Text(
                                _folderPath,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: cs.onSurface.withValues(alpha: 0.85),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      Wrap(
                        spacing: 10,
                        runSpacing: 8,
                        alignment: WrapAlignment.center,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (_tracks.isNotEmpty) ...[
                            FilledButton.icon(
                              style: FilledButton.styleFrom(
                                shape: const StadiumBorder(),
                                padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
                              ),
                              onPressed: () => audio.playList(_tracks, 0, shuffle: false),
                              icon: const Icon(Icons.play_arrow_rounded, size: 20),
                              label: Text(
                                tr('Слушать'),
                                style: const TextStyle(fontWeight: FontWeight.w700),
                              ),
                            ),
                            IconButton.filledTonal(
                              tooltip: tr('Перемешать'),
                              onPressed: () => audio.playList(_tracks, 0, shuffle: true),
                              icon: const Icon(Icons.shuffle_rounded, size: 20),
                            ),
                          ],
                          IconButton.filledTonal(
                            tooltip: tr('Сохранить в Music'),
                            onPressed: _syncingFolder ? null : _openOrExportFolder,
                            icon: _syncingFolder
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: PolyLiquidLoader(strokeWidth: 2),
                                  )
                                : const Icon(Icons.folder_special_rounded, size: 20),
                          ),
                        ],
                      ),
                      ValueListenableBuilder<BatchDownloadState?>(
                        valueListenable: OfflineManager.instance.batch,
                        builder: (_, batch, _) {
                          if (batch == null || batch.targetId != '__redownload_all__') {
                            return const SizedBox.shrink();
                          }
                          return Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Column(
                              children: [
                                Text(
                                  '${tr('Перекачиваю…')} ${batch.done}/${batch.total}',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: cs.primary,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(999),
                                  child: LinearProgressIndicator(value: batch.progress),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                      if (!kIsWeb) ...[
                        const SizedBox(height: 14),
                        const AutoDownloadControlPanel(),
                      ],
                    ],
                  ),
                ),
              ),

              if (_tracks.isNotEmpty)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                    child: TextField(
                      controller: _searchCtrl,
                      onChanged: (v) => setState(() => _query = v),
                      decoration: InputDecoration(
                        hintText: tr('Поиск по скачанным трекам'),
                        filled: true,
                        fillColor: cs.onSurface.withValues(alpha: 0.06),
                        prefixIcon: const Icon(Icons.search_rounded, size: 19),
                        suffixIcon: _query.isEmpty
                            ? null
                            : IconButton(
                                icon: const Icon(Icons.close_rounded, size: 18),
                                onPressed: () {
                                  _searchCtrl.clear();
                                  setState(() => _query = '');
                                },
                              ),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(999),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                  ),
                ),

              if (_loading)
                const SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: SizedBox.square(
                      dimension: 34,
                      child: PolyLiquidLoader(size: 34),
                    ),
                  ),
                )
              else if (filtered.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _tracks.isEmpty
                                ? Icons.download_for_offline_outlined
                                : Icons.search_off_rounded,
                            size: 46,
                            color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                          ),
                          const SizedBox(height: 12),
                          Text(
                            _tracks.isEmpty
                                ? tr('Пока нет скачанных треков')
                                : tr('Ничего не найдено'),
                            style: ts.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          if (_tracks.isEmpty) ...[
                            const SizedBox(height: 6),
                            Text(
                              tr('Нажми «Скачать» в меню любого трека или плейлиста — файлы появятся здесь и в папке Music/Poly Music'),
                              textAlign: TextAlign.center,
                              style: ts.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                )
              else
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(10, 0, 10, 96),
                  sliver: SliverList.builder(
                    itemCount: filtered.length,
                    itemBuilder: (context, i) {
                      final t = filtered[i];
                      final key = '${t.source}:${t.id}';
                      final busy = _redownloadingKeys.contains(key);
                      final dur = _fmtTrackDur(t.durationSec);
                      return ListTile(
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                        leading: _trackCoverThumb(t, cs, size: 46, radius: 10),
                        title: Text(
                          t.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                        ),
                        subtitle: Text(
                          dur.isEmpty ? t.artist : '${t.artist} · $dur',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: cs.onSurfaceVariant.withValues(alpha: 0.85),
                            fontSize: 12.5,
                          ),
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: tr('Перекачать'),
                              visualDensity: VisualDensity.compact,
                              onPressed: busy ? null : () => _redownloadOne(t),
                              icon: busy
                                  ? const SizedBox(
                                      width: 17,
                                      height: 17,
                                      child: PolyLiquidLoader(strokeWidth: 2),
                                    )
                                  : const Icon(Icons.refresh_rounded, size: 20),
                            ),
                            IconButton(
                              tooltip: tr('Ещё'),
                              visualDensity: VisualDensity.compact,
                              onPressed: () => showTrackMenu(context, t),
                              icon: Icon(
                                Icons.more_vert_rounded,
                                size: 20,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                        onTap: () => audio.playList(filtered, i, shuffle: false),
                        onLongPress: () => showTrackMenu(context, t),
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

  Widget _buildFlowMobileDownloads(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final inkSoft = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    final inkMute = ink.withValues(alpha: isDark ? 0.40 : 0.46);
    final hairline = ink.withValues(alpha: isDark ? 0.12 : 0.12);
    final hairlineStrong = ink.withValues(alpha: isDark ? 0.16 : 0.16);
    final fieldBg =
        isDark ? const Color(0xFF0A0B0E) : const Color(0xFFFFFFFF);
    final formats = _formatsSummary();
    final trackCountLabel =
        '$_count ${plural(_count, 'трек', 'трека', 'треков', 'track', 'tracks')}';

    final q = _query.trim().toLowerCase();
    final filtered = q.isEmpty
        ? _tracks
        : [
            for (final t in _tracks)
              if (t.title.toLowerCase().contains(q) || t.artist.toLowerCase().contains(q)) t,
          ];

    final totalUsed = (_mb + _cacheMb).clamp(0.01, double.infinity);
    final budget = totalUsed > 512 ? totalUsed * 1.15 : 512.0;
    var dlFrac = (_mb / budget).clamp(0.0, 1.0);
    if (_mb > 0 && dlFrac < 0.04) dlFrac = 0.04;
    var cacheFrac = (_cacheMb / budget).clamp(0.0, (1.0 - dlFrac).clamp(0.0, 1.0));
    if (_cacheMb > 0 && cacheFrac < 0.04 && dlFrac < 0.92) cacheFrac = 0.04;

    const dlPlasma = FlowPlasmaTarget(
      centerX: 0.91,
      centerY: 0.08,
      spread: 0.42,
      intensity: 0.40,
      paletteMix: 1.0,
      safeLeftPx: 265,
      minSafeLeft: 0.68,
      maxSafeLeft: 0.78,
    );

    return Scaffold(
      backgroundColor: bg,
      body: Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: FlowSurfaceCanvas(
                mode: FlowSurfaceMode.halftoneWave,
                isLight: !isDark,
                plasmaTarget: dlPlasma,
              ),
            ),
          ),
          SafeArea(
            child: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // Clean top nav bar (back button on left)
                        Row(
                          children: [
                            _FlowGhostIconButton(
                              tooltip: tr('Назад'),
                              icon: Icons.arrow_back_rounded,
                              isDark: isDark,
                              size: 34,
                              iconSize: 17,
                              onTap: () => Navigator.of(context).maybePop(),
                            ),
                            const Spacer(),
                          ],
                        ),
                        const SizedBox(height: 14),

                        // Unboxed Editorial Flow Header (1:1 parity with Desktop Flow)
                        Column(
                          key: const ValueKey('flow_mobile_downloads_header'),
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _downloadsEyebrow(formats),
                              style: TextStyle(
                                fontSize: 9.8,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 1.45,
                                color: inkMute,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                            const SizedBox(height: 5),
                            Wrap(
                              spacing: 9,
                              runSpacing: 3,
                              crossAxisAlignment: WrapCrossAlignment.end,
                              children: [
                                Text(
                                  tr('Скачанное'),
                                  style: TextStyle(
                                    fontSize: 27,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: -0.85,
                                    height: 1.06,
                                    color: ink,
                                  ),
                                ),
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 3),
                                  child: Text(
                                    trackCountLabel,
                                    style: TextStyle(
                                      fontSize: 12.6,
                                      fontWeight: FontWeight.w500,
                                      color: inkSoft,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 5),
                            _FlowFolderLink(
                              path: _folderPath,
                              onTap: _syncingFolder
                                  ? null
                                  : _openOrExportFolder,
                              ink: ink,
                              inkSoft: inkSoft,
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),

                        // Primary Flow Play button + Sleek Hairline Ghost Circle Actions
                        ValueListenableBuilder<BatchDownloadState?>(
                          valueListenable: OfflineManager.instance.batch,
                          builder: (_, batch, _) {
                            final running = batch != null &&
                                batch.targetId == '__redownload_all__';
                            return Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                if (_tracks.isNotEmpty) ...[
                                  _FlowPrimaryPillButton(
                                    key: const ValueKey(
                                      'flow_downloads_play_btn',
                                    ),
                                    label: tr('Слушать'),
                                    icon: Icons.play_arrow_rounded,
                                    isDark: isDark,
                                    onTap: () {
                                      tick();
                                      audio.playList(_tracks, 0, shuffle: false);
                                    },
                                  ),
                                  _FlowGhostIconButton(
                                    key: const ValueKey(
                                      'flow_downloads_shuffle_btn',
                                    ),
                                    tooltip: tr('Перемешать'),
                                    icon: Icons.shuffle_rounded,
                                    isDark: isDark,
                                    onTap: () {
                                      tick();
                                      audio.playList(_tracks, 0, shuffle: true);
                                    },
                                  ),
                                ],
                                _FlowGhostIconButton(
                                  key: const ValueKey(
                                    'flow_downloads_folder_btn',
                                  ),
                                  tooltip: tr('Сохранить в Music'),
                                  isDark: isDark,
                                  onTap: _syncingFolder
                                      ? null
                                      : _openOrExportFolder,
                                  icon: _syncingFolder
                                      ? null
                                      : Icons.folder_open_rounded,
                                  child: _syncingFolder
                                      ? const SizedBox(
                                          width: 15,
                                          height: 15,
                                          child: PolyLiquidLoader(
                                            strokeWidth: 2,
                                          ),
                                        )
                                      : null,
                                ),
                                if (_tracks.isNotEmpty) ...[
                                  _FlowGhostIconButton(
                                    key: const ValueKey(
                                      'flow_downloads_redownload_btn',
                                    ),
                                    tooltip: running
                                        ? '${tr('Отмена')} (${batch.done}/${batch.total})'
                                        : tr('Перекачать всё'),
                                    icon: running
                                        ? Icons.close_rounded
                                        : Icons.refresh_rounded,
                                    isDark: isDark,
                                    onTap: running
                                        ? () => OfflineManager.instance
                                            .cancelBatch()
                                        : () => OfflineManager.instance
                                            .redownloadAll(context),
                                  ),
                                  _FlowGhostIconButton(
                                    key: const ValueKey(
                                      'flow_downloads_clear_btn',
                                    ),
                                    tooltip: tr('Удалить всё'),
                                    icon: Icons.delete_outline_rounded,
                                    isDark: isDark,
                                    onTap: _clearAll,
                                  ),
                                ],
                              ],
                            );
                          },
                        ),
                        const SizedBox(height: 16),

                        // Sleek 4px Monochrome Storage Bar + Tabular Legend + 1px Hairline Divider
                        ValueListenableBuilder<BatchDownloadState?>(
                          valueListenable: OfflineManager.instance.batch,
                          builder: (_, batch, _) => _FlowStorageMeter(
                            isDark: isDark,
                            dlMb: _mb,
                            cacheMb: _cacheMb,
                            dlFrac: dlFrac,
                            cacheFrac: cacheFrac,
                            formatsSummary: formats,
                            onClearCache: _clearCache,
                            batch: batch,
                          ),
                        ),
                        if (!kIsWeb) ...[
                          const SizedBox(height: 14),
                          const AutoDownloadControlPanel(),
                        ],
                      ],
                    ),
                  ),
                ),

                if (_tracks.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                      child: TextField(
                        controller: _searchCtrl,
                        onChanged: (v) => setState(() => _query = v),
                        style: TextStyle(fontSize: 13.2, color: ink),
                        decoration: InputDecoration(
                          hintText: tr('Поиск по скачанным трекам'),
                          hintStyle: TextStyle(fontSize: 13.2, color: inkMute),
                          filled: true,
                          fillColor: fieldBg,
                          prefixIcon: Icon(Icons.search_rounded, size: 18, color: inkMute),
                          suffixIcon: _query.isEmpty
                              ? null
                              : IconButton(
                                  icon: Icon(Icons.close_rounded, size: 17, color: inkSoft),
                                  onPressed: () {
                                    _searchCtrl.clear();
                                    setState(() => _query = '');
                                  },
                                ),
                          isDense: true,
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: hairline, width: 1),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(
                              color: ink.withValues(alpha: 0.34),
                              width: 1.2,
                            ),
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: hairline, width: 1),
                          ),
                        ),
                      ),
                    ),
                  ),

                if (_loading)
                  const SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: SizedBox.square(
                        dimension: 34,
                        child: PolyLiquidLoader(size: 34),
                      ),
                    ),
                  )
                else if (filtered.isEmpty)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(28),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 50,
                              height: 50,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(color: hairline, width: 1),
                              ),
                              alignment: Alignment.center,
                              child: Icon(
                                _tracks.isEmpty
                                    ? Icons.download_for_offline_outlined
                                    : Icons.search_off_rounded,
                                size: 23,
                                color: inkMute,
                              ),
                            ),
                            const SizedBox(height: 12),
                            Text(
                              _tracks.isEmpty
                                  ? tr('Пока нет скачанных треков')
                                  : tr('Ничего не найдено'),
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                                color: ink,
                              ),
                            ),
                            if (_tracks.isEmpty) ...[
                              const SizedBox(height: 6),
                              Text(
                                tr('Нажми «Скачать» в меню любого трека или плейлиста — файлы появятся здесь и в папке Music/Poly Music'),
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 12.2, color: inkSoft),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  )
                else
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 96),
                    sliver: SliverList.builder(
                      itemCount: filtered.length,
                      itemBuilder: (context, i) {
                        final t = filtered[i];
                        final key = '${t.source}:${t.id}';
                        final meta = _meta[key];
                        final busy = _redownloadingKeys.contains(key);
                        final active = _playingUrl != null &&
                            (_playingUrl == opaqueTrackMediaId(t) ||
                                (t.url.isNotEmpty && _playingUrl == t.url));
                        final dur = _fmtTrackDur(t.durationSec);
                        final cs = Theme.of(context).colorScheme;
                        return FlowTrackRowHighlight(
                          active: active,
                          hovered: false,
                          radius: 8,
                          showBottomHairline: i < filtered.length - 1,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: () => audio.playList(filtered, i, shuffle: false),
                            onLongPress: () => showTrackMenu(context, t),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 8,
                              ),
                              child: Row(
                                children: [
                                  _trackCoverThumb(
                                    t,
                                    cs,
                                    size: 42,
                                    radius: 7,
                                    isFlow: true,
                                    isDark: isDark,
                                  ),
                                  const SizedBox(width: 11),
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
                                            fontSize: 13.5,
                                            fontWeight: active
                                                ? FontWeight.w800
                                                : FontWeight.w600,
                                            color: ink,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Row(
                                          children: [
                                            Icon(
                                              Icons.download_done_rounded,
                                              size: 12,
                                              color: inkSoft,
                                            ),
                                            const SizedBox(width: 4),
                                            Expanded(
                                              child: Text(
                                                dur.isEmpty
                                                    ? t.artist
                                                    : '${t.artist} · $dur',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11.8,
                                                  color: inkSoft,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                  if (meta != null) ...[
                                    const SizedBox(width: 8),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 7,
                                        vertical: 2.5,
                                      ),
                                      decoration: BoxDecoration(
                                        color: ink.withValues(
                                          alpha: isDark ? 0.035 : 0.03,
                                        ),
                                        borderRadius: BorderRadius.circular(999),
                                        border: Border.all(
                                          color: hairlineStrong,
                                          width: 1,
                                        ),
                                      ),
                                      child: Text(
                                        '${meta.format} · ${_fmtBytesMb(meta.bytes)}',
                                        style: TextStyle(
                                          fontSize: 10.2,
                                          fontWeight: FontWeight.w600,
                                          color: inkSoft,
                                          fontFeatures: const [
                                            FontFeature.tabularFigures(),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                  const SizedBox(width: 4),
                                  if (busy)
                                    const Padding(
                                      padding: EdgeInsets.symmetric(horizontal: 6),
                                      child: SizedBox(
                                        width: 18,
                                        height: 18,
                                        child: PolyLiquidLoader(size: 18),
                                      ),
                                    )
                                  else
                                    IconButton(
                                      tooltip: tr('Перекачать'),
                                      visualDensity: VisualDensity.compact,
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints.tightFor(
                                        width: 30,
                                        height: 30,
                                      ),
                                      onPressed: () => _redownloadOne(t),
                                      icon: Icon(
                                        Icons.refresh_rounded,
                                        size: 17,
                                        color: inkSoft,
                                      ),
                                    ),
                                  IconButton(
                                    tooltip: tr('Удалить загрузку'),
                                    visualDensity: VisualDensity.compact,
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints.tightFor(
                                      width: 30,
                                      height: 30,
                                    ),
                                    onPressed: busy ? null : () => _removeOne(t),
                                    icon: Icon(
                                      Icons.delete_outline_rounded,
                                      size: 17,
                                      color: inkMute,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

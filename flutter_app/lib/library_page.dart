// Медиатека: stats tiles, Плейлисты / Любимое switch, playlist grid, playlist screen,
// «В плейлист…» sheet and the sleep timer sheet.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'api.dart';
import 'art.dart';
import 'artist_page.dart' show ArtistPage, downloadsVersion;
import 'color_pipette.dart' show buildColorToolButtons, colorToHex, isHexColorString, parseHexColor;
import 'confirm_dialog.dart';
import 'crop_page.dart';
import 'desktop/desktop_dialogs.dart'
    show showDesktopAddToPlaylistDialog, showDesktopSleepDialog;
import 'desktop/desktop_theme_tokens.dart' show DesktopNavScope;
import 'downloads_page.dart';
import 'flow_surface.dart' show FlowPlasmaTarget, FlowSurfaceCanvas, FlowSurfaceMode;
import 'history.dart';
import 'i18n.dart';
import 'import_page.dart' show openImport;
import 'main.dart' show audio, TrackGroup, MiniPlayer, SelectAllButton;
import 'music_folder.dart' show getMusicFolderDisplayPath, inspectOfflineTracksMeta;
import 'offline_manager.dart';
import 'player_extras.dart' show favoritesVersion, PillSwitch;
import 'poly_settings_controls.dart' show PolySettingsSwitch;
import 'profile_page.dart' show profileVersion;
import 'search_source_preset.dart' show artistSourceDisplayLabel, normalizeArtistSource;
import 'selection.dart';
import 'settings_page.dart' show SettingsIcon, tick;
import 'shared_playlist_page.dart';
import 'smart_wave.dart' show toggleTrackFavoriteWithWave;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart';
import 'sync.dart' show syncVersion;
import 'theme.dart' show isFlowSurfacePreset;
import 'year_review_data.dart' show shouldShowPublicYearReviewBanner;
import 'year_review_page.dart' show YearReviewBannerCard;
import 'tile_order.dart';
import 'week_page.dart';

/// Bumped when playlists change.
final playlistsVersion = ValueNotifier<int>(0);

const _favIconsMap = <String, IconData>{
  'favorite': Icons.favorite_rounded,
  'local_fire_department': Icons.local_fire_department_rounded,
  'star': Icons.star_rounded,
  'auto_awesome': Icons.auto_awesome_rounded,
  'bolt': Icons.bolt_rounded,
  'headphones': Icons.headphones_rounded,
  'album': Icons.album_rounded,
  'diamond': Icons.diamond_rounded,
};

const _favStylePresets = <(String, String, Color, Color, Color)>[
  ('accent', 'По теме', Color(0x00000000), Color(0x00000000), Color(0x00000000)),
  ('violet', 'Фиолет', Color(0xFFC4ABFF), Color(0xFF5835C4), Color(0xFFF6F2FF)),
  ('indigo', 'Индиго', Color(0xFFA5B4FC), Color(0xFF3730A3), Color(0xFFEEF2FF)),
  ('ocean', 'Океан', Color(0xFF7CC4FF), Color(0xFF1B56B5), Color(0xFFF0F7FF)),
  ('teal', 'Бирюза', Color(0xFF72EFDD), Color(0xFF0F766E), Color(0xFFF0FDFA)),
  ('emerald', 'Изумруд', Color(0xFF7BE3B7), Color(0xFF136B4A), Color(0xFFEDFFF7)),
  ('lime', 'Лайм', Color(0xFFBEF264), Color(0xFF3F6212), Color(0xFFF7FEE7)),
  ('amber', 'Янтарь', Color(0xFFFFC078), Color(0xFFC44D12), Color(0xFFFFF7ED)),
  ('sunset', 'Закат', Color(0xFFFFB076), Color(0xFFB83B0A), Color(0xFFFFF5EB)),
  ('crimson', 'Рубин', Color(0xFFFF8787), Color(0xFF9E1B28), Color(0xFFFFF2F2)),
  ('rose', 'Роза', Color(0xFFFF85B3), Color(0xFFB8326A), Color(0xFFFFF5F9)),
  ('obsidian', 'Графит', Color(0xFFA1A1AA), Color(0xFF27272A), Color(0xFFFAFAFA)),
];

(Color, Color, Color) _resolveFavStyleColors(BuildContext context, String styleKey) {
  for (final s in _favStylePresets) {
    if (s.$1 == styleKey && s.$1 != 'accent') return (s.$3, s.$4, s.$5);
  }
  final custom = parseHexColor(styleKey);
  if (custom != null) {
    final hsl = HSLColor.fromColor(custom);
    final s = hsl.saturation < 0.08 ? hsl.saturation : hsl.saturation.clamp(0.45, 0.92);
    final c1 = HSLColor.fromAHSL(1, hsl.hue, s, (hsl.lightness + 0.2).clamp(0.68, 0.82)).toColor();
    final c2 = HSLColor.fromAHSL(1, (hsl.hue + 8) % 360, s, (hsl.lightness - 0.16).clamp(0.2, 0.42)).toColor();
    final fg = HSLColor.fromAHSL(1, hsl.hue, math.min(0.6, s), 0.96).toColor();
    return (c1, c2, fg);
  }
  final isDark = Theme.of(context).brightness == Brightness.dark;
  if (isDark) {
    return (
      const Color(0xFF1A1A20),
      const Color(0xFF0A0A0D),
      const Color(0xFFF6F6F8),
    );
  }
  return (
    const Color(0xFF202126),
    const Color(0xFF0D0D10),
    const Color(0xFFF4F3EE),
  );
}

Widget favTileCoverWidget(BuildContext context, {double? iconSize}) {
  final tl = TileOrder.instance;
  final custom = tl.favCover;
  if (custom != null && custom.isNotEmpty) {
    return artImage(custom);
  }
  final (c1, c2, fg) = _resolveFavStyleColors(context, tl.favStyle);
  final icon = _favIconsMap[tl.favIcon] ?? Icons.favorite_rounded;
  return LayoutBuilder(builder: (context, c) {
    final sz = iconSize ?? (c.maxWidth.isFinite && c.maxWidth > 0 ? c.maxWidth * 0.42 : 48.0);
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [c1, c2],
        ),
      ),
      child: Center(child: Icon(icon, size: sz, color: fg)),
    );
  });
}

Future<String?> _pickAndUploadSquareCover(BuildContext context) async {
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

Future<void> showCustomizeFavoritesSheet(BuildContext context) async {
  await TileOrder.instance.load();
  if (!context.mounted) return;
  final messenger = ScaffoldMessenger.of(context);
  final isFlowOuter = isFlowSurfacePreset();
  final isDarkOuter = Theme.of(context).brightness == Brightness.dark;
  var busy = false;
  await showModalBottomSheet(
    context: context,
    backgroundColor: isFlowOuter
        ? (isDarkOuter ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
        : null,
    showDragHandle: true,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 540),
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setSheet) {
        final cs = Theme.of(ctx).colorScheme;
        final isFlow = isFlowSurfacePreset();
        final isDark = Theme.of(ctx).brightness == Brightness.dark;
        final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
        final flowInkSoft = flowInk.withValues(alpha: isDark ? 0.56 : 0.60);
        final flowHairline = flowInk.withValues(alpha: isDark ? 0.12 : 0.12);
        final flowHairlineStrong = flowInk.withValues(alpha: isDark ? 0.20 : 0.18);
        final flowPriFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
        final flowSurface = isDark ? const Color(0xFF0A0B0E) : const Color(0xFFFFFFFF);
        final tl = TileOrder.instance;
        final hasImg = tl.favCover != null && tl.favCover!.isNotEmpty;
        final isDefault = !hasImg && tl.favIcon == 'favorite' && tl.favStyle == 'accent';
        void notifyAll() {
          favoritesVersion.value++;
          playlistsVersion.value++;
          profileVersion.value++;
        }

        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tr('Оформление плитки'),
                  style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w800,
                    color: isFlow ? flowInk : null,
                  ),
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: isFlow ? flowSurface : cs.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(isFlow ? 16 : 24),
                    border: isFlow ? Border.all(color: flowHairline, width: 1) : null,
                  ),
                  child: Row(children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(isFlow ? 12 : 22),
                      child: SizedBox.square(
                        dimension: 84,
                        child: favTileCoverWidget(ctx, iconSize: 36),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tr('Любимое'),
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: isFlow ? flowInk : null,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            tr('Синхронизируется между телефоном и сайтом'),
                            style: TextStyle(
                              fontSize: 12.5,
                              color: isFlow ? flowInkSoft : cs.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 10),
                          Wrap(spacing: 8, runSpacing: 8, children: [
                            FilledButton.tonalIcon(
                              style: isFlow
                                  ? FilledButton.styleFrom(
                                      backgroundColor: flowInk,
                                      foregroundColor: flowPriFg,
                                      elevation: 0,
                                      shape: const StadiumBorder(),
                                      visualDensity: VisualDensity.compact,
                                      padding: const EdgeInsets.symmetric(horizontal: 12),
                                    )
                                  : FilledButton.styleFrom(
                                      visualDensity: VisualDensity.compact,
                                      padding: const EdgeInsets.symmetric(horizontal: 12),
                                    ),
                              onPressed: busy
                                  ? null
                                  : () async {
                                      setSheet(() => busy = true);
                                      try {
                                        final url = await _pickAndUploadSquareCover(ctx);
                                        if (url != null) {
                                          await tl.setFavVisual(cover: url);
                                          notifyAll();
                                          messenger.showSnackBar(SnackBar(content: Text(tr('Обложка обновлена'))));
                                        }
                                      } catch (_) {
                                        messenger.showSnackBar(SnackBar(content: Text(tr('Не удалось загрузить обложку'))));
                                      } finally {
                                        if (ctx.mounted) setSheet(() => busy = false);
                                      }
                                    },
                              icon: busy
                                  ? const SizedBox.square(dimension: 16, child: PolyLiquidLoader(strokeWidth: 2))
                                  : const Icon(Icons.photo_library_rounded, size: 18),
                              label: Text(tr('Загрузить из галереи')),
                            ),
                            if (!isDefault)
                              IconButton.filledTonal(
                                style: isFlow
                                    ? IconButton.styleFrom(
                                        backgroundColor: Colors.transparent,
                                        foregroundColor: flowInk,
                                        side: BorderSide(color: flowHairlineStrong, width: 1),
                                        visualDensity: VisualDensity.compact,
                                      )
                                    : null,
                                visualDensity: VisualDensity.compact,
                                tooltip: tr('Сбросить оформление'),
                                onPressed: busy
                                    ? null
                                    : () async {
                                        if (!await showPolyConfirmDialog(
                                          ctx,
                                          title: tr('Сбросить оформление?'),
                                          message: tr('Обложка, значок и палитра плитки «Любимое» вернутся к стандартным.'),
                                          isDanger: false,
                                        )) {
                                          return;
                                        }
                                        await tl.resetFavVisual();
                                        notifyAll();
                                        if (ctx.mounted) setSheet(() {});
                                        messenger.showSnackBar(SnackBar(content: Text(tr('Оформление сброшено'))));
                                      },
                                icon: const Icon(Icons.restart_alt_rounded, size: 18),
                              ),
                          ]),
                        ],
                      ),
                    ),
                  ]),
                ),
                const SizedBox(height: 16),
                Text(
                  tr('Значок').toUpperCase(),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.8,
                    color: isFlow ? flowInkSoft : cs.primary,
                  ),
                ),
                const SizedBox(height: 8),
                GridView.count(
                  crossAxisCount: 4,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  childAspectRatio: 1.55,
                  children: [
                    for (final e in _favIconsMap.entries)
                      Builder(builder: (_) {
                        final on = !hasImg && tl.favIcon == e.key;
                        return Material(
                          color: isFlow
                              ? (on ? flowInk : flowSurface)
                              : (on ? cs.primaryContainer : cs.surfaceContainerHigh),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(isFlow ? 12 : 16),
                            side: isFlow
                                ? BorderSide(color: on ? flowInk : flowHairline, width: 1)
                                : BorderSide.none,
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: () async {
                              tick();
                              await tl.setFavVisual(icon: e.key, clearCover: true);
                              notifyAll();
                              if (ctx.mounted) setSheet(() {});
                            },
                            child: Center(
                              child: Icon(
                                e.value,
                                size: 24,
                                color: isFlow
                                    ? (on ? flowPriFg : flowInkSoft)
                                    : (on ? cs.onPrimaryContainer : cs.onSurfaceVariant),
                              ),
                            ),
                          ),
                        );
                      }),
                  ],
                ),
                const SizedBox(height: 16),
                Builder(builder: (_) {
                  final customHex = !hasImg && isHexColorString(tl.favStyle);
                  final seedColor = parseHexColor(tl.favStyle) ?? _resolveFavStyleColors(ctx, tl.favStyle).$1;
                  return Row(
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            Text(
                              tr('Палитра').toUpperCase(),
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 0.8,
                                color: isFlow ? flowInkSoft : cs.primary,
                              ),
                            ),
                            if (customHex) ...[
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: isFlow ? flowSurface : cs.primaryContainer,
                                  borderRadius: BorderRadius.circular(8),
                                  border: isFlow ? Border.all(color: flowHairlineStrong, width: 1) : null,
                                ),
                                child: Text(
                                  tl.favStyle.toUpperCase(),
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: isFlow ? flowInk : cs.onPrimaryContainer,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      for (final (idx, tool) in buildColorToolButtons(
                        context: ctx,
                        currentColor: seedColor,
                        isCustomSelected: customHex,
                        size: 34,
                        onColorPicked: (picked) async {
                          tick();
                          await tl.setFavVisual(style: colorToHex(picked), clearCover: true);
                          notifyAll();
                          if (ctx.mounted) setSheet(() {});
                        },
                      ).indexed) ...[
                        if (idx > 0) const SizedBox(width: 8),
                        tool,
                      ],
                    ],
                  );
                }),
                const SizedBox(height: 8),
                GridView.count(
                  crossAxisCount: 2,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  childAspectRatio: 3.4,
                  children: [
                    for (final s in _favStylePresets)
                      Builder(builder: (_) {
                        final on = !hasImg && tl.favStyle == s.$1;
                        final (c1, c2, _) = _resolveFavStyleColors(ctx, s.$1);
                        return Material(
                          color: isFlow
                              ? (on ? flowInk : flowSurface)
                              : (on ? cs.primaryContainer : cs.surfaceContainerHigh),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(isFlow ? 12 : 14),
                            side: isFlow
                                ? BorderSide(color: on ? flowInk : flowHairline, width: 1)
                                : BorderSide.none,
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: () async {
                              tick();
                              await tl.setFavVisual(style: s.$1, clearCover: true);
                              notifyAll();
                              if (ctx.mounted) setSheet(() {});
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 12),
                              child: Row(children: [
                                Container(
                                  width: 20,
                                  height: 20,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    gradient: LinearGradient(colors: [c1, c2], begin: Alignment.topLeft, end: Alignment.bottomRight),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    tr(s.$2),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: isFlow
                                          ? (on ? flowPriFg : flowInk)
                                          : (on ? cs.onPrimaryContainer : cs.onSurface),
                                    ),
                                  ),
                                ),
                              ]),
                            ),
                          ),
                        );
                      }),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}

Future<void> showCustomizePlaylistCoverSheet(BuildContext context, PlaylistInfo p) async {
  await TileOrder.instance.load();
  if (!context.mounted) return;
  final messenger = ScaffoldMessenger.of(context);
  final tl = TileOrder.instance;
  final hasCustom = tl.playlistCover(p.id) != null;
  final isFlowOuter = isFlowSurfacePreset();
  final isDarkOuter = Theme.of(context).brightness == Brightness.dark;
  final choice = await showModalBottomSheet<String>(
    context: context,
    backgroundColor: isFlowOuter
        ? (isDarkOuter ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
        : null,
    showDragHandle: true,
    constraints: const BoxConstraints(maxWidth: 480),
    builder: (ctx) {
      final isFlow = isFlowSurfacePreset();
      final isDark = Theme.of(ctx).brightness == Brightness.dark;
      final ink = isFlow ? (isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012)) : null;
      final sub = isFlow ? ink!.withValues(alpha: 0.56) : null;
      return SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            tileColor: Colors.transparent,
            leading: Icon(Icons.photo_library_rounded, color: ink),
            title: Text(tr('Загрузить из галереи'), style: ink != null ? TextStyle(color: ink) : null),
            subtitle: Text(
              tr('Синхронизируется между телефоном и сайтом'),
              style: sub != null ? TextStyle(color: sub) : null,
            ),
            onTap: () => Navigator.pop(ctx, 'pick'),
          ),
          if (hasCustom)
            ListTile(
              tileColor: Colors.transparent,
              leading: Icon(Icons.delete_outline_rounded, color: ink),
              title: Text(tr('Сбросить обложку'), style: ink != null ? TextStyle(color: ink) : null),
              onTap: () => Navigator.pop(ctx, 'reset'),
            ),
        ]),
      );
    },
  );
  if (choice == null || !context.mounted) return;
  if (choice == 'reset') {
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Сбросить обложку?'),
      message: tr('Своя обложка плейлиста «{n}» будет удалена.').replaceAll('{n}', p.name),
    )) {
      return;
    }
    await tl.setPlaylistCover(p.id, null);
    playlistsVersion.value++;
    profileVersion.value++;
    messenger.showSnackBar(SnackBar(content: Text(tr('Обложка сброшена'))));
    return;
  }
  try {
    final url = await _pickAndUploadSquareCover(context);
    if (url != null) {
      await tl.setPlaylistCover(p.id, url);
      playlistsVersion.value++;
      profileVersion.value++;
      messenger.showSnackBar(SnackBar(content: Text(tr('Обложка обновлена'))));
    }
  } catch (_) {
    messenger.showSnackBar(SnackBar(content: Text(tr('Не удалось загрузить обложку'))));
  }
}

bool trackMatchesQuery(Track t, String rawQuery) {
  final q = rawQuery.trim().toLowerCase();
  if (q.isEmpty) return true;
  return t.title.toLowerCase().contains(q) || t.artist.toLowerCase().contains(q);
}

/// Compact M3 stadium filter pill (kept exported for SharedPlaylistPage & sheets).
class PlaylistSearchPill extends StatelessWidget {
  const PlaylistSearchPill({
    super.key,
    required this.controller,
    required this.hint,
    required this.onChanged,
    this.autofocus = true,
  });

  final TextEditingController controller;
  final String hint;
  final ValueChanged<String> onChanged;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final flowBorder = flowInk.withValues(alpha: isDark ? 0.14 : 0.13);
    final flowFill = isDark ? Colors.white.withValues(alpha: 0.036) : Colors.white;
    final radius = BorderRadius.all(Radius.circular(isFlow ? 12 : 22));
    return SizedBox(
      height: 44,
      child: ValueListenableBuilder<TextEditingValue>(
        valueListenable: controller,
        builder: (context, val, _) => TextField(
          controller: controller,
          autofocus: autofocus,
          onChanged: onChanged,
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: isFlow ? flowInk : null,
          ),
          decoration: InputDecoration(
            hintText: hint,
            hintStyle: TextStyle(
              fontSize: 14,
              color: isFlow ? flowInk.withValues(alpha: 0.42) : cs.onSurfaceVariant,
            ),
            filled: true,
            fillColor: isFlow ? flowFill : cs.surfaceContainerHigh,
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            prefixIcon: Icon(
              Icons.search_rounded,
              size: 20,
              color: isFlow ? flowInk.withValues(alpha: 0.46) : cs.onSurfaceVariant,
            ),
            prefixIconConstraints: const BoxConstraints(minWidth: 40, minHeight: 44),
            suffixIcon: val.text.isEmpty
                ? null
                : IconButton(
                    visualDensity: VisualDensity.compact,
                    iconSize: 18,
                    icon: Icon(
                      Icons.close_rounded,
                      color: isFlow ? flowInk.withValues(alpha: 0.54) : cs.onSurfaceVariant,
                    ),
                    onPressed: () {
                      controller.clear();
                      onChanged('');
                    },
                  ),
            border: OutlineInputBorder(
              borderRadius: radius,
              borderSide: isFlow ? BorderSide(color: flowBorder, width: 1) : BorderSide.none,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: radius,
              borderSide: isFlow ? BorderSide(color: flowBorder, width: 1) : BorderSide.none,
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: radius,
              borderSide: isFlow
                  ? BorderSide(color: flowInk.withValues(alpha: 0.34), width: 1.2)
                  : BorderSide.none,
            ),
          ),
        ),
      ),
    );
  }
}

/// Round action buttons next to a list header — all the same size, scaled on narrow screens.
ButtonStyle _roundBtnFor(BuildContext context) {
  final w = MediaQuery.sizeOf(context).width;
  final s = w < 325 ? 38.0 : (w < 375 ? 42.0 : 48.0);
  return IconButton.styleFrom(
    fixedSize: Size.square(s),
    minimumSize: Size.square(s),
    padding: EdgeInsets.zero,
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    iconSize: s <= 38 ? 19 : 22,
  );
}

/// «Все треки 142» with round actions on the right.
class _ListHeader extends StatelessWidget {
  const _ListHeader({required this.title, required this.count, this.actions = const []});
  final String title;
  final int count;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final compact = MediaQuery.sizeOf(context).width < 340;
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Row(children: [
        Expanded(
          child: Text.rich(
            TextSpan(children: [
              TextSpan(text: title, style: t.textTheme.titleLarge),
              TextSpan(text: '  $count', style: t.textTheme.titleSmall?.copyWith(color: t.colorScheme.onSurfaceVariant)),
            ]),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        for (final a in actions) Padding(padding: EdgeInsets.only(left: compact ? 6 : 8), child: a),
      ]),
    );
  }
}

String tracksWord(int n) {
  final m10 = n % 10, m100 = n % 100;
  if (appLang.value != 'ru') return n == 1 ? '$n track' : '$n tracks';
  if (m10 == 1 && m100 != 11) return '$n трек';
  if (m10 >= 2 && m10 <= 4 && (m100 < 10 || m100 >= 20)) return '$n трека';
  return '$n треков';
}

bool _trackMatchesQueryLower(Track t, String qLower) {
  return t.title.toLowerCase().contains(qLower) || t.artist.toLowerCase().contains(qLower);
}

class _InlineM3SearchBar extends StatelessWidget {
  const _InlineM3SearchBar({
    required this.controller,
    required this.focusNode,
    required this.hint,
    required this.onChanged,
    required this.onClose,
    this.compact = false,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String hint;
  final ValueChanged<String> onChanged;
  final VoidCallback onClose;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    return Container(
      constraints: BoxConstraints(minHeight: compact ? 40 : 46),
      decoration: BoxDecoration(
        color: isFlow
            ? (isDark ? Colors.white.withValues(alpha: 0.036) : Colors.white)
            : cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(isFlow ? 12 : 24),
        border: isFlow
            ? Border.all(
                color: flowInk.withValues(alpha: isDark ? 0.14 : 0.13),
                width: 1,
              )
            : null,
      ),
      alignment: Alignment.center,
      child: TextField(
        controller: controller,
        focusNode: focusNode,
        onChanged: onChanged,
        textInputAction: TextInputAction.search,
        style: TextStyle(fontSize: compact ? 14 : 15, color: isFlow ? flowInk : null),
        decoration: InputDecoration(
          isDense: true,
          hintText: hint,
          hintStyle: TextStyle(
            fontSize: compact ? 14 : 15,
            color: isFlow ? flowInk.withValues(alpha: 0.42) : cs.onSurfaceVariant,
          ),
          prefixIcon: Icon(
            Icons.search_rounded,
            size: 20,
            color: isFlow ? flowInk.withValues(alpha: 0.48) : cs.onSurfaceVariant,
          ),
          prefixIconConstraints: const BoxConstraints(minWidth: 42, minHeight: 38),
          suffixIcon: IconButton(
            tooltip: tr('Закрыть поиск'),
            visualDensity: VisualDensity.compact,
            icon: Icon(
              Icons.close_rounded,
              size: 20,
              color: isFlow ? flowInk.withValues(alpha: 0.56) : cs.onSurfaceVariant,
            ),
            onPressed: onClose,
          ),
          border: InputBorder.none,
          contentPadding: EdgeInsets.symmetric(vertical: compact ? 9 : 12),
        ),
      ),
    );
  }
}

class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key});
  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  int view = 0;
  int _flowTab = 0; // 0=Любимое, 1=Плейлисты, 2=Подписки, 3=Загрузки, 4=История
  bool _searching = false;
  String _query = '';
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    if (TileOrder.instance.order.isEmpty) {
      TileOrder.instance.load().then((_) {
        if (mounted) setState(() {});
      }).catchError((_) {});
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _toggleSearch() {
    tick();
    setState(() {
      _searching = !_searching;
      if (!_searching) {
        _query = '';
        _searchCtrl.clear();
      }
    });
    if (_searching) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _searchFocus.requestFocus();
      });
    } else {
      _searchFocus.unfocus();
    }
  }

  void _closeSearch() {
    if (!_searching && _query.isEmpty) return;
    setState(() {
      _searching = false;
      _query = '';
      _searchCtrl.clear();
    });
    _searchFocus.unfocus();
  }

  Widget _buildViewToggleButton(BuildContext context, {ButtonStyle? style}) {
    final isList = TileOrder.instance.isListView;
    return IconButton.filledTonal(
      style: style,
      tooltip: isList ? tr('Вид плитками') : tr('Вид списка'),
      onPressed: () async {
        tick();
        await TileOrder.instance.toggleView();
        playlistsVersion.value++;
        if (mounted) setState(() {});
      },
      icon: Icon(isList ? Icons.grid_view_rounded : Icons.format_list_bulleted_rounded),
    );
  }

  Widget _buildLandscapeTopBar(BuildContext context, ThemeData t) {
    return LayoutBuilder(
      builder: (context, c) {
        final barW = c.maxWidth;
        final btnCount = view == 0 ? 4 : 3;
        final ultraNarrow = barW < (view == 0 ? 390 : 350);
        final btnDim = barW < 310 ? 30.0 : (ultraNarrow ? 32.0 : 36.0);
        final btnGap = ultraNarrow ? 4.0 : 6.0;
        final btnStyle = IconButton.styleFrom(
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          minimumSize: Size.square(btnDim),
          fixedSize: Size.square(btnDim),
          padding: EdgeInsets.zero,
          iconSize: barW < 310 ? 16 : (ultraNarrow ? 17 : 19),
        );
        final showSwitchIcons = barW >= (view == 0 ? 480 : 440);
        final maxAvailForSwitch = math.max(
          76.0,
          barW - (btnDim * btnCount + btnGap * (btnCount - 1) + (ultraNarrow ? 68.0 : 104.0)),
        );
        final switchMaxW = math.min(showSwitchIcons ? 224.0 : 172.0, maxAvailForSwitch);
        return Row(
          children: [
            Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  tr('Медиатека'),
                  maxLines: 1,
                  style: t.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
                ),
              ),
            ),
            SizedBox(width: ultraNarrow ? 6 : 8),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: switchMaxW),
              child: PillSwitch(
                dense: true,
                items: [
                  (showSwitchIcons ? Icons.queue_music_rounded : null, tr('Плейлисты')),
                  (showSwitchIcons ? Icons.music_note_rounded : null, tr('Треки')),
                ],
                selected: view,
                onChanged: (i) {
                  if (i != 1) _tracksSel?.clear();
                  setState(() => view = i);
                },
              ),
            ),
            SizedBox(width: ultraNarrow ? 6 : 8),
            _searching
                ? IconButton.filled(
                    style: btnStyle,
                    tooltip: tr('Поиск по медиатеке'),
                    onPressed: _toggleSearch,
                    icon: const Icon(Icons.search_rounded),
                  )
                : IconButton.filledTonal(
                    style: btnStyle,
                    tooltip: tr('Поиск по медиатеке'),
                    onPressed: _toggleSearch,
                    icon: const Icon(Icons.search_rounded),
                  ),
            if (view == 0) ...[
              SizedBox(width: btnGap),
              _buildViewToggleButton(context, style: btnStyle),
            ],
            SizedBox(width: btnGap),
            IconButton.filledTonal(
              style: btnStyle,
              tooltip: tr('История'),
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const HistoryPage())),
              icon: const Icon(Icons.history_rounded),
            ),
            SizedBox(width: btnGap),
            IconButton.filledTonal(
              style: btnStyle,
              tooltip: tr('Новый плейлист'),
              onPressed: () => newPlaylistDialog(context),
              icon: const Icon(Icons.add_rounded),
            ),
            if (!kIsWeb) ...[
              SizedBox(width: btnGap),
              IconButton.filledTonal(
                style: btnStyle,
                tooltip: tr('Скачанное'),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const DownloadsPage()),
                ),
                icon: const Icon(Icons.download_done_rounded),
              ),
            ],
          ],
        );
      },
    );
  }

  TrackSelection? _tracksSel;

  Widget _buildFlowLibrary(BuildContext context) {
    final mqSize = MediaQuery.sizeOf(context);
    final screenW = mqSize.width;
    final isShort = mqSize.height < 460;
    final hPad = screenW < 340 ? 12.0 : 16.0;
    final topBtnDim = screenW < 340 ? 32.0 : 34.0;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkMute = ink.withValues(alpha: isDark ? 0.42 : 0.46);
    final hairline = ink.withValues(alpha: isDark ? 0.10 : 0.11);
    final hairlineStrong = ink.withValues(alpha: isDark ? 0.18 : 0.18);
    final priFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);

    final topBtnStyle = IconButton.styleFrom(
      visualDensity: VisualDensity.compact,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      minimumSize: Size.square(topBtnDim),
      fixedSize: Size.square(topBtnDim),
      padding: EdgeInsets.zero,
      iconSize: 17,
      foregroundColor: ink,
      backgroundColor: Colors.transparent,
      side: BorderSide(color: hairlineStrong, width: 1),
    );
    final topBtnSolidStyle = IconButton.styleFrom(
      visualDensity: VisualDensity.compact,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      minimumSize: Size.square(topBtnDim),
      fixedSize: Size.square(topBtnDim),
      padding: EdgeInsets.zero,
      iconSize: 17,
      foregroundColor: priFg,
      backgroundColor: ink,
    );

    final tabs = <String>[
      tr('Любимое'),
      tr('Плейлисты'),
      tr('Подписки'),
      tr('Загрузки'),
      tr('История'),
    ];
    final searchHint = switch (_flowTab) {
      0 => tr('Поиск в любимом…'),
      1 => tr('Поиск плейлистов и треков…'),
      2 => tr('Поиск подписок и артистов…'),
      3 => tr('Поиск по скачанным трекам…'),
      _ => tr('Поиск по истории…'),
    };
    const libPlasma = FlowPlasmaTarget(
      centerX: 0.90,
      centerY: 0.11,
      spread: 0.40,
      intensity: 0.42,
      paletteMix: 0.92,
      safeLeftPx: 270,
      minSafeLeft: 0.70,
      maxSafeLeft: 0.78,
    );

    return WithSelection(
      floating: _flowTab == 0 || _flowTab == 4,
      allTracks: () => _latestAllVisible,
      onRemove: _flowTab == 0
          ? (ts) async {
              for (final x in ts) {
                await toggleTrackFavoriteWithWave(x);
              }
              favoritesVersion.value++;
            }
          : null,
      builder: (context, sel) {
        _tracksSel = sel;
        final bottomPad = sel.active ? 92.0 : (isShort ? 20.0 : 28.0);
        final list = ColoredBox(
          color: bg,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Positioned.fill(
                child: IgnorePointer(
                  child: FlowSurfaceCanvas(
                    mode: FlowSurfaceMode.halftoneWave,
                    isLight: !isDark,
                    plasmaTarget: libPlasma,
                  ),
                ),
              ),
              CustomScrollView(
                scrollCacheExtent: const ScrollCacheExtent.pixels(450.0),
                slivers: [
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(hPad, isShort ? 8 : 12, hPad, 0),
                    sliver: SliverList.list(
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    tr('МЕДИАТЕКА').toUpperCase(),
                                    style: TextStyle(
                                      fontSize: 9.2,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: 1.5,
                                      color: inkMute,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  FittedBox(
                                    fit: BoxFit.scaleDown,
                                    alignment: Alignment.centerLeft,
                                    child: Text(
                                      tr('Медиатека'),
                                      maxLines: 1,
                                      style: TextStyle(
                                        fontSize: 26,
                                        fontWeight: FontWeight.w800,
                                        letterSpacing: -0.85,
                                        height: 1.06,
                                        color: ink,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            IconButton(
                              style: _searching ? topBtnSolidStyle : topBtnStyle,
                              tooltip: tr('Поиск по медиатеке'),
                              onPressed: _toggleSearch,
                              icon: const Icon(Icons.search_rounded),
                            ),
                            if (_flowTab == 1) ...[
                              const SizedBox(width: 6),
                              IconButton(
                                style: topBtnStyle,
                                tooltip: TileOrder.instance.isListView
                                    ? tr('Вид плитками')
                                    : tr('Вид списка'),
                                onPressed: () async {
                                  tick();
                                  await TileOrder.instance.toggleView();
                                  playlistsVersion.value++;
                                  if (mounted) setState(() {});
                                },
                                icon: Icon(
                                  TileOrder.instance.isListView
                                      ? Icons.grid_view_rounded
                                      : Icons.format_list_bulleted_rounded,
                                ),
                              ),
                            ],
                            const SizedBox(width: 6),
                            IconButton(
                              style: topBtnStyle,
                              tooltip: tr('Перенос музыки'),
                              onPressed: () {
                                tick();
                                unawaited(openImport(context));
                              },
                              icon: const Icon(Icons.move_to_inbox_outlined),
                            ),
                            const SizedBox(width: 6),
                            IconButton(
                              style: topBtnSolidStyle,
                              tooltip: tr('Новый плейлист'),
                              onPressed: () => newPlaylistDialog(context),
                              icon: const Icon(Icons.add_rounded),
                            ),
                          ],
                        ),
                        if (_searching) ...[
                          const SizedBox(height: 10),
                          _InlineM3SearchBar(
                            controller: _searchCtrl,
                            focusNode: _searchFocus,
                            hint: searchHint,
                            compact: isShort,
                            onChanged: (v) => setState(() => _query = v),
                            onClose: _closeSearch,
                          ),
                        ],
                        const SizedBox(height: 10),
                        if (!_searching || _query.trim().isEmpty) ...[
                          if (shouldShowPublicYearReviewBanner()) ...[
                            const YearReviewBannerCard(compact: true),
                            const SizedBox(height: 10),
                          ],
                        ],
                        // Clean 2px-underline Flow Surface tabs (ZERO bulky M3 pills)
                        Container(
                          decoration: BoxDecoration(
                            border: Border(
                              bottom: BorderSide(color: hairline, width: 1),
                            ),
                          ),
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                for (var i = 0; i < tabs.length; i++) ...[
                                  if (i > 0) SizedBox(width: screenW < 360 ? 12 : 16),
                                  GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () {
                                      if (i == _flowTab) return;
                                      tick();
                                      sel.clear();
                                      setState(() => _flowTab = i);
                                    },
                                    child: IntrinsicWidth(
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        crossAxisAlignment: CrossAxisAlignment.stretch,
                                        children: [
                                          Padding(
                                            padding: const EdgeInsets.only(top: 4, bottom: 9),
                                            child: Text(
                                              tabs[i],
                                              maxLines: 1,
                                              style: TextStyle(
                                                fontSize: 12.6,
                                                fontWeight: _flowTab == i
                                                    ? FontWeight.w700
                                                    : FontWeight.w500,
                                                letterSpacing: -0.15,
                                                color: _flowTab == i
                                                    ? ink
                                                    : ink.withValues(alpha: isDark ? 0.44 : 0.48),
                                              ),
                                            ),
                                          ),
                                          AnimatedContainer(
                                            duration: const Duration(milliseconds: 180),
                                            curve: Curves.easeOutCubic,
                                            height: 2,
                                            decoration: BoxDecoration(
                                              color: _flowTab == i
                                                  ? ink
                                                  : Colors.transparent,
                                              borderRadius: BorderRadius.circular(2),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                    ),
                  ),
                  if (_flowTab == 0)
                    _FlowLibraryFavoritesSliver(
                      query: _query,
                      selection: sel,
                      hPad: hPad,
                      bottomPad: bottomPad,
                    )
                  else if (_flowTab == 1)
                    _PlaylistGrid(query: _query, hPad: hPad, bottomPad: bottomPad)
                  else if (_flowTab == 2)
                    _FlowLibrarySubscriptionsSliver(
                      query: _query,
                      hPad: hPad,
                      bottomPad: bottomPad,
                    )
                  else if (_flowTab == 3)
                    _FlowLibraryDownloadsSliver(
                      query: _query,
                      hPad: hPad,
                      bottomPad: bottomPad,
                    )
                  else
                    _FlowLibraryHistorySliver(
                      query: _query,
                      selection: sel,
                      hPad: hPad,
                      bottomPad: bottomPad,
                    ),
                ],
              ),
            ],
          ),
        );
        if (screenW >= 900) {
          return Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 900),
              child: list,
            ),
          );
        }
        return list;
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (isFlowSurfacePreset()) {
      return _buildFlowLibrary(context);
    }
    final t = Theme.of(context);
    final mqSize = MediaQuery.sizeOf(context);
    final screenW = mqSize.width;
    final isShort = mqSize.height < 460;
    final hPad = screenW < 315 ? 10.0 : (screenW < 360 ? 12.0 : 16.0);
    final topBtnDim = screenW < 340 ? 34.0 : (screenW < 410 ? 38.0 : 40.0);
    final topBtnGap = screenW < 340 ? 5.0 : 6.0;
    final isDark = t.brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final canvasBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final topBtnStyle = IconButton.styleFrom(
      visualDensity: VisualDensity.compact,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      minimumSize: Size.square(topBtnDim),
      fixedSize: Size.square(topBtnDim),
      padding: EdgeInsets.zero,
      iconSize: screenW < 340 ? 17 : 18.5,
      foregroundColor: ink,
      backgroundColor: Colors.transparent,
      side: BorderSide(color: ink.withValues(alpha: isDark ? 0.18 : 0.16), width: 1),
    );
    final topBtnActiveStyle = IconButton.styleFrom(
      visualDensity: VisualDensity.compact,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      minimumSize: Size.square(topBtnDim),
      fixedSize: Size.square(topBtnDim),
      padding: EdgeInsets.zero,
      iconSize: screenW < 340 ? 17 : 18.5,
      foregroundColor: canvasBg,
      backgroundColor: ink,
    );
    final searchHint = view == 0 ? tr('Поиск плейлистов и треков…') : tr('Поиск по трекам…');
    return WithSelection(
      floating: view == 1,
      allTracks: () => _latestAllVisible,
      builder: (context, sel) {
        _tracksSel = sel;
        final topPad = isShort ? 8.0 : 12.0;
        final bottomPad = sel.active && view == 1 ? 88.0 : (isShort ? 20.0 : 24.0);
        final list = CustomScrollView(
          scrollCacheExtent: const ScrollCacheExtent.pixels(450.0),
          slivers: [
            SliverPadding(
              padding: EdgeInsets.fromLTRB(hPad, topPad, hPad, 0),
              sliver: SliverList.list(
                children: [
                  if (isShort) ...[
                    _buildLandscapeTopBar(context, t),
                    if (_searching) ...[
                      const SizedBox(height: 8),
                      _InlineM3SearchBar(
                        controller: _searchCtrl,
                        focusNode: _searchFocus,
                        hint: searchHint,
                        compact: true,
                        onChanged: (v) => setState(() => _query = v),
                        onClose: _closeSearch,
                      ),
                    ],
                    const SizedBox(height: 10),
                  ] else ...[
                    Row(children: [
                      Expanded(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(tr('Медиатека'), maxLines: 1, style: t.textTheme.headlineLarge),
                        ),
                      ),
                      const SizedBox(width: 10),
                      _searching
                          ? IconButton(
                              style: topBtnActiveStyle,
                              tooltip: tr('Поиск по медиатеке'),
                              onPressed: _toggleSearch,
                              icon: const Icon(Icons.search_rounded),
                            )
                          : IconButton(
                              style: topBtnStyle,
                              tooltip: tr('Поиск по медиатеке'),
                              onPressed: _toggleSearch,
                              icon: const Icon(Icons.search_rounded),
                            ),
                      SizedBox(width: topBtnGap),
                      IconButton(
                        style: topBtnStyle,
                        tooltip: tr('История'),
                        onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const HistoryPage())),
                        icon: const Icon(Icons.history_rounded),
                      ),
                      SizedBox(width: topBtnGap),
                      IconButton(
                        style: topBtnActiveStyle,
                        tooltip: tr('Новый плейлист'),
                        onPressed: () => newPlaylistDialog(context),
                        icon: const Icon(Icons.add_rounded),
                      ),
                      if (!kIsWeb) ...[
                        SizedBox(width: topBtnGap),
                        IconButton(
                          style: topBtnStyle,
                          tooltip: tr('Скачанное'),
                          onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute(builder: (_) => const DownloadsPage()),
                          ),
                          icon: const Icon(Icons.download_done_rounded),
                        ),
                      ],
                    ]),
                    if (_searching) ...[
                      const SizedBox(height: 12),
                      _InlineM3SearchBar(
                        controller: _searchCtrl,
                        focusNode: _searchFocus,
                        hint: searchHint,
                        onChanged: (v) => setState(() => _query = v),
                        onClose: _closeSearch,
                      ),
                    ],
                    const SizedBox(height: 14),
                    if (!_searching || _query.trim().isEmpty) ...[
                      if (shouldShowPublicYearReviewBanner()) ...[
                        const YearReviewBannerCard(compact: true),
                        const SizedBox(height: 12),
                      ],
                      GestureDetector(onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const WeekPage())), child: const _StatsRow()),
                      const SizedBox(height: 14),
                    ],
                    Row(
                      children: [
                        Expanded(
                          child: PillSwitch(
                            items: [(Icons.queue_music_rounded, tr('Плейлисты')), (Icons.music_note_rounded, tr('Треки'))],
                            selected: view,
                            onChanged: (i) {
                              if (i == view) return;
                              if (i != 1) sel.clear();
                              setState(() => view = i);
                            },
                          ),
                        ),
                        if (view == 0) ...[
                          SizedBox(width: screenW < 340 ? 6 : 8),
                          _buildViewToggleButton(
                            context,
                            style: IconButton.styleFrom(
                              fixedSize: Size.square(mqSize.height < 520 || screenW < 340 ? 40 : 46),
                              minimumSize: Size.square(mqSize.height < 520 || screenW < 340 ? 40 : 46),
                              padding: EdgeInsets.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              iconSize: screenW < 340 ? 19 : 21,
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 16),
                  ],
                ],
              ),
            ),
            if (view == 0)
              _PlaylistGrid(query: _query, hPad: hPad, bottomPad: bottomPad)
            else
              _AllTracks(query: _query, selection: sel, hPad: hPad, bottomPad: bottomPad),
          ],
        );
        if (screenW >= 900) {
          return Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 900), child: list),
          );
        }
        return list;
      },
    );
  }
}

class _StatsRow extends StatefulWidget {
  const _StatsRow();
  @override
  State<_StatsRow> createState() => _StatsRowState();
}

class _StatsRowState extends State<_StatsRow> {
  static Stats? _lastStats;
  Stats? _stats = _lastStats;
  Timer? _debounce;
  bool _loading = false;
  bool _pendingReload = false;

  @override
  void initState() {
    super.initState();
    historyVersion.addListener(_scheduleRefresh);
    favoritesVersion.addListener(_scheduleRefresh);
    playlistsVersion.addListener(_scheduleRefresh);
    _refresh();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    historyVersion.removeListener(_scheduleRefresh);
    favoritesVersion.removeListener(_scheduleRefresh);
    playlistsVersion.removeListener(_scheduleRefresh);
    super.dispose();
  }

  void _scheduleRefresh() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 160), _refresh);
  }

  Future<void> _refresh() async {
    if (_loading) {
      _pendingReload = true;
      return;
    }
    _loading = true;
    _pendingReload = false;
    try {
      final s = await stats();
      _lastStats = s;
      if (mounted &&
          (_stats == null ||
              _stats!.plays != s.plays ||
              (_stats!.hours - s.hours).abs() > 0.01 ||
              _stats!.topArtist != s.topArtist)) {
        setState(() => _stats = s);
      }
    } catch (_) {} finally {
      _loading = false;
      if (_pendingReload && mounted) {
        _pendingReload = false;
        unawaited(_refresh());
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mq = MediaQuery.of(context);
    final w = mq.size.width;
    final gap = w < 340 ? 6.0 : 8.0;
    final pad = w < 325
        ? const EdgeInsets.fromLTRB(9, 10, 7, 10)
        : (w < 380 ? const EdgeInsets.fromLTRB(11, 12, 8, 12) : const EdgeInsets.fromLTRB(14, 14, 10, 14));
    final valH = math.max(28.0, mq.textScaler.scale(24.0));
    final s = _stats;
    final h = s?.hours ?? 0;
    final tiles = [
      (s?.topArtist ?? '—', tr('топ-артист')),
      (h >= 10 ? '${h.round()} ${tr('ч')}' : '${h.toStringAsFixed(1).replaceAll('.', ',')} ${tr('ч')}', tr('прослушано')),
      ('${s?.plays ?? 0}', tr('прослушиваний')),
    ];
    return Row(children: [
      for (var i = 0; i < tiles.length; i++) ...[
        if (i > 0) SizedBox(width: gap),
        Expanded(
          child: Container(
            padding: pad,
            decoration: BoxDecoration(color: i == 0 ? cs.tertiaryContainer : cs.surfaceContainer, borderRadius: BorderRadius.circular(w < 340 ? 20 : 24)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(
                height: valH,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 160),
                    child: Text(tiles[i].$1, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: i == 0 ? cs.onTertiaryContainer : cs.onSurface)),
                  ),
                ),
              ),
              const SizedBox(height: 2),
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  tiles[i].$2,
                  maxLines: 1,
                  softWrap: false,
                  style: TextStyle(fontSize: 12, color: i == 0 ? cs.onTertiaryContainer : cs.onSurfaceVariant),
                ),
              ),
            ]),
          ),
        ),
      ],
    ]);
  }
}

class _BatchOfflineButton extends StatefulWidget {
  const _BatchOfflineButton({
    super.key,
    required this.targetId,
    required this.label,
    required this.tracks,
    required this.style,
  });

  final String targetId;
  final String label;
  final List<Track> tracks;
  final ButtonStyle? style;

  @override
  State<_BatchOfflineButton> createState() => _BatchOfflineButtonState();
}

class _BatchOfflineButtonState extends State<_BatchOfflineButton> {
  bool _allDone = false;

  @override
  void initState() {
    super.initState();
    downloadsVersion.addListener(_recheck);
    _recheck();
  }

  @override
  void didUpdateWidget(covariant _BatchOfflineButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.targetId != widget.targetId || oldWidget.tracks.length != widget.tracks.length) {
      _recheck();
    }
  }

  @override
  void dispose() {
    downloadsVersion.removeListener(_recheck);
    super.dispose();
  }

  Future<void> _recheck() async {
    if (kIsWeb) return;
    try {
      final ok = await OfflineManager.instance.areAllDownloaded(widget.tracks);
      if (mounted && ok != _allDone) setState(() => _allDone = ok);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb) return const SizedBox.shrink();
    final remote = [for (final t in widget.tracks) if (t.source != 'local') t];
    if (remote.isEmpty) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    return ValueListenableBuilder<BatchDownloadState?>(
      valueListenable: OfflineManager.instance.batch,
      builder: (context, batch, _) {
        final active = batch != null && batch.targetId == widget.targetId;
        if (active) {
          final activeIcon = Stack(
            alignment: Alignment.center,
            children: [
              SizedBox.square(
                dimension: 22,
                child: PolyLiquidLoader(
                  value: batch.progress > 0 ? batch.progress : null,
                  strokeWidth: 2.2,
                ),
              ),
              const Icon(Icons.close_rounded, size: 12),
            ],
          );
          final cancelTip = '${tr('Отменить загрузку')} (${batch.done + batch.failed}/${batch.total})';
          void onCancel() {
            tick();
            OfflineManager.instance.cancelBatch();
          }
          if (isFlow) {
            return IconButton(
              style: widget.style,
              tooltip: cancelTip,
              onPressed: onCancel,
              icon: activeIcon,
            );
          }
          return IconButton.filledTonal(
            style: widget.style,
            tooltip: cancelTip,
            onPressed: onCancel,
            icon: activeIcon,
          );
        }
        final dlIcon = Icon(
          _allDone ? Icons.download_done_rounded : Icons.download_rounded,
          color: _allDone ? (isFlow ? flowInk : cs.primary) : null,
        );
        final dlTip = _allDone ? tr('Удалить из офлайна') : tr('Скачать всё для офлайна');
        Future<void> onPress() async {
          tick();
          if (_allDone) {
            if (!await showPolyConfirmDialog(
              context,
              title: tr('Удалить загрузки?'),
              message: tr('Треки из «{n}» останутся в медиатеке, но без интернета играть не будут.').replaceAll('{n}', widget.label),
            )) {
              return;
            }
            await OfflineManager.instance.removeDownloads(remote);
            if (mounted) setState(() => _allDone = false);
            return;
          }
          await OfflineManager.instance.downloadBatch(
            context,
            targetId: widget.targetId,
            label: widget.label,
            tracks: remote,
          );
        }
        if (isFlow) {
          return IconButton(
            style: widget.style,
            tooltip: dlTip,
            onPressed: onPress,
            icon: dlIcon,
          );
        }
        return IconButton.filledTonal(
          style: widget.style,
          tooltip: dlTip,
          onPressed: onPress,
          icon: dlIcon,
        );
      },
    );
  }
}

Future<void> _showFavoritesMenuSheet(
  BuildContext context, {
  required int trackCount,
}) async {
  tick();
  final messenger = ScaffoldMessenger.maybeOf(context);
  final order = TileOrder.instance;
  final isFlowOuter = isFlowSurfacePreset();
  final isDarkOuter = Theme.of(context).brightness == Brightness.dark;
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: isFlowOuter
        ? (isDarkOuter ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
        : null,
    showDragHandle: true,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 520),
    builder: (ctx) {
      final isFlow = isFlowSurfacePreset();
      final isDark = Theme.of(ctx).brightness == Brightness.dark;
      final cs = Theme.of(ctx).colorScheme;
      final ink = isFlow ? (isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012)) : cs.onSurface;
      final subColor = isFlow ? ink.withValues(alpha: 0.54) : cs.onSurfaceVariant;
      final pinned = order.isPinned(favTileId);
      return SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                child: Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: SizedBox.square(
                        dimension: 48,
                        child: favTileCoverWidget(ctx, iconSize: 22),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tr('Любимое'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: ink),
                          ),
                          Text(
                            tracksWord(trackCount),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12.5, color: subColor),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              if (!kIsWeb)
                ValueListenableBuilder<bool>(
                  valueListenable: OfflineManager.instance.autoOfflineFavs,
                  builder: (_, enabled, _) => ListTile(
                    key: const ValueKey('favorites_menu_auto_download_tile'),
                    tileColor: Colors.transparent,
                    leading: Icon(
                      enabled ? Icons.download_done_rounded : Icons.download_for_offline_outlined,
                      color: enabled ? (isFlow ? ink : cs.primary) : ink,
                    ),
                    title: Text(
                      tr('Автоскачивание Любимого'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: ink, fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      tr('Скачивать треки при добавлении в Любимое'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: subColor),
                    ),
                    trailing: PolySettingsSwitch(
                      key: const ValueKey('favorites_menu_auto_download_switch'),
                      value: enabled,
                      onChanged: (v) {
                        tick();
                        unawaited(OfflineManager.instance.setAutoOfflineFavs(v));
                      },
                    ),
                    onTap: () {
                      tick();
                      unawaited(OfflineManager.instance.setAutoOfflineFavs(!enabled));
                    },
                  ),
                ),
              ListTile(
                key: const ValueKey('favorites_menu_customize_tile'),
                tileColor: Colors.transparent,
                leading: Icon(Icons.palette_outlined, color: ink),
                title: Text(
                  tr('Оформление плитки'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: ink),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  showCustomizeFavoritesSheet(context);
                },
              ),
              ListTile(
                key: const ValueKey('favorites_menu_pin_tile'),
                tileColor: Colors.transparent,
                leading: Icon(
                  pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                  color: pinned ? (isFlow ? ink : cs.primary) : ink,
                ),
                title: Text(
                  pinned ? tr('Открепить') : tr('Закрепить'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: ink),
                ),
                onTap: () async {
                  Navigator.pop(ctx);
                  await order.togglePin(favTileId);
                  playlistsVersion.value++;
                  messenger?.showSnackBar(
                    SnackBar(
                      content: Text(
                        order.isPinned(favTileId)
                            ? tr('Плитка закреплена на своём месте')
                            : tr('Плитка откреплена'),
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// Liked tracks — the «Любимое» tile among the playlists (appears with the first like).
class FavoritesPage extends StatefulWidget {
  const FavoritesPage({super.key, this.favoritesLoader});

  /// Optional test hook to inject favorites without Rust FFI initialization.
  final Future<List<Track>> Function()? favoritesLoader;

  @override
  State<FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends State<FavoritesPage> {
  static List<Track> _cachedFavs = const [];
  bool _searching = false;
  String _query = '';
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  late List<Track> _favs = widget.favoritesLoader != null ? const [] : _cachedFavs;
  late bool _loaded = widget.favoritesLoader == null && _cachedFavs.isNotEmpty;
  Timer? _debounce;
  bool _loading = false;
  bool _pendingReload = false;

  void _onFavsChanged() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 90), _loadFavs);
  }

  Future<void> _loadFavs() async {
    if (_loading) {
      _pendingReload = true;
      return;
    }
    _loading = true;
    _pendingReload = false;
    try {
      final list = await (widget.favoritesLoader != null ? widget.favoritesLoader!() : favorites());
      if (widget.favoritesLoader == null) _cachedFavs = list;
      if (mounted) {
        setState(() {
          _favs = list;
          _loaded = true;
        });
      }
    } catch (_) {
      if (mounted && !_loaded) setState(() => _loaded = true);
    } finally {
      _loading = false;
      if (_pendingReload && mounted) {
        _pendingReload = false;
        unawaited(_loadFavs());
      }
    }
  }

  @override
  void initState() {
    super.initState();
    favoritesVersion.addListener(_onFavsChanged);
    _loadFavs();
    if (widget.favoritesLoader == null && TileOrder.instance.order.isEmpty) {
      TileOrder.instance.load().then((_) {
        if (mounted) setState(() {});
      }).catchError((_) {});
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    favoritesVersion.removeListener(_onFavsChanged);
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  List<Track> _visibleTracks() {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return _favs;
    return [for (final t in _favs) if (_trackMatchesQueryLower(t, q)) t];
  }

  void _toggleSearch() {
    tick();
    setState(() {
      _searching = !_searching;
      if (!_searching) {
        _query = '';
        _searchCtrl.clear();
      }
    });
    if (_searching) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _searchFocus.requestFocus();
      });
    } else {
      _searchFocus.unfocus();
    }
  }

  void _closeSearch() {
    if (!_searching && _query.isEmpty) return;
    setState(() {
      _searching = false;
      _query = '';
      _searchCtrl.clear();
    });
    _searchFocus.unfocus();
  }

  @override
  Widget build(BuildContext context) => WithSelection(builder: _page, allTracks: _visibleTracks, floating: false);

  Widget _page(BuildContext context, TrackSelection sel) {
    final t = Theme.of(context);
    final isFlow = isFlowSurfacePreset();
    final isDark = t.brightness == Brightness.dark;
    final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final mq = MediaQuery.of(context);
    final w = mq.size.width;
    final h = mq.size.height;
    final coverD = h < 500 ? 112.0 : (h < 640 || w < 340 ? 152.0 : 200.0);
    final hPad = w < 340 ? 12.0 : 16.0;
    final appBarBtnStyle = w < 350 ? IconButton.styleFrom(visualDensity: VisualDensity.compact, tapTargetSize: MaterialTapTargetSize.shrinkWrap) : null;
    final hasFilter = _searching && _query.trim().isNotEmpty;
    return Scaffold(
      backgroundColor: isFlow ? flowBg : null,
      bottomNavigationBar: sel.active
          ? SelectionBar(
              selection: sel,
              onRemove: (ts) async {
                for (final x in ts) {
                  await toggleTrackFavoriteWithWave(x);
                }
                favoritesVersion.value++;
              },
            )
          : const SafeArea(top: false, child: Column(mainAxisSize: MainAxisSize.min, children: [MiniPlayer()])),
      appBar: AppBar(
        backgroundColor: isFlow ? flowBg : null,
        surfaceTintColor: isFlow ? Colors.transparent : null,
        scrolledUnderElevation: isFlow ? 0 : null,
        actions: [
        IconButton(
          style: appBarBtnStyle,
          isSelected: _searching,
          tooltip: tr('Поиск в плейлисте'),
          icon: const Icon(Icons.search_rounded),
          onPressed: _toggleSearch,
        ),
        SelectAllButton(selection: sel),
        IconButton(
          key: const ValueKey('favorites_more_btn'),
          style: appBarBtnStyle,
          tooltip: tr('Ещё'),
          icon: const Icon(Icons.more_vert_rounded),
          onPressed: () => _showFavoritesMenuSheet(context, trackCount: _favs.length),
        ),
      ]),
      body: Builder(
        builder: (context) {
          final content = Column(
            children: [
              if (_searching)
                Padding(
                  padding: EdgeInsets.fromLTRB(hPad, 4, hPad, 8),
                  child: _InlineM3SearchBar(
                    controller: _searchCtrl,
                    focusNode: _searchFocus,
                    hint: tr('Поиск в любимом…'),
                    compact: h < 460,
                    onChanged: (v) => setState(() => _query = v),
                    onClose: _closeSearch,
                  ),
                ),
              Expanded(
                child: CustomScrollView(
                  scrollCacheExtent: const ScrollCacheExtent.pixels(450.0),
                  slivers: [
                    if (!hasFilter)
                      SliverPadding(
                        padding: EdgeInsets.symmetric(horizontal: hPad),
                        sliver: SliverList.list(
                          children: [
                            Center(
                              child: GestureDetector(
                                onTap: () => showCustomizeFavoritesSheet(context),
                                child: Container(
                                  decoration: isFlow
                                      ? BoxDecoration(
                                          borderRadius: BorderRadius.circular(14),
                                          border: Border.all(
                                            color: flowInk.withValues(alpha: 0.16),
                                            width: 1,
                                          ),
                                        )
                                      : null,
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(
                                      isFlow ? 13 : (coverD < 140 ? 24 : 32),
                                    ),
                                    child: SizedBox.square(
                                      dimension: coverD,
                                      child: Stack(fit: StackFit.expand, children: [
                                        favTileCoverWidget(context, iconSize: coverD * 0.4),
                                        Positioned(
                                          right: 10,
                                          bottom: 10,
                                          child: CircleAvatar(
                                            radius: 17,
                                            backgroundColor: Colors.black.withValues(alpha: 0.55),
                                            child: const Icon(Icons.palette_outlined, size: 17, color: Colors.white),
                                          ),
                                        ),
                                      ]),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 16),
                            Text(
                              tr('Любимое'),
                              textAlign: TextAlign.center,
                              style: isFlow
                                  ? TextStyle(
                                      fontSize: 26,
                                      fontWeight: FontWeight.w800,
                                      letterSpacing: -0.75,
                                      color: flowInk,
                                    )
                                  : t.textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w800),
                            ),
                            const SizedBox(height: 16),
                          ],
                        ),
                      ),
                    ..._listSlivers(sel, hPad),
                  ],
                ),
              ),
            ],
          );
          if (w >= 680) {
            return Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 680), child: content),
            );
          }
          return content;
        },
      ),
    );
  }

  List<Widget> _listSlivers(TrackSelection sel, double hPad) {
    if (!_loaded) return const [];
    final list = _favs;
    if (list.isEmpty) {
      return [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 32),
          sliver: SliverToBoxAdapter(child: _Empty(tr('Жми ❤️ в плеере — трек появится здесь.'))),
        ),
      ];
    }
    final q = _query.trim().toLowerCase();
    final pairs = <(int, Track)>[
      for (var i = 0; i < list.length; i++)
        if (q.isEmpty || _trackMatchesQueryLower(list[i], q)) (i, list[i]),
    ];
    if (pairs.isEmpty) {
      return [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 32),
          sliver: SliverToBoxAdapter(child: _Empty(tr('Ничего не найдено'))),
        ),
      ];
    }
    final filtered = [for (final pair in pairs) pair.$2];
    final btnStyle = _roundBtnFor(context);
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final flowPriFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final flowHairlineStrong = flowInk.withValues(alpha: isDark ? 0.20 : 0.18);
    final flowPrimaryBtnStyle = btnStyle.copyWith(
      backgroundColor: WidgetStatePropertyAll(flowInk),
      foregroundColor: WidgetStatePropertyAll(flowPriFg),
    );
    final flowGhostBtnStyle = btnStyle.copyWith(
      backgroundColor: const WidgetStatePropertyAll(Colors.transparent),
      foregroundColor: WidgetStatePropertyAll(flowInk),
      side: WidgetStatePropertyAll(BorderSide(color: flowHairlineStrong, width: 1)),
    );
    return [
      SliverPadding(
        padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 12),
        sliver: SliverToBoxAdapter(
          child: _ListHeader(
            title: tr('Любимое'),
            count: pairs.length,
            actions: [
              _BatchOfflineButton(
                key: const ValueKey('favorites_download_all_btn'),
                targetId: favTileId,
                label: tr('Любимое'),
                tracks: list,
                style: isFlow ? flowGhostBtnStyle : btnStyle,
              ),
              if (isFlow)
                IconButton.filled(
                  key: const ValueKey('favorites_play_btn'),
                  style: flowPrimaryBtnStyle,
                  tooltip: tr('Слушать'),
                  onPressed: () => audio.playList(list, pairs.first.$1, shuffle: false),
                  icon: const Icon(Icons.play_arrow_rounded),
                )
              else
                IconButton.filledTonal(
                  key: const ValueKey('favorites_play_btn'),
                  style: btnStyle,
                  tooltip: tr('Слушать'),
                  onPressed: () => audio.playList(list, pairs.first.$1, shuffle: false),
                  icon: const Icon(Icons.play_arrow_rounded),
                ),
              if (isFlow)
                IconButton(
                  key: const ValueKey('favorites_shuffle_btn'),
                  style: flowGhostBtnStyle,
                  tooltip: tr('Перемешать'),
                  onPressed: () => audio.playList(list, 0, shuffle: true),
                  icon: const Icon(Icons.shuffle_rounded),
                )
              else
                IconButton.filled(
                  key: const ValueKey('favorites_shuffle_btn'),
                  style: btnStyle,
                  tooltip: tr('Перемешать'),
                  onPressed: () => audio.playList(list, 0, shuffle: true),
                  icon: const Icon(Icons.shuffle_rounded),
                ),
            ],
          ),
        ),
      ),
      SliverPadding(
        padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 32),
        sliver: TrackGroup(
          sliver: true,
          tracks: filtered,
          selection: sel,
          onPlay: (fi) => audio.playList(list, pairs[fi].$1),
          removeLabel: tr('Убрать из любимого'),
          onRemove: (fi) async {
            final target = list[pairs[fi].$1];
            if (!await showPolyConfirmDialog(
              context,
              title: tr('Удалить трек?'),
              message: tr('Убрать «{t}» из любимого?').replaceAll('{t}', target.title),
            )) {
              return;
            }
            await toggleTrackFavoriteWithWave(target);
            favoritesVersion.value++;
          },
          onReorder: q.isNotEmpty
              ? null
              : (newList) async {
                  await reorderFavorites(tracks: newList);
                  favoritesVersion.value++;
                },
        ),
      ),
    ];
  }
}

/// Latest playlists snapshot for synchronous access (e.g. «select all»).
List<PlaylistInfo>? playlistsSync;

/// Playlist tiles: hold one to drag it around like an app icon; pinned tiles stay put,
/// the others move to the front when they get a new track.
Widget playlistCoverWidget(BuildContext context, PlaylistInfo p, {double? emptyIconSize}) {
  final custom = TileOrder.instance.playlistCover(p.id);
  if (custom != null && custom.isNotEmpty) {
    return artImage(custom);
  }
  final arts = <String>[];
  for (final t in p.tracks) {
    final a = t.artwork;
    if (a != null && a.isNotEmpty && !arts.contains(a)) {
      arts.add(a);
      if (arts.length == 4) break;
    }
  }
  if (arts.length >= 4) {
    return Column(
      children: [
        Expanded(
          child: Row(
            children: [
              Expanded(child: SizedBox.expand(child: artImage(arts[0]))),
              Expanded(child: SizedBox.expand(child: artImage(arts[1]))),
            ],
          ),
        ),
        Expanded(
          child: Row(
            children: [
              Expanded(child: SizedBox.expand(child: artImage(arts[2]))),
              Expanded(child: SizedBox.expand(child: artImage(arts[3]))),
            ],
          ),
        ),
      ],
    );
  }
  if (arts.isNotEmpty) {
    return artImage(arts.first);
  }
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
  final sz = emptyIconSize ?? (MediaQuery.sizeOf(context).width < 320 ? 36.0 : 48.0);
  return ColoredBox(
    color: isDark ? const Color(0xFF121216) : const Color(0xFFE6E4DD),
    child: Center(
      child: Icon(
        Icons.queue_music_rounded,
        size: sz,
        color: ink.withValues(alpha: isDark ? 0.36 : 0.44),
      ),
    ),
  );
}

class _PlaylistGrid extends StatefulWidget {
  const _PlaylistGrid({this.query = '', this.hPad = 16, this.bottomPad = 24});
  final String query;
  final double hPad;
  final double bottomPad;
  @override
  State<_PlaylistGrid> createState() => _PlaylistGridState();
}

class _PlaylistGridState extends State<_PlaylistGrid> {
  static Map<String, PlaylistInfo> _cachedLists = {};
  static List<Track> _cachedFav = const [];
  static List<String> _cachedIds = const [];
  static Set<String> _cachedDownloaded = const {};

  final _order = TileOrder.instance;
  Map<String, PlaylistInfo> _lists = _cachedLists;
  List<Track> _fav = _cachedFav;
  List<String> _ids = _cachedIds;
  Set<String> _downloaded = _cachedDownloaded;
  String? _dragging;
  Timer? _loadDebounce;
  Timer? _dlDebounce;
  bool _loading = false;
  bool _pendingReload = false;
  bool _dlLoading = false;
  bool _dlPending = false;

  @override
  void initState() {
    super.initState();
    playlistsVersion.addListener(_scheduleLoad);
    favoritesVersion.addListener(_scheduleLoad);
    downloadsVersion.addListener(_scheduleRefreshDownloads);
    _load();
  }

  @override
  void dispose() {
    _loadDebounce?.cancel();
    _dlDebounce?.cancel();
    playlistsVersion.removeListener(_scheduleLoad);
    favoritesVersion.removeListener(_scheduleLoad);
    downloadsVersion.removeListener(_scheduleRefreshDownloads);
    super.dispose();
  }

  void _scheduleLoad() {
    _loadDebounce?.cancel();
    _loadDebounce = Timer(const Duration(milliseconds: 90), _load);
  }

  void _scheduleRefreshDownloads() {
    _dlDebounce?.cancel();
    _dlDebounce = Timer(const Duration(milliseconds: 140), _refreshDownloads);
  }

  Future<void> _load() async {
    if (_loading) {
      _pendingReload = true;
      return;
    }
    _loading = true;
    _pendingReload = false;
    try {
      await _order.load();
      final r = await Future.wait([playlists(), favorites()]);
      final lists = r[0] as List<PlaylistInfo>, fav = r[1] as List<Track>;
      final counts = <String, int>{
        favTileId: fav.length,
        for (final p in lists) p.id: p.tracks.length,
      };
      final nextLists = {for (final p in lists) p.id: p};
      final nextIds = _dragging == null ? List.of(_order.arrange(counts)) : _ids;
      _cachedLists = nextLists;
      _cachedFav = fav;
      if (_dragging == null) _cachedIds = nextIds;
      if (!mounted) return;
      setState(() {
        _lists = nextLists;
        _fav = fav;
        if (_dragging == null) _ids = nextIds;
      });
      _scheduleRefreshDownloads();
    } catch (_) {
    } finally {
      _loading = false;
      if (_pendingReload && mounted) {
        _pendingReload = false;
        unawaited(_load());
      }
    }
  }

  Future<bool> _allDownloaded(List<Track> tracks) => OfflineManager.instance.areAllDownloaded(tracks);

  Future<void> _refreshDownloads() async {
    if (_dlLoading) {
      _dlPending = true;
      return;
    }
    _dlLoading = true;
    _dlPending = false;
    try {
      final next = <String>{};
      if (await _allDownloaded(_fav)) next.add(favTileId);
      for (final p in _lists.values) {
        if (await _allDownloaded(p.tracks)) next.add(p.id);
      }
      _cachedDownloaded = next;
      if (!mounted) return;
      if (next.length != _downloaded.length || !next.containsAll(_downloaded) || !_downloaded.containsAll(next)) {
        setState(() => _downloaded = next);
      }
    } catch (_) {
    } finally {
      _dlLoading = false;
      if (_dlPending && mounted) {
        _dlPending = false;
        _scheduleRefreshDownloads();
      }
    }
  }

  bool _matches(String id, String qLower) {
    if (qLower.isEmpty) return true;
    if (id == favTileId) {
      if (tr('Любимое').toLowerCase().contains(qLower) ||
          'любимое'.contains(qLower) ||
          'favorites'.contains(qLower)) {
        return true;
      }
      return _fav.any((t) => _trackMatchesQueryLower(t, qLower));
    }
    final p = _lists[id];
    if (p == null) return false;
    if (p.name.toLowerCase().contains(qLower)) return true;
    return p.tracks.any((t) => _trackMatchesQueryLower(t, qLower));
  }

  void _openTile(BuildContext context, String id) {
    if (id == favTileId) {
      Navigator.of(context).push(MaterialPageRoute(builder: (_) => const FavoritesPage()));
      return;
    }
    if (_lists.containsKey(id)) {
      Navigator.of(context).push(MaterialPageRoute(builder: (_) => PlaylistPage(id: id)));
    }
  }

  Future<void> _showTileMenu(BuildContext context, String id) async {
    tick();
    final isFav = id == favTileId;
    final p = isFav ? null : _lists[id];
    if (!isFav && p == null) return;
    final tracks = isFav ? _fav : p!.tracks;
    final pinned = _order.isPinned(id);
    final title = isFav ? tr('Любимое') : p!.name;
    final sub = isFav
        ? '${tr('Любимое')} · ${tracksWord(_fav.length)}'
        : '${tr('Плейлист')} · ${tracksWord(p!.tracks.length)}';
    final messenger = ScaffoldMessenger.maybeOf(context);
    final isFlowOuter = isFlowSurfacePreset();
    final isDarkOuter = Theme.of(context).brightness == Brightness.dark;

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: isFlowOuter
          ? (isDarkOuter ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
          : null,
      showDragHandle: true,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 520),
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        final isFlow = isFlowSurfacePreset();
        final isDark = Theme.of(ctx).brightness == Brightness.dark;
        final ink = isFlow ? (isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012)) : cs.onSurface;
        final subColor = isFlow ? ink.withValues(alpha: 0.56) : cs.onSurfaceVariant;
        final accent = isFlow ? ink : cs.primary;
        final danger = isFlow ? const Color(0xFFE5484D) : cs.error;
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                  child: Row(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: SizedBox.square(
                          dimension: 48,
                          child: isFav
                              ? favTileCoverWidget(ctx, iconSize: 22)
                              : playlistCoverWidget(ctx, p!, emptyIconSize: 22),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: ink)),
                            Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, color: subColor)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                if (isFlow) Divider(height: 1, thickness: 1, color: ink.withValues(alpha: 0.10)),
                if (tracks.isNotEmpty) ...[
                  ListTile(
                    tileColor: Colors.transparent,
                    leading: Icon(Icons.play_arrow_rounded, color: ink),
                    title: Text(tr('Слушать'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: ink)),
                    onTap: () {
                      Navigator.pop(ctx);
                      audio.playList(tracks, 0, shuffle: false);
                    },
                  ),
                  ListTile(
                    tileColor: Colors.transparent,
                    leading: Icon(Icons.shuffle_rounded, color: ink),
                    title: Text(tr('Перемешать'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: ink)),
                    onTap: () {
                      Navigator.pop(ctx);
                      audio.playList(tracks, 0, shuffle: true);
                    },
                  ),
                ],
                if (isFav)
                  ListTile(
                    tileColor: Colors.transparent,
                    leading: Icon(Icons.palette_outlined, color: ink),
                    title: Text(tr('Оформление плитки'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: ink)),
                    onTap: () {
                      Navigator.pop(ctx);
                      showCustomizeFavoritesSheet(context);
                    },
                  )
                else
                  ListTile(
                    tileColor: Colors.transparent,
                    leading: Icon(Icons.photo_camera_outlined, color: ink),
                    title: Text(tr('Сменить обложку'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: ink)),
                    onTap: () {
                      Navigator.pop(ctx);
                      showCustomizePlaylistCoverSheet(context, p!);
                    },
                  ),
                ListTile(
                  tileColor: Colors.transparent,
                  leading: Icon(pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined, color: pinned ? accent : ink),
                  title: Text(pinned ? tr('Открепить') : tr('Закрепить'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: ink)),
                  onTap: () async {
                    Navigator.pop(ctx);
                    try {
                      await _order.togglePin(id);
                      playlistsVersion.value++;
                      messenger?.showSnackBar(
                        SnackBar(content: Text(_order.isPinned(id) ? tr('Плитка закреплена на своём месте') : tr('Плитка откреплена'))),
                      );
                    } catch (_) {}
                  },
                ),
                if (!isFav) ...[
                  ListTile(
                    tileColor: Colors.transparent,
                    leading: Icon(Icons.share_rounded, color: ink),
                    title: Text(tr('Поделиться'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: ink)),
                    onTap: () {
                      Navigator.pop(ctx);
                      sharePlaylist(context, p!);
                    },
                  ),
                ],
                if (!kIsWeb)
                  ListenableBuilder(
                    listenable: isFav
                        ? OfflineManager.instance.autoOfflineFavs
                        : Listenable.merge([
                            OfflineManager.instance.autoOfflinePlaylists,
                            OfflineManager.instance.autoOfflinePlaylistIds,
                          ]),
                    builder: (_, _) {
                      final autoOn = isFav
                          ? OfflineManager.instance.autoOfflineFavs.value
                          : OfflineManager.instance.isPlaylistAutoDownloadEnabled(p!.id);
                      void toggleAuto(bool v) {
                        tick();
                        if (isFav) {
                          unawaited(OfflineManager.instance.setAutoOfflineFavs(v));
                        } else {
                          unawaited(
                            OfflineManager.instance.setPlaylistAutoDownload(
                              p!.id,
                              v,
                              allPlaylistIds: _lists.keys,
                            ),
                          );
                        }
                      }
                      return ListTile(
                        tileColor: Colors.transparent,
                        leading: Icon(
                          autoOn ? Icons.download_done_rounded : Icons.download_for_offline_outlined,
                          color: autoOn ? accent : ink,
                        ),
                        title: Text(
                          isFav ? tr('Автоскачивание Любимого') : tr('Автоскачивание этого плейлиста'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: ink),
                        ),
                        trailing: PolySettingsSwitch(
                          value: autoOn,
                          onChanged: toggleAuto,
                        ),
                        onTap: () => toggleAuto(!autoOn),
                      );
                    },
                  ),
                if (!kIsWeb && tracks.any((t) => t.source != 'local'))
                  Builder(builder: (_) {
                    final activeBatch = OfflineManager.instance.batch.value;
                    final downloadingThis = activeBatch != null && activeBatch.targetId == id;
                    final allDownloaded = _downloaded.contains(id);
                    if (downloadingThis) {
                      return ListTile(
                        tileColor: Colors.transparent,
                        leading: Icon(Icons.close_rounded, color: ink),
                        title: Text(
                          '${tr('Отменить загрузку')} (${activeBatch.done + activeBatch.failed}/${activeBatch.total})',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: ink),
                        ),
                        onTap: () {
                          Navigator.pop(ctx);
                          OfflineManager.instance.cancelBatch();
                        },
                      );
                    }
                    if (allDownloaded) {
                      return ListTile(
                        tileColor: Colors.transparent,
                        leading: Icon(Icons.download_done_rounded, color: accent),
                        title: Text(tr('Удалить из офлайна'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: ink)),
                        onTap: () async {
                          Navigator.pop(ctx);
                          if (!context.mounted) return;
                          if (!await showPolyConfirmDialog(
                            context,
                            title: tr('Удалить загрузки?'),
                            message: tr('Треки из «{n}» останутся в медиатеке, но без интернета играть не будут.').replaceAll('{n}', title),
                          )) {
                            return;
                          }
                          try {
                            await OfflineManager.instance.removeDownloads(tracks);
                          } catch (_) {}
                        },
                      );
                    }
                    return ListTile(
                      tileColor: Colors.transparent,
                      leading: Icon(Icons.download_rounded, color: ink),
                      title: Text(isFav ? tr('Скачать всё любимое') : tr('Скачать весь плейлист'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: ink)),
                      onTap: () {
                        Navigator.pop(ctx);
                        OfflineManager.instance.downloadBatch(
                          context,
                          targetId: id,
                          label: title,
                          tracks: tracks,
                        );
                      },
                    );
                  }),
                if (!isFav)
                  ListTile(
                    tileColor: Colors.transparent,
                    leading: Icon(Icons.delete_outline_rounded, color: danger),
                    title: Text(tr('Удалить плейлист'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: danger)),
                    onTap: () async {
                      Navigator.pop(ctx);
                      if (!context.mounted) return;
                      if (!await showPolyConfirmDialog(
                        context,
                        title: tr('Удалить «{n}»?').replaceAll('{n}', p!.name),
                        message: tr('Плейлист будет удалён безвозвратно.'),
                      )) {
                        return;
                      }
                      try {
                        await deletePlaylist(id: p.id);
                        unawaited(OfflineManager.instance.removePlaylistAutoDownloadId(p.id));
                        await _order.removeTile(p.id);
                        playlistsVersion.value++;
                      } catch (_) {}
                    },
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _tile(BuildContext context, String id) {
    final pinned = _order.isPinned(id);
    final downloaded = _downloaded.contains(id);
    if (id == favTileId) {
      return _Card(
        title: tr('Любимое'),
        sub: tracksWord(_fav.length),
        customCover: favTileCoverWidget(context),
        liked: true,
        pinned: pinned,
        downloaded: downloaded,
        onTap: () => _openTile(context, id),
      );
    }
    final p = _lists[id]!;
    return _Card(
      title: p.name,
      sub: tracksWord(p.tracks.length),
      customCover: playlistCoverWidget(context, p),
      pinned: pinned,
      downloaded: downloaded,
      onTap: () => _openTile(context, id),
    );
  }

  Widget _listRow(BuildContext context, String id, {int? reorderIndex, required bool compact}) {
    final pinned = _order.isPinned(id);
    final downloaded = _downloaded.contains(id);
    if (id == favTileId) {
      return _LibraryListRow(
        key: ValueKey('row_$id'),
        title: tr('Любимое'),
        subtitle: '${tr('Любимое')} · ${tracksWord(_fav.length)}',
        cover: favTileCoverWidget(context, iconSize: 26),
        pinned: pinned,
        downloaded: downloaded,
        compact: compact,
        reorderIndex: reorderIndex,
        onTap: () => _openTile(context, id),
        onMenu: () => _showTileMenu(context, id),
      );
    }
    final p = _lists[id]!;
    return _LibraryListRow(
      key: ValueKey('row_$id'),
      title: p.name,
      subtitle: '${tr('Плейлист')} · ${tracksWord(p.tracks.length)}',
      cover: playlistCoverWidget(context, p, emptyIconSize: 26),
      pinned: pinned,
      downloaded: downloaded,
      compact: compact,
      reorderIndex: reorderIndex,
      onTap: () => _openTile(context, id),
      onMenu: () => _showTileMenu(context, id),
    );
  }

  Widget _draggable(BuildContext context, String id, Size size) {
    final tile = _tile(context, id);
    return DragTarget<String>(
      onWillAcceptWithDetails: (d) {
        if (d.data != id) {
          HapticFeedback.selectionClick();
          setState(() {
            _order.move(d.data, id);
            _ids = List.of(_order.order);
          });
        }
        return true;
      },
      builder: (context, _, _) => LongPressDraggable<String>(
        data: id,
        onDragStarted: () {
          HapticFeedback.mediumImpact();
          setState(() => _dragging = id);
        },
        onDragEnd: (_) {
          setState(() => _dragging = null);
          _order.save();
          _load();
        },
        feedback: SizedBox.fromSize(
          size: size,
          child: Material(color: Colors.transparent, child: Transform.scale(scale: 1.06, child: tile)),
        ),
        childWhenDragging: Opacity(opacity: .25, child: tile),
        child: tile,
      ),
    );
  }

  void _onReorderList(List<String> visibleIds, int oldIndex, int newIndex) {
    if (oldIndex == newIndex ||
        oldIndex < 0 ||
        newIndex < 0 ||
        oldIndex >= visibleIds.length ||
        newIndex >= visibleIds.length) {
      return;
    }
    HapticFeedback.selectionClick();
    final movedId = visibleIds[oldIndex];
    final targetId = visibleIds[newIndex];
    setState(() {
      final from = _order.order.indexOf(movedId);
      final to = _order.order.indexOf(targetId);
      if (from >= 0 && to >= 0 && from != to) {
        _order.order
          ..removeAt(from)
          ..insert(to, movedId);
        _ids = List.of(_order.order);
      }
    });
    _order.save();
  }

  @override
  Widget build(BuildContext context) {
    final q = widget.query.trim().toLowerCase();
    final visibleIds = [
      for (final id in _ids)
        if ((id == favTileId || _lists.containsKey(id)) && _matches(id, q)) id,
    ];
    if (q.isNotEmpty && visibleIds.isEmpty) {
      return SliverPadding(
        padding: EdgeInsets.fromLTRB(widget.hPad, 0, widget.hPad, widget.bottomPad),
        sliver: SliverToBoxAdapter(child: _Empty(tr('Ничего не найдено'))),
      );
    }
    return SliverPadding(
      padding: EdgeInsets.fromLTRB(widget.hPad, 0, widget.hPad, widget.bottomPad),
      sliver: SliverLayoutBuilder(builder: (context, constraints) {
        final maxW = constraints.crossAxisExtent;
        if (_order.isListView) {
          final compact = maxW < 330;
          final cs = Theme.of(context).colorScheme;
          if (q.isEmpty) {
            return SliverMainAxisGroup(
              slivers: [
                SliverReorderableList(
                  itemCount: visibleIds.length,
                  onReorderItem: (oldIdx, newIdx) => _onReorderList(visibleIds, oldIdx, newIdx),
                  proxyDecorator: (child, _, animation) => AnimatedBuilder(
                    animation: animation,
                    builder: (context, child) => Material(
                      elevation: 6 * animation.value,
                      color: cs.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(16),
                      clipBehavior: Clip.antiAlias,
                      child: child,
                    ),
                    child: child,
                  ),
                  itemBuilder: (context, idx) => _listRow(
                    context,
                    visibleIds[idx],
                    reorderIndex: visibleIds.length > 1 ? idx : null,
                    compact: compact,
                  ),
                ),
                SliverToBoxAdapter(
                  child: _NewPlaylistListRow(compact: compact, onTap: () => newPlaylistDialog(context)),
                ),
              ],
            );
          }
          return SliverList.builder(
            itemCount: visibleIds.length,
            addAutomaticKeepAlives: false,
            itemBuilder: (context, idx) => _listRow(context, visibleIds[idx], compact: compact),
          );
        }
        final isShort = MediaQuery.sizeOf(context).height < 460;
        final cols = isShort
            ? (maxW >= 640 ? 4 : (maxW >= 360 ? 3 : 2))
            : (maxW >= 700 ? 4 : (maxW >= 480 ? 3 : 2));
        final crossGap = maxW < 310 ? 8.0 : (isShort && cols >= 3 && maxW < 440 ? 10.0 : 12.0);
        final mainGap = isShort ? 10.0 : 14.0;
        final w = math.max(96.0, (maxW - crossGap * (cols - 1)) / cols);
        final textH = 8.0 + MediaQuery.textScalerOf(context).scale(42.0);
        final tileH = w + math.max(w * (1 / .78 - 1), textH);
        final size = Size(w, tileH);
        final itemCount = visibleIds.length + (q.isEmpty ? 1 : 0);
        return SliverGrid(
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            mainAxisSpacing: mainGap,
            crossAxisSpacing: crossGap,
            mainAxisExtent: tileH,
          ),
          delegate: SliverChildBuilderDelegate(
            (context, idx) {
              if (idx >= visibleIds.length) {
                return _Card(
                  title: tr('Новый плейлист'),
                  sub: '',
                  icon: Icons.add_rounded,
                  dashed: true,
                  onTap: () => newPlaylistDialog(context),
                );
              }
              final id = visibleIds[idx];
              return KeyedSubtree(
                key: ValueKey(id),
                child: q.isEmpty ? _draggable(context, id, size) : _tile(context, id),
              );
            },
            childCount: itemCount,
            addAutomaticKeepAlives: false,
          ),
        );
      }),
    );
  }
}

class _LibraryListRow extends StatelessWidget {
  const _LibraryListRow({
    super.key,
    required this.title,
    required this.subtitle,
    required this.cover,
    required this.pinned,
    required this.downloaded,
    required this.compact,
    this.reorderIndex,
    required this.onTap,
    required this.onMenu,
  });

  final String title;
  final String subtitle;
  final Widget cover;
  final bool pinned;
  final bool downloaded;
  final bool compact;
  final int? reorderIndex;
  final VoidCallback onTap;
  final VoidCallback onMenu;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        onLongPress: onMenu,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: compact ? 2 : 4, vertical: 6),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(5),
                child: SizedBox.square(
                  dimension: 52,
                  child: cover,
                ),
              ),
              SizedBox(width: compact ? 10 : 12),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: compact ? 14.5 : 15.5,
                        fontWeight: FontWeight.w700,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        if (pinned) ...[
                          Icon(Icons.push_pin_rounded, size: 13, color: cs.primary),
                          const SizedBox(width: 4),
                        ],
                        if (downloaded) ...[
                          Icon(Icons.download_done_rounded, size: 13, color: cs.primary),
                          const SizedBox(width: 4),
                        ],
                        Expanded(
                          child: Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: compact ? 12.0 : 12.5,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                style: IconButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  minimumSize: Size.square(compact ? 32 : 36),
                  fixedSize: Size.square(compact ? 32 : 36),
                  padding: EdgeInsets.zero,
                  iconSize: compact ? 18 : 20,
                ),
                tooltip: tr('Ещё'),
                onPressed: onMenu,
                icon: Icon(Icons.more_vert_rounded, color: cs.onSurfaceVariant),
              ),
              if (reorderIndex != null)
                ReorderableDragStartListener(
                  index: reorderIndex!,
                  child: Tooltip(
                    message: tr('Переместить'),
                    child: SizedBox(
                      width: compact ? 28 : 34,
                      height: 44,
                      child: Center(
                        child: Icon(Icons.drag_handle_rounded, size: compact ? 18 : 20, color: cs.onSurfaceVariant),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NewPlaylistListRow extends StatelessWidget {
  const _NewPlaylistListRow({required this.compact, required this.onTap});
  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: compact ? 2 : 4, vertical: 6),
          child: Row(
            children: [
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(5),
                  border: Border.all(color: cs.onSurface.withValues(alpha: 0.22), width: 1.0),
                ),
                child: Icon(Icons.add_rounded, size: 22, color: cs.onSurfaceVariant),
              ),
              SizedBox(width: compact ? 10 : 12),
              Expanded(
                child: Text(
                  tr('Новый плейлист'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: compact ? 14.5 : 15.5,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 📌 in a playlist's top bar: keep the tile where it is.
class PinButton extends StatefulWidget {
  const PinButton({super.key, required this.id, this.style});
  final String id;
  final ButtonStyle? style;
  @override
  State<PinButton> createState() => _PinButtonState();
}

class _PinButtonState extends State<PinButton> {
  @override
  void initState() {
    super.initState();
    TileOrder.instance.load().then((_) => mounted ? setState(() {}) : null);
  }

  @override
  Widget build(BuildContext context) {
    final on = TileOrder.instance.isPinned(widget.id);
    return IconButton(
      style: widget.style,
      tooltip: on ? tr('Открепить') : tr('Закрепить'),
      isSelected: on,
      icon: const Icon(Icons.push_pin_outlined),
      selectedIcon: const Icon(Icons.push_pin_rounded),
      onPressed: () async {
        final m = ScaffoldMessenger.of(context);
        await TileOrder.instance.togglePin(widget.id);
        if (!mounted) return;
        setState(() {});
        playlistsVersion.value++;
        m.showSnackBar(SnackBar(
          content: Text(TileOrder.instance.isPinned(widget.id) ? tr('Плитка закреплена на своём месте') : tr('Плитка откреплена')),
        ));
      },
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({required this.title, required this.sub, this.customCover, this.icon, this.dashed = false, this.liked = false, this.pinned = false, this.downloaded = false, required this.onTap});
  final String title, sub;
  final Widget? customCover;
  final IconData? icon;
  final bool dashed, liked, pinned, downloaded;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final canvasBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final coverRadius = BorderRadius.circular(6);
    return InkWell(
      borderRadius: coverRadius,
      onTap: onTap,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        AspectRatio(
          aspectRatio: 1,
          child: Container(
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: dashed
                  ? Colors.transparent
                  : (isDark ? const Color(0xFF121216) : const Color(0xFFE6E4DD)),
              borderRadius: coverRadius,
              border: Border.all(
                color: ink.withValues(alpha: dashed ? 0.22 : 0.09),
                width: 1.0,
              ),
            ),
            child: Stack(fit: StackFit.expand, children: [
              if (customCover != null)
                customCover!
              else
                Icon(
                  icon ?? Icons.queue_music_rounded,
                  size: MediaQuery.sizeOf(context).width < 320 ? 34 : 42,
                  color: ink.withValues(alpha: dashed ? 0.46 : 0.42),
                ),
              if (pinned)
                Positioned(
                  top: 7,
                  right: 7,
                  child: Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: canvasBg.withValues(alpha: 0.86),
                      shape: BoxShape.circle,
                      border: Border.all(color: ink.withValues(alpha: 0.16), width: 1),
                    ),
                    child: Icon(Icons.push_pin_rounded, size: 12, color: ink),
                  ),
                ),
              if (downloaded)
                Positioned(
                  bottom: 7,
                  right: 7,
                  child: Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: canvasBg.withValues(alpha: 0.86),
                      shape: BoxShape.circle,
                      border: Border.all(color: ink.withValues(alpha: 0.16), width: 1),
                    ),
                    child: Icon(Icons.download_done_rounded, size: 12, color: ink),
                  ),
                ),
            ]),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: dashed ? ink2 : ink,
          ),
        ),
        if (sub.isNotEmpty)
          Text(
            sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11.5, color: ink2),
          ),
      ]),
    );
  }
}

class PlaylistPage extends StatefulWidget {
  const PlaylistPage({super.key, required this.id});
  final String id;
  @override
  State<PlaylistPage> createState() => _PlaylistPageState();
}

class _PlaylistPageState extends State<PlaylistPage> {
  bool _searching = false;
  String _query = '';
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  List<PlaylistInfo> _playlists = playlistsSync ?? const [];
  bool _loaded = playlistsSync != null;
  Timer? _debounce;
  bool _loading = false;
  bool _pendingReload = false;

  void _onPlaylistsChanged() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 90), _loadPlaylists);
  }

  Future<void> _loadPlaylists() async {
    if (_loading) {
      _pendingReload = true;
      return;
    }
    _loading = true;
    _pendingReload = false;
    try {
      final list = await playlists();
      playlistsSync = list;
      if (mounted) {
        setState(() {
          _playlists = list;
          _loaded = true;
        });
      }
    } catch (_) {
      if (mounted && !_loaded) setState(() => _loaded = true);
    } finally {
      _loading = false;
      if (_pendingReload && mounted) {
        _pendingReload = false;
        unawaited(_loadPlaylists());
      }
    }
  }

  @override
  void initState() {
    super.initState();
    playlistsVersion.addListener(_onPlaylistsChanged);
    _loadPlaylists();
    if (TileOrder.instance.order.isEmpty) {
      TileOrder.instance.load().then((_) {
        if (mounted) setState(() {});
      }).catchError((_) {});
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    playlistsVersion.removeListener(_onPlaylistsChanged);
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  List<Track> _visibleTracks() {
    final p = (playlistsSync ?? const <PlaylistInfo>[]).where((x) => x.id == widget.id).firstOrNull;
    final all = p?.tracks ?? const <Track>[];
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return all;
    return [for (final t in all) if (_trackMatchesQueryLower(t, q)) t];
  }

  void _toggleSearch() {
    tick();
    setState(() {
      _searching = !_searching;
      if (!_searching) {
        _query = '';
        _searchCtrl.clear();
      }
    });
    if (_searching) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _searchFocus.requestFocus();
      });
    } else {
      _searchFocus.unfocus();
    }
  }

  void _closeSearch() {
    if (!_searching && _query.isEmpty) return;
    setState(() {
      _searching = false;
      _query = '';
      _searchCtrl.clear();
    });
    _searchFocus.unfocus();
  }

  Future<void> _openPlaylistMenu(PlaylistInfo p) async {
    tick();
    final messenger = ScaffoldMessenger.maybeOf(context);
    final order = TileOrder.instance;
    final allIds = [for (final item in _playlists) item.id];
    final isFlowOuter = isFlowSurfacePreset();
    final isDarkOuter = Theme.of(context).brightness == Brightness.dark;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: isFlowOuter
          ? (isDarkOuter ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
          : null,
      showDragHandle: true,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 520),
      builder: (ctx) {
        final isFlow = isFlowSurfacePreset();
        final isDark = Theme.of(ctx).brightness == Brightness.dark;
        final cs = Theme.of(ctx).colorScheme;
        final ink = isFlow ? (isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012)) : cs.onSurface;
        final subColor = isFlow ? ink.withValues(alpha: 0.54) : cs.onSurfaceVariant;
        final pinned = order.isPinned(p.id);
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                  child: Row(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: SizedBox.square(
                          dimension: 48,
                          child: playlistCoverWidget(ctx, p, emptyIconSize: 22),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              p.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: ink),
                            ),
                            Text(
                              tracksWord(p.tracks.length),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12.5, color: subColor),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                if (!kIsWeb)
                  ListenableBuilder(
                    listenable: Listenable.merge([
                      OfflineManager.instance.autoOfflinePlaylists,
                      OfflineManager.instance.autoOfflinePlaylistIds,
                    ]),
                    builder: (_, _) {
                      final enabled = OfflineManager.instance.isPlaylistAutoDownloadEnabled(p.id);
                      void toggle(bool v) {
                        tick();
                        unawaited(
                          OfflineManager.instance.setPlaylistAutoDownload(
                            p.id,
                            v,
                            allPlaylistIds: allIds,
                          ),
                        );
                      }
                      return ListTile(
                        key: const ValueKey('playlist_menu_auto_download_tile'),
                        tileColor: Colors.transparent,
                        leading: Icon(
                          enabled ? Icons.download_done_rounded : Icons.download_for_offline_outlined,
                          color: enabled ? (isFlow ? ink : cs.primary) : ink,
                        ),
                        title: Text(
                          tr('Автоскачивание этого плейлиста'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: ink, fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          tr('Скачивать треки при добавлении в этот плейлист'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: subColor),
                        ),
                        trailing: PolySettingsSwitch(
                          key: const ValueKey('playlist_menu_auto_download_switch'),
                          value: enabled,
                          onChanged: toggle,
                        ),
                        onTap: () => toggle(!enabled),
                      );
                    },
                  ),
                ListTile(
                  key: const ValueKey('playlist_menu_cover_tile'),
                  tileColor: Colors.transparent,
                  leading: Icon(Icons.photo_camera_outlined, color: ink),
                  title: Text(tr('Сменить обложку'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: ink)),
                  onTap: () {
                    Navigator.pop(ctx);
                    showCustomizePlaylistCoverSheet(context, p);
                  },
                ),
                ListTile(
                  key: const ValueKey('playlist_menu_pin_tile'),
                  tileColor: Colors.transparent,
                  leading: Icon(
                    pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                    color: pinned ? (isFlow ? ink : cs.primary) : ink,
                  ),
                  title: Text(
                    pinned ? tr('Открепить') : tr('Закрепить'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: ink),
                  ),
                  onTap: () async {
                    Navigator.pop(ctx);
                    await order.togglePin(p.id);
                    playlistsVersion.value++;
                    messenger?.showSnackBar(
                      SnackBar(
                        content: Text(
                          order.isPinned(p.id)
                              ? tr('Плитка закреплена на своём месте')
                              : tr('Плитка откреплена'),
                        ),
                      ),
                    );
                  },
                ),
                ListTile(
                  key: const ValueKey('playlist_menu_share_tile'),
                  tileColor: Colors.transparent,
                  leading: Icon(Icons.share_rounded, color: ink),
                  title: Text(tr('Поделиться'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: ink)),
                  onTap: () {
                    Navigator.pop(ctx);
                    sharePlaylist(context, p);
                  },
                ),
                ListTile(
                  key: const ValueKey('playlist_menu_delete_tile'),
                  tileColor: Colors.transparent,
                  leading: Icon(Icons.delete_outline_rounded, color: cs.error),
                  title: Text(
                    tr('Удалить плейлист'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: cs.error),
                  ),
                  onTap: () async {
                    Navigator.pop(ctx);
                    if (!mounted) return;
                    if (!await showPolyConfirmDialog(
                      context,
                      title: tr('Удалить «{n}»?').replaceAll('{n}', p.name),
                      message: tr('Плейлист будет удалён безвозвратно.'),
                    )) {
                      return;
                    }
                    await deletePlaylist(id: widget.id);
                    unawaited(OfflineManager.instance.removePlaylistAutoDownloadId(widget.id));
                    await TileOrder.instance.removeTile(widget.id);
                    playlistsVersion.value++;
                    if (mounted) Navigator.pop(context);
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) => WithSelection(builder: _page, allTracks: _visibleTracks, floating: false);

  Widget _page(BuildContext context, TrackSelection sel) {
    final t = Theme.of(context);
    final isFlow = isFlowSurfacePreset();
    final isDark = t.brightness == Brightness.dark;
    final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final flowPriFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final flowHairlineStrong = flowInk.withValues(alpha: isDark ? 0.20 : 0.18);
    final p = _playlists.where((x) => x.id == widget.id).firstOrNull;
    final mq = MediaQuery.of(context);
    final w = mq.size.width;
    final h = mq.size.height;
    final coverD = h < 500 ? 112.0 : (h < 640 || w < 340 ? 152.0 : 200.0);
    final hPad = w < 340 ? 12.0 : 16.0;
    final compactBtns = w < 380;
    final appBarBtnStyle = w < 360 ? IconButton.styleFrom(visualDensity: VisualDensity.compact, tapTargetSize: MaterialTapTargetSize.shrinkWrap) : null;
    final q = _query.trim().toLowerCase();
    final hasFilter = _searching && q.isNotEmpty;
    final fullTracks = p?.tracks ?? const <Track>[];
    final pairs = <(int, Track)>[
      for (var i = 0; i < fullTracks.length; i++)
        if (q.isEmpty || _trackMatchesQueryLower(fullTracks[i], q)) (i, fullTracks[i]),
    ];
    final filteredTracks = [for (final pair in pairs) pair.$2];

    final customCover = p == null ? null : TileOrder.instance.playlistCover(p.id);
    String? fallbackArtwork;
    for (final track in fullTracks) {
      final a = track.artwork?.trim();
      if (a != null && a.isNotEmpty) {
        fallbackArtwork = a;
        break;
      }
    }
    final coverUrl = (customCover != null && customCover.isNotEmpty) ? customCover : fallbackArtwork;

    final scrollBody = CustomScrollView(scrollCacheExtent: const ScrollCacheExtent.pixels(450.0), slivers: [
      if (!hasFilter)
        SliverPadding(
          padding: EdgeInsets.symmetric(horizontal: hPad),
          sliver: SliverList.list(children: [
            Center(
              child: GestureDetector(
                onTap: p == null ? null : () => showCustomizePlaylistCoverSheet(context, p),
                child: Container(
                  decoration: isFlow
                      ? BoxDecoration(
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: flowInk.withValues(alpha: 0.16),
                            width: 1,
                          ),
                        )
                      : null,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(isFlow ? 13 : (coverD < 140 ? 24 : 32)),
                    child: SizedBox.square(
                      dimension: coverD,
                      child: Stack(fit: StackFit.expand, children: [
                        if (p == null || coverUrl == null)
                          ColoredBox(
                            color: isFlow
                                ? (isDark ? const Color(0xFF0E0E12) : const Color(0xFFE6E4DD))
                                : t.colorScheme.primaryContainer,
                            child: Icon(
                              Icons.queue_music_rounded,
                              size: coverD * 0.36,
                              color: isFlow ? flowInk.withValues(alpha: 0.42) : null,
                            ),
                          )
                        else
                          artImage(coverUrl),
                        if (p != null)
                          Positioned(
                            right: 10,
                            bottom: 10,
                            child: CircleAvatar(
                              radius: 17,
                              backgroundColor: Colors.black.withValues(alpha: 0.55),
                              child: const Icon(Icons.photo_camera_outlined, size: 17, color: Colors.white),
                            ),
                          ),
                      ]),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
            if (p != null) ...[
              Text(
                p.name,
                textAlign: TextAlign.center,
                style: isFlow
                    ? TextStyle(
                        fontSize: 25,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.7,
                        color: flowInk,
                      )
                    : t.textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w800),
              ),
              Text(
                tracksWord(fullTracks.length),
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: isFlow ? flowInk.withValues(alpha: 0.54) : t.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              if (fullTracks.isNotEmpty)
                Row(children: [
                  Expanded(
                    child: FilledButton.icon(
                      style: isFlow
                          ? FilledButton.styleFrom(
                              backgroundColor: flowInk,
                              foregroundColor: flowPriFg,
                              elevation: 0,
                              shape: const StadiumBorder(),
                              minimumSize: Size.fromHeight(compactBtns ? 44 : 48),
                              padding: EdgeInsets.symmetric(horizontal: compactBtns ? 10 : 18),
                            )
                          : FilledButton.styleFrom(
                              minimumSize: Size.fromHeight(compactBtns ? 46 : 52),
                              padding: EdgeInsets.symmetric(horizontal: compactBtns ? 10 : 18),
                            ),
                      onPressed: () => audio.playList(fullTracks, 0, shuffle: false),
                      icon: const Icon(Icons.play_arrow_rounded),
                      label: Text(tr('Слушать'), maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.tonalIcon(
                      style: isFlow
                          ? FilledButton.styleFrom(
                              backgroundColor: Colors.transparent,
                              foregroundColor: flowInk,
                              elevation: 0,
                              shape: StadiumBorder(
                                side: BorderSide(color: flowHairlineStrong, width: 1),
                              ),
                              minimumSize: Size.fromHeight(compactBtns ? 44 : 48),
                              padding: EdgeInsets.symmetric(horizontal: compactBtns ? 10 : 18),
                            )
                          : FilledButton.styleFrom(
                              minimumSize: Size.fromHeight(compactBtns ? 46 : 52),
                              padding: EdgeInsets.symmetric(horizontal: compactBtns ? 10 : 18),
                            ),
                      onPressed: () => audio.playList(fullTracks, 0, shuffle: true),
                      icon: const Icon(Icons.shuffle_rounded),
                      label: Text(tr('Перемешать'), maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                  ),
                  if (!kIsWeb && fullTracks.any((x) => x.source != 'local')) ...[
                    const SizedBox(width: 8),
                    _BatchOfflineButton(
                      targetId: p.id,
                      label: p.name,
                      tracks: fullTracks,
                      style: IconButton.styleFrom(
                        minimumSize: Size.square(compactBtns ? 44 : 48),
                        fixedSize: Size.square(compactBtns ? 44 : 48),
                        backgroundColor: isFlow ? Colors.transparent : null,
                        foregroundColor: isFlow ? flowInk : null,
                        side: isFlow ? BorderSide(color: flowHairlineStrong, width: 1) : null,
                      ),
                    ),
                  ],
                ]),
              const SizedBox(height: 16),
            ],
          ]),
        ),
      if (p != null)
        SliverPadding(
          padding: EdgeInsets.fromLTRB(hPad, hasFilter ? 4 : 0, hPad, 32),
          sliver: fullTracks.isEmpty
              ? SliverToBoxAdapter(child: _Empty(tr('Пусто. Добавляй треки через ⋮ → «В плейлист…»')))
              : (pairs.isEmpty
                  ? SliverToBoxAdapter(child: _Empty(tr('Ничего не найдено')))
                  : TrackGroup(
                      sliver: true,
                      tracks: filteredTracks,
                      selection: sel,
                      onPlay: (fi) => audio.playList(fullTracks, pairs[fi].$1),
                      onRemove: (fi) async {
                        final target = fullTracks[pairs[fi].$1];
                        if (!await showPolyConfirmDialog(
                          context,
                          title: tr('Удалить трек?'),
                          message: tr('Убрать «{t}» из плейлиста?').replaceAll('{t}', target.title),
                        )) {
                          return;
                        }
                        await removeFromPlaylist(id: widget.id, source: target.source, trackId: target.id);
                        playlistsVersion.value++;
                      },
                      onReorder: q.isNotEmpty
                          ? null
                          : (newList) async {
                              await reorderPlaylistTracks(id: widget.id, tracks: newList);
                              playlistsVersion.value++;
                            },
                    )),
        ),
    ]);

    final pageBody = Column(
      children: [
        if (_searching)
          Padding(
            padding: EdgeInsets.fromLTRB(hPad, 4, hPad, 8),
            child: _InlineM3SearchBar(
              controller: _searchCtrl,
              focusNode: _searchFocus,
              hint: tr('Поиск в плейлисте…'),
              compact: h < 460,
              onChanged: (v) => setState(() => _query = v),
              onClose: _closeSearch,
            ),
          ),
        Expanded(child: scrollBody),
      ],
    );

    return Scaffold(
      backgroundColor: isFlow ? flowBg : null,
      bottomNavigationBar: sel.active
          ? SelectionBar(
              selection: sel,
              onRemove: (ts) async {
                for (final x in ts) {
                  await removeFromPlaylist(id: widget.id, source: x.source, trackId: x.id);
                }
                playlistsVersion.value++;
              },
            )
          : const SafeArea(top: false, child: Column(mainAxisSize: MainAxisSize.min, children: [MiniPlayer()])),
      appBar: AppBar(
        backgroundColor: isFlow ? flowBg : null,
        surfaceTintColor: isFlow ? Colors.transparent : null,
        scrolledUnderElevation: isFlow ? 0 : null,
        actions: [
          if (p != null)
            IconButton(
              style: appBarBtnStyle,
              isSelected: _searching,
              tooltip: tr('Поиск в плейлисте'),
              icon: const Icon(Icons.search_rounded),
              onPressed: _toggleSearch,
            ),
          SelectAllButton(selection: sel),
          if (p != null)
            IconButton(
              key: const ValueKey('playlist_more_btn'),
              style: appBarBtnStyle,
              tooltip: tr('Ещё'),
              icon: const Icon(Icons.more_vert_rounded),
              onPressed: () => _openPlaylistMenu(p),
            ),
        ],
      ),
      body: p == null
          ? Center(
              child: !_loaded
                  ? const PolyLiquidLoader()
                  : _Empty(tr('Плейлист не найден')),
            )
          : (w >= 680
              ? Align(alignment: Alignment.topCenter, child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 680), child: pageBody))
              : pageBody),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty(this.text);
  final String text;
  @override
  Widget build(BuildContext context) =>
      Padding(padding: const EdgeInsets.all(24), child: Text(text, textAlign: TextAlign.center, style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)));
}

class _NewPlaylistDialog extends StatefulWidget {
  const _NewPlaylistDialog();

  @override
  State<_NewPlaylistDialog> createState() => _NewPlaylistDialogState();
}

class _NewPlaylistDialogState extends State<_NewPlaylistDialog> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final priFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final border = ink.withValues(alpha: isDark ? 0.16 : 0.14);
    return AlertDialog(
      backgroundColor: isFlow ? bg : null,
      surfaceTintColor: isFlow ? Colors.transparent : null,
      shape: isFlow
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
              side: BorderSide(color: border, width: 1),
            )
          : null,
      scrollable: true,
      title: Text(
        tr('Новый плейлист'),
        style: isFlow
            ? TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: ink)
            : null,
      ),
      content: TextField(
        controller: _ctrl,
        autofocus: true,
        style: isFlow ? TextStyle(color: ink) : null,
        decoration: isFlow
            ? InputDecoration(
                hintText: tr('Название'),
                hintStyle: TextStyle(color: ink.withValues(alpha: 0.42)),
                filled: true,
                fillColor: isDark ? Colors.white.withValues(alpha: 0.038) : Colors.white,
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: border, width: 1),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: ink.withValues(alpha: 0.36), width: 1.2),
                ),
              )
            : InputDecoration(hintText: tr('Название')),
        onSubmitted: (v) => Navigator.pop(context, v),
      ),
      actions: [
        TextButton(
          style: isFlow
              ? TextButton.styleFrom(foregroundColor: ink.withValues(alpha: 0.65))
              : null,
          onPressed: () => Navigator.pop(context),
          child: Text(tr('Отмена')),
        ),
        FilledButton(
          style: isFlow
              ? FilledButton.styleFrom(
                  backgroundColor: ink,
                  foregroundColor: priFg,
                  shape: const StadiumBorder(),
                  elevation: 0,
                )
              : null,
          onPressed: () => Navigator.pop(context, _ctrl.text),
          child: Text(tr('Создать')),
        ),
      ],
    );
  }
}

Future<PlaylistInfo?> newPlaylistDialog(BuildContext context) async {
  final name = await showDialog<String>(
    context: context,
    builder: (_) => const _NewPlaylistDialog(),
  );
  if (name == null || name.trim().isEmpty) return null;
  final p = await createPlaylist(name: name);
  playlistsVersion.value++;
  return p;
}

/// «В плейлист…»: pick one (or make a new one with the track in it).
Future<void> addToPlaylistSheet(BuildContext context, Track t) => addManyToPlaylistSheet(context, [t]);

class _AddToPlaylistChoice {
  const _AddToPlaylistChoice.createNew()
      : createNew = true,
        playlist = null;
  const _AddToPlaylistChoice.existing(PlaylistInfo this.playlist) : createNew = false;

  final bool createNew;
  final PlaylistInfo? playlist;
}

class _AddManyToPlaylistSheet extends StatefulWidget {
  const _AddManyToPlaylistSheet({required this.list});

  final List<PlaylistInfo> list;

  @override
  State<_AddManyToPlaylistSheet> createState() => _AddManyToPlaylistSheetState();
}

class _AddManyToPlaylistSheetState extends State<_AddManyToPlaylistSheet> {
  final _filterCtrl = TextEditingController();
  String _q = '';

  @override
  void dispose() {
    _filterCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isFlow ? (isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012)) : null;
    final subColor = isFlow ? ink!.withValues(alpha: 0.56) : null;
    final hairline = isFlow ? ink!.withValues(alpha: 0.14) : null;
    final qq = _q.trim().toLowerCase();
    final shown = [
      for (final p in widget.list)
        if (qq.isEmpty || p.name.toLowerCase().contains(qq)) p,
    ];
    Widget leadingIcon(IconData icon) {
      if (!isFlow) return SettingsIcon(icon);
      return Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: hairline!, width: 1),
        ),
        child: Icon(icon, size: 19, color: ink),
      );
    }

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.8),
          child: ListView(shrinkWrap: true, padding: EdgeInsets.zero, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text(
                tr('В плейлист'),
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: ink),
              ),
            ),
            if (widget.list.length >= 6)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: PlaylistSearchPill(
                  controller: _filterCtrl,
                  hint: tr('Поиск по плейлистам'),
                  autofocus: false,
                  onChanged: (v) => setState(() => _q = v),
                ),
              ),
            ListTile(
              tileColor: Colors.transparent,
              leading: leadingIcon(Icons.add_rounded),
              title: Text(tr('Новый плейлист'), style: ink != null ? TextStyle(color: ink) : null),
              onTap: () => Navigator.pop(context, const _AddToPlaylistChoice.createNew()),
            ),
            for (final p in shown)
              ListTile(
                tileColor: Colors.transparent,
                leading: leadingIcon(Icons.queue_music_rounded),
                title: Text(
                  p.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ink != null ? TextStyle(color: ink) : null,
                ),
                subtitle: Text(
                  tracksWord(p.tracks.length),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: subColor != null ? TextStyle(color: subColor) : null,
                ),
                onTap: () => Navigator.pop(context, _AddToPlaylistChoice.existing(p)),
              ),
          ]),
        ),
      ),
    );
  }
}

/// «В плейлист…» for one or several tracks; true when they were added.
Future<bool> addManyToPlaylistSheet(BuildContext context, List<Track> ts) async {
  if (DesktopNavScope.peek(context) != null) {
    return showDesktopAddToPlaylistDialog(context, ts);
  }
  final List<PlaylistInfo> list;
  try {
    list = await playlists();
  } catch (_) {
    return false;
  }
  if (!context.mounted) return false;

  Future<bool> add(PlaylistInfo p) async {
    try {
      await addTracksToPlaylist(id: p.id, tracks: ts);
    } catch (_) {
      return false;
    }
    playlistsVersion.value++;
    unawaited(
      OfflineManager.instance.onTracksAddedToPlaylist(
        ts,
        playlistId: p.id,
        playlistName: p.name,
      ),
    );
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
        content: Text(ts.length == 1
            ? tr('Добавлено в «{n}»').replaceAll('{n}', p.name)
            : tr('{k} → «{n}»').replaceAll('{k}', tracksWord(ts.length)).replaceAll('{n}', p.name)),
      ));
    }
    return true;
  }

  final isFlow = isFlowSurfacePreset();
  final isDarkOuter = Theme.of(context).brightness == Brightness.dark;
  final choice = await showModalBottomSheet<_AddToPlaylistChoice>(
    context: context,
    backgroundColor: isFlow
        ? (isDarkOuter ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
        : null,
    showDragHandle: true,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (_) => _AddManyToPlaylistSheet(list: list),
  );
  if (choice == null) return false;
  if (choice.createNew) {
    if (!context.mounted) return false;
    final p = await newPlaylistDialog(context);
    if (p == null) return false;
    return add(p);
  }
  final chosen = choice.playlist;
  if (chosen == null) return false;
  return add(chosen);
}

/// Sleep timer sheet in Poly Music Flow Surface (2px underline tabs + hairline rows) or M3 Expressive for legacy themes.
Future<void> sleepTimerSheet(BuildContext context) {
  if (DesktopNavScope.peek(context) != null) {
    return showDesktopSleepDialog(context);
  }
  final isFlow = isFlowSurfacePreset();
  final isDarkOuter = Theme.of(context).brightness == Brightness.dark;
  return showModalBottomSheet(
      context: context,
      backgroundColor: isFlow
          ? (isDarkOuter ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
          : null,
      showDragHandle: true,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (ctx) {
        var mode = audio.sleepAfterTracks != null ? 1 : 0;
        return StatefulBuilder(
          builder: (ctx, setSheet) {
            final cs = Theme.of(ctx).colorScheme;
            final isDark = Theme.of(ctx).brightness == Brightness.dark;
            final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
            final flowInkSoft = flowInk.withValues(alpha: isDark ? 0.54 : 0.58);
            final flowHairline = flowInk.withValues(alpha: isDark ? 0.12 : 0.12);
            final at = audio.sleepAt;
            final left = at?.difference(DateTime.now());
            final active = at != null || audio.sleepAfterTracks != null;
            String? activeSub;
            if (audio.sleepAfterTracks != null) {
              activeSub = tr('Пауза через {n} трек(а)').replaceAll('{n}', '${audio.sleepAfterTracks}');
            } else if (left != null) {
              activeSub = tr('Пауза через {n} мин').replaceAll('{n}', '${(left.inMinutes + 1).clamp(1, 999)}');
            }

            final timeRows = <(int, String)>[
              (15, tr('15 минут')),
              (30, tr('30 минут')),
              (45, tr('45 минут')),
              (60, tr('1 час')),
              (90, tr('1,5 часа')),
            ];
            final trackRows = <(int, String)>[
              (1, tr('После текущего трека')),
              (3, tr('Через 3 трека')),
              (5, tr('Через 5 треков')),
            ];

            Widget modeSwitcher;
            if (isFlow) {
              final tabLabels = [tr('По времени'), tr('По трекам')];
              modeSwitcher = Container(
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: flowHairline, width: 1)),
                ),
                child: Row(
                  children: [
                    for (var i = 0; i < tabLabels.length; i++) ...[
                      if (i > 0) const SizedBox(width: 22),
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () {
                          tick();
                          setSheet(() => mode = i);
                        },
                        child: IntrinsicWidth(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(top: 2, bottom: 9),
                                child: Text(
                                  tabLabels[i],
                                  style: TextStyle(
                                    fontSize: 13.4,
                                    fontWeight: mode == i ? FontWeight.w700 : FontWeight.w500,
                                    color: mode == i ? flowInk : flowInkSoft,
                                  ),
                                ),
                              ),
                              AnimatedContainer(
                                duration: const Duration(milliseconds: 180),
                                height: 2,
                                decoration: BoxDecoration(
                                  color: mode == i ? flowInk : Colors.transparent,
                                  borderRadius: BorderRadius.circular(2),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              );
            } else {
              modeSwitcher = PillSwitch(
                items: [
                  (Icons.schedule_rounded, tr('По времени')),
                  (Icons.music_note_rounded, tr('По трекам')),
                ],
                selected: mode,
                onChanged: (i) {
                  tick();
                  setSheet(() => mode = i);
                },
              );
            }

            return SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.88),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          if (isFlow)
                            Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(color: flowHairline, width: 1),
                              ),
                              alignment: Alignment.center,
                              child: Icon(Icons.bedtime_outlined, size: 18, color: flowInk),
                            )
                          else
                            const SettingsIcon(Icons.bedtime_rounded),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  tr('Таймер сна'),
                                  style: TextStyle(
                                    fontSize: 20,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: isFlow ? -0.4 : null,
                                    color: isFlow ? flowInk : null,
                                  ),
                                ),
                                if (activeSub != null)
                                  Text(
                                    activeSub,
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: isFlow ? flowInkSoft : cs.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          if (active)
                            FilledButton.tonal(
                              style: isFlow
                                  ? FilledButton.styleFrom(
                                      backgroundColor: Colors.transparent,
                                      foregroundColor: flowInk,
                                      elevation: 0,
                                      visualDensity: VisualDensity.compact,
                                      shape: StadiumBorder(
                                        side: BorderSide(color: flowHairline, width: 1),
                                      ),
                                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                    )
                                  : FilledButton.styleFrom(
                                      visualDensity: VisualDensity.compact,
                                      shape: const StadiumBorder(),
                                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                    ),
                              onPressed: () {
                                tick();
                                audio.setSleepTimer(null);
                                audio.setSleepAfterTracks(null);
                                Navigator.pop(ctx);
                              },
                              child: Text(tr('Сбросить')),
                            ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      modeSwitcher,
                      const SizedBox(height: 12),
                      Container(
                        decoration: BoxDecoration(
                          color: isFlow ? Colors.transparent : cs.surfaceContainer,
                          borderRadius: BorderRadius.circular(isFlow ? 14 : 24),
                          border: isFlow ? Border.all(color: flowHairline, width: 1) : null,
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: mode == 0
                              ? [
                                  for (var i = 0; i < timeRows.length; i++) ...[
                                    if (i > 0)
                                      Divider(
                                        height: 1,
                                        thickness: isFlow ? 1 : 0.5,
                                        indent: isFlow ? 0 : 20,
                                        endIndent: isFlow ? 0 : 20,
                                        color: isFlow
                                            ? flowHairline
                                            : cs.outlineVariant.withValues(alpha: .35),
                                      ),
                                    ListTile(
                                      tileColor: Colors.transparent,
                                      title: Text(
                                        timeRows[i].$2,
                                        style: TextStyle(
                                          fontWeight: FontWeight.w600,
                                          color: isFlow ? flowInk : null,
                                        ),
                                      ),
                                      trailing: Icon(
                                        Icons.chevron_right_rounded,
                                        color: isFlow ? flowInkSoft : cs.onSurfaceVariant,
                                      ),
                                      onTap: () {
                                        tick();
                                        audio.setSleepAfterTracks(null);
                                        audio.setSleepTimer(Duration(minutes: timeRows[i].$1));
                                        Navigator.pop(ctx);
                                      },
                                    ),
                                  ],
                                ]
                              : [
                                  for (var i = 0; i < trackRows.length; i++) ...[
                                    if (i > 0)
                                      Divider(
                                        height: 1,
                                        thickness: isFlow ? 1 : 0.5,
                                        indent: isFlow ? 0 : 20,
                                        endIndent: isFlow ? 0 : 20,
                                        color: isFlow
                                            ? flowHairline
                                            : cs.outlineVariant.withValues(alpha: .35),
                                      ),
                                    ListTile(
                                      tileColor: Colors.transparent,
                                      title: Text(
                                        trackRows[i].$2,
                                        style: TextStyle(
                                          fontWeight: FontWeight.w600,
                                          color: isFlow ? flowInk : null,
                                        ),
                                      ),
                                      trailing: Icon(
                                        Icons.chevron_right_rounded,
                                        color: isFlow ? flowInkSoft : cs.onSurfaceVariant,
                                      ),
                                      onTap: () {
                                        tick();
                                        audio.setSleepTimer(null);
                                        audio.setSleepAfterTracks(trackRows[i].$1);
                                        Navigator.pop(ctx);
                                      },
                                    ),
                                  ],
                                ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
}

/// Tracks imported from the phone + the import button.
/// In liked, a playlist or added from the phone — what [deleteFromLibrary] can remove.
Future<bool> inLibrary(Track t) async {
  if (t.source == 'local') return true;
  final key = '${t.source}:${t.id}';
  final favs = await favorites().catchError((_) => <Track>[]);
  if (favs.any((f) => '${f.source}:${f.id}' == key)) return true;
  final pls = await playlists().catchError((_) => <PlaylistInfo>[]);
  return pls.any((p) => p.tracks.any((x) => '${x.source}:${x.id}' == key));
}

/// Out of the whole library: liked, every playlist that has it, and the file itself
/// for a track added from the phone.
Future<void> deleteFromLibrary(BuildContext context, Track t) async {
  final favs = await favorites().catchError((_) => <Track>[]);
  final pls = await playlists().catchError((_) => <PlaylistInfo>[]);
  final key = '${t.source}:${t.id}';
  final liked = favs.any((f) => '${f.source}:${f.id}' == key);
  final inPls = [for (final p in pls) if (p.tracks.any((x) => '${x.source}:${x.id}' == key)) p];
  if (!context.mounted) return;
  final where = [
    if (liked) tr('из любимого'),
    if (inPls.isNotEmpty) tr('из плейлистов: {n}').replaceAll('{n}', '${inPls.length}'),
    if (t.source == 'local') tr('с телефона'),
  ].join(', ');
  if (!await showPolyConfirmDialog(
    context,
    title: tr('Удалить трек?'),
    message: tr('«{t}» удалится {w}.').replaceAll('{t}', t.title).replaceAll('{w}', where),
  )) {
    return;
  }
  try {
    if (liked) await toggleTrackFavoriteWithWave(t);
    for (final p in inPls) {
      await removeFromPlaylist(id: p.id, source: t.source, trackId: t.id);
    }
    if (t.source == 'local') await deleteImported(id: t.id);
  } catch (_) {
    if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Не удалось удалить трек'))));
  }
  if (liked) favoritesVersion.value++;
  if (inPls.isNotEmpty) playlistsVersion.value++;
  if (!liked && inPls.isEmpty) playlistsVersion.value++;
}

List<Track> _latestAllVisible = const [];

/// «Треки»: all my music in one list — liked, from every playlist and from the phone.
class _AllTracks extends StatefulWidget {
  const _AllTracks({
    this.query = '',
    required this.selection,
    this.hPad = 16,
    this.bottomPad = 24,
  });
  final String query;
  final TrackSelection selection;
  final double hPad;
  final double bottomPad;
  @override
  State<_AllTracks> createState() => _AllTracksState();
}

Future<List<Track>> allTracks() async {
  final r = await Future.wait([favorites(), playlists(), importedTracks()]);
  final seen = <String>{};
  return [
    for (final t in [...r[0] as List<Track>, for (final p in r[1] as List<PlaylistInfo>) ...p.tracks, ...r[2] as List<Track>])
      if (seen.add('${t.source}:${t.id}')) t,
  ];
}

/// Clears static in-memory library/favorites caches on sign-out or account switch.
void resetLibraryMemoryCaches() {
  _StatsRowState._lastStats = null;
  playlistsSync = null;
  _latestAllVisible = const [];
  _FavoritesPageState._cachedFavs = const [];
  _PlaylistGridState._cachedLists = {};
  _PlaylistGridState._cachedFav = const [];
  _PlaylistGridState._cachedIds = const [];
  _PlaylistGridState._cachedDownloaded = const {};
  _AllTracksState._cachedAll = const [];
}

class _AllTracksState extends State<_AllTracks> {
  static List<Track> _cachedAll = const [];
  List<Track> _tracks = _cachedAll;
  bool _loaded = _cachedAll.isNotEmpty;
  Timer? _debounce;
  bool _loading = false;
  bool _pendingReload = false;

  void _reload() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 90), _loadAll);
  }

  Future<void> _loadAll() async {
    if (_loading) {
      _pendingReload = true;
      return;
    }
    _loading = true;
    _pendingReload = false;
    try {
      final list = await allTracks();
      _cachedAll = list;
      if (mounted) {
        setState(() {
          _tracks = list;
          _loaded = true;
        });
      }
    } catch (_) {
      if (mounted && !_loaded) setState(() => _loaded = true);
    } finally {
      _loading = false;
      if (_pendingReload && mounted) {
        _pendingReload = false;
        unawaited(_loadAll());
      }
    }
  }

  @override
  void initState() {
    super.initState();
    favoritesVersion.addListener(_reload);
    playlistsVersion.addListener(_reload);
    _loadAll();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    favoritesVersion.removeListener(_reload);
    playlistsVersion.removeListener(_reload);
    super.dispose();
  }
  bool busy = false;

  Future<void> pick() async {
    final List<PlatformFile> files;
    try {
      files = await FilePicker.pickFiles(type: FileType.audio);
    } catch (_) {
      return;
    }
    if (!mounted || files.isEmpty) return;
    setState(() => busy = true);
    var n = 0;
    try {
      for (final f in files) {
        if (f.path == null) continue;
        try {
          await importFile(srcPath: f.path!, title: f.name);
          n++;
        } catch (_) {}
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
    if (!mounted) return;
    await _loadAll();
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(n > 0 ? tr('Добавлено: {n}').replaceAll('{n}', tracksWord(n)) : tr('Не удалось добавить файлы'))));
  }

  @override
  Widget build(BuildContext context) {
    final sel = widget.selection;
    final l = _tracks;
    final q = widget.query.trim().toLowerCase();
    final pairs = <(int, Track)>[
      for (var i = 0; i < l.length; i++)
        if (q.isEmpty || _trackMatchesQueryLower(l[i], q)) (i, l[i]),
    ];
    final visible = [for (final pair in pairs) pair.$2];
    _latestAllVisible = visible;
    return SliverMainAxisGroup(
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(widget.hPad, 0, widget.hPad, 12),
          sliver: SliverToBoxAdapter(
            child: _ListHeader(
              title: tr('Все треки'),
              count: q.isNotEmpty ? pairs.length : l.length,
              actions: [
                IconButton.filledTonal(
                  style: _roundBtnFor(context),
                  tooltip: tr('Добавить с телефона'),
                  onPressed: busy ? null : pick,
                  icon: busy ? const SizedBox.square(dimension: 18, child: PolyLiquidLoader(strokeWidth: 2)) : const Icon(Icons.create_new_folder_rounded),
                ),
                if (l.isNotEmpty)
                  IconButton.filled(
                    style: _roundBtnFor(context),
                    tooltip: tr('Перемешать'),
                    onPressed: () => audio.playList(l, 0, shuffle: true),
                    icon: const Icon(Icons.shuffle_rounded),
                  ),
              ],
            ),
          ),
        ),
        SliverPadding(
          padding: EdgeInsets.fromLTRB(widget.hPad, 0, widget.hPad, widget.bottomPad),
          sliver: (!_loaded && l.isEmpty)
              ? const SliverToBoxAdapter(child: SizedBox.shrink())
              : l.isEmpty
                  ? SliverToBoxAdapter(child: _Empty(tr('Здесь будет вся твоя музыка: любимое, плейлисты и треки с телефона.')))
                  : pairs.isEmpty
                      ? SliverToBoxAdapter(child: _Empty(tr('Ничего не найдено')))
                      : TrackGroup(
                          sliver: true,
                          tracks: visible,
                          selection: sel,
                          onPlay: (fi) => audio.playList(l, pairs[fi].$1),
                          removeLabel: tr('Удалить из медиатеки'),
                          onRemove: (fi) => deleteFromLibrary(context, l[pairs[fi].$1]),
                        ),
        ),
      ],
    );
  }
}

/// Tap on the stats: the most-listened artists.
Future<void> topArtistsSheet(BuildContext context, {List<(String, int)>? of}) async {
  final top = of ?? await topArtists(limit: 10);
  if (!context.mounted) return;
  final isFlow = isFlowSurfacePreset();
  final isDarkOuter = Theme.of(context).brightness == Brightness.dark;
  await showModalBottomSheet(
    context: context,
    backgroundColor: isFlow
        ? (isDarkOuter ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
        : null,
    showDragHandle: true,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (ctx) => SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.8),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          children: [
            Text(tr('Топ исполнителей'), style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            if (top.isEmpty) _Empty(tr('Послушай что-нибудь — здесь появится статистика')),
            for (var i = 0; i < top.length; i++)
              ListTile(
                tileColor: Colors.transparent,
                leading: Text('${i + 1}', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                title: Text(top[i].$1, maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: Text('${top[i].$2}'),
              ),
          ],
        ),
      ),
    ),
  );
}

// ─────────────────────────────────────────────────────────────────────────────
// Flow Surface Inline Library Tabs (Любимое, Подписки, Загрузки, История)
// ─────────────────────────────────────────────────────────────────────────────

class _FlowLibraryFavoritesSliver extends StatefulWidget {
  const _FlowLibraryFavoritesSliver({
    required this.query,
    required this.selection,
    required this.hPad,
    required this.bottomPad,
  });

  final String query;
  final TrackSelection selection;
  final double hPad;
  final double bottomPad;

  @override
  State<_FlowLibraryFavoritesSliver> createState() => _FlowLibraryFavoritesSliverState();
}

class _FlowLibraryFavoritesSliverState extends State<_FlowLibraryFavoritesSliver> {
  List<Track> _favs = _FavoritesPageState._cachedFavs;
  bool _loaded = _FavoritesPageState._cachedFavs.isNotEmpty;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    favoritesVersion.addListener(_scheduleLoad);
    _load();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    favoritesVersion.removeListener(_scheduleLoad);
    super.dispose();
  }

  void _scheduleLoad() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 90), _load);
  }

  Future<void> _load() async {
    try {
      final list = await favorites();
      _FavoritesPageState._cachedFavs = list;
      if (mounted) {
        setState(() {
          _favs = list;
          _loaded = true;
        });
      }
    } catch (_) {
      if (mounted && !_loaded) setState(() => _loaded = true);
    }
  }

  String _fmtTotalDur(List<Track> list) {
    final totalSec = list.fold<double>(0, (acc, x) => acc + x.durationSec).round();
    if (totalSec <= 0) return '';
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    if (h > 0) return '$h ${tr('ч')} $m ${tr('мин')}';
    return '$m ${tr('мин')}';
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final inkMute = ink.withValues(alpha: isDark ? 0.40 : 0.46);
    final hairline = ink.withValues(alpha: isDark ? 0.10 : 0.11);
    final hairlineStrong = ink.withValues(alpha: isDark ? 0.18 : 0.18);
    final priFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);

    final q = widget.query.trim().toLowerCase();
    final pairs = <(int, Track)>[
      for (var i = 0; i < _favs.length; i++)
        if (q.isEmpty || _trackMatchesQueryLower(_favs[i], q)) (i, _favs[i]),
    ];
    final filtered = [for (final p in pairs) p.$2];
    _latestAllVisible = filtered;
    final durStr = _fmtTotalDur(_favs);
    final metaSub = durStr.isEmpty
        ? tracksWord(_favs.length)
        : '${tracksWord(_favs.length)} · $durStr';

    return SliverMainAxisGroup(
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(widget.hPad, 0, widget.hPad, 12),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  padding: const EdgeInsets.only(bottom: 14),
                  decoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: hairline, width: 1)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          GestureDetector(
                            onTap: () => showCustomizeFavoritesSheet(context),
                            child: Container(
                              width: 58,
                              height: 58,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(color: hairlineStrong, width: 1),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: favTileCoverWidget(context, iconSize: 25),
                            ),
                          ),
                          const SizedBox(width: 13),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  tr('ИЗБРАННОЕ').toUpperCase(),
                                  style: TextStyle(
                                    fontSize: 9.2,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 1.4,
                                    color: inkMute,
                                  ),
                                ),
                                const SizedBox(height: 1),
                                Text(
                                  tr('Любимые треки'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 17,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: -0.35,
                                    color: ink,
                                  ),
                                ),
                                Text(
                                  metaSub,
                                  style: TextStyle(
                                    fontSize: 11.8,
                                    color: inkSoft,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Row(
                        key: const ValueKey('flow_favorites_action_row'),
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Expanded(
                            child: Row(
                              children: [
                                Material(
                                  color: ink,
                                  borderRadius: BorderRadius.circular(999),
                                  clipBehavior: Clip.antiAlias,
                                  child: InkWell(
                                    key: const ValueKey('flow_favorites_tab_play_btn'),
                                    onTap: _favs.isEmpty
                                        ? null
                                        : () {
                                            tick();
                                            audio.playList(
                                              _favs,
                                              pairs.isNotEmpty ? pairs.first.$1 : 0,
                                              shuffle: false,
                                            );
                                          },
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 15,
                                        vertical: 7.5,
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(Icons.play_arrow_rounded, size: 16, color: priFg),
                                          const SizedBox(width: 4),
                                          Text(
                                            tr('Играть'),
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w600,
                                              color: priFg,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Flexible(
                                  child: Material(
                                    color: Colors.transparent,
                                    shape: StadiumBorder(
                                      side: BorderSide(color: hairlineStrong, width: 1),
                                    ),
                                    clipBehavior: Clip.antiAlias,
                                    child: InkWell(
                                      key: const ValueKey('flow_favorites_tab_shuffle_btn'),
                                      onTap: _favs.isEmpty
                                          ? null
                                          : () {
                                              tick();
                                              audio.playList(_favs, 0, shuffle: true);
                                            },
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 13,
                                          vertical: 7,
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(Icons.shuffle_rounded, size: 14.5, color: ink),
                                            const SizedBox(width: 5),
                                            Flexible(
                                              child: Text(
                                                tr('Перемешать'),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 12.2,
                                                  fontWeight: FontWeight.w600,
                                                  color: ink,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          _BatchOfflineButton(
                            key: const ValueKey('flow_favorites_tab_download_btn'),
                            targetId: favTileId,
                            label: tr('Любимое'),
                            tracks: _favs,
                            style: IconButton.styleFrom(
                              fixedSize: const Size.square(34),
                              minimumSize: const Size.square(34),
                              padding: EdgeInsets.zero,
                              iconSize: 16,
                              backgroundColor: Colors.transparent,
                              foregroundColor: ink,
                              side: BorderSide(color: hairlineStrong, width: 1),
                            ),
                          ),
                          const SizedBox(width: 7),
                          IconButton(
                            key: const ValueKey('flow_favorites_tab_more_btn'),
                            tooltip: tr('Ещё'),
                            onPressed: () => _showFavoritesMenuSheet(context, trackCount: _favs.length),
                            style: IconButton.styleFrom(
                              fixedSize: const Size.square(34),
                              minimumSize: const Size.square(34),
                              padding: EdgeInsets.zero,
                              iconSize: 17,
                              backgroundColor: Colors.transparent,
                              foregroundColor: ink,
                              side: BorderSide(color: hairlineStrong, width: 1),
                            ),
                            icon: const Icon(Icons.more_vert_rounded),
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
        SliverPadding(
          padding: EdgeInsets.fromLTRB(widget.hPad, 0, widget.hPad, widget.bottomPad),
          sliver: !_loaded
              ? const SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.all(36),
                    child: Center(child: PolyLiquidLoader()),
                  ),
                )
              : _favs.isEmpty
                  ? SliverToBoxAdapter(
                      child: _Empty(tr('Жми ❤️ в плеере — трек появится здесь.')),
                    )
                  : pairs.isEmpty
                      ? SliverToBoxAdapter(child: _Empty(tr('Ничего не найдено')))
                      : TrackGroup(
                          sliver: true,
                          tracks: filtered,
                          selection: widget.selection,
                          onPlay: (fi) => audio.playList(_favs, pairs[fi].$1),
                          removeLabel: tr('Убрать из любимого'),
                          onRemove: (fi) async {
                            final target = _favs[pairs[fi].$1];
                            if (!await showPolyConfirmDialog(
                              context,
                              title: tr('Удалить трек?'),
                              message: tr('Убрать «{t}» из любимого?')
                                  .replaceAll('{t}', target.title),
                            )) {
                              return;
                            }
                            await toggleTrackFavoriteWithWave(target);
                            favoritesVersion.value++;
                          },
                        ),
        ),
      ],
    );
  }
}

class _FlowLibrarySubscriptionsSliver extends StatefulWidget {
  const _FlowLibrarySubscriptionsSliver({
    required this.query,
    required this.hPad,
    required this.bottomPad,
  });

  final String query;
  final double hPad;
  final double bottomPad;

  @override
  State<_FlowLibrarySubscriptionsSliver> createState() =>
      _FlowLibrarySubscriptionsSliverState();
}

class _FlowLibrarySubscriptionsSliverState
    extends State<_FlowLibrarySubscriptionsSliver> {
  List<FollowedArtist> _artists = const [];
  Map<String, int> _plays = const {};
  bool _loaded = false;
  Timer? _debounce;
  bool _loading = false;
  bool _pendingReload = false;

  @override
  void initState() {
    super.initState();
    profileVersion.addListener(_scheduleLoad);
    syncVersion.addListener(_scheduleLoad);
    _load();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    profileVersion.removeListener(_scheduleLoad);
    syncVersion.removeListener(_scheduleLoad);
    super.dispose();
  }

  void _scheduleLoad() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 90), _load);
  }

  Future<void> _load() async {
    if (_loading) {
      _pendingReload = true;
      return;
    }
    _loading = true;
    _pendingReload = false;
    try {
      final rawFollowed = await followed();
      final seen = <String>{};
      final deduped = <FollowedArtist>[];
      for (final a in rawFollowed) {
        final key = a.name.trim().toLowerCase();
        if (key.isEmpty || !seen.add(key)) continue;
        deduped.add(a);
      }
      final plays = <String, int>{};
      try {
        final tops = await topArtists(limit: 100);
        for (final (name, count) in tops) {
          final key = name.trim().toLowerCase();
          if (key.isNotEmpty) plays[key] = count;
        }
      } catch (_) {}
      if (mounted) {
        setState(() {
          _artists = deduped;
          _plays = plays;
          _loaded = true;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loaded = true);
    } finally {
      _loading = false;
      if (_pendingReload && mounted) {
        _pendingReload = false;
        unawaited(_load());
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final hairline = ink.withValues(alpha: isDark ? 0.10 : 0.11);
    final q = widget.query.trim().toLowerCase();
    final shown = q.isEmpty
        ? _artists
        : [
            for (final a in _artists)
              if (a.name.toLowerCase().contains(q)) a,
          ];

    if (!_loaded) {
      return const SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.all(42),
          child: Center(child: PolyLiquidLoader()),
        ),
      );
    }
    if (shown.isEmpty) {
      return SliverPadding(
        padding: EdgeInsets.fromLTRB(widget.hPad, 16, widget.hPad, widget.bottomPad),
        sliver: SliverToBoxAdapter(
          child: _Empty(
            _artists.isEmpty
                ? tr('Подпишись на артистов — они появятся здесь')
                : tr('Ничего не найдено'),
          ),
        ),
      );
    }
    return SliverPadding(
      padding: EdgeInsets.fromLTRB(widget.hPad, 0, widget.hPad, widget.bottomPad),
      sliver: SliverList.separated(
        itemCount: shown.length,
        separatorBuilder: (_, _) => Divider(height: 1, thickness: 1, color: hairline),
        itemBuilder: (context, idx) {
          final a = shown[idx];
          final name = a.name;
          final plays = _plays[name.trim().toLowerCase()] ?? 0;
          final avatar = a.avatar?.trim();
          final initial = name.isNotEmpty ? name.characters.first.toUpperCase() : '?';
          final subText = plays > 0
              ? '$plays ${plural(plays, 'прослушивание', 'прослушивания', 'прослушиваний', 'play', 'plays')}'
              : artistSourceDisplayLabel(a.source);
          return InkWell(
            onTap: () {
              tick();
              final src = normalizeArtistSource(a.source);
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => ArtistPage(name: name, source: src),
                ),
              );
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: ink.withValues(alpha: 0.06),
                      border: Border.all(
                        color: ink.withValues(alpha: isDark ? 0.16 : 0.14),
                        width: 1,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    alignment: Alignment.center,
                    child: (avatar != null && avatar.isNotEmpty)
                        ? SizedBox.expand(child: artImage(avatar, size: 44))
                        : Text(
                            initial,
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: ink,
                            ),
                          ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: ink,
                          ),
                        ),
                        Text(
                          subText,
                          style: TextStyle(fontSize: 11.8, color: inkSoft),
                        ),
                      ],
                    ),
                  ),
                  Icon(Icons.chevron_right_rounded, size: 18, color: inkSoft),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _FlowLibraryDownloadsSliver extends StatefulWidget {
  const _FlowLibraryDownloadsSliver({
    required this.query,
    required this.hPad,
    required this.bottomPad,
  });

  final String query;
  final double hPad;
  final double bottomPad;

  @override
  State<_FlowLibraryDownloadsSliver> createState() =>
      _FlowLibraryDownloadsSliverState();
}

class _FlowLibraryDownloadsSliverState extends State<_FlowLibraryDownloadsSliver> {
  List<Track> _tracks = const [];
  Map<String, ({String format, int bytes})> _meta = const {};
  double _dlMb = 0;
  double _cacheMb = 0;
  String _folderPath = 'Music/Poly Music';
  bool _loading = true;
  Timer? _debounce;
  bool _inFlight = false;
  bool _pendingReload = false;

  @override
  void initState() {
    super.initState();
    downloadsVersion.addListener(_scheduleLoad);
    _load();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    downloadsVersion.removeListener(_scheduleLoad);
    super.dispose();
  }

  void _scheduleLoad() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 160), _load);
  }

  Future<void> _load() async {
    if (_inFlight) {
      _pendingReload = true;
      return;
    }
    _inFlight = true;
    _pendingReload = false;
    try {
      final res = await Future.wait<dynamic>([
        OfflineManager.instance.getDownloadedTracks(),
        downloadsSize(),
        cacheSize(),
        getMusicFolderDisplayPath(),
      ]);
      final list = res[0] as List<Track>;
      final (_, dmb) = res[1] as (int, double);
      final (_, cmb) = res[2] as (int, double);
      final fp = res[3] as String;
      final meta = await inspectOfflineTracksMeta(list);
      if (mounted) {
        setState(() {
          _tracks = list;
          _meta = meta;
          _dlMb = dmb;
          _cacheMb = cmb;
          _folderPath = fp;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    } finally {
      _inFlight = false;
      if (_pendingReload && mounted) {
        _pendingReload = false;
        _scheduleLoad();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final hairline = ink.withValues(alpha: isDark ? 0.10 : 0.11);
    final hairlineStrong = ink.withValues(alpha: isDark ? 0.18 : 0.18);
    final priFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final cyan = isDark ? const Color(0xFF00B8FF) : const Color(0xFF0A66E8);
    final green = isDark ? const Color(0xFF4BE3A2) : const Color(0xFF0F8A5F);

    final q = widget.query.trim().toLowerCase();
    final shown = q.isEmpty
        ? _tracks
        : [
            for (final t in _tracks)
              if (_trackMatchesQueryLower(t, q)) t,
          ];
    final totalUsed = (_dlMb + _cacheMb).clamp(0.01, double.infinity);
    final budget = totalUsed > 512 ? totalUsed * 1.15 : 512.0;
    final dlFrac = (_dlMb / budget).clamp(0.0, 1.0);
    final cacheFrac = (_cacheMb / budget).clamp(0.0, (1.0 - dlFrac).clamp(0.0, 1.0));

    return SliverMainAxisGroup(
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(widget.hPad, 0, widget.hPad, 12),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const AutoDownloadControlPanel(),
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(13),
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: hairlineStrong, width: 1),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _folderPath,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.4,
                                fontWeight: FontWeight.w600,
                                color: ink,
                              ),
                            ),
                          ),
                          GestureDetector(
                            onTap: () => Navigator.of(context).push(
                              MaterialPageRoute(builder: (_) => const DownloadsPage()),
                            ),
                            child: Text(
                              '${tr('Управление')} →',
                              style: TextStyle(
                                fontSize: 11.4,
                                fontWeight: FontWeight.w600,
                                color: inkSoft,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 9),
                      Container(
                        height: 6,
                        decoration: BoxDecoration(
                          color: hairline,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: Row(
                          children: [
                            if (dlFrac > 0.005)
                              Expanded(
                                flex: (dlFrac * 1000).round().clamp(1, 1000),
                                child: ColoredBox(color: ink),
                              ),
                            if (cacheFrac > 0.005)
                              Expanded(
                                flex: (cacheFrac * 1000).round().clamp(1, 1000),
                                child: ColoredBox(color: cyan),
                              ),
                            if (1.0 - dlFrac - cacheFrac > 0.005)
                              Expanded(
                                flex: ((1.0 - dlFrac - cacheFrac) * 1000)
                                    .round()
                                    .clamp(1, 1000),
                                child: const SizedBox.shrink(),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 7),
                      Text(
                        '${tr('Скачано')}: ${decimal(_dlMb, _dlMb < 10 ? 1 : 0)} ${tr('МБ')} · ${tr('Кеш')}: ${decimal(_cacheMb, _cacheMb < 10 ? 1 : 0)} ${tr('МБ')}',
                        style: TextStyle(
                          fontSize: 11,
                          color: inkSoft,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      if (_tracks.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Material(
                              color: ink,
                              borderRadius: BorderRadius.circular(999),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                onTap: () =>
                                    audio.playList(_tracks, 0, shuffle: false),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 7,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(Icons.play_arrow_rounded, size: 15, color: priFg),
                                      const SizedBox(width: 4),
                                      Text(
                                        tr('Слушать'),
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: priFg,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Material(
                              color: Colors.transparent,
                              shape: StadiumBorder(
                                side: BorderSide(color: hairlineStrong, width: 1),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                onTap: () =>
                                    audio.playList(_tracks, 0, shuffle: true),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 6.5,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(Icons.shuffle_rounded, size: 14, color: ink),
                                      const SizedBox(width: 4),
                                      Text(
                                        tr('Перемешать'),
                                        style: TextStyle(
                                          fontSize: 11.8,
                                          fontWeight: FontWeight.w600,
                                          color: ink,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        if (_loading)
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.all(36),
              child: Center(child: PolyLiquidLoader()),
            ),
          )
        else if (shown.isEmpty)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(widget.hPad, 8, widget.hPad, widget.bottomPad),
            sliver: SliverToBoxAdapter(
              child: _Empty(
                _tracks.isEmpty
                    ? tr('Пока нет скачанных треков')
                    : tr('Ничего не найдено'),
              ),
            ),
          )
        else
          SliverPadding(
            padding: EdgeInsets.fromLTRB(widget.hPad, 0, widget.hPad, widget.bottomPad),
            sliver: SliverList.separated(
              itemCount: shown.length,
              separatorBuilder: (_, _) => Divider(height: 1, thickness: 1, color: hairline),
              itemBuilder: (context, idx) {
                final t = shown[idx];
                final m = _meta['${t.source}:${t.id}'];
                return InkWell(
                  onTap: () => audio.playList(shown, idx, shuffle: false),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: SizedBox.square(
                            dimension: 42,
                            child: (t.artwork != null && t.artwork!.isNotEmpty)
                                ? artImage(t.artwork!, size: 42)
                                : ColoredBox(
                                    color: ink.withValues(alpha: 0.08),
                                    child: Icon(Icons.music_note_rounded, size: 18, color: inkSoft),
                                  ),
                          ),
                        ),
                        const SizedBox(width: 11),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                t.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.4,
                                  fontWeight: FontWeight.w600,
                                  color: ink,
                                ),
                              ),
                              Row(
                                children: [
                                  Icon(Icons.download_done_rounded, size: 12, color: green),
                                  const SizedBox(width: 4),
                                  Expanded(
                                    child: Text(
                                      t.artist,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 11.8, color: inkSoft),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        if (m != null)
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(color: hairlineStrong, width: 1),
                            ),
                            child: Text(
                              m.format,
                              style: TextStyle(
                                fontSize: 10.2,
                                fontWeight: FontWeight.w600,
                                color: inkSoft,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}

class _FlowLibraryHistorySliver extends StatefulWidget {
  const _FlowLibraryHistorySliver({
    required this.query,
    required this.selection,
    required this.hPad,
    required this.bottomPad,
  });

  final String query;
  final TrackSelection selection;
  final double hPad;
  final double bottomPad;

  @override
  State<_FlowLibraryHistorySliver> createState() =>
      _FlowLibraryHistorySliverState();
}

class _FlowLibraryHistorySliverState extends State<_FlowLibraryHistorySliver> {
  List<(Track, DateTime)>? _entries;

  @override
  void initState() {
    super.initState();
    historyVersion.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    historyVersion.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final list = await listenHistory();
      if (mounted) setState(() => _entries = list);
    } catch (_) {
      if (mounted && _entries == null) setState(() => _entries = const []);
    }
  }

  String _dayLabel(DateTime d) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(d.year, d.month, d.day);
    final diff = today.difference(day).inDays;
    if (diff == 0) return tr('Сегодня');
    if (diff == 1) return tr('Вчера');
    const ru = [
      'января', 'февраля', 'марта', 'апреля', 'мая', 'июня',
      'июля', 'августа', 'сентября', 'октября', 'ноября', 'декабря',
    ];
    const en = [
      'January', 'February', 'March', 'April', 'May', 'June',
      'July', 'August', 'September', 'October', 'November', 'December',
    ];
    final m = appLang.value == 'ru'
        ? '${d.day} ${ru[d.month - 1]}'
        : '${en[d.month - 1]} ${d.day}';
    return d.year == now.year ? m : '$m ${d.year}';
  }

  Future<void> _clearAll() async {
    tick();
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Очистить историю?'),
      message: tr('История прослушиваний на этом устройстве будет удалена.'),
    )) {
      return;
    }
    await clearHistory();
    if (mounted) {
      setState(() => _entries = const []);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('История очищена'))),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final inkMute = ink.withValues(alpha: isDark ? 0.38 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.10 : 0.11);
    final hairlineStrong = ink.withValues(alpha: isDark ? 0.18 : 0.18);

    final entries = _entries;
    if (entries == null) {
      return const SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.all(42),
          child: Center(child: PolyLiquidLoader()),
        ),
      );
    }
    final q = widget.query.trim().toLowerCase();
    final filtered = q.isEmpty
        ? entries
        : [
            for (final e in entries)
              if (_trackMatchesQueryLower(e.$1, q)) e,
          ];
    final allTracks = [for (final e in filtered) e.$1];
    _latestAllVisible = allTracks;

    final groups = <(String, int, int)>[];
    for (var i = 0; i < filtered.length; i++) {
      final lbl = _dayLabel(filtered[i].$2);
      if (groups.isEmpty || groups.last.$1 != lbl) {
        groups.add((lbl, i, i + 1));
      } else {
        groups[groups.length - 1] = (lbl, groups.last.$2, i + 1);
      }
    }

    return SliverMainAxisGroup(
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(widget.hPad, 0, widget.hPad, 8),
          sliver: SliverToBoxAdapter(
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tr('ХРОНОЛОГИЯ').toUpperCase(),
                        style: TextStyle(
                          fontSize: 9.2,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.5,
                          color: inkMute,
                        ),
                      ),
                      Text(
                        tr('Что вы слушали'),
                        style: TextStyle(fontSize: 12.6, color: inkSoft),
                      ),
                    ],
                  ),
                ),
                if (entries.isNotEmpty)
                  Material(
                    color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
                    shape: StadiumBorder(
                      side: BorderSide(color: hairlineStrong, width: 1),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: _clearAll,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6.5,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.delete_outline_rounded, size: 14, color: ink),
                            const SizedBox(width: 5),
                            Text(
                              tr('Очистить'),
                              style: TextStyle(
                                fontSize: 11.8,
                                fontWeight: FontWeight.w600,
                                color: ink,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (entries.isEmpty)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(widget.hPad, 20, widget.hPad, widget.bottomPad),
            sliver: SliverToBoxAdapter(
              child: _Empty(tr('Здесь появятся треки, которые ты слушал')),
            ),
          )
        else if (groups.isEmpty)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(widget.hPad, 20, widget.hPad, widget.bottomPad),
            sliver: SliverToBoxAdapter(child: _Empty(tr('Ничего не найдено'))),
          )
        else ...[
          for (var gi = 0; gi < groups.length; gi++) ...[
            SliverPadding(
              padding: EdgeInsets.fromLTRB(widget.hPad, gi == 0 ? 4 : 14, widget.hPad, 6),
              sliver: SliverToBoxAdapter(
                child: Row(
                  children: [
                    Text(
                      groups[gi].$1.toUpperCase(),
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 1.4,
                        color: inkSoft,
                      ),
                    ),
                    const SizedBox(width: 7),
                    Text(
                      '${groups[gi].$3 - groups[gi].$2}',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: inkMute,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(child: Container(height: 1, color: hairline)),
                  ],
                ),
              ),
            ),
            SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: widget.hPad),
              sliver: TrackGroup(
                sliver: true,
                tracks: allTracks.sublist(groups[gi].$2, groups[gi].$3),
                selection: widget.selection,
                onPlay: (k) => audio.playList(allTracks, groups[gi].$2 + k),
              ),
            ),
          ],
          SliverToBoxAdapter(child: SizedBox(height: widget.bottomPad)),
        ],
      ],
    );
  }
}

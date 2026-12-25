// Unified Flow 1.5.59+ monochrome «Не предлагать» choice sheet/dialog
// (track vs artist) and tabbed «Скрытые треки и артисты» manager.
import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'api.dart' show Api;
import 'audio.dart' show PolyAudioHandler;
import 'desktop/desktop_theme_tokens.dart' show DesktopNavScope;
import 'i18n.dart' show tr;
import 'main.dart' show audio;
import 'settings_page.dart' show tick;
import 'smart_wave.dart'
    show
        WaveBanEntry,
        WaveTrackBanEntry,
        banWaveArtist,
        banWaveTrack,
        canBanWaveArtist,
        matchesArtistName,
        refreshWaveState,
        unbanWaveArtist,
        unbanWaveTrack,
        waveBans,
        waveTrackBans;
import 'src/rust/api/core.dart' show Track;

PolyAudioHandler? _safeAudioHandler() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

enum _DontRecommendChoice { track, artist }

/// Opens the unified Flow monochrome choice sheet (mobile) or centered dialog
/// (`desktop: true`) letting the listener hide either this single track or
/// the entire artist from «Моя волна».
Future<void> showDontRecommendSheet(
  BuildContext context,
  Track track, {
  bool desktop = false,
}) async {
  final useDialog = desktop || DesktopNavScope.peek(context) != null;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final artist = track.artist.trim();
  final showArtistOption = canBanWaveArtist && artist.isNotEmpty;

  _DontRecommendChoice? choice;
  if (useDialog) {
    choice = await showDialog<_DontRecommendChoice>(
      context: context,
      builder: (dc) => _DontRecommendDialog(
        track: track,
        artist: artist,
        showArtistOption: showArtistOption,
      ),
    );
  } else {
    choice = await showModalBottomSheet<_DontRecommendChoice>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      elevation: 0,
      builder: (sc) => _DontRecommendBottomSheet(
        track: track,
        artist: artist,
        showArtistOption: showArtistOption,
      ),
    );
  }

  if (choice == null) return;
  tick();

  if (choice == _DontRecommendChoice.track) {
    await banWaveTrack(track);
    final handler = _safeAudioHandler();
    final cur = handler?.current;
    if (handler != null &&
        cur != null &&
        cur.source == track.source &&
        cur.id == track.id) {
      if (handler.tracks.length > 1) {
        unawaited(handler.skipToNext().catchError((_) {}));
      } else {
        unawaited(handler.stop().catchError((_) {}));
      }
    }
    messenger?.showSnackBar(
      SnackBar(
        content: Text(
          tr('Трек скрыт из волны: {t}').replaceAll('{t}', track.title),
        ),
      ),
    );
  } else if (choice == _DontRecommendChoice.artist && artist.isNotEmpty) {
    await banWaveArtist(artist);
    final handler = _safeAudioHandler();
    final cur = handler?.current;
    if (handler != null &&
        handler.isWave &&
        cur != null &&
        matchesArtistName(cur.artist, artist)) {
      if (handler.tracks.length > 1) {
        unawaited(handler.skipToNext().catchError((_) {}));
      } else {
        unawaited(handler.stop().catchError((_) {}));
      }
    }
    messenger?.showSnackBar(
      SnackBar(
        content: Text(
          tr('Исполнитель скрыт из волны: {a}').replaceAll('{a}', artist),
        ),
      ),
    );
  }
}

class _DontRecommendDialog extends StatelessWidget {
  const _DontRecommendDialog({
    required this.track,
    required this.artist,
    required this.showArtistOption,
  });

  final Track track;
  final String artist;
  final bool showArtistOption;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final hairline = ink.withValues(alpha: isDark ? 0.12 : 0.11);
    final screen = MediaQuery.sizeOf(context);
    return Dialog(
      backgroundColor: bg,
      surfaceTintColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: hairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: math.min(420.0, math.max(280.0, screen.width - 48.0)),
        ),
        child: _DontRecommendContent(
          track: track,
          artist: artist,
          showArtistOption: showArtistOption,
          isDialog: true,
        ),
      ),
    );
  }
}

class _DontRecommendBottomSheet extends StatelessWidget {
  const _DontRecommendBottomSheet({
    required this.track,
    required this.artist,
    required this.showArtistOption,
  });

  final Track track;
  final String artist;
  final bool showArtistOption;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final hairline = ink.withValues(alpha: isDark ? 0.12 : 0.11);
    return SafeArea(
      top: false,
      child: Container(
        decoration: BoxDecoration(
          color: bg,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          border: Border(
            top: BorderSide(color: hairline),
            left: BorderSide(color: hairline),
            right: BorderSide(color: hairline),
          ),
        ),
        child: _DontRecommendContent(
          track: track,
          artist: artist,
          showArtistOption: showArtistOption,
          isDialog: false,
        ),
      ),
    );
  }
}

class _DontRecommendContent extends StatelessWidget {
  const _DontRecommendContent({
    required this.track,
    required this.artist,
    required this.showArtistOption,
    required this.isDialog,
  });

  final Track track;
  final String artist;
  final bool showArtistOption;
  final bool isDialog;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ink2 = isDark ? const Color(0xFF8E95A3) : const Color(0xFF6B6B73);
    final hairline = ink.withValues(alpha: isDark ? 0.10 : 0.10);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!isDialog)
          Center(
            child: Container(
              margin: const EdgeInsets.only(top: 10, bottom: 4),
              width: 34,
              height: 3.5,
              decoration: BoxDecoration(
                color: ink.withValues(alpha: 0.18),
                borderRadius: BorderRadius.circular(999),
              ),
            ),
          ),
        Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            isDialog ? 18 : 12,
            isDialog ? 12 : 20,
            14,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      tr('Не предлагать'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.3,
                        color: ink,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      artist.isNotEmpty
                          ? '${track.title} · $artist'
                          : track.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: ink2),
                    ),
                  ],
                ),
              ),
              if (isDialog)
                IconButton(
                  tooltip: tr('Закрыть'),
                  onPressed: () => Navigator.of(context).pop(),
                  icon: Icon(Icons.close_rounded, size: 19, color: ink2),
                ),
            ],
          ),
        ),
        Divider(height: 1, thickness: 1, color: hairline),
        _DontRecommendOptionRow(
          key: const ValueKey('dont_recommend_track_option'),
          icon: Icons.music_off_rounded,
          title: tr('Не предлагать этот трек'),
          subtitle: tr('Скроется только этот трек, остальные треки автора останутся'),
          ink: ink,
          ink2: ink2,
          onTap: () => Navigator.of(context).pop(_DontRecommendChoice.track),
        ),
        if (showArtistOption) ...[
          Divider(height: 1, thickness: 1, color: hairline),
          _DontRecommendOptionRow(
            key: const ValueKey('dont_recommend_artist_option'),
            icon: Icons.person_off_outlined,
            title: tr('Не предлагать артиста'),
            subtitle: tr(
              'Все треки «{a}» больше не будут попадаться в «Моей волне»',
            ).replaceAll('{a}', artist),
            ink: ink,
            ink2: ink2,
            onTap: () => Navigator.of(context).pop(_DontRecommendChoice.artist),
          ),
        ],
        SizedBox(height: isDialog ? 8 : 10),
      ],
    );
  }
}

class _DontRecommendOptionRow extends StatefulWidget {
  const _DontRecommendOptionRow({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.ink,
    required this.ink2,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Color ink;
  final Color ink2;
  final VoidCallback onTap;

  @override
  State<_DontRecommendOptionRow> createState() => _DontRecommendOptionRowState();
}

class _DontRecommendOptionRowState extends State<_DontRecommendOptionRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: InkWell(
        onTap: widget.onTap,
        hoverColor: widget.ink.withValues(alpha: 0.05),
        splashColor: widget.ink.withValues(alpha: 0.08),
        child: ColoredBox(
          color: _hovered
              ? widget.ink.withValues(alpha: 0.04)
              : Colors.transparent,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 15),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(widget.icon, size: 20, color: widget.ink),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        widget.title,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.15,
                          color: widget.ink,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        widget.subtitle,
                        style: TextStyle(
                          fontSize: 12.2,
                          height: 1.32,
                          color: widget.ink2,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: widget.ink2,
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

/// Opens the Flow monochrome «Скрытые треки и артисты» manager with `2px`
/// underline tabs (`Треки · {n}` and `Артисты · {n}`) and instant «Вернуть» actions.
Future<void> showHiddenWaveItemsDialog(
  BuildContext context, {
  bool desktop = false,
  int initialTab = 0,
}) async {
  if (Api.instance.signedIn) {
    unawaited(refreshWaveState());
  }
  final useDialog = desktop || DesktopNavScope.peek(context) != null;
  if (useDialog) {
    await showDialog<void>(
      context: context,
      builder: (dc) {
        final isDark = Theme.of(dc).brightness == Brightness.dark;
        final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
        final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
        final hairline = ink.withValues(alpha: isDark ? 0.12 : 0.11);
        final screen = MediaQuery.sizeOf(dc);
        return Dialog(
          backgroundColor: bg,
          surfaceTintColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(color: hairline),
          ),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: math.min(480.0, math.max(280.0, screen.width - 48.0)),
              maxHeight: math.min(540.0, math.max(260.0, screen.height - 40.0)),
            ),
            child: _HiddenWaveItemsContent(
              isDialog: true,
              initialTab: initialTab,
            ),
          ),
        );
      },
    );
  } else {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      elevation: 0,
      builder: (sc) {
        final isDark = Theme.of(sc).brightness == Brightness.dark;
        final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
        final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
        final hairline = ink.withValues(alpha: isDark ? 0.12 : 0.11);
        final maxH = MediaQuery.sizeOf(sc).height * 0.78;
        return SafeArea(
          top: false,
          child: Container(
            constraints: BoxConstraints(maxHeight: maxH),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
              border: Border(
                top: BorderSide(color: hairline),
                left: BorderSide(color: hairline),
                right: BorderSide(color: hairline),
              ),
            ),
            child: _HiddenWaveItemsContent(
              isDialog: false,
              initialTab: initialTab,
            ),
          ),
        );
      },
    );
  }
}

class _HiddenWaveItemsContent extends StatefulWidget {
  const _HiddenWaveItemsContent({
    required this.isDialog,
    required this.initialTab,
  });

  final bool isDialog;
  final int initialTab;

  @override
  State<_HiddenWaveItemsContent> createState() =>
      _HiddenWaveItemsContentState();
}

class _HiddenWaveItemsContentState extends State<_HiddenWaveItemsContent> {
  late int _tab = widget.initialTab.clamp(0, 1);
  final Set<String> _busyKeys = <String>{};

  Future<void> _restoreTrack(WaveTrackBanEntry entry) async {
    final key = 't:${entry.tk.isNotEmpty ? entry.tk : '${entry.source}:${entry.id}'}';
    if (_busyKeys.contains(key)) return;
    tick();
    setState(() => _busyKeys.add(key));
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await unbanWaveTrack(entry);
      messenger?.showSnackBar(
        SnackBar(
          content: Text(
            tr('Трек возвращён в волну: {t}').replaceAll('{t}', entry.title),
          ),
        ),
      );
    } catch (_) {
    } finally {
      if (mounted) setState(() => _busyKeys.remove(key));
    }
  }

  Future<void> _restoreArtist(WaveBanEntry entry) async {
    final key = 'a:${entry.ak.isNotEmpty ? entry.ak : entry.name.toLowerCase()}';
    if (_busyKeys.contains(key)) return;
    tick();
    setState(() => _busyKeys.add(key));
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await unbanWaveArtist(entry.ak, artist: entry.name);
      messenger?.showSnackBar(
        SnackBar(
          content: Text(
            tr('Исполнитель возвращён в волну: {a}')
                .replaceAll('{a}', entry.name),
          ),
        ),
      );
    } catch (_) {
    } finally {
      if (mounted) setState(() => _busyKeys.remove(key));
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ink2 = isDark ? const Color(0xFF8E95A3) : const Color(0xFF6B6B73);
    final hairline = ink.withValues(alpha: isDark ? 0.10 : 0.10);

    return AnimatedBuilder(
      animation: Listenable.merge([waveTrackBans, waveBans]),
      builder: (context, _) {
        final trackBans = waveTrackBans.value;
        final artistBans = waveBans.value;

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!widget.isDialog)
              Center(
                child: Container(
                  margin: const EdgeInsets.only(top: 10, bottom: 4),
                  width: 34,
                  height: 3.5,
                  decoration: BoxDecoration(
                    color: ink.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ),
            Padding(
              padding: EdgeInsets.fromLTRB(
                20,
                widget.isDialog ? 16 : 10,
                12,
                8,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      tr('Скрытые треки и артисты'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 17.5,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.3,
                        color: ink,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: tr('Закрыть'),
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(Icons.close_rounded, size: 20, color: ink2),
                  ),
                ],
              ),
            ),
            // Flow 2px underline tabs
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: hairline)),
              ),
              child: Row(
                children: [
                  _UnderlineTab(
                    key: const ValueKey('hidden_tab_tracks'),
                    label: '${tr('Треки')} · ${trackBans.length}',
                    active: _tab == 0,
                    ink: ink,
                    ink2: ink2,
                    onTap: () => setState(() => _tab = 0),
                  ),
                  const SizedBox(width: 22),
                  _UnderlineTab(
                    key: const ValueKey('hidden_tab_artists'),
                    label: '${tr('Артисты')} · ${artistBans.length}',
                    active: _tab == 1,
                    ink: ink,
                    ink2: ink2,
                    onTap: () => setState(() => _tab = 1),
                  ),
                ],
              ),
            ),
            Flexible(
              child: _tab == 0
                  ? _buildTracksList(trackBans, ink, ink2, hairline)
                  : _buildArtistsList(artistBans, ink, ink2, hairline),
            ),
            if (widget.isDialog) ...[
              Divider(height: 1, thickness: 1, color: hairline),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 16, 10),
                child: Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(
                      tr('Закрыть'),
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: ink2,
                      ),
                    ),
                  ),
                ),
              ),
            ] else
              const SizedBox(height: 12),
          ],
        );
      },
    );
  }

  Widget _buildTracksList(
    List<WaveTrackBanEntry> items,
    Color ink,
    Color ink2,
    Color hairline,
  ) {
    if (items.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 34),
        child: Text(
          tr('Список скрытых треков пуст'),
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 13.5, color: ink2),
        ),
      );
    }
    return ListView.separated(
      shrinkWrap: true,
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: items.length,
      separatorBuilder: (_, _) => Divider(
        height: 1,
        thickness: 1,
        indent: 20,
        endIndent: 20,
        color: hairline,
      ),
      itemBuilder: (_, i) {
        final b = items[i];
        final busyKey =
            't:${b.tk.isNotEmpty ? b.tk : '${b.source}:${b.id}'}';
        final busy = _busyKeys.contains(busyKey);
        final title = b.title.isNotEmpty ? b.title : b.id;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
          child: Row(
            children: [
              Icon(Icons.music_off_rounded, size: 18, color: ink2),
              const SizedBox(width: 12),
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
                        fontSize: 13.8,
                        fontWeight: FontWeight.w600,
                        color: ink,
                      ),
                    ),
                    if (b.artist.isNotEmpty) ...[
                      const SizedBox(height: 1),
                      Text(
                        b.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: ink2),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: busy ? null : () => _restoreTrack(b),
                style: TextButton.styleFrom(
                  foregroundColor: ink,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                ),
                child: Text(
                  tr('Вернуть'),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: busy ? ink2 : ink,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildArtistsList(
    List<WaveBanEntry> items,
    Color ink,
    Color ink2,
    Color hairline,
  ) {
    if (items.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 34),
        child: Text(
          tr('Список пуст — в Моей волне разрешены все артисты'),
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 13.5, color: ink2),
        ),
      );
    }
    return ListView.separated(
      shrinkWrap: true,
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: items.length,
      separatorBuilder: (_, _) => Divider(
        height: 1,
        thickness: 1,
        indent: 20,
        endIndent: 20,
        color: hairline,
      ),
      itemBuilder: (_, i) {
        final b = items[i];
        final busyKey =
            'a:${b.ak.isNotEmpty ? b.ak : b.name.toLowerCase()}';
        final busy = _busyKeys.contains(busyKey);
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
          child: Row(
            children: [
              Icon(Icons.person_off_outlined, size: 18, color: ink2),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  b.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.8,
                    fontWeight: FontWeight.w600,
                    color: ink,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: busy ? null : () => _restoreArtist(b),
                style: TextButton.styleFrom(
                  foregroundColor: ink,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                ),
                child: Text(
                  tr('Вернуть'),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: busy ? ink2 : ink,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _UnderlineTab extends StatelessWidget {
  const _UnderlineTab({
    super.key,
    required this.label,
    required this.active,
    required this.ink,
    required this.ink2,
    required this.onTap,
  });

  final String label;
  final bool active;
  final Color ink;
  final Color ink2;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.only(top: 10, bottom: 10),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: active ? ink : Colors.transparent,
                width: 2.0,
              ),
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13.2,
              fontWeight: active ? FontWeight.w700 : FontWeight.w500,
              color: active ? ink : ink2,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ),
    );
  }
}

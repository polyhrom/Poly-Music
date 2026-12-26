// Flow 1.5.59+ editorial «Любимые артисты» circular avatar grid picker for «Моя волна».
// Users tap artists (and search any artist) to follow/unfollow them; as they
// pick artists, the server dynamically expands the grid with similar artists
// (Yandex + Deezer + Poly Collaborative Filtering) and immediately tunes My Wave.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'api.dart' show Api;
import 'art.dart' show artImage;
import 'i18n.dart' show tr;
import 'main.dart' show audio;
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'poly_minimal_icons.dart' show PolyIconKind, PolyMinimalIcon;
import 'settings_page.dart' show tick;
import 'smart_wave.dart'
    show
        WaveArtistSuggestion,
        canFetchWaveArtistSuggestions,
        clearLocalWaveCandidatePool,
        fetchWaveArtistSuggestions,
        smartWave;
import 'sync.dart' show toggleArtistFollowWithServer;

/// Safely derives 1–2 uppercase grapheme initials for monochrome editorial monograms.
String artistMonogramInitials(String rawName) {
  final cleaned = rawName.trim();
  if (cleaned.isEmpty) return '?';
  final words = cleaned
      .split(RegExp(r'[\s&+/·,]+'))
      .where((w) => w.isNotEmpty)
      .toList();
  if (words.length >= 2) {
    final a = words[0].characters.first;
    final b = words[1].characters.first;
    return '$a$b'.toUpperCase();
  }
  final first = words.isNotEmpty ? words.first : cleaned;
  return first.characters.take(2).toString().toUpperCase();
}

/// Compact overlapping stack of up to 3 circular followed-artist avatars +
/// monochrome tabular count badge, used on «Любимые артисты» settings rows.
class WaveFollowedArtistsPreview extends StatelessWidget {
  const WaveFollowedArtistsPreview({
    super.key,
    required this.artists,
    required this.cutoutColor,
    this.avatarSize = 22,
  });

  final List<({String name, String? avatar})> artists;
  final Color cutoutColor;
  final double avatarSize;

  @override
  Widget build(BuildContext context) {
    if (artists.isEmpty) return const SizedBox.shrink();

    // Deduplicate case-insensitively across sources, prioritizing entries with avatars.
    final seen = <String, ({String name, String? avatar})>{};
    for (final a in artists) {
      final key = a.name.trim().toLowerCase();
      if (key.isEmpty) continue;
      final existing = seen[key];
      final hasAv = a.avatar != null && a.avatar!.trim().isNotEmpty;
      if (existing == null ||
          ((existing.avatar == null || existing.avatar!.trim().isEmpty) &&
              hasAv)) {
        seen[key] = a;
      }
    }
    if (seen.isEmpty) return const SizedBox.shrink();

    final unique = seen.values.toList();
    final withAv = [
      for (final a in unique)
        if (a.avatar != null && a.avatar!.trim().isNotEmpty) a,
    ];
    final withoutAv = [
      for (final a in unique)
        if (a.avatar == null || a.avatar!.trim().isEmpty) a,
    ];
    final shown = [...withAv, ...withoutAv].take(3).toList();

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final monogramBg =
        isDark ? const Color(0xFF111318) : const Color(0xFFE5E2D9);
    final pillBg = isDark ? const Color(0xFF111318) : const Color(0xFFECEAE3);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ink2 = isDark ? const Color(0xFF8E95A3) : const Color(0xFF6B6B73);
    final hairline = ink.withValues(alpha: isDark ? 0.12 : 0.11);

    final step = avatarSize * 0.68;
    final stackW = avatarSize + (shown.length - 1) * step;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: stackW,
          height: avatarSize,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              for (var i = 0; i < shown.length; i++)
                Positioned(
                  left: i * step,
                  top: 0,
                  child: Container(
                    width: avatarSize,
                    height: avatarSize,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: cutoutColor,
                      border: Border.all(color: cutoutColor, width: 1.5),
                    ),
                    child: ClipOval(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: monogramBg,
                        ),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Center(
                              child: Text(
                                artistMonogramInitials(shown[i].name),
                                maxLines: 1,
                                style: TextStyle(
                                  fontSize: avatarSize * 0.38,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.2,
                                  color: ink2,
                                ),
                              ),
                            ),
                            if (shown[i].avatar != null &&
                                shown[i].avatar!.trim().isNotEmpty)
                              artImage(shown[i].avatar!, size: 32),
                            DecoratedBox(
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(color: hairline, width: 0.75),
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
        const SizedBox(width: 7),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
          decoration: BoxDecoration(
            color: pillBg,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: hairline),
          ),
          child: Text(
            '${unique.length}',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: ink,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }
}

/// Opens the Flow «Любимые артисты» picker as a full screen (Mobile).
Future<bool> openWaveTastePickerPage(BuildContext context) async {
  final changed = await Navigator.of(context).push<bool>(
        MaterialPageRoute(builder: (_) => const WaveTastePickerPage()),
      ) ??
      false;
  if (changed) {
    clearLocalWaveCandidatePool();
    if (audio.isWave) {
      unawaited(audio.rebuildWaveQueue(smartWave).catchError((_) {}));
    }
  }
  return changed;
}

/// Opens the Flow «Любимые артисты» picker as a clean monochrome dialog (Desktop).
Future<bool> showWaveTastePickerDialog(BuildContext context) async {
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
  final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
  final hairline = ink.withValues(alpha: isDark ? 0.12 : 0.11);
  final changed = await showDialog<bool>(
        context: context,
        builder: (dc) {
          final screen = MediaQuery.sizeOf(dc);
          final maxW = math.min(660.0, math.max(280.0, screen.width - 48.0));
          final maxH = math.min(620.0, math.max(260.0, screen.height - 40.0));
          return Dialog(
            backgroundColor: bg,
            surfaceTintColor: Colors.transparent,
            insetPadding:
                const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
              side: BorderSide(color: hairline),
            ),
            clipBehavior: Clip.antiAlias,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxW, maxHeight: maxH),
              child: const _WaveTastePickerBody(isDialog: true),
            ),
          );
        },
      ) ??
      false;
  if (changed) {
    clearLocalWaveCandidatePool();
    if (audio.isWave) {
      unawaited(audio.rebuildWaveQueue(smartWave).catchError((_) {}));
    }
  }
  return changed;
}

class WaveTastePickerPage extends StatelessWidget {
  const WaveTastePickerPage({super.key});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    return Scaffold(
      backgroundColor: bg,
      body: const SafeArea(
        bottom: false,
        child: _WaveTastePickerBody(isDialog: false),
      ),
    );
  }
}

class _WaveTastePickerBody extends StatefulWidget {
  const _WaveTastePickerBody({required this.isDialog});

  final bool isDialog;

  @override
  State<_WaveTastePickerBody> createState() => _WaveTastePickerBodyState();
}

class _WaveTastePickerBodyState extends State<_WaveTastePickerBody> {
  static const int _selectedCollapseLimit = 24;

  final TextEditingController _searchCtrl = TextEditingController();
  Timer? _debounce;
  Timer? _refreshTimer;
  int _reqSeq = 0;
  bool _hasSearchText = false;
  List<WaveArtistSuggestion> _items = const [];
  int _followedCount = 0;
  bool _loading = true;
  bool _changed = false;
  bool _selectedExpanded = false;
  bool _pendingSilentRefresh = false;
  final Set<String> _busyAks = <String>{};
  final Map<String, bool> _inFlightDesired = <String, bool>{};

  bool get _canLoad => canFetchWaveArtistSuggestions;

  String _itemKey(WaveArtistSuggestion item) =>
      item.ak.isNotEmpty ? item.ak : item.name.toLowerCase();

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _refreshTimer?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _scheduleSilentRefresh(int gen) {
    if (_searchCtrl.text.trim().isNotEmpty) return;
    _refreshTimer?.cancel();
    _refreshTimer = Timer(const Duration(milliseconds: 650), () {
      if (!mounted ||
          gen != Api.instance.sessionGeneration ||
          !_canLoad ||
          _searchCtrl.text.trim().isNotEmpty) {
        return;
      }
      if (_busyAks.isNotEmpty) {
        _pendingSilentRefresh = true;
        return;
      }
      unawaited(_load(silent: true));
    });
  }

  Future<void> _load({String? queryOverride, bool silent = false}) async {
    if (silent && _busyAks.isNotEmpty) {
      _pendingSilentRefresh = true;
      return;
    }
    final seq = ++_reqSeq;
    final gen = Api.instance.sessionGeneration;
    if (!_canLoad) {
      if (mounted) {
        setState(() {
          _items = const [];
          _followedCount = 0;
          _loading = false;
        });
      }
      return;
    }
    final q = (queryOverride ?? _searchCtrl.text).trim();
    if (!silent && mounted) setState(() => _loading = true);
    try {
      final res = await fetchWaveArtistSuggestions(query: q, limit: 36);
      if (!mounted ||
          seq != _reqSeq ||
          gen != Api.instance.sessionGeneration ||
          !_canLoad) {
        return;
      }
      if (silent && _busyAks.isNotEmpty) {
        _pendingSilentRefresh = true;
        return;
      }
      if (!silent && _busyAks.isNotEmpty && q.isEmpty) {
        _pendingSilentRefresh = true;
      }
      // Preserve any optimistic toggles that are still awaiting the server.
      final overlaid = <WaveArtistSuggestion>[
        for (final it in res.artists)
          if (_inFlightDesired.containsKey(_itemKey(it)))
            it.copyWith(
              followed: _inFlightDesired[_itemKey(it)]!,
              reason: _inFlightDesired[_itemKey(it)]!
                  ? tr('Выбрано')
                  : it.reason,
            )
          else
            it,
      ];
      final resolvedCount = q.isEmpty
          ? overlaid.where((e) => e.followed).length
          : res.followedCount;
      setState(() {
        _items = overlaid;
        _followedCount = resolvedCount;
        _loading = false;
      });
    } catch (_) {
      if (mounted && seq == _reqSeq && gen == Api.instance.sessionGeneration) {
        setState(() => _loading = false);
      }
    }
  }

  void _onSearchChanged(String val) {
    final hasText = val.isNotEmpty;
    if (hasText != _hasSearchText) {
      setState(() => _hasSearchText = hasText);
    }
    _refreshTimer?.cancel();
    _debounce?.cancel();
    _debounce = Timer(
      const Duration(milliseconds: 260),
      () => _load(queryOverride: val),
    );
  }

  void _clearSearch() {
    _debounce?.cancel();
    _refreshTimer?.cancel();
    _searchCtrl.clear();
    if (_hasSearchText) {
      setState(() => _hasSearchText = false);
    }
    unawaited(_load(queryOverride: ''));
  }

  Future<void> _toggleArtist(WaveArtistSuggestion item) async {
    if (!_canLoad) return;
    final key = _itemKey(item);
    if (_busyAks.contains(key)) return;
    final gen = Api.instance.sessionGeneration;
    final messenger = ScaffoldMessenger.maybeOf(context);
    tick();
    _refreshTimer?.cancel();
    final nextFollowed = !item.followed;
    setState(() {
      _busyAks.add(key);
      _inFlightDesired[key] = nextFollowed;
      _items = [
        for (final it in _items)
          if (it.ak == item.ak && it.name == item.name)
            it.copyWith(
              followed: nextFollowed,
              reason: nextFollowed ? tr('Выбрано') : it.reason,
            )
          else
            it,
      ];
      _followedCount = _searchCtrl.text.trim().isEmpty
          ? _items.where((e) => e.followed).length
          : (_followedCount + (nextFollowed ? 1 : -1)).clamp(0, 500);
    });
    try {
      await toggleArtistFollowWithServer(
        source: item.source.isNotEmpty ? item.source : 'soundcloud',
        name: item.name,
        avatar: item.avatar,
        follow: nextFollowed,
        awaitServer: true,
      );
      if (!mounted ||
          gen != Api.instance.sessionGeneration ||
          !_canLoad) {
        return;
      }
      _changed = true;
      clearLocalWaveCandidatePool();
      if (_searchCtrl.text.trim().isEmpty && nextFollowed) {
        _pendingSilentRefresh = true;
      }
    } catch (_) {
      if (mounted && gen == Api.instance.sessionGeneration) {
        setState(() {
          _items = [
            for (final it in _items)
              if (it.ak == item.ak && it.name == item.name)
                it.copyWith(followed: item.followed, reason: item.reason)
              else
                it,
          ];
          _followedCount = _searchCtrl.text.trim().isEmpty
              ? _items.where((e) => e.followed).length
              : (_followedCount + (nextFollowed ? -1 : 1)).clamp(0, 500);
        });
        messenger?.showSnackBar(
          SnackBar(
            content: Text(
              tr('Не удалось обновить подписку — попробуй ещё раз'),
            ),
          ),
        );
      }
    } finally {
      _busyAks.remove(key);
      _inFlightDesired.remove(key);
      if (mounted) {
        setState(() {});
        if (_busyAks.isEmpty && _pendingSilentRefresh) {
          _pendingSilentRefresh = false;
          _scheduleSilentRefresh(gen);
        }
      }
    }
  }

  void _close() => Navigator.of(context).pop(_changed);

  Widget _buildGridSliver({
    required List<WaveArtistSuggestion> items,
    required int crossAxisCount,
    required double crossAxisSpacing,
    required double mainAxisSpacing,
    required double mainAxisExtent,
    required EdgeInsets padding,
    required Color bg,
    required Color monogramBg,
    required Color ink,
    required Color ink2,
    required Color hairline,
    required Color ctaBg,
    required Color ctaFg,
  }) {
    return SliverPadding(
      padding: padding,
      sliver: SliverGrid(
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: crossAxisCount,
          crossAxisSpacing: crossAxisSpacing,
          mainAxisSpacing: mainAxisSpacing,
          mainAxisExtent: mainAxisExtent,
        ),
        delegate: SliverChildBuilderDelegate(
          (context, index) {
            final item = items[index];
            final itemKey =
                item.ak.isNotEmpty ? item.ak : item.name.toLowerCase();
            return _ArtistAvatarTile(
              key: ValueKey<String>(itemKey),
              item: item,
              isDialog: widget.isDialog,
              bg: bg,
              monogramBg: monogramBg,
              ink: ink,
              ink2: ink2,
              hairline: hairline,
              ctaBg: ctaBg,
              ctaFg: ctaFg,
              onTap: () => _toggleArtist(item),
            );
          },
          childCount: items.length,
        ),
      ),
    );
  }

  Widget _buildSectionHeader(
    String text,
    Color ink3,
    double hPad, {
    double topPad = 14,
  }) {
    return SliverToBoxAdapter(
      child: Padding(
        padding: EdgeInsets.fromLTRB(hPad, topPad, hPad, 12),
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w700,
            letterSpacing: 1.1,
            color: ink3,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final surface = isDark
        ? (widget.isDialog
            ? const Color(0xFF0D0F14)
            : const Color(0xFF0A0B0E))
        : (widget.isDialog
            ? const Color(0xFFFFFFFF)
            : const Color(0xFFECEAE3));
    final monogramBg =
        isDark ? const Color(0xFF111318) : const Color(0xFFE5E2D9);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ink2 = isDark ? const Color(0xFF8E95A3) : const Color(0xFF6B6B73);
    final ink3 = ink.withValues(alpha: isDark ? 0.42 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.11 : 0.10);
    final hairlineSub = ink.withValues(alpha: 0.09);
    final ctaBg = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ctaFg = isDark ? const Color(0xFF000000) : const Color(0xFFFFFFFF);

    final hPad = widget.isDialog ? 22.0 : 16.0;
    final isSearching = _searchCtrl.text.trim().isNotEmpty;
    final selectedItems = isSearching
        ? const <WaveArtistSuggestion>[]
        : [
            for (final it in _items)
              if (it.followed) it,
          ];
    final suggestedItems = isSearching
        ? const <WaveArtistSuggestion>[]
        : [
            for (final it in _items)
              if (!it.followed) it,
          ];
    final effectiveFollowedCount =
        !isSearching && !_loading ? selectedItems.length : _followedCount;
    final doneLabel = effectiveFollowedCount > 0
        ? '${tr('Готово')} · $effectiveFollowedCount'
        : tr('Готово');
    final subtitleText = effectiveFollowedCount > 0
        ? tr('Выбрано: {n} · волна подстраивается под них')
            .replaceAll('{n}', '$effectiveFollowedCount')
        : tr('Отметь артистов — волна сразу поймёт твой вкус');

    final showSelectedSection = !isSearching && selectedItems.isNotEmpty;
    final canCollapseSelected =
        selectedItems.length > _selectedCollapseLimit;
    final visibleSelectedItems = canCollapseSelected && !_selectedExpanded
        ? selectedItems.take(_selectedCollapseLimit).toList()
        : selectedItems;

    return ColoredBox(
      color: bg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Header
          Padding(
            padding: EdgeInsets.fromLTRB(
              widget.isDialog ? 22 : 6,
              widget.isDialog ? 18 : 8,
              widget.isDialog ? 16 : 16,
              12,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (!widget.isDialog) ...[
                  IconButton(
                    tooltip: tr('Назад'),
                    onPressed: _close,
                    icon: Icon(Icons.arrow_back_rounded, size: 20, color: ink),
                  ),
                  const SizedBox(width: 2),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        tr('Любимые артисты'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 19,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.3,
                          height: 1.15,
                          color: ink,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitleText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12.2, color: ink2),
                      ),
                    ],
                  ),
                ),
                if (widget.isDialog) ...[
                  const SizedBox(width: 12),
                  _MinimalCloseButton(
                    ink: ink,
                    ink2: ink2,
                    hairline: hairline,
                    onTap: _close,
                  ),
                ],
              ],
            ),
          ),
          // Search field
          Padding(
            padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 12),
            child: Container(
              height: 42,
              decoration: BoxDecoration(
                color: surface,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: hairline),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 13),
              child: Row(
                children: [
                  PolyMinimalIcon(PolyIconKind.search, size: 16, color: ink3),
                  const SizedBox(width: 9),
                  Expanded(
                    child: TextField(
                      controller: _searchCtrl,
                      onChanged: _onSearchChanged,
                      style: TextStyle(fontSize: 13.5, color: ink),
                      cursorColor: ink,
                      decoration: InputDecoration(
                        isCollapsed: true,
                        border: InputBorder.none,
                        hintText: tr('Найти артиста…'),
                        hintStyle: TextStyle(fontSize: 13.5, color: ink3),
                      ),
                    ),
                  ),
                  if (_hasSearchText || _searchCtrl.text.isNotEmpty)
                    MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _clearSearch,
                        child: Padding(
                          padding: const EdgeInsets.all(4),
                          child: Icon(
                            Icons.close_rounded,
                            size: 16,
                            color: ink2,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          Divider(height: 1, thickness: 1, color: hairlineSub),
          // Editorial circular avatar grid
          Expanded(
            child: !_canLoad
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 28),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          PolyMinimalIcon(
                            PolyIconKind.profile,
                            size: 28,
                            color: ink3,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            tr('Войди в аккаунт, чтобы выбрать любимых артистов'),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: ink,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            tr('Подписки синхронизируются с твоим профилем и сразу настраивают «Мою волну»'),
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 12.5, color: ink2),
                          ),
                        ],
                      ),
                    ),
                  )
                : _loading
                    ? Center(child: PolyLiquidLoader(color: ink))
                    : _items.isEmpty
                        ? Center(
                            child: Text(
                              tr('Никого не нашли'),
                              style: TextStyle(fontSize: 13.5, color: ink2),
                            ),
                          )
                        : LayoutBuilder(
                            builder: (context, constraints) {
                              final availW = constraints.maxWidth;
                              final crossAxisCount = widget.isDialog
                                  ? (availW >= 480
                                      ? 4
                                      : (availW >= 330 ? 3 : 2))
                                  : (availW >= 560
                                      ? 4
                                      : (availW < 260 ? 2 : 3));
                              final crossSpacing = widget.isDialog ? 14.0 : 12.0;
                              final mainSpacing = widget.isDialog ? 20.0 : 18.0;
                              final textScale = MediaQuery.textScalerOf(context)
                                  .scale(1.0)
                                  .clamp(1.0, 2.0);
                              final outerAvatar = widget.isDialog ? 89.0 : 85.0;
                              final baseTextH = widget.isDialog ? 35.0 : 34.0;
                              final mainExtent = outerAvatar +
                                  8.0 +
                                  (baseTextH * textScale).ceilToDouble();

                              return CustomScrollView(
                                slivers: [
                                  if (showSelectedSection) ...[
                                    _buildSectionHeader(
                                      '${tr('Выбрано').toUpperCase()} · ${selectedItems.length}',
                                      ink3,
                                      hPad,
                                      topPad: 14,
                                    ),
                                    _buildGridSliver(
                                      items: visibleSelectedItems,
                                      crossAxisCount: crossAxisCount,
                                      crossAxisSpacing: crossSpacing,
                                      mainAxisSpacing: mainSpacing,
                                      mainAxisExtent: mainExtent,
                                      padding: EdgeInsets.fromLTRB(
                                        hPad,
                                        0,
                                        hPad,
                                        canCollapseSelected ? 10 : 18,
                                      ),
                                      bg: bg,
                                      monogramBg: monogramBg,
                                      ink: ink,
                                      ink2: ink2,
                                      hairline: hairline,
                                      ctaBg: ctaBg,
                                      ctaFg: ctaFg,
                                    ),
                                    if (canCollapseSelected)
                                      SliverToBoxAdapter(
                                        child: Padding(
                                          padding: EdgeInsets.fromLTRB(
                                            hPad,
                                            0,
                                            hPad,
                                            16,
                                          ),
                                          child: Align(
                                            alignment: Alignment.centerLeft,
                                            child: MouseRegion(
                                              cursor: SystemMouseCursors.click,
                                              child: GestureDetector(
                                                key: const ValueKey(
                                                  'wave_taste_toggle_all_selected',
                                                ),
                                                behavior:
                                                    HitTestBehavior.opaque,
                                                onTap: () {
                                                  tick();
                                                  setState(() {
                                                    _selectedExpanded =
                                                        !_selectedExpanded;
                                                  });
                                                },
                                                child: Container(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                    horizontal: 12,
                                                    vertical: 7,
                                                  ),
                                                  decoration: BoxDecoration(
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                      999,
                                                    ),
                                                    border: Border.all(
                                                      color: hairline,
                                                    ),
                                                  ),
                                                  child: Text(
                                                    _selectedExpanded
                                                        ? tr('Свернуть')
                                                        : tr(
                                                            'Показать всех ({n})',
                                                          ).replaceAll(
                                                            '{n}',
                                                            '${selectedItems.length}',
                                                          ),
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                      color: ink,
                                                      fontFeatures: const [
                                                        FontFeature
                                                            .tabularFigures(),
                                                      ],
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    if (suggestedItems.isNotEmpty) ...[
                                      SliverToBoxAdapter(
                                        child: Padding(
                                          padding: EdgeInsets.symmetric(
                                            horizontal: hPad,
                                          ),
                                          child: Divider(
                                            height: 1,
                                            thickness: 1,
                                            color: hairlineSub,
                                          ),
                                        ),
                                      ),
                                      _buildSectionHeader(
                                        tr('Артисты для тебя').toUpperCase(),
                                        ink3,
                                        hPad,
                                        topPad: 16,
                                      ),
                                      _buildGridSliver(
                                        items: suggestedItems,
                                        crossAxisCount: crossAxisCount,
                                        crossAxisSpacing: crossSpacing,
                                        mainAxisSpacing: mainSpacing,
                                        mainAxisExtent: mainExtent,
                                        padding: EdgeInsets.fromLTRB(
                                          hPad,
                                          0,
                                          hPad,
                                          24,
                                        ),
                                        bg: bg,
                                        monogramBg: monogramBg,
                                        ink: ink,
                                        ink2: ink2,
                                        hairline: hairline,
                                        ctaBg: ctaBg,
                                        ctaFg: ctaFg,
                                      ),
                                    ],
                                  ] else
                                    _buildGridSliver(
                                      items: _items,
                                      crossAxisCount: crossAxisCount,
                                      crossAxisSpacing: crossSpacing,
                                      mainAxisSpacing: mainSpacing,
                                      mainAxisExtent: mainExtent,
                                      padding: EdgeInsets.fromLTRB(
                                        hPad,
                                        16,
                                        hPad,
                                        24,
                                      ),
                                      bg: bg,
                                      monogramBg: monogramBg,
                                      ink: ink,
                                      ink2: ink2,
                                      hairline: hairline,
                                      ctaBg: ctaBg,
                                      ctaFg: ctaFg,
                                    ),
                                ],
                              );
                            },
                          ),
          ),
          // Pinned bottom CTA bar
          Divider(height: 1, thickness: 1, color: hairlineSub),
          if (widget.isDialog)
            Padding(
              padding: const EdgeInsets.fromLTRB(22, 12, 22, 14),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      tr('Выбери исполнителей — волна подстроится под них'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: ink2),
                    ),
                  ),
                  const SizedBox(width: 14),
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _close,
                      child: Container(
                        height: 36,
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        decoration: BoxDecoration(
                          color: ctaBg,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          doneLabel,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: ctaFg,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            )
          else
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _close,
                  child: Container(
                    height: 46,
                    decoration: BoxDecoration(
                      color: ctaBg,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    alignment: Alignment.center,
                    child: Text(
                      doneLabel,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.1,
                        color: ctaFg,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _MinimalCloseButton extends StatefulWidget {
  const _MinimalCloseButton({
    required this.ink,
    required this.ink2,
    required this.hairline,
    required this.onTap,
  });

  final Color ink;
  final Color ink2;
  final Color hairline;
  final VoidCallback onTap;

  @override
  State<_MinimalCloseButton> createState() => _MinimalCloseButtonState();
}

class _MinimalCloseButtonState extends State<_MinimalCloseButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tr('Закрыть'),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 130),
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: _hovered
                  ? widget.ink.withValues(alpha: 0.08)
                  : Colors.transparent,
              border: Border.all(color: widget.hairline),
            ),
            alignment: Alignment.center,
            child: Icon(
              Icons.close_rounded,
              size: 17,
              color: _hovered ? widget.ink : widget.ink2,
            ),
          ),
        ),
      ),
    );
  }
}

class _ArtistAvatarTile extends StatefulWidget {
  const _ArtistAvatarTile({
    super.key,
    required this.item,
    required this.isDialog,
    required this.bg,
    required this.monogramBg,
    required this.ink,
    required this.ink2,
    required this.hairline,
    required this.ctaBg,
    required this.ctaFg,
    required this.onTap,
  });

  final WaveArtistSuggestion item;
  final bool isDialog;
  final Color bg;
  final Color monogramBg;
  final Color ink;
  final Color ink2;
  final Color hairline;
  final Color ctaBg;
  final Color ctaFg;
  final VoidCallback onTap;

  @override
  State<_ArtistAvatarTile> createState() => _ArtistAvatarTileState();
}

class _ArtistAvatarTileState extends State<_ArtistAvatarTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final selected = item.followed;
    final hasAvatar = item.avatar != null && item.avatar!.trim().isNotEmpty;
    final showReason = !selected && item.reason.isNotEmpty;
    final avatarSize = widget.isDialog ? 80.0 : 76.0;
    // 2.0px outer ring + 2.5px gap on each side = +9.0px total outer diameter.
    final outerSize = avatarSize + 9.0;
    final hoverBorder = widget.ink.withValues(alpha: 0.28);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            AnimatedScale(
              scale: selected ? 1.03 : 1.0,
              duration: const Duration(milliseconds: 150),
              curve: Curves.easeOutCubic,
              child: SizedBox.square(
                dimension: outerSize,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Positioned.fill(
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 150),
                        curve: Curves.easeOutCubic,
                        padding: const EdgeInsets.all(2.5),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: widget.bg,
                          border: Border.all(
                            color: selected ? widget.ctaBg : Colors.transparent,
                            width: 2.0,
                          ),
                        ),
                        child: Container(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: widget.monogramBg,
                          ),
                          foregroundDecoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: selected
                                  ? widget.ink.withValues(alpha: 0.06)
                                  : (_hovered ? hoverBorder : widget.hairline),
                              width: 1.0,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: ClipOval(
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                Center(
                                  child: Text(
                                    artistMonogramInitials(item.name),
                                    maxLines: 1,
                                    style: TextStyle(
                                      fontSize: 22,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.4,
                                      color: widget.ink2,
                                    ),
                                  ),
                                ),
                                if (hasAvatar) artImage(item.avatar!, size: 80),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    // Floating 24px circular check badge on selected artists
                    Positioned(
                      right: 0,
                      bottom: 0,
                      child: IgnorePointer(
                        child: AnimatedScale(
                          scale: selected ? 1.0 : 0.0,
                          duration: const Duration(milliseconds: 150),
                          curve: Curves.easeOutBack,
                          child: AnimatedOpacity(
                            opacity: selected ? 1.0 : 0.0,
                            duration: const Duration(milliseconds: 120),
                            child: Container(
                              width: 24,
                              height: 24,
                              decoration: BoxDecoration(
                                color: widget.ctaBg,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: widget.bg,
                                  width: 2.0,
                                ),
                              ),
                              alignment: Alignment.center,
                              child: PolyMinimalIcon(
                                PolyIconKind.check,
                                size: 12,
                                color: widget.ctaFg,
                                strokeWidth: 2.2,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              item.name,
              maxLines: showReason ? 1 : 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.2,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                color: widget.ink,
              ),
            ),
            if (showReason) ...[
              const SizedBox(height: 2),
              Text(
                item.reason,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 10.5,
                  height: 1.2,
                  color: widget.ink2,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

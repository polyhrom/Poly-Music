import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/services.dart';

import 'api.dart' show Api;
import 'art.dart';
import 'artist_avatars.dart' show lookupArtistAvatar;
import 'avatar.dart' show BetaBadge;
import 'confirm_dialog.dart';
import 'i18n.dart';
import 'notifications.dart' show NotifyPrefs, loadNotifyPrefs, lobbyInvitePrivacySubtitle, showLobbyInvitePrivacySheet;
import 'optimistic.dart';
import 'profile_model.dart';
import 'profile_rhythm_widget.dart' show ProfileWeeklyRhythm;
import 'responsive.dart';
import 'search_source_preset.dart'
    show artistSourceDisplayLabel, loadArtistWithServerFallback, normalizeArtistSource;
import 'stats_tiles.dart';
import 'theme.dart' show isFlowSurfacePreset;

/// «Now» for relative times; tests pin it so screenshots don't change by the hour.
DateTime Function() profileClock = DateTime.now;

Color _solidAvatarBg(ColorScheme cs) =>
    Color.alphaBlend(cs.primaryContainer.withValues(alpha: 1.0), cs.surface.withValues(alpha: 1.0));

String relTime(DateTime t) {
  final now = profileClock();
  final diff = now.difference(t);
  if (diff.inSeconds < 60) return tr('только что');
  if (diff.inMinutes < 60) return tr('{n} мин назад').replaceAll('{n}', '${diff.inMinutes}');
  if (diff.inHours < 24) return tr('{n} ч назад').replaceAll('{n}', '${diff.inHours}');
  if (diff.inDays < 7) return tr('{n} дн назад').replaceAll('{n}', '${diff.inDays}');
  final m = t.month.toString().padLeft(2, '0');
  final d = t.day.toString().padLeft(2, '0');
  return '$d.$m.${t.year}';
}

/// Crisp Flow monochrome bottom sheet for mobile profile header `⋯` actions.
Future<void> showProfileMoreSheet(
  BuildContext context, {
  VoidCallback? onShare,
  VoidCallback? onEdit,
}) {
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final bg = isDark ? const Color(0xFF08080A) : const Color(0xFFFFFFFF);
  final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF141416);
  final borderColor = isDark
      ? const Color(0xFFFFFFFF).withValues(alpha: 0.12)
      : const Color(0xFF141416).withValues(alpha: 0.10);
  final hairline = isDark
      ? const Color(0xFFFFFFFF).withValues(alpha: 0.08)
      : const Color(0xFF141416).withValues(alpha: 0.09);

  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: bg,
    elevation: 0,
    showDragHandle: true,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 520),
    shape: RoundedRectangleBorder(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      side: BorderSide(color: borderColor, width: 1),
    ),
    builder: (ctx) => SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              key: const ValueKey('profile_more_share_tile'),
              tileColor: Colors.transparent,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              leading: Icon(Icons.share_rounded, size: 20, color: ink),
              title: Text(
                tr('Поделиться'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: 'Onest',
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: ink,
                ),
              ),
              onTap: () {
                Navigator.pop(ctx);
                onShare?.call();
              },
            ),
            Divider(height: 1, thickness: 1, indent: 16, endIndent: 16, color: hairline),
            ListTile(
              key: const ValueKey('profile_more_edit_tile'),
              tileColor: Colors.transparent,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              leading: Icon(Icons.edit_outlined, size: 20, color: ink),
              title: Text(
                tr('Редактировать'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: 'Onest',
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: ink,
                ),
              ),
              onTap: () {
                Navigator.pop(ctx);
                onEdit?.call();
              },
            ),
          ],
        ),
      ),
    ),
  );
}

class ProfileView extends StatefulWidget {
  const ProfileView({
    super.key,
    required this.profile,
    required this.own,
    this.editing = false,
    this.onEdit,
    this.onPlayTrack,
    this.onOpenPlaylist,
    this.onOpenUser,
    this.onPostComment,
    this.onDeleteComment,
    this.onFriendAction,
    this.onFollow,
    this.onAllComments,
    this.onEditShowcase,
    this.onAvatarTap,
    this.onStatsTap,
    this.onBannerTap,
    this.onEditBio,
    this.onOpenFriends,
    this.onOpenFollowers,
    this.onOpenFollowing,
    this.onShare,
    this.onOpenSettings,
    this.onEditName,
    this.onEditTheme,
    this.onListenTogether,
    this.friendInRoom = false,
    this.onTrackMenu,
    this.onToggleCommentLike,
    this.onOpenArtist,
    this.blockOrder = const [],
    this.onReorder,
    this.bottomPad = 32,
    this.statsLayout = StatsLayout.initial,
    this.onStatsLayout,
    this.playing,
    this.statsCover,
    this.likesCount,
    this.offline = false,
    this.onRetry,
  });

  /// Order and sizes of the stats tiles (own: saved on the phone; visitors: published).
  final StatsLayout statsLayout;
  final ValueChanged<StatsLayout>? onStatsLayout;
  /// The record in «Прослушано» spins while this is true.
  final ValueListenable<bool>? playing;
  /// The record's label: what's playing, or a favourite cover.
  final String? statsCover;
  final int? likesCount;
  /// Shown when the server could not be reached and a local/cached profile is displayed.
  final bool offline;
  final VoidCallback? onRetry;

  final VoidCallback? onShare;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onEditName;
  final VoidCallback? onEditTheme;
  final VoidCallback? onListenTogether;
  final bool friendInRoom;
  final void Function(ProfileTrack)? onTrackMenu;
  final List<String> blockOrder;
  final void Function(List<String> order, {bool done})? onReorder;
  final double bottomPad;
  final Profile profile;
  final bool own;
  final bool editing;
  final VoidCallback? onEdit;
  final void Function(ProfileTrack)? onPlayTrack;
  final void Function(ProfilePlaylist)? onOpenPlaylist;
  final void Function(ProfileUser)? onOpenUser;
  final void Function(String text)? onPostComment;
  final void Function(ProfileComment)? onDeleteComment;
  final VoidCallback? onFriendAction;
  final VoidCallback? onFollow;
  final VoidCallback? onAllComments;
  final VoidCallback? onEditShowcase;
  final VoidCallback? onAvatarTap;
  final VoidCallback? onStatsTap;
  final VoidCallback? onBannerTap;
  final VoidCallback? onEditBio;
  final VoidCallback? onOpenFriends;
  final VoidCallback? onOpenFollowers;
  final VoidCallback? onOpenFollowing;
  final void Function(ProfileComment c, bool liked)? onToggleCommentLike;
  final void Function(ProfileArtist)? onOpenArtist;

  @override
  State<ProfileView> createState() => _ProfileViewState();
}

class _ProfileViewState extends State<ProfileView> {
  bool get _isBaseline {
    final mq = MediaQuery.of(context);
    final ts = mq.textScaler.scale(14.0) / 14.0;
    return mq.size.width >= 405 && mq.size.width < 600 && mq.size.height >= 700 && ts <= 1.02;
  }

  double get _hPad {
    if (_isBaseline) return 16.0;
    final w = MediaQuery.sizeOf(context).width;
    return w < 310 ? 10.0 : (w < 360 ? 12.0 : 16.0);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final p = widget.profile;
    final mqSize = MediaQuery.sizeOf(context);
    final screenW = mqSize.width;
    final isShort = mqSize.height < 460;

    final children = <Widget>[
      if (isShort)
        _buildLandscapeHeader(cs)
      else ...[
        _buildHero(cs),
        _buildIdentity(cs),
        if (p.activity != null &&
            p.activity!.kind == ActivityKind.listening &&
            p.activity!.track != null)
          _buildActivityLine(cs),
      ],
      if (widget.offline) _buildOfflineBanner(cs),
      if ((p.bio != null && p.bio!.trim().isNotEmpty) || (widget.own && widget.editing))
        _buildBio(cs),
      if (!isShort) ...[
        _buildCounters(cs),
        if (!widget.own) _buildActionRow(cs),
      ],
      for (final id in _blockIds) _movable(context, id, _blocks(cs)[id]!),
      if (p.friends != null && p.friends!.isNotEmpty) _buildFriendsStrip(cs),
      if (p.comments != null || p.commentsClosed)
        ListenableBuilder(listenable: optimisticChanges, builder: (context, _) => _buildComments(cs)),
      if (p.joinedAt != null) _buildFooter(cs),
    ];

    final list = ListView(
      padding: EdgeInsets.only(bottom: widget.bottomPad),
      children: children,
    );
    if (screenW >= 640) {
      return Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: list,
        ),
      );
    }
    return list;
  }

  Map<String, Widget> _blocks(ColorScheme cs) => {
        if (widget.profile.showcase != null) 'showcase': _buildShowcase(cs),
        if (widget.profile.stats != null) 'stats': _buildStats(cs),
        if (widget.profile.playlists != null) 'playlists': _buildPlaylists(cs),
      };

  List<String> get _blockIds {
    final have = [
      if (widget.profile.showcase != null) 'showcase',
      if (widget.profile.stats != null) 'stats',
      if (widget.profile.playlists != null) 'playlists',
    ];
    return [...widget.blockOrder.where(have.contains), ...have.where((id) => !widget.blockOrder.contains(id))];
  }

  Widget _movable(BuildContext context, String id, Widget block) {
    if (!widget.own || widget.onReorder == null) return block;
    return DragTarget<String>(
      onWillAcceptWithDetails: (d) {
        if (d.data != id) {
          final ids = _blockIds;
          final from = ids.indexOf(d.data), to = ids.indexOf(id);
          if (from >= 0 && to >= 0) {
            HapticFeedback.selectionClick();
            ids
              ..removeAt(from)
              ..insert(to, d.data);
            widget.onReorder!(ids);
          }
        }
        return true;
      },
      builder: (context, _, _) => LongPressDraggable<String>(
        data: id,
        axis: Axis.vertical,
        onDragStarted: HapticFeedback.mediumImpact,
        onDragEnd: (_) => widget.onReorder!(_blockIds, done: true),
        feedback: Material(
          color: Colors.transparent,
          child: SizedBox(
            width: math.min(640.0, MediaQuery.sizeOf(context).width),
            child: Opacity(opacity: .92, child: Transform.scale(scale: .97, child: block)),
          ),
        ),
        childWhenDragging: Opacity(opacity: .25, child: block),
        child: block,
      ),
    );
  }

  Widget _buildLandscapeHeader(ColorScheme cs) {
    final p = widget.profile;
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowCanvasBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final flowSurfaceBg = isDark ? const Color(0xFF0A0B0E) : const Color(0xFFFFFFFF);
    final flowInk = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final flowCtaFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final flowHairline = flowInk.withValues(alpha: isDark ? 0.10 : 0.11);
    final flowPillSide = BorderSide(color: flowInk.withValues(alpha: 0.16), width: 1);
    final headerBg = isFlow ? flowSurfaceBg : cs.surfaceContainer;

    return Container(
      margin: EdgeInsets.fromLTRB(_hPad, 8, _hPad, 0),
      padding: const EdgeInsets.all(12),
      decoration: isFlow
          ? BoxDecoration(
              color: flowSurfaceBg,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: flowHairline, width: 1),
            )
          : BoxDecoration(
              color: cs.surfaceContainer,
              borderRadius: BorderRadius.circular(24),
            ),
      child: LayoutBuilder(
        builder: (context, c) {
          final innerW = c.maxWidth;
          final avatarD = innerW < 300 ? 44.0 : 52.0;
          final textScale = MediaQuery.textScalerOf(context).scale(14.0) / 14.0;
          final showActionLabel = innerW >= 420 && textScale <= 1.2;
          final icoBtnStyle = IconButton.styleFrom(
            backgroundColor: isFlow
                ? flowCanvasBg.withValues(alpha: isDark ? 0.56 : 0.78)
                : null,
            foregroundColor: isFlow ? flowInk : null,
            side: isFlow ? flowPillSide : null,
            fixedSize: const Size.square(36),
            minimumSize: const Size.square(36),
            padding: EdgeInsets.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            iconSize: 18,
          );

          Widget nameRow = Row(
            children: [
              Flexible(
                flex: 3,
                child: Text(
                  p.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.3,
                  ),
                ),
              ),
              if (p.tester) ...[
                const SizedBox(width: 6),
                const BetaBadge(compact: true),
              ],
              if (p.username != null && p.username!.isNotEmpty) ...[
                const SizedBox(width: 6),
                Flexible(
                  flex: 2,
                  child: Text(
                    '@${p.username}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                  ),
                ),
              ],
              if (widget.own && widget.editing && widget.onEditName != null) ...[
                const SizedBox(width: 4),
                Icon(Icons.edit_rounded, size: 14, color: cs.primary),
              ],
            ],
          );

          if (widget.own && widget.editing && widget.onEditName != null) {
            nameRow = GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onEditName,
              child: nameRow,
            );
          }

          Widget counterChip(int count, String label, VoidCallback? onTap) => GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onTap ?? () {},
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: _formatNumber(count),
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: cs.onSurface),
                      ),
                      TextSpan(
                        text: ' $label',
                        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              );

          final metaItems = <Widget>[
            if (p.friendsCount != null)
              counterChip(
                p.friendsCount!,
                _pluralLabel(p.friendsCount!, 'друг', 'друга', 'друзей', 'friend', 'friends'),
                widget.onOpenFriends,
              ),
            if (p.followersCount != null)
              counterChip(
                p.followersCount!,
                _pluralLabel(p.followersCount!, 'подписчик', 'подписчика', 'подписчиков', 'follower', 'followers'),
                widget.onOpenFollowers,
              ),
            if (p.followingCount != null || (p.followedArtists?.isNotEmpty ?? false)) ...[
              counterChip(
                (p.followingCount ?? 0) + (p.followedArtists?.length ?? 0),
                _pluralLabel(
                  (p.followingCount ?? 0) + (p.followedArtists?.length ?? 0),
                  'подписка',
                  'подписки',
                  'подписок',
                  'following',
                  'following',
                ),
                widget.onOpenFollowing,
              ),
            ],
          ];

          final act = p.activity;
          if (act != null) {
            if (act.kind == ActivityKind.listening && act.track != null) {
              final track = act.track!;
              metaItems.add(
                GestureDetector(
                  onTap: () => widget.onPlayTrack?.call(track),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.graphic_eq_rounded, size: 13, color: cs.primary),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          tr('Слушает: {track}').replaceAll('{track}', '${track.title} — ${track.artist}'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.primary),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            } else if (act.kind == ActivityKind.online) {
              metaItems.add(
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: const BoxDecoration(
                        color: Color(0xFF3DDC84),
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        tr('В сети'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFF3DDC84)),
                      ),
                    ),
                  ],
                ),
              );
            } else if (act.lastSeen != null) {
              metaItems.add(
                Text(
                  tr('Был(а) в сети {t}').replaceAll('{t}', relTime(act.lastSeen!)),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              );
            }
          }

          final centerCol = Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              nameRow,
              if (metaItems.isNotEmpty) ...[
                const SizedBox(height: 3),
                LayoutBuilder(
                  builder: (ctx, cMeta) => Wrap(
                    spacing: 6,
                    runSpacing: 2,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      for (var i = 0; i < metaItems.length; i++) ...[
                        if (i > 0)
                          Text(
                            '·',
                            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                          ),
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: cMeta.maxWidth),
                          child: metaItems[i],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ],
          );

          final compactPillStyle = FilledButton.styleFrom(
            backgroundColor: isFlow ? flowInk : null,
            foregroundColor: isFlow ? flowCtaFg : null,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            visualDensity: VisualDensity.compact,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            textStyle: const TextStyle(
              fontFamily: 'Onest',
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          );

          final actionWidgets = <Widget>[
            if (widget.own && !widget.editing) ...[
              IconButton.filledTonal(
                key: const ValueKey('profile_more_btn'),
                style: icoBtnStyle,
                tooltip: tr('Ещё'),
                onPressed: () => showProfileMoreSheet(
                  context,
                  onShare: widget.onShare,
                  onEdit: widget.onEdit,
                ),
                icon: const Icon(Icons.more_horiz_rounded),
              ),
              if (widget.onOpenSettings != null)
                IconButton.filledTonal(
                  style: icoBtnStyle,
                  tooltip: tr('Настройки'),
                  onPressed: widget.onOpenSettings,
                  icon: const Icon(Icons.settings_rounded),
                ),
            ] else if (widget.own && widget.editing) ...[
              if (showActionLabel)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 126, minHeight: 36, maxHeight: 36),
                  child: FilledButton.tonalIcon(
                    style: compactPillStyle,
                    onPressed: widget.onEdit ?? () {},
                    icon: const Icon(Icons.check_rounded, size: 17),
                    label: Text(
                      tr('Готово'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                )
              else
                IconButton.filledTonal(
                  style: isFlow
                      ? icoBtnStyle.copyWith(
                          backgroundColor: WidgetStatePropertyAll(flowInk),
                          foregroundColor: WidgetStatePropertyAll(flowCtaFg),
                          side: const WidgetStatePropertyAll(BorderSide.none),
                        )
                      : icoBtnStyle.copyWith(
                          backgroundColor: WidgetStatePropertyAll(cs.primary),
                          foregroundColor: WidgetStatePropertyAll(cs.onPrimary),
                        ),
                  tooltip: tr('Готово'),
                  onPressed: widget.onEdit ?? () {},
                  icon: const Icon(Icons.check_rounded),
                ),
              if (widget.onEditName != null)
                IconButton.filledTonal(
                  style: icoBtnStyle,
                  tooltip: tr('Имя и ник'),
                  onPressed: widget.onEditName,
                  icon: const Icon(Icons.badge_rounded),
                ),
              if (!isFlow && widget.onEditTheme != null)
                IconButton.filledTonal(
                  style: icoBtnStyle,
                  tooltip: tr('Тема'),
                  onPressed: widget.onEditTheme,
                  icon: const Icon(Icons.palette_rounded),
                ),
              if (widget.onOpenSettings != null)
                IconButton.filledTonal(
                  style: icoBtnStyle,
                  tooltip: tr('Настройки'),
                  onPressed: widget.onOpenSettings,
                  icon: const Icon(Icons.settings_rounded),
                ),
            ] else ...[
              if (showActionLabel)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 136, minHeight: 36, maxHeight: 36),
                  child: _buildFriendButton(cs, compactPillStyle),
                )
              else
                _buildCompactFriendIconButton(cs, icoBtnStyle),
              if (widget.profile.friendState == FriendState.friends && widget.onListenTogether != null)
                IconButton.filledTonal(
                  style: icoBtnStyle,
                  tooltip: widget.friendInRoom ? tr('Присоединиться к комнате') : tr('Слушать вместе'),
                  onPressed: widget.onListenTogether,
                  icon: Badge(
                    isLabelVisible: widget.friendInRoom,
                    smallSize: 8,
                    backgroundColor: const Color(0xFF7FDCA4),
                    child: const Icon(Icons.sensors_rounded),
                  ),
                ),
              IconButton.filledTonal(
                style: icoBtnStyle,
                tooltip: tr('Поделиться'),
                onPressed: widget.onShare,
                icon: const Icon(Icons.share_rounded),
              ),
            ],
          ];

          if (innerW < 250) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    _buildAvatar(cs, p, avatarD, borderColor: headerBg),
                    const SizedBox(width: 8),
                    Expanded(child: centerCol),
                  ],
                ),
                const SizedBox(height: 8),
                ClampedTextScale.chrome(
                  child: Wrap(spacing: 6, runSpacing: 6, children: actionWidgets),
                ),
              ],
            );
          }

          return Row(
            children: [
              _buildAvatar(cs, p, avatarD, borderColor: headerBg),
              SizedBox(width: innerW < 340 ? 8 : 12),
              Expanded(child: centerCol),
              SizedBox(width: innerW < 340 ? 6 : 10),
              ClampedTextScale.chrome(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < actionWidgets.length; i++) ...[
                      if (i > 0) const SizedBox(width: 6),
                      actionWidgets[i],
                    ],
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildCompactFriendIconButton(ColorScheme cs, ButtonStyle style) {
    switch (widget.profile.friendState) {
      case FriendState.none:
        return IconButton.filled(
          style: style,
          tooltip: tr('В друзья'),
          onPressed: widget.onFriendAction ?? () {},
          icon: const Icon(Icons.person_add_rounded),
        );
      case FriendState.outgoing:
        return IconButton.filledTonal(
          style: style,
          tooltip: tr('Заявка отправлена'),
          onPressed: widget.onFriendAction ?? () {},
          icon: const Icon(Icons.schedule_rounded),
        );
      case FriendState.incoming:
        return IconButton.filled(
          style: style,
          tooltip: tr('Принять'),
          onPressed: widget.onFriendAction ?? () {},
          icon: const Icon(Icons.check_rounded),
        );
      case FriendState.friends:
        return IconButton.filledTonal(
          style: style,
          tooltip: tr('Друзья'),
          onPressed: widget.onFriendAction ?? () {},
          icon: const Icon(Icons.people_rounded),
        );
    }
  }

  Widget _buildHero(ColorScheme cs) {
    final p = widget.profile;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final canvasBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final baseline = _isBaseline;
    final mq = MediaQuery.of(context);
    final effW = math.min(640.0, mq.size.width);
    final hasBanner = p.bannerUrl != null && p.bannerUrl!.trim().isNotEmpty;
    final bannerH = hasBanner
        ? (baseline ? 186.0 : (effW < 330 ? 156.0 : 186.0))
        : (baseline ? 112.0 : 96.0);
    final avatarD = baseline ? 92.0 : (effW < 310 ? 74.0 : (effW < 355 ? 82.0 : 92.0));
    final heroH = bannerH + (hasBanner ? avatarD * 0.42 : avatarD * 0.52);
    final pad = _hPad;

    return SizedBox(
      height: heroH,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // Full-bleed clean banner photo dissolving silently into canvasBg (zero rounded clip, zero plasma clash).
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: bannerH,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (hasBanner)
                  ClipRect(
                    child: ShaderMask(
                      blendMode: BlendMode.dstIn,
                      shaderCallback: (bounds) => LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Colors.white.withValues(alpha: isDark ? 0.74 : 0.86),
                          Colors.white.withValues(alpha: isDark ? 0.86 : 0.92),
                          Colors.white.withValues(alpha: 0.14),
                          Colors.transparent,
                          Colors.transparent,
                        ],
                        stops: const [0.0, 0.36, 0.76, 0.91, 1.0],
                      ).createShader(bounds),
                      child: Image(
                        image: artProviderSync(p.bannerUrl!),
                        fit: BoxFit.cover,
                        alignment: const Alignment(0, -0.15),
                        errorBuilder: (_, _, _) => const SizedBox.shrink(),
                      ),
                    ),
                  )
                else
                  DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: RadialGradient(
                        center: const Alignment(0.0, -0.6),
                        radius: 1.15,
                        colors: [
                          ink.withValues(alpha: isDark ? 0.08 : 0.06),
                          canvasBg,
                        ],
                      ),
                    ),
                  ),
                if (widget.own && widget.editing)
                  Positioned(
                    right: pad,
                    bottom: 14,
                    child: GestureDetector(
                      onTap: widget.onBannerTap ?? () {},
                      child: Container(
                        height: 30,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        decoration: BoxDecoration(
                          color: canvasBg.withValues(alpha: isDark ? 0.62 : 0.82),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: ink.withValues(alpha: 0.22),
                            width: 1,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.photo_camera_outlined, size: 14, color: ink),
                            const SizedBox(width: 6),
                            Text(
                              tr('Шапка'),
                              style: TextStyle(
                                fontSize: 11.5,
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
          // Centered pure monochrome avatar overlapping banner dissolve.
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Center(
              child: _buildAvatar(cs, p, avatarD, borderColor: canvasBg),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAvatar(ColorScheme cs, Profile p, double diameter, {Color? borderColor}) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final canvasBg = borderColor ??
        (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE));
    final fallbackBg = isDark ? const Color(0xFF121215) : const Color(0xFFE4E2DC);
    final compact = diameter <= 56;
    final letter = (p.name.isEmpty ? '?' : p.name).characters.first.toUpperCase();
    final letterSize = diameter >= 90 ? 32.0 : (diameter * 0.36).roundToDouble();
    final hasArt = p.avatarUrl != null && p.avatarUrl!.isNotEmpty;

    final fallbackChild = ColoredBox(
      color: fallbackBg,
      child: Center(
        child: Text(
          letter,
          style: TextStyle(
            fontSize: letterSize,
            fontWeight: FontWeight.w700,
            color: ink,
          ),
        ),
      ),
    );

    final dot = _buildStatusDot(cs, p, diameter, canvasBg);

    final avatarWidget = Stack(
      clipBehavior: Clip.none,
      children: [
        Container(
          width: diameter,
          height: diameter,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: fallbackBg,
          ),
          foregroundDecoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: ink.withValues(alpha: isDark ? 0.16 : 0.12),
              width: 1.0,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: hasArt
              ? Image(
                  image: artProvider(p.avatarUrl!, size: diameter),
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => fallbackChild,
                )
              : fallbackChild,
        ),
        if (dot != null)
          Positioned(
            right: compact ? 0 : 2,
            bottom: compact ? 0 : 2,
            child: dot,
          ),
        if (widget.own && widget.editing)
          Positioned(
            right: compact ? -2 : -2,
            top: compact ? -2 : -2,
            child: Container(
              width: compact ? 20 : 26,
              height: compact ? 20 : 26,
              decoration: BoxDecoration(
                color: ink,
                shape: BoxShape.circle,
                border: Border.all(color: canvasBg, width: 2),
              ),
              child: Icon(
                Icons.camera_alt_outlined,
                size: compact ? 11 : 13,
                color: canvasBg,
              ),
            ),
          ),
      ],
    );

    if (widget.own && widget.onAvatarTap != null) {
      return GestureDetector(
        onTap: widget.onAvatarTap,
        child: avatarWidget,
      );
    }
    return avatarWidget;
  }

  Widget? _buildStatusDot(ColorScheme cs, Profile p, double diameter, Color borderBg) {
    final act = p.activity;
    if (act == null) return null;
    final compact = diameter <= 56;
    if (act.kind == ActivityKind.online || act.kind == ActivityKind.listening) {
      return Container(
        width: compact ? 12 : 14,
        height: compact ? 12 : 14,
        decoration: BoxDecoration(
          color: const Color(0xFF7FDCA4),
          shape: BoxShape.circle,
          border: Border.all(color: borderBg, width: compact ? 2 : 3),
        ),
      );
    }
    return null;
  }

  Widget _buildCounters(ColorScheme cs) {
    final p = widget.profile;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.46);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.11);
    final blocks = <Widget>[];

    Widget statCol(int count, String label, VoidCallback? onTap) => Expanded(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap ?? () {},
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _formatNumber(count),
                  style: TextStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w700,
                    color: ink,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  label.toUpperCase(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 1.15,
                    color: ink3,
                  ),
                ),
              ],
            ),
          ),
        );

    if (p.friendsCount != null) {
      blocks.add(
        statCol(
          p.friendsCount!,
          _pluralLabel(p.friendsCount!, 'друг', 'друга', 'друзей', 'friend', 'friends'),
          widget.onOpenFriends,
        ),
      );
    }
    if (p.followersCount != null) {
      blocks.add(
        statCol(
          p.followersCount!,
          _pluralLabel(p.followersCount!, 'подписчик', 'подписчика', 'подписчиков', 'follower', 'followers'),
          widget.onOpenFollowers,
        ),
      );
    }
    if (p.followingCount != null || (p.followedArtists?.isNotEmpty ?? false)) {
      final totalFollowing = (p.followingCount ?? 0) + (p.followedArtists?.length ?? 0);
      blocks.add(
        statCol(
          totalFollowing,
          _pluralLabel(totalFollowing, 'подписка', 'подписки', 'подписок', 'following', 'following'),
          widget.onOpenFollowing,
        ),
      );
    }

    if (blocks.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: EdgeInsets.fromLTRB(_hPad, 16, _hPad, 0),
      padding: const EdgeInsets.symmetric(vertical: 12),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: hairline, width: 1),
          bottom: BorderSide(color: hairline, width: 1),
        ),
      ),
      child: Row(children: blocks),
    );
  }

  String _formatNumber(int n) {
    if (n >= 1000) {
      final k = n / 1000;
      final str = decimal(k, 1);
      final base = (str.endsWith(',0') || str.endsWith('.0'))
          ? str.substring(0, str.length - 2)
          : str;
      return '${base}K';
    }
    return '$n';
  }

  String _pluralLabel(int n, String one, String few, String many, String enOne, String enMany) =>
      plural(n, one, few, many, enOne, enMany);

  Widget _buildOfflineBanner(ColorScheme cs) {
    return Container(
      margin: EdgeInsets.fromLTRB(_hPad, 10, _hPad, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Icon(Icons.cloud_off_rounded, size: 16, color: cs.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              tr('Нет связи с сервером — показан локальный профиль'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, height: 1.25, color: cs.onSurfaceVariant),
            ),
          ),
          if (widget.onRetry != null) ...[
            const SizedBox(width: 6),
            TextButton(
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                minimumSize: const Size(0, 30),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.compact,
                textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
              ),
              onPressed: widget.onRetry,
              child: Text(tr('Повторить'), maxLines: 1),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildIdentity(ColorScheme cs) {
    final p = widget.profile;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.50 : 0.56);
    final canTapName = widget.own && widget.editing && widget.onEditName != null;

    final statusParts = <String>[];
    if (p.username != null && p.username!.isNotEmpty) {
      statusParts.add('@${p.username!.toUpperCase()}');
    }
    final act = p.activity;
    if (act?.kind == ActivityKind.online || act?.kind == ActivityKind.listening) {
      statusParts.add(tr('В СЕТИ').toUpperCase());
    } else if (act?.lastSeen != null) {
      statusParts.add('${tr('БЫЛ(А)')} ${relTime(act!.lastSeen!)}'.toUpperCase());
    }

    Widget content = Column(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                p.name,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 27,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.8,
                  height: 1.08,
                  color: ink,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (p.tester) ...[
              const SizedBox(width: 8),
              const BetaBadge(size: 28),
            ],
            if (canTapName) ...[
              const SizedBox(width: 6),
              Icon(Icons.edit_outlined, size: 16, color: ink2),
            ],
          ],
        ),
        if (statusParts.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: Text(
              statusParts.join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 10.2,
                fontWeight: FontWeight.w600,
                letterSpacing: 1.35,
                color: ink2,
              ),
            ),
          ),
      ],
    );

    if (canTapName) {
      content = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onEditName,
        child: content,
      );
    }

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: 12),
      child: content,
    );
  }

  Widget _buildActivityLine(ColorScheme cs) {
    final act = widget.profile.activity!;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    if (act.kind == ActivityKind.listening && act.track != null) {
      final track = act.track!;
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: 8),
        child: Center(
          child: GestureDetector(
            onTap: () => widget.onPlayTrack?.call(track),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.graphic_eq_rounded, size: 14, color: ink),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    '${track.title} · ${track.artist}',
                    style: TextStyle(fontSize: 12.2, fontWeight: FontWeight.w500, color: ink2),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return const SizedBox.shrink();
  }

  Widget _buildBio(ColorScheme cs) {
    final bio = widget.profile.bio ?? '';
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.62);
    final pad = _hPad;
    final isShort = MediaQuery.sizeOf(context).height < 460;
    if (widget.own && widget.editing) {
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: pad).copyWith(top: isShort ? 8 : 10),
        child: GestureDetector(
          onTap: widget.onEditBio ?? () {},
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: ink.withValues(alpha: 0.18), width: 1),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    bio.trim().isEmpty ? tr('Добавить описание') : bio,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.4,
                      color: bio.trim().isEmpty ? ink2 : ink,
                    ),
                    maxLines: isShort ? 2 : 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                Icon(Icons.edit_outlined, size: 16, color: ink2),
              ],
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: pad + 10).copyWith(top: isShort ? 8 : 9),
      child: Text(
        bio.trim(),
        textAlign: TextAlign.center,
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12.6, height: 1.4, color: ink2),
      ),
    );
  }

  Widget _monoMobilePill({
    required String label,
    required VoidCallback? onTap,
    bool primary = true,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final bg = primary ? ink : Colors.transparent;
    final fg = primary
        ? (isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE))
        : ink;
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: 38,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: primary
                ? null
                : Border.all(color: ink.withValues(alpha: 0.20), width: 1),
          ),
          alignment: Alignment.center,
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.8,
              fontWeight: FontWeight.w600,
              color: fg,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildActionRow(ColorScheme cs) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: 14),
      child: Row(
        children: [
          Expanded(
            child: widget.own
                ? _monoMobilePill(
                    label: widget.editing ? tr('Готово') : tr('Редактировать'),
                    onTap: widget.onEdit ?? () {},
                    primary: true,
                  )
                : _buildFriendButton(cs),
          ),
          if (!widget.own && widget.profile.friendState == FriendState.friends && widget.onListenTogether != null) ...[
            const SizedBox(width: 8),
            Material(
              color: Colors.transparent,
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: widget.onListenTogether,
                child: Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: ink.withValues(alpha: 0.20), width: 1),
                  ),
                  alignment: Alignment.center,
                  child: Badge(
                    isLabelVisible: widget.friendInRoom,
                    smallSize: 7,
                    backgroundColor: const Color(0xFF7FDCA4),
                    child: Icon(Icons.sensors_rounded, size: 18, color: ink),
                  ),
                ),
              ),
            ),
          ],
          if (widget.onShare != null) ...[
            const SizedBox(width: 8),
            Expanded(
              child: _monoMobilePill(
                label: tr('Поделиться'),
                onTap: widget.onShare,
                primary: false,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildFriendButton(ColorScheme cs, [ButtonStyle? style]) {
    switch (widget.profile.friendState) {
      case FriendState.none:
        return _monoMobilePill(
          label: tr('В друзья'),
          onTap: widget.onFriendAction ?? () {},
          primary: true,
        );
      case FriendState.outgoing:
        return _monoMobilePill(
          label: tr('Заявка отправлена'),
          onTap: widget.onFriendAction ?? () {},
          primary: false,
        );
      case FriendState.incoming:
        return _monoMobilePill(
          label: tr('Принять'),
          onTap: widget.onFriendAction ?? () {},
          primary: true,
        );
      case FriendState.friends:
        return _monoMobilePill(
          label: tr('В друзьях'),
          onTap: widget.onFriendAction ?? () {},
          primary: false,
        );
    }
  }

  Widget _buildShowcase(ColorScheme cs) {
    final p = widget.profile;
    final showcase = p.showcase!;
    if (showcase.isEmpty && !widget.own) return const SizedBox.shrink();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.11);
    final isShort = MediaQuery.sizeOf(context).height < 460;

    return Container(
      margin: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: isShort ? 14 : 20),
      padding: const EdgeInsets.only(top: 16),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: hairline, width: 1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          _Section(
            title: tr('Витрина'),
            count: showcase.isNotEmpty
                ? '01 / ${showcase.length.toString().padLeft(2, '0')}'
                : null,
            trailing: (widget.own && widget.editing)
                ? GestureDetector(
                    onTap: widget.onEditShowcase,
                    child: Text(
                      tr('Изменить').toUpperCase(),
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 1.1,
                        color: ink,
                      ),
                    ),
                  )
                : null,
          ),
          const SizedBox(height: 10),
          if (showcase.isEmpty)
            _buildShowcaseEmpty(cs)
          else ...[
            _buildShowcaseMainCard(cs, showcase.first),
            for (int i = 1; i < showcase.length; i++) ...[
              Divider(height: 1, thickness: 1, color: hairline),
              _buildShowcaseRow(cs, showcase[i], rank: i + 1),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildShowcaseEmpty(ColorScheme cs) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onEditShowcase ?? () {},
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            Icon(Icons.push_pin_outlined, size: 16, color: ink2),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                tr('Закрепи любимые треки на витрине'),
                style: TextStyle(fontSize: 12.8, color: ink2),
              ),
            ),
            Text(
              tr('Выбрать').toUpperCase(),
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.1,
                color: ink,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildShowcaseMainCard(ColorScheme cs, ProfileTrack track) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final ctaBg = ink;
    final ctaFg = isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => widget.onPlayTrack?.call(track),
      onLongPress: widget.onTrackMenu == null ? null : () => widget.onTrackMenu!(track),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(5),
              child: _Artwork(url: track.artwork, size: 60),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    track.title,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.35,
                      color: ink,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    track.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.2, color: ink2),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: ctaBg,
                shape: BoxShape.circle,
              ),
              child: Icon(Icons.play_arrow_rounded, size: 20, color: ctaFg),
            ),
            if (widget.onTrackMenu != null)
              IconButton(
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints.tightFor(width: 30, height: 30),
                padding: EdgeInsets.zero,
                tooltip: tr('Ещё'),
                icon: Icon(Icons.more_vert_rounded, size: 18, color: ink2),
                onPressed: () => widget.onTrackMenu!(track),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildShowcaseRow(ColorScheme cs, ProfileTrack track, {int rank = 2}) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.44);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => widget.onPlayTrack?.call(track),
      onLongPress: widget.onTrackMenu == null ? null : () => widget.onTrackMenu!(track),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 9),
        child: Row(
          children: [
            SizedBox(
              width: 20,
              child: Text(
                rank.toString().padLeft(2, '0'),
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  color: ink3,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            const SizedBox(width: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: _Artwork(url: track.artwork, size: 36),
            ),
            const SizedBox(width: 11),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    track.title,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: ink,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    track.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: ink2),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Text(
              _formatDuration(track.durationSec),
              maxLines: 1,
              style: TextStyle(
                fontSize: 11.5,
                color: ink3,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            if (widget.onTrackMenu != null)
              IconButton(
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints.tightFor(width: 28, height: 28),
                padding: EdgeInsets.zero,
                tooltip: tr('Ещё'),
                icon: Icon(Icons.more_vert_rounded, size: 17, color: ink2),
                onPressed: () => widget.onTrackMenu!(track),
              ),
          ],
        ),
      ),
    );
  }

  String _formatDuration(double sec) {
    final m = (sec / 60).floor();
    final s = (sec % 60).floor().toString().padLeft(2, '0');
    return '$m:$s';
  }

  String _formatHoursCompact(double hours) {
    final s = decimal(hours, 1);
    final normalized = (s.endsWith(',0') || s.endsWith('.0'))
        ? s.substring(0, s.length - 2)
        : s;
    return '$normalized ${tr('ч')}';
  }

  Widget _buildStats(ColorScheme cs) {
    final p = widget.profile;
    final s = p.stats!;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.11);
    final subtle = ink.withValues(alpha: isDark ? 0.032 : 0.028);
    final isShort = MediaQuery.sizeOf(context).height < 460;

    final days = (s.weekHours != null && s.weekHours!.length == 7)
        ? s.weekHours!
        : const [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0];
    String? peakPart;
    if (s.dayParts != null && s.dayParts!.length == 4) {
      final maxDp = s.dayParts!.fold<double>(0, math.max);
      if (maxDp > 0) {
        var idx = 0;
        for (var i = 1; i < 4; i++) {
          if (s.dayParts![i] > s.dayParts![idx]) idx = i;
        }
        peakPart = [tr('Ночь'), tr('Утро'), tr('День'), tr('Вечер')][idx];
      }
    }
    final topA = s.topArtists.firstOrNull;
    final avgDay = days.fold<double>(0.0, (a, b) => a + b) / 7.0;

    Widget statTile({
      required String kicker,
      required String value,
      required String sub,
      VoidCallback? onTap,
    }) {
      return Expanded(
        child: Material(
          color: subtle,
          borderRadius: BorderRadius.circular(12),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: hairline, width: 1),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    kicker.toUpperCase(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 9.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.9,
                      color: ink3,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 17.5,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.45,
                      height: 1.12,
                      color: ink,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    sub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: ink2,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final playsLabel =
        '${_formatNumber(s.plays)} ${_pluralLabel(s.plays, 'трек', 'трека', 'треков', 'play', 'plays')}';
    final avgSuffix = avgDay >= 0.05
        ? ' · ${_formatHoursCompact(avgDay)}/${tr('д')}'
        : '';

    return Container(
      margin: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: isShort ? 12 : 18),
      padding: const EdgeInsets.only(top: 14),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: hairline, width: 1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              statTile(
                kicker: tr('Прослушано'),
                value: _formatHoursCompact(s.hours),
                sub: '$playsLabel$avgSuffix',
                onTap: widget.onStatsTap,
              ),
              const SizedBox(width: 8),
              statTile(
                kicker: tr('Топ артист'),
                value: topA?.$1 ?? '—',
                sub: topA != null
                    ? '${_formatNumber(topA.$2)} ${tr('раз')}${peakPart != null ? ' · ${tr('Пик')}: $peakPart' : ''}'
                    : (peakPart != null ? '${tr('Пик')}: $peakPart' : tr('Нет данных')),
                onTap: (topA != null && widget.onOpenArtist != null)
                    ? () => widget.onOpenArtist!(
                          ProfileArtist(source: '', name: topA.$1),
                        )
                    : widget.onStatsTap,
              ),
            ],
          ),
          const SizedBox(height: 14),
          ProfileWeeklyRhythm(
            days: days,
            playsCount: s.plays,
            peakDayPart: peakPart,
            topArtistName: topA?.$1,
            rows: 6,
            matrixHeight: 62,
            onTapWeek: widget.onStatsTap,
            onTapArtist: (topA != null && widget.onOpenArtist != null)
                ? () => widget.onOpenArtist!(
                      ProfileArtist(source: '', name: topA.$1),
                    )
                : null,
          ),
        ],
      ),
    );
  }

  /// Clean monochrome-rimmed Friends strip (ZERO red or rainbow rings).
  Widget _buildFriendsStrip(ColorScheme cs) {
    final p = widget.profile;
    final friends = p.friends ?? const <ProfileUser>[];
    if (friends.isEmpty) return const SizedBox.shrink();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.62);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.11);
    final canvasBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final fallbackBg = isDark ? const Color(0xFF121215) : const Color(0xFFE4E2DC);
    final isShort = MediaQuery.sizeOf(context).height < 460;
    final total = p.friendsCount ?? friends.length;

    return Container(
      margin: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: isShort ? 12 : 18),
      padding: const EdgeInsets.only(top: 16),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: hairline, width: 1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onOpenFriends,
            child: _Section(
              title: tr('Друзья'),
              count: '${tr('ВСЕ').toUpperCase()} $total',
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: 70,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: math.min(friends.length, 12),
              separatorBuilder: (_, _) => const SizedBox(width: 14),
              itemBuilder: (context, i) {
                final f = friends[i];
                final letter = (f.name.isEmpty ? '?' : f.name).characters.first.toUpperCase();
                final hasArt = f.avatarUrl != null && f.avatarUrl!.isNotEmpty;
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => widget.onOpenUser?.call(f),
                  child: SizedBox(
                    width: 58,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Stack(
                          clipBehavior: Clip.none,
                          children: [
                            Container(
                              width: 44,
                              height: 44,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: fallbackBg,
                              ),
                              foregroundDecoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: ink.withValues(alpha: isDark ? 0.16 : 0.12),
                                  width: 1,
                                ),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: hasArt
                                  ? Image(
                                      image: artProvider(f.avatarUrl!, size: 44),
                                      fit: BoxFit.cover,
                                      errorBuilder: (_, _, _) => Center(
                                        child: Text(
                                          letter,
                                          style: TextStyle(
                                            fontSize: 15,
                                            fontWeight: FontWeight.w700,
                                            color: ink,
                                          ),
                                        ),
                                      ),
                                    )
                                  : Center(
                                      child: Text(
                                        letter,
                                        style: TextStyle(
                                          fontSize: 15,
                                          fontWeight: FontWeight.w700,
                                          color: ink,
                                        ),
                                      ),
                                    ),
                            ),
                            if (f.online)
                              Positioned(
                                right: 0,
                                bottom: 0,
                                child: Container(
                                  width: 10,
                                  height: 10,
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF7FDCA4),
                                    shape: BoxShape.circle,
                                    border: Border.all(color: canvasBg, width: 2),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 5),
                        Text(
                          f.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            color: ink2,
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
      ),
    );
  }

  Widget _buildPlaylists(ColorScheme cs) {
    final p = widget.profile;
    final playlists = p.playlists!;
    if (playlists.isEmpty && !(widget.own && widget.editing)) {
      return const SizedBox.shrink();
    }
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.11);
    final mqSize = MediaQuery.sizeOf(context);
    final isShort = mqSize.height < 460;
    final cardW = isShort ? 96.0 : 108.0;
    final listH = cardW + 8.0 + MediaQuery.textScalerOf(context).scale(38.0);

    return Container(
      margin: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: isShort ? 12 : 18),
      padding: const EdgeInsets.only(top: 16),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: hairline, width: 1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          _Section(
            title: tr('Плейлисты'),
            count: playlists.isNotEmpty
                ? '${tr('ВСЕ').toUpperCase()} ${playlists.length} ›'
                : null,
          ),
          const SizedBox(height: 12),
          if (playlists.isEmpty)
            Text(
              tr('Публичных плейлистов пока нет'),
              style: TextStyle(fontSize: 12.6, color: ink2),
            )
          else
            SizedBox(
              height: listH,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: playlists.length,
                separatorBuilder: (_, _) => const SizedBox(width: 12),
                itemBuilder: (context, i) => _buildPlaylistCard(cs, playlists[i], cardW),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildPlaylistCard(ColorScheme cs, ProfilePlaylist pl, [double size = 108]) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.50 : 0.58);
    return GestureDetector(
      onTap: () => widget.onOpenPlaylist?.call(pl),
      child: SizedBox(
        width: size,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(5),
              child: _PlaylistCover(artworks: pl.artworks, size: size),
            ),
            const SizedBox(height: 7),
            Text(
              pl.name,
              style: TextStyle(
                fontSize: 12.6,
                fontWeight: FontWeight.w600,
                color: ink,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            Text(
              '${pl.trackCount} ${plural(pl.trackCount, 'трек', 'трека', 'треков', 'track', 'tracks')}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: ink2),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildComments(ColorScheme cs) {
    final p = widget.profile;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.11);
    final isShort = MediaQuery.sizeOf(context).height < 460;

    if (p.commentsClosed) {
      return Container(
        margin: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: isShort ? 12 : 18),
        padding: const EdgeInsets.only(top: 16),
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: hairline, width: 1)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _Section(title: tr('Стена')),
            const SizedBox(height: 10),
            Row(
              children: [
                Icon(Icons.comments_disabled_outlined, size: 17, color: ink2),
                const SizedBox(width: 8),
                Text(
                  tr('Комментарии закрыты'),
                  style: TextStyle(fontSize: 12.8, color: ink2),
                ),
              ],
            ),
          ],
        ),
      );
    }

    final commentKey = p.handle.isNotEmpty ? p.handle : p.username;
    final comments = withOptimistic(commentKey, p.comments ?? []);
    final sending = comments.where((c) => c.id < 0).length;
    final total = p.commentsTotal != null ? p.commentsTotal! + sending : comments.length;
    final countWord = plural(
      total,
      'КОММЕНТАРИЙ',
      'КОММЕНТАРИЯ',
      'КОММЕНТАРИЕВ',
      'COMMENT',
      'COMMENTS',
    );
    final showInput = widget.own || p.canComment;

    return Container(
      margin: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: isShort ? 12 : 18),
      padding: const EdgeInsets.only(top: 16),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: hairline, width: 1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          _Section(
            title: tr('Стена'),
            count: total > 0 ? '$total $countWord' : null,
          ),
          const SizedBox(height: 8),
          if (showInput) ...[
            _CommentBox(onPost: widget.onPostComment),
            const SizedBox(height: 6),
          ],
          if (comments.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Text(
                widget.own
                    ? tr('Здесь друзья смогут оставить тебе пару слов')
                    : tr('Пока никто ничего не написал. Будь первым!'),
                style: TextStyle(fontSize: 12.6, color: ink2),
              ),
            )
          else
            Column(
              children: [
                for (int i = 0; i < comments.length; i++) ...[
                  if (i > 0) Divider(height: 1, thickness: 1, color: hairline),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    child: _buildComment(cs, comments[i]),
                  ),
                ],
              ],
            ),
          if (p.commentsTotal != null && p.commentsTotal! + sending > comments.length)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    foregroundColor: ink2,
                  ),
                  onPressed: widget.onAllComments,
                  child: Text(
                    tr('Показать все ({n})').replaceAll('{n}', '${p.commentsTotal}'),
                    style: const TextStyle(fontSize: 12.2),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildComment(ColorScheme cs, ProfileComment c) {
    final compact = !_isBaseline && MediaQuery.sizeOf(context).width < 360;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        GestureDetector(
          onTap: () => widget.onOpenUser?.call(c.author),
          child: CircleAvatar(
            radius: compact ? 18 : 20,
            backgroundColor: _solidAvatarBg(cs),
            foregroundColor: cs.onPrimaryContainer,
            foregroundImage: c.author.avatarUrl != null
                ? artProvider(c.author.avatarUrl!, size: compact ? 36 : 40)
                : null,
            child: Text(
              (c.author.name.isEmpty ? '?' : c.author.name).characters.first.toUpperCase(),
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
            ),
          ),
        ),
        SizedBox(width: compact ? 8 : 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      c.author.name,
                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (c.author.tester) ...[
                    const SizedBox(width: 4),
                    const BetaBadge(compact: true),
                  ],
                  const SizedBox(width: 4),
                  Flexible(
                    flex: 0,
                    child: Text(
                      '· ${c.id < 0 ? tr('отправляется…') : relTime(c.at)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                c.text,
                style: const TextStyle(fontSize: 15, height: 1.4),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  InkWell(
                    onTap: () => widget.onToggleCommentLike?.call(c, !c.liked),
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            c.liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                            size: 16,
                            color: c.liked ? cs.primary : cs.onSurfaceVariant,
                          ),
                          if (c.likes > 0) ...[
                            const SizedBox(width: 4),
                            Text(
                              '${c.likes}',
                              style: TextStyle(
                                fontSize: 12,
                                color: c.liked ? cs.primary : cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (c.canDelete)
          IconButton(
            style: compact
                ? IconButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size.square(36),
                  )
                : null,
            onPressed: () => widget.onDeleteComment?.call(c),
            icon: const Icon(Icons.delete_outline_rounded, size: 20),
            color: cs.onSurfaceVariant,
          ),
      ],
    );
  }

  Widget _buildFooter(ColorScheme cs) {
    final joined = widget.profile.joinedAt!;
    final dateStr = formatLocalizedMonthYear(joined);

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: 32),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.cake_rounded, size: 16, color: cs.onSurfaceVariant),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              tr('В Poly Music с {date}').replaceAll('{date}', dateStr),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({
    required this.title,
    this.count,
    this.trailing,
  });

  final String title;
  final String? count;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.44);
    return Row(
      children: [
        Expanded(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.2,
              color: ink,
            ),
          ),
        ),
        if (count != null) ...[
          const SizedBox(width: 8),
          Text(
            count!,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              letterSpacing: 1.25,
              color: ink3,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
        if (trailing != null) ...[
          const SizedBox(width: 8),
          Flexible(flex: 0, child: trailing!),
        ],
      ],
    );
  }
}

class _Artwork extends StatelessWidget {
  const _Artwork({required this.url, required this.size});

  final String? url;
  final double size;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (url == null || url!.isEmpty) {
      return Container(
        width: size,
        height: size,
        color: cs.surfaceContainerHigh,
        child: Icon(Icons.music_note_rounded, color: cs.onSurfaceVariant),
      );
    }
    return Image(
      image: artProviderSync(url!, size: size),
      width: size,
      height: size,
      fit: BoxFit.cover,
      errorBuilder: (_, _, _) => Container(
        width: size,
        height: size,
        color: cs.surfaceContainerHigh,
        child: Icon(Icons.music_note_rounded, color: cs.onSurfaceVariant),
      ),
    );
  }
}

class _PlaylistCover extends StatelessWidget {
  const _PlaylistCover({required this.artworks, required this.size});

  final List<String> artworks;
  final double size;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (artworks.isEmpty) {
      return Container(
        width: size,
        height: size,
        color: cs.surfaceContainerHigh,
        child: Icon(Icons.queue_music_rounded, color: cs.onSurfaceVariant),
      );
    }

    if (artworks.length >= 4) {
      final half = size / 2;
      return SizedBox(
        width: size,
        height: size,
        child: Column(
          children: [
            Expanded(
              child: Row(
                children: [
                  Expanded(child: _Artwork(url: artworks[0], size: half)),
                  Expanded(child: _Artwork(url: artworks[1], size: half)),
                ],
              ),
            ),
            Expanded(
              child: Row(
                children: [
                  Expanded(child: _Artwork(url: artworks[2], size: half)),
                  Expanded(child: _Artwork(url: artworks[3], size: half)),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return _Artwork(url: artworks.first, size: size);
  }
}

class _ExpandableText extends StatefulWidget {
  const _ExpandableText({required this.text});

  final String text;

  @override
  State<_ExpandableText> createState() => _ExpandableTextState();
}

class _ExpandableTextState extends State<_ExpandableText> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final isLong = widget.text.length > 120;

    if (!isLong) {
      return Text(
        widget.text,
        style: const TextStyle(fontSize: 15, height: 1.45),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          widget.text,
          style: const TextStyle(fontSize: 15, height: 1.45),
          maxLines: _expanded ? null : 4,
          overflow: TextOverflow.ellipsis,
        ),
        if (!_expanded)
          TextButton(
            onPressed: () => setState(() => _expanded = true),
            child: Text(tr('ещё')),
          ),
      ],
    );
  }
}

class _CommentBox extends StatefulWidget {
  const _CommentBox({this.onPost});

  final void Function(String text)? onPost;

  @override
  State<_CommentBox> createState() => _CommentBoxState();
}

class _CommentBoxState extends State<_CommentBox> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.44);
    final hasText = _controller.text.trim().isNotEmpty;

    return Container(
      height: 38,
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: ink.withValues(alpha: isDark ? 0.18 : 0.20),
            width: 1,
          ),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _controller,
              maxLength: 500,
              style: TextStyle(fontSize: 12.8, color: ink),
              onChanged: (_) => setState(() {}),
              textInputAction: TextInputAction.send,
              onSubmitted: (t) {
                if (t.trim().isEmpty) return;
                widget.onPost?.call(t.trim());
                _controller.clear();
                setState(() {});
              },
              decoration: InputDecoration(
                hintText: tr('Написать комментарий…'),
                hintStyle: TextStyle(fontSize: 12.6, color: ink3),
                isDense: true,
                filled: false,
                contentPadding: const EdgeInsets.symmetric(vertical: 8),
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                counterText: '',
              ),
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints.tightFor(width: 32, height: 32),
            padding: EdgeInsets.zero,
            onPressed: hasText
                ? () {
                    final text = _controller.text.trim();
                    widget.onPost?.call(text);
                    _controller.clear();
                    setState(() {});
                  }
                : null,
            icon: Icon(
              Icons.arrow_forward_rounded,
              size: 16,
              color: hasText ? ink : ink3,
            ),
          ),
        ],
      ),
    );
  }
}

Future<void> showPeopleSheet(
  BuildContext context, {
  required String title,
  required List<ProfileUser> people,
  List<ProfileUser> requests = const [],
  Future<List<ProfileUser>> Function(String q)? search,
  void Function(ProfileUser)? onOpen,
  Future<void> Function(ProfileUser)? onAcceptRequest,
  Future<void> Function(ProfileUser)? onDeclineRequest,
}) async {
  final wide = MediaQuery.sizeOf(context).width >= 600;
  final isFlow = isFlowSurfacePreset();
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
  final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
  await showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    backgroundColor: isFlow ? flowBg : null,
    shape: isFlow
        ? RoundedRectangleBorder(
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
            side: BorderSide(
              color: flowInk.withValues(alpha: isDark ? 0.14 : 0.12),
              width: 1,
            ),
          )
        : null,
    constraints: wide ? const BoxConstraints(maxWidth: 560) : null,
    builder: (ctx) => _PeopleSheet(
      title: title,
      people: people,
      requests: requests,
      search: search,
      onOpen: onOpen,
      onAcceptRequest: onAcceptRequest,
      onDeclineRequest: onDeclineRequest,
    ),
  );
}

class _PeopleSheet extends StatefulWidget {
  const _PeopleSheet({
    required this.title,
    required this.people,
    this.requests = const [],
    this.search,
    this.onOpen,
    this.onAcceptRequest,
    this.onDeclineRequest,
  });

  final String title;
  final List<ProfileUser> people;
  /// Incoming friend requests, shown above the list.
  final List<ProfileUser> requests;
  /// Global search: people beyond this list, by username or name.
  final Future<List<ProfileUser>> Function(String q)? search;
  final void Function(ProfileUser)? onOpen;
  final Future<void> Function(ProfileUser)? onAcceptRequest;
  final Future<void> Function(ProfileUser)? onDeclineRequest;

  @override
  State<_PeopleSheet> createState() => _PeopleSheetState();
}

class _PeopleSheetState extends State<_PeopleSheet> {
  final _searchController = TextEditingController();
  String _query = '';
  late final List<ProfileUser> _people = List.of(widget.people);
  late final List<ProfileUser> _requests = List.of(widget.requests);
  final Set<int> _busyIds = {};

  @override
  void initState() {
    super.initState();
    _searchController.addListener(() {
      final q = _searchController.text.trim().toLowerCase();
      if (q == _query) return;
      setState(() => _query = q);
      _debounce?.cancel();
      if (widget.search == null || q.replaceFirst('@', '').length < 2) {
        setState(() => _remote = const []);
        return;
      }
      _debounce = Timer(const Duration(milliseconds: 350), () async {
        try {
          final found = await widget.search!(q);
          if (!mounted || q != _query) return;
          final mine = {for (final u in _people) u.id};
          setState(() => _remote = [for (final u in found) if (!mine.contains(u.id)) u]);
        } catch (_) {}
      });
    });
  }

  Timer? _debounce;
  List<ProfileUser> _remote = const [];

  @override
  void dispose() {
    _debounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _accept(ProfileUser u) async {
    if (_busyIds.contains(u.id) || widget.onAcceptRequest == null) return;
    setState(() => _busyIds.add(u.id));
    try {
      await widget.onAcceptRequest!(u);
      if (!mounted) return;
      setState(() {
        _busyIds.remove(u.id);
        _requests.removeWhere((x) => x.id == u.id);
        if (widget.title == tr('Друзья') && !_people.any((x) => x.id == u.id)) {
          _people.insert(0, u);
        }
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _busyIds.remove(u.id));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('Не получилось — проверь интернет'))),
      );
    }
  }

  Future<void> _decline(ProfileUser u) async {
    if (_busyIds.contains(u.id) || widget.onDeclineRequest == null) return;
    final display = u.name.isEmpty ? (u.username ?? '') : u.name;
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Отклонить заявку?'),
      message: tr('Заявка в друзья от «{name}» будет отклонена.').replaceAll('{name}', display),
    )) {
      return;
    }
    if (!mounted || _busyIds.contains(u.id)) return;
    setState(() => _busyIds.add(u.id));
    try {
      await widget.onDeclineRequest!(u);
      if (!mounted) return;
      setState(() {
        _busyIds.remove(u.id);
        _requests.removeWhere((x) => x.id == u.id);
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _busyIds.remove(u.id));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('Не получилось — проверь интернет'))),
      );
    }
  }

  Widget _header(ColorScheme cs, String text) => Padding(
        padding: const EdgeInsets.only(top: 12, bottom: 4),
        child: Text(text, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant)),
      );

  Widget _tile(ColorScheme cs, ProfileUser u, {bool isRequest = false}) {
    final busy = _busyIds.contains(u.id);
    final hasRequestActions = isRequest && (widget.onAcceptRequest != null || widget.onDeclineRequest != null);
    final narrow = MediaQuery.sizeOf(context).width < 340;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: ListTile(
        tileColor: Colors.transparent,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        leading: Stack(
          clipBehavior: Clip.none,
          children: [
            CircleAvatar(
              radius: 22,
              backgroundColor: _solidAvatarBg(cs),
              foregroundColor: cs.onPrimaryContainer,
              foregroundImage: u.avatarUrl != null ? artProvider(u.avatarUrl!, size: 44) : null,
              child: Text(
                (u.name.isEmpty ? '?' : u.name).characters.first.toUpperCase(),
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
            ),
            if (u.online)
              Positioned(
                right: 0,
                bottom: 0,
                child: Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    color: const Color(0xFF3DDC84),
                    shape: BoxShape.circle,
                    border: Border.all(color: cs.surface.withValues(alpha: 1.0), width: 2),
                  ),
                ),
              ),
          ],
        ),
        title: Row(
          children: [
            Flexible(
              child: Text(
                u.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
              ),
            ),
            if (u.tester) ...[
              const SizedBox(width: 6),
              const BetaBadge(compact: true),
            ],
          ],
        ),
        subtitle: (u.username != null && u.username!.isNotEmpty)
            ? Text(
                '@${u.username}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              )
            : null,
        trailing: hasRequestActions
            ? (busy
                ? const SizedBox(width: 22, height: 22, child: PolyLiquidLoader(strokeWidth: 2))
                : ClampedTextScale.chrome(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (widget.onAcceptRequest != null)
                          narrow
                              ? IconButton.filledTonal(
                                  visualDensity: VisualDensity.compact,
                                  tooltip: tr('Принять'),
                                  icon: const Icon(Icons.check_rounded, size: 19),
                                  onPressed: () => _accept(u),
                                )
                              : FilledButton.tonal(
                                  style: FilledButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    shape: const StadiumBorder(),
                                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                                  ),
                                  onPressed: () => _accept(u),
                                  child: Text(tr('Принять')),
                                ),
                        if (widget.onDeclineRequest != null) ...[
                          const SizedBox(width: 4),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: tr('Отклонить'),
                            icon: const Icon(Icons.close_rounded, size: 20),
                            onPressed: () => _decline(u),
                          ),
                        ],
                      ],
                    ),
                  ))
            : const Icon(Icons.chevron_right_rounded),
        onTap: () => widget.onOpen?.call(u),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final shortH = MediaQuery.sizeOf(context).height < 520;
    final filtered = _people.where((u) {
      if (_query.isEmpty) return true;
      return u.name.toLowerCase().contains(_query) ||
          (u.username != null && u.username!.toLowerCase().contains(_query));
    }).toList();
    final headerCount = _people.isEmpty && _requests.isNotEmpty ? _requests.length : _people.length;

    return DraggableScrollableSheet(
      initialChildSize: shortH ? 0.88 : 0.7,
      minChildSize: 0.5,
      maxChildSize: 0.94,
      expand: false,
      builder: (context, scrollController) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      '$headerCount',
                      style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                controller: _searchController,
                decoration: InputDecoration(
                  hintText: tr('Поиск'),
                  filled: true,
                  fillColor: cs.surfaceContainerHigh,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: BorderSide.none,
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: BorderSide.none,
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: BorderSide.none,
                  ),
                  prefixIcon: const Icon(Icons.search_rounded),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Expanded(
              child: (filtered.isEmpty && _remote.isEmpty && (_requests.isEmpty || _query.isNotEmpty))
                  ? Center(
                      child: Text(
                        _query.isEmpty ? tr('Пока никого') : tr('Никого не нашли'),
                        style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
                      ),
                    )
                  : ListView(
                      controller: scrollController,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      children: [
                        if (_requests.isNotEmpty && _query.isEmpty) ...[
                          _header(cs, tr('Заявки в друзья')),
                          for (final u in _requests) _tile(cs, u, isRequest: true),
                          if (filtered.isNotEmpty) _header(cs, widget.title),
                        ],
                        for (final u in filtered) _tile(cs, u),
                        if (_remote.isNotEmpty) ...[
                          _header(cs, tr('Все пользователи')),
                          for (final u in _remote) _tile(cs, u),
                        ],
                      ],
                    ),
            ),
          ],
        );
      },
    );
  }
}

Future<void> showSubscriptionsSheet(
  BuildContext context, {
  required List<ProfileUser> people,
  required List<ProfileArtist> artists,
  bool own = false,
  Future<List<ProfileUser>> Function(String q)? search,
  void Function(ProfileUser)? onOpenUser,
  void Function(ProfileArtist)? onOpenArtist,
  Future<void> Function(ProfileUser)? onCancelFollowing,
  Future<void> Function(ProfileArtist artist, bool follow)? onToggleArtistFollow,
}) async {
  final wide = MediaQuery.sizeOf(context).width >= 600;
  final isFlow = isFlowSurfacePreset();
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
  final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
  await showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    backgroundColor: isFlow ? flowBg : null,
    shape: isFlow
        ? RoundedRectangleBorder(
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
            side: BorderSide(
              color: flowInk.withValues(alpha: isDark ? 0.14 : 0.12),
              width: 1,
            ),
          )
        : null,
    constraints: wide ? const BoxConstraints(maxWidth: 560) : null,
    builder: (ctx) => _SubscriptionsSheet(
      people: people,
      artists: artists,
      own: own,
      search: search,
      onOpenUser: onOpenUser,
      onOpenArtist: onOpenArtist,
      onCancelFollowing: onCancelFollowing,
      onToggleArtistFollow: onToggleArtistFollow,
    ),
  );
}

class _SubscriptionsSheet extends StatefulWidget {
  const _SubscriptionsSheet({
    required this.people,
    required this.artists,
    this.own = false,
    this.search,
    this.onOpenUser,
    this.onOpenArtist,
    this.onCancelFollowing,
    this.onToggleArtistFollow,
  });

  final List<ProfileUser> people;
  final List<ProfileArtist> artists;
  final bool own;
  final Future<List<ProfileUser>> Function(String q)? search;
  final void Function(ProfileUser)? onOpenUser;
  final void Function(ProfileArtist)? onOpenArtist;
  final Future<void> Function(ProfileUser)? onCancelFollowing;
  final Future<void> Function(ProfileArtist artist, bool follow)? onToggleArtistFollow;

  @override
  State<_SubscriptionsSheet> createState() => _SubscriptionsSheetState();
}

class _SubscriptionsSheetState extends State<_SubscriptionsSheet> {
  final _searchController = TextEditingController();
  late final List<ProfileUser> _people = List.of(widget.people);
  late final List<ProfileArtist> _artists = List.of(widget.artists);
  late int _section = (_people.isEmpty && _artists.isNotEmpty) ? 1 : 0; // 0 = Друзья, 1 = Исполнители
  final Set<int> _busyUserIds = {};
  final Set<String> _unfollowedArtists = {};
  final Map<String, String> _resolvedAvatars = {};
  String _query = '';
  Timer? _debounce;
  List<ProfileUser> _remote = const [];

  @override
  void initState() {
    super.initState();
    _prefetchArtistAvatars();
    _searchController.addListener(() {
      final q = _searchController.text.trim().toLowerCase();
      if (q == _query) return;
      setState(() => _query = q);
      _debounce?.cancel();
      if (widget.search == null || q.replaceFirst('@', '').length < 2) {
        setState(() => _remote = const []);
        return;
      }
      _debounce = Timer(const Duration(milliseconds: 350), () async {
        try {
          final found = await widget.search!(q);
          if (!mounted || q != _query) return;
          final mine = {for (final u in _people) u.id};
          setState(() => _remote = [for (final u in found) if (!mine.contains(u.id)) u]);
        } catch (_) {}
      });
    });
  }

  Future<String?> _resolveAvatarForArtist(ProfileArtist a) async {
    final normSrc = normalizeArtistSource(a.source);
    if (normSrc != 'soundcloud') {
      try {
        final fetched = await loadArtistWithServerFallback(
          source: normSrc,
          name: a.name,
        ).timeout(const Duration(seconds: 15));
        final av = fetched.avatar?.trim();
        if (av != null && av.isNotEmpty) return av;
      } catch (_) {}
    }
    return lookupArtistAvatar(a.name);
  }

  void _prefetchArtistAvatars() {
    if (WidgetsBinding.instance.runtimeType.toString().contains('Test')) return;
    for (final a in _artists) {
      if (a.avatar != null && a.avatar!.isNotEmpty) continue;
      unawaited(
        _resolveAvatarForArtist(a).then((url) {
          if (mounted && url != null && url.isNotEmpty) {
            setState(() => _resolvedAvatars[a.name] = url);
          }
        }).catchError((_) {}),
      );
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _cancelFollowing(ProfileUser u) async {
    if (_busyUserIds.contains(u.id) || widget.onCancelFollowing == null) return;
    final ok = await showPolyConfirmDialog(
      context,
      title: tr('Отменить заявку?'),
      message: tr('Отправленная заявка в друзья будет отменена.'),
    );
    if (!ok || !mounted) return;
    setState(() => _busyUserIds.add(u.id));
    try {
      await widget.onCancelFollowing!(u);
      if (!mounted) return;
      setState(() {
        _busyUserIds.remove(u.id);
        _people.removeWhere((x) => x.id == u.id);
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _busyUserIds.remove(u.id));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('Не получилось — проверь интернет'))),
      );
    }
  }

  Future<void> _toggleArtist(ProfileArtist a) async {
    if (widget.onToggleArtistFollow == null) return;
    final key = a.name.toLowerCase();
    final wasOff = _unfollowedArtists.contains(key);
    setState(() {
      wasOff ? _unfollowedArtists.remove(key) : _unfollowedArtists.add(key);
    });
    try {
      await widget.onToggleArtistFollow!(a, wasOff);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        wasOff ? _unfollowedArtists.add(key) : _unfollowedArtists.remove(key);
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('Не получилось — проверь интернет'))),
      );
    }
  }

  Widget _splitPill(
    ColorScheme cs, {
    required IconData icon,
    required String label,
    required int count,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final isFlow = isFlowSurfacePreset();
    if (isFlow) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
      final inkSoft = ink.withValues(alpha: isDark ? 0.50 : 0.54);
      final hairline = ink.withValues(alpha: isDark ? 0.12 : 0.12);
      return InkWell(
        onTap: () {
          HapticFeedback.selectionClick();
          onTap();
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: selected ? ink : hairline,
                width: selected ? 2 : 1,
              ),
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 16, color: selected ? ink : inkSoft),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected ? ink : inkSoft,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '$count',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: selected ? ink : inkSoft,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      );
    }
    final bg = selected ? cs.primaryContainer : cs.surfaceContainerHigh;
    final fg = selected ? cs.onPrimaryContainer : cs.onSurfaceVariant;
    final border = selected
        ? cs.primary.withValues(alpha: 0.48)
        : cs.outlineVariant.withValues(alpha: 0.28);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () {
          HapticFeedback.selectionClick();
          onTap();
        },
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: border),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 17, color: fg),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: fg),
                ),
              ),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: selected
                      ? cs.primary.withValues(alpha: 0.22)
                      : cs.surfaceContainerHighest.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: fg,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _userTile(ColorScheme cs, ProfileUser u, {bool allowCancel = false}) {
    final busy = _busyUserIds.contains(u.id);
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final flowInkSoft = flowInk.withValues(alpha: isDark ? 0.56 : 0.60);
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: ListTile(
        tileColor: Colors.transparent,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        leading: Stack(
          clipBehavior: Clip.none,
          children: [
            CircleAvatar(
              radius: 22,
              backgroundColor: isFlow ? flowInk.withValues(alpha: 0.08) : _solidAvatarBg(cs),
              foregroundColor: isFlow ? flowInk : cs.onPrimaryContainer,
              foregroundImage: u.avatarUrl != null ? artProvider(u.avatarUrl!, size: 44) : null,
              child: Text(
                (u.name.isEmpty ? '?' : u.name).characters.first.toUpperCase(),
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
            ),
            if (u.online)
              Positioned(
                right: 0,
                bottom: 0,
                child: Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    color: const Color(0xFF3DDC84),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: isFlow
                          ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
                          : cs.surface.withValues(alpha: 1.0),
                      width: 2,
                    ),
                  ),
                ),
              ),
          ],
        ),
        title: Row(
          children: [
            Flexible(
              child: Text(
                u.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: isFlow ? flowInk : null),
              ),
            ),
            if (u.tester) ...[
              const SizedBox(width: 6),
              const BetaBadge(compact: true),
            ],
          ],
        ),
        subtitle: (u.username != null && u.username!.isNotEmpty)
            ? Text(
                '@${u.username}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: isFlow ? flowInkSoft : cs.onSurfaceVariant),
              )
            : null,
        trailing: allowCancel && widget.onCancelFollowing != null
            ? (busy
                ? const SizedBox(width: 22, height: 22, child: PolyLiquidLoader(strokeWidth: 2))
                : IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: tr('Отменить заявку'),
                    icon: Icon(Icons.close_rounded, size: 20, color: isFlow ? flowInkSoft : null),
                    onPressed: () => _cancelFollowing(u),
                  ))
            : Icon(Icons.chevron_right_rounded, color: isFlow ? flowInkSoft : null),
        onTap: () {
          Navigator.of(context).pop();
          widget.onOpenUser?.call(u);
        },
      ),
    );
  }

  Widget _artistTile(ColorScheme cs, ProfileArtist a) {
    final followed = !_unfollowedArtists.contains(a.name.toLowerCase());
    final avatar = (a.avatar != null && a.avatar!.isNotEmpty) ? a.avatar : _resolvedAvatars[a.name];
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final flowInkSoft = flowInk.withValues(alpha: isDark ? 0.56 : 0.60);
    final flowPriFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final flowHairlineStrong = flowInk.withValues(alpha: isDark ? 0.20 : 0.18);
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: ListTile(
        tileColor: Colors.transparent,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        leading: CircleAvatar(
          radius: 22,
          backgroundColor: isFlow ? flowInk.withValues(alpha: 0.08) : cs.secondaryContainer,
          foregroundColor: isFlow ? flowInk : cs.onSecondaryContainer,
          foregroundImage: (avatar != null && avatar.isNotEmpty) ? artProvider(avatar, size: 44) : null,
          child: Text(
            (a.name.isEmpty ? '?' : a.name).characters.first.toUpperCase(),
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
          ),
        ),
        title: Text(
          a.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: isFlow ? flowInk : null),
        ),
        subtitle: Text(
          artistSourceDisplayLabel(a.source),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 12.5, color: isFlow ? flowInkSoft : cs.onSurfaceVariant),
        ),
        trailing: widget.own && widget.onToggleArtistFollow != null
            ? ClampedTextScale.chrome(
                child: FilledButton.tonal(
                  style: isFlow
                      ? FilledButton.styleFrom(
                          backgroundColor: followed ? Colors.transparent : flowInk,
                          foregroundColor: followed ? flowInk : flowPriFg,
                          elevation: 0,
                          side: followed ? BorderSide(color: flowHairlineStrong, width: 1) : null,
                          visualDensity: VisualDensity.compact,
                          shape: const StadiumBorder(),
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        )
                      : FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          shape: const StadiumBorder(),
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        ),
                  onPressed: () => _toggleArtist(a),
                  child: Text(followed ? tr('В подписках') : tr('Подписаться')),
                ),
              )
            : Icon(Icons.chevron_right_rounded, color: isFlow ? flowInkSoft : null),
        onTap: () {
          Navigator.of(context).pop();
          widget.onOpenArtist?.call(a);
        },
      ),
    );
  }

  Widget _subHeader(ColorScheme cs, String text) => Padding(
        padding: const EdgeInsets.only(top: 10, bottom: 4, left: 8),
        child: Text(text, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant)),
      );

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final flowInkSoft = flowInk.withValues(alpha: isDark ? 0.56 : 0.60);
    final flowHairline = flowInk.withValues(alpha: isDark ? 0.14 : 0.13);
    final flowFieldFill = isDark ? Colors.white.withValues(alpha: 0.036) : Colors.white;
    final shortH = MediaQuery.sizeOf(context).height < 520;
    final activeArtistsCount = _artists.where((a) => !_unfollowedArtists.contains(a.name.toLowerCase())).length;
    final totalCount = _people.length + activeArtistsCount;

    final filteredPeople = _people.where((u) {
      if (_query.isEmpty) return true;
      return u.name.toLowerCase().contains(_query) ||
          (u.username != null && u.username!.toLowerCase().contains(_query));
    }).toList();
    final filteredArtists = _artists.where((a) {
      if (_query.isEmpty) return true;
      return a.name.toLowerCase().contains(_query);
    }).toList();

    return DraggableScrollableSheet(
      initialChildSize: shortH ? 0.88 : 0.72,
      minChildSize: 0.5,
      maxChildSize: 0.94,
      expand: false,
      builder: (context, scrollController) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      tr('Подписки'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: isFlow ? flowInk : null),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: isFlow ? Colors.transparent : cs.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(12),
                      border: isFlow ? Border.all(color: flowHairline, width: 1) : null,
                    ),
                    child: Text(
                      '$totalCount',
                      style: TextStyle(
                        fontSize: 13,
                        color: isFlow ? flowInkSoft : cs.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                controller: _searchController,
                style: isFlow ? TextStyle(color: flowInk) : null,
                decoration: InputDecoration(
                  hintText: tr('Найти людей или подписки'),
                  hintStyle: isFlow ? TextStyle(color: flowInk.withValues(alpha: 0.42)) : null,
                  filled: true,
                  fillColor: isFlow ? flowFieldFill : cs.surfaceContainerHigh,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(isFlow ? 12 : 24),
                    borderSide: isFlow ? BorderSide(color: flowHairline, width: 1) : BorderSide.none,
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(isFlow ? 12 : 24),
                    borderSide: isFlow ? BorderSide(color: flowHairline, width: 1) : BorderSide.none,
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(isFlow ? 12 : 24),
                    borderSide: isFlow
                        ? BorderSide(color: flowInk.withValues(alpha: 0.34), width: 1.2)
                        : BorderSide.none,
                  ),
                  prefixIcon: Icon(Icons.search_rounded, color: isFlow ? flowInkSoft : null),
                ),
              ),
            ),
            if (_query.isEmpty) ...[
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: [
                    Expanded(
                      child: _splitPill(
                        cs,
                        icon: Icons.people_outline_rounded,
                        label: tr('Друзья'),
                        count: _people.length,
                        selected: _section == 0,
                        onTap: () => setState(() => _section = 0),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _splitPill(
                        cs,
                        icon: Icons.music_note_rounded,
                        label: tr('Исполнители'),
                        count: activeArtistsCount,
                        selected: _section == 1,
                        onTap: () => setState(() => _section = 1),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 12),
            Expanded(
              child: _query.isNotEmpty
                  ? ((filteredArtists.isEmpty && filteredPeople.isEmpty && _remote.isEmpty)
                      ? Center(
                          child: Text(
                            tr('Никого не нашли'),
                            style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
                          ),
                        )
                      : ListView(
                          controller: scrollController,
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          children: [
                            if (filteredArtists.isNotEmpty) ...[
                              _subHeader(cs, tr('Исполнители')),
                              for (final a in filteredArtists) _artistTile(cs, a),
                            ],
                            if (filteredPeople.isNotEmpty) ...[
                              _subHeader(cs, tr('Друзья')),
                              for (final u in filteredPeople) _userTile(cs, u, allowCancel: widget.own),
                            ],
                            if (_remote.isNotEmpty) ...[
                              _subHeader(cs, tr('Все пользователи')),
                              for (final u in _remote) _userTile(cs, u),
                            ],
                          ],
                        ))
                  : _section == 0
                      ? (_people.isEmpty
                          ? Center(
                              child: Text(
                                tr('Нет подписок на друзей'),
                                style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
                              ),
                            )
                          : ListView.builder(
                              controller: scrollController,
                              padding: const EdgeInsets.symmetric(horizontal: 16),
                              itemCount: _people.length,
                              itemBuilder: (_, i) => _userTile(cs, _people[i], allowCancel: widget.own),
                            ))
                      : (_artists.isEmpty
                          ? Center(
                              child: Text(
                                tr('Нет подписок на исполнителей'),
                                style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
                              ),
                            )
                          : ListView.builder(
                              controller: scrollController,
                              padding: const EdgeInsets.symmetric(horizontal: 16),
                              itemCount: _artists.length,
                              itemBuilder: (_, i) => _artistTile(cs, _artists[i]),
                            )),
            ),
          ],
        );
      },
    );
  }
}

class PrivacySettingsPage extends StatefulWidget {
  const PrivacySettingsPage({
    super.key,
    required this.initial,
    required this.onChanged,
    this.onPreview,
    this.showLobbyPrivacy,
  });

  final ProfilePrivacy initial;
  final void Function(ProfilePrivacy) onChanged;
  final VoidCallback? onPreview;
  final bool? showLobbyPrivacy;

  @override
  State<PrivacySettingsPage> createState() => _PrivacySettingsPageState();
}

class _PrivacySettingsPageState extends State<PrivacySettingsPage> {
  late ProfilePrivacy _privacy;
  NotifyPrefs _notifyPrefs = NotifyPrefs();

  @override
  void initState() {
    super.initState();
    _privacy = widget.initial;
    if (Api.instance.signedIn) {
      loadNotifyPrefs().then((p) {
        if (mounted) setState(() => _notifyPrefs = p);
      }, onError: (_) {});
    }
  }

  void _update(String section, Vis value) {
    final newPrivacy = switch (section) {
      'activity' => _privacy.copyWith(activity: value),
      'stats' => _privacy.copyWith(stats: value),
      'showcase' => _privacy.copyWith(showcase: value),
      'playlists' => _privacy.copyWith(playlists: value),
      'social' => _privacy.copyWith(social: value),
      'follows' => _privacy.copyWith(follows: value),
      'comments' => _privacy.copyWith(comments: value),
      'joined' => _privacy.copyWith(joined: value),
      _ => _privacy,
    };
    setState(() => _privacy = newPrivacy);
    widget.onChanged(newPrivacy);
  }

  String _visLabel(Vis v, {bool isComments = false}) {
    switch (v) {
      case Vis.everyone:
        return isComments ? tr('Все могут писать') : tr('Все');
      case Vis.friends:
        return tr('Только друзья');
      case Vis.nobody:
        return isComments ? tr('Закрыты') : tr('Никто');
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final flowInkSoft = flowInk.withValues(alpha: isDark ? 0.56 : 0.60);
    final flowHairline = flowInk.withValues(alpha: isDark ? 0.10 : 0.11);
    final flowHairlineStrong = flowInk.withValues(alpha: isDark ? 0.20 : 0.18);
    final screenW = MediaQuery.sizeOf(context).width;

    final divider = isFlow
        ? Divider(height: 1, thickness: 1, color: flowHairline)
        : Divider(height: 1, thickness: 0.5, indent: 66, endIndent: 20, color: cs.outlineVariant.withValues(alpha: .35));

    final rowsColumn = Column(
      children: [
        _PrivacyRow(
          icon: Icons.graphic_eq_rounded,
          title: tr('Статус активности'),
          subtitle: _visLabel(_privacy.activity),
          onTap: () => _showPicker(context, tr('Статус активности'), _privacy.activity, (v) => _update('activity', v)),
        ),
        divider,
        _PrivacyRow(
          icon: Icons.insights_rounded,
          title: tr('Статистика'),
          subtitle: _visLabel(_privacy.stats),
          onTap: () => _showPicker(context, tr('Статистика'), _privacy.stats, (v) => _update('stats', v)),
        ),
        divider,
        _PrivacyRow(
          icon: Icons.push_pin_rounded,
          title: tr('Витрина'),
          subtitle: _visLabel(_privacy.showcase),
          onTap: () => _showPicker(context, tr('Витрина'), _privacy.showcase, (v) => _update('showcase', v)),
        ),
        divider,
        _PrivacyRow(
          icon: Icons.queue_music_rounded,
          title: tr('Плейлисты'),
          subtitle: _visLabel(_privacy.playlists),
          onTap: () => _showPicker(context, tr('Плейлисты'), _privacy.playlists, (v) => _update('playlists', v)),
        ),
        divider,
        _PrivacyRow(
          icon: Icons.people_rounded,
          title: tr('Друзья и подписки'),
          subtitle: _visLabel(_privacy.social),
          onTap: () => _showPicker(context, tr('Друзья и подписки'), _privacy.social, (v) => _update('social', v)),
        ),
        divider,
        _PrivacyRow(
          icon: Icons.person_pin_circle_rounded,
          title: tr('Подписки на артистов'),
          subtitle: _visLabel(_privacy.follows),
          onTap: () => _showPicker(context, tr('Подписки на артистов'), _privacy.follows, (v) => _update('follows', v)),
        ),
        divider,
        _PrivacyRow(
          icon: Icons.forum_rounded,
          title: tr('Комментарии'),
          subtitle: _visLabel(_privacy.comments, isComments: true),
          onTap: () => _showPicker(context, tr('Комментарии'), _privacy.comments, (v) => _update('comments', v), isComments: true),
        ),
        divider,
        _PrivacyRow(
          icon: Icons.cake_rounded,
          title: tr('Дата регистрации'),
          subtitle: _visLabel(_privacy.joined),
          onTap: () => _showPicker(context, tr('Дата регистрации'), _privacy.joined, (v) => _update('joined', v)),
        ),
        if (widget.showLobbyPrivacy ?? Api.instance.signedIn) ...[
          divider,
          _PrivacyRow(
            icon: Icons.headphones_rounded,
            title: tr('Кто может звать в лобби'),
            subtitle: lobbyInvitePrivacySubtitle(_notifyPrefs),
            onTap: () => showLobbyInvitePrivacySheet(
              context,
              prefs: _notifyPrefs,
              onSaved: (saved) {
                if (mounted) setState(() => _notifyPrefs = saved);
              },
            ),
          ),
        ],
      ],
    );

    final list = ListView(
      padding: EdgeInsets.all(screenW < 340 ? 12 : 16),
      children: [
        Text(
          tr('Выбери, что видно в твоём профиле. Имя, аватар, обложка и описание видны всем.'),
          style: TextStyle(fontSize: 14, color: isFlow ? flowInkSoft : cs.onSurfaceVariant),
        ),
        const SizedBox(height: 16),
        if (isFlow)
          Container(
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(color: flowHairline, width: 1),
                bottom: BorderSide(color: flowHairline, width: 1),
              ),
            ),
            child: rowsColumn,
          )
        else
          Material(
            color: cs.surfaceContainer,
            borderRadius: BorderRadius.circular(28),
            clipBehavior: Clip.antiAlias,
            child: rowsColumn,
          ),
        const SizedBox(height: 24),
        FilledButton.tonal(
          style: isFlow
              ? FilledButton.styleFrom(
                  backgroundColor: Colors.transparent,
                  foregroundColor: flowInk,
                  elevation: 0,
                  shape: StadiumBorder(
                    side: BorderSide(color: flowHairlineStrong, width: 1),
                  ),
                  minimumSize: const Size.fromHeight(46),
                )
              : null,
          onPressed: widget.onPreview ?? () {},
          child: Text(tr('Посмотреть, как видят другие'), textAlign: TextAlign.center),
        ),
      ],
    );

    return Scaffold(
      backgroundColor: isFlow ? flowBg : null,
      appBar: AppBar(
        backgroundColor: isFlow ? flowBg : null,
        surfaceTintColor: isFlow ? Colors.transparent : null,
        scrolledUnderElevation: isFlow ? 0 : null,
        title: Text(
          tr('Конфиденциальность'),
          style: isFlow ? TextStyle(color: flowInk, fontWeight: FontWeight.w700) : null,
        ),
      ),
      body: screenW >= 640
          ? Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 640), child: list),
            )
          : list,
    );
  }

  void _showPicker(BuildContext context, String title, Vis current, ValueChanged<Vis> onPick, {bool isComments = false}) {
    final wide = MediaQuery.sizeOf(context).width >= 600;
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    showModalBottomSheet(
      context: context,
      backgroundColor: isFlow ? flowBg : null,
      showDragHandle: true,
      isScrollControlled: true,
      constraints: wide ? const BoxConstraints(maxWidth: 520) : null,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) {
          Vis selected = current;
          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: RadioGroup<Vis>(
                groupValue: selected,
                onChanged: (v) {
                  if (v != null) {
                    setState(() => selected = v);
                    Navigator.pop(ctx);
                    onPick(v);
                  }
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(title, textAlign: TextAlign.center, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                    const SizedBox(height: 16),
                    RadioListTile<Vis>(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      title: Text(isComments ? tr('Все могут писать') : tr('Все')),
                      value: Vis.everyone,
                    ),
                    const SizedBox(height: 4),
                    RadioListTile<Vis>(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      title: Text(tr('Только друзья')),
                      value: Vis.friends,
                    ),
                    const SizedBox(height: 4),
                    RadioListTile<Vis>(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      title: Text(isComments ? tr('Закрыты') : tr('Никто')),
                      value: Vis.nobody,
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _PrivacyRow extends StatelessWidget {
  const _PrivacyRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final flowInkSoft = flowInk.withValues(alpha: isDark ? 0.56 : 0.60);
    return ListTile(
      tileColor: Colors.transparent,
      contentPadding: EdgeInsets.symmetric(horizontal: isFlow ? 4 : 16, vertical: 2),
      leading: isFlow
          ? Icon(icon, size: 20, color: flowInk)
          : Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: cs.secondaryContainer.withValues(alpha: .65),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, size: 20, color: cs.onSecondaryContainer),
            ),
      title: Text(
        title,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: isFlow ? flowInk : null),
      ),
      subtitle: Text(
        subtitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 13, color: isFlow ? flowInkSoft : cs.onSurfaceVariant),
      ),
      trailing: Icon(Icons.chevron_right_rounded, color: isFlow ? flowInkSoft : null),
      onTap: onTap,
    );
  }
}

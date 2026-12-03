import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'api.dart' show Api;
import 'art.dart';
import 'avatar.dart' show BetaBadge;
import 'confirm_dialog.dart';
import 'i18n.dart';
import 'notifications.dart' show NotifyPrefs, loadNotifyPrefs, lobbyInvitePrivacySubtitle, showLobbyInvitePrivacySheet;
import 'optimistic.dart';
import 'profile_model.dart';
import 'responsive.dart';
import 'stats_tiles.dart';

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
        if (p.activity != null && p.activity!.kind != ActivityKind.online) _buildActivityLine(cs),
      ],
      if (widget.offline) _buildOfflineBanner(cs),
      if ((p.bio != null && p.bio!.trim().isNotEmpty) || (widget.own && widget.editing)) _buildBio(cs),
      // Visitor profiles keep the [В друзья] + [Поделиться] bar; own portrait uses compact top-right controls.
      if (!isShort && !widget.own) _buildActionRow(cs),
      for (final id in _blockIds) _movable(context, id, _blocks(cs)[id]!),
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
    return Container(
      margin: EdgeInsets.fromLTRB(_hPad, 8, _hPad, 0),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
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
            fixedSize: const Size.square(36),
            minimumSize: const Size.square(36),
            padding: EdgeInsets.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            iconSize: 19,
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
            if (p.followingCount != null)
              counterChip(
                p.followingCount!,
                _pluralLabel(p.followingCount!, 'подписка', 'подписки', 'подписок', 'following', 'following'),
                widget.onOpenFollowing,
              ),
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
            padding: const EdgeInsets.symmetric(horizontal: 12),
            visualDensity: VisualDensity.compact,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
          );

          final primaryAction = widget.own
              ? (showActionLabel
                  ? ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 126, minHeight: 36, maxHeight: 36),
                      child: FilledButton.tonalIcon(
                        style: compactPillStyle,
                        onPressed: widget.onEdit ?? () {},
                        icon: Icon(widget.editing ? Icons.check_rounded : Icons.edit_rounded, size: 17),
                        label: Text(
                          widget.editing ? tr('Готово') : tr('Изменить'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    )
                  : IconButton.filledTonal(
                      style: icoBtnStyle,
                      tooltip: widget.editing ? tr('Готово') : tr('Изменить'),
                      onPressed: widget.onEdit ?? () {},
                      icon: Icon(widget.editing ? Icons.check_rounded : Icons.edit_rounded),
                    ))
              : (showActionLabel
                  ? ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 136, minHeight: 36, maxHeight: 36),
                      child: _buildFriendButton(cs, compactPillStyle),
                    )
                  : _buildCompactFriendIconButton(cs, icoBtnStyle));

          final actionWidgets = <Widget>[
            primaryAction,
            if (widget.own && widget.editing && widget.onEditName != null)
              IconButton.filledTonal(
                style: icoBtnStyle,
                tooltip: tr('Имя и ник'),
                onPressed: widget.onEditName,
                icon: const Icon(Icons.badge_rounded),
              ),
            if (widget.own && widget.editing && widget.onEditTheme != null)
              IconButton.filledTonal(
                style: icoBtnStyle,
                tooltip: tr('Тема'),
                onPressed: widget.onEditTheme,
                icon: const Icon(Icons.palette_rounded),
              ),
            if (!widget.own && widget.profile.friendState == FriendState.friends && widget.onListenTogether != null)
              IconButton.filledTonal(
                style: icoBtnStyle,
                tooltip: widget.friendInRoom ? tr('Присоединиться к комнате') : tr('Слушать вместе'),
                onPressed: widget.onListenTogether,
                icon: Badge(
                  isLabelVisible: widget.friendInRoom,
                  smallSize: 8,
                  backgroundColor: cs.primary,
                  child: const Icon(Icons.headphones_rounded),
                ),
              ),
            IconButton.filledTonal(
              style: icoBtnStyle,
              tooltip: tr('Поделиться'),
              onPressed: widget.onShare,
              icon: const Icon(Icons.share_rounded),
            ),
            if (widget.own && widget.onOpenSettings != null)
              IconButton.filledTonal(
                style: icoBtnStyle,
                tooltip: tr('Настройки'),
                onPressed: widget.onOpenSettings,
                icon: const Icon(Icons.settings_rounded),
              ),
          ];

          if (innerW < 250) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    _buildAvatar(cs, p, avatarD, borderColor: cs.surfaceContainer),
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
              _buildAvatar(cs, p, avatarD, borderColor: cs.surfaceContainer),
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
    final baseline = _isBaseline;
    final mq = MediaQuery.of(context);
    final effW = math.min(640.0, mq.size.width);
    final bannerH = baseline ? 150.0 : (mq.size.height < 460 ? 116.0 : (effW < 330 ? 132.0 : 150.0));
    final avatarD = baseline ? 96.0 : (effW < 310 ? 72.0 : (effW < 355 ? 82.0 : 96.0));
    final heroH = bannerH + avatarD / 2;
    final pad = _hPad;
    final counterGap = baseline ? 16.0 : (effW < 340 ? 8.0 : 16.0);

    final firstArtwork = (p.showcase != null && p.showcase!.isNotEmpty)
        ? p.showcase!.first.artwork
        : null;

    return SizedBox(
      height: heroH,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: bannerH,
            child: ClipRRect(
              borderRadius: const BorderRadius.vertical(bottom: Radius.circular(32)),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (p.bannerUrl != null && p.bannerUrl!.isNotEmpty)
                    Image(
                      image: artProviderSync(p.bannerUrl!),
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => Container(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [cs.primaryContainer, cs.tertiaryContainer],
                          ),
                        ),
                      ),
                    )
                  else
                    Container(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [cs.primaryContainer, cs.tertiaryContainer],
                        ),
                      ),
                    ),
                  if (p.bannerUrl == null && firstArtwork != null)
                    Opacity(
                      opacity: 0.35,
                      child: Image(
                        image: artProviderSync(firstArtwork),
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => const SizedBox.shrink(),
                      ),
                    ),
                  if (widget.own && widget.editing)
                    Positioned(
                      right: pad,
                      bottom: baseline ? 16 : (effW < 340 ? 10 : 16),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: math.max(110.0, effW - pad * 2 - avatarD - 8)),
                        child: FilledButton.tonalIcon(
                          onPressed: widget.onBannerTap ?? () {},
                          style: baseline
                              ? null
                              : FilledButton.styleFrom(
                                  padding: EdgeInsets.symmetric(horizontal: effW < 340 ? 10 : 16),
                                  visualDensity: effW < 340 ? VisualDensity.compact : VisualDensity.standard,
                                ),
                          icon: Icon(Icons.photo_camera_rounded, size: baseline || effW >= 340 ? 18 : 16),
                          label: Text(tr('Обложка'), maxLines: 1, overflow: TextOverflow.ellipsis),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          Positioned(
            left: pad,
            top: bannerH - avatarD / 2,
            child: _buildAvatar(cs, p, avatarD),
          ),
          Positioned(
            left: pad + avatarD + counterGap,
            right: pad,
            top: bannerH + (baseline ? 8 : 6),
            child: _buildCounters(cs),
          ),
        ],
      ),
    );
  }

  Widget _buildAvatar(ColorScheme cs, Profile p, double diameter, {Color? borderColor}) {
    final radius = diameter / 2;
    final borderBg = Color.alphaBlend(
      (borderColor ?? cs.surface).withValues(alpha: 1.0),
      cs.surface.withValues(alpha: 1.0),
    );
    final compact = diameter <= 56;
    final letter = (p.name.isEmpty ? '?' : p.name).characters.first.toUpperCase();
    final letterSize = diameter >= 96 ? 36.0 : (diameter * 0.375).roundToDouble();
    final avatar = CircleAvatar(
      radius: radius,
      backgroundColor: _solidAvatarBg(cs),
      foregroundColor: cs.onPrimaryContainer,
      foregroundImage: p.avatarUrl != null ? artProvider(p.avatarUrl!, size: radius * 2) : null,
      child: Text(
        letter,
        style: TextStyle(fontSize: letterSize, fontWeight: FontWeight.w800),
      ),
    );

    final dot = _buildStatusDot(cs, p, diameter, borderBg);

    final avatarWidget = Stack(
      clipBehavior: Clip.none,
      children: [
        Container(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: borderBg,
            border: Border.all(color: borderBg, width: compact ? 2.5 : (diameter < 80 ? 3 : 4)),
          ),
          child: avatar,
        ),
        // Status dot cut into the avatar's corner, like Discord.
        if (dot != null)
          Positioned(
            right: compact ? 0 : diameter * .02,
            bottom: compact ? 0 : diameter * .02,
            child: dot,
          ),
        if (widget.own && widget.editing)
          Positioned(
            right: compact ? -2 : -4,
            top: compact ? -2 : -4,
            child: Container(
              width: compact ? 20 : (diameter < 80 ? 24 : 28),
              height: compact ? 20 : (diameter < 80 ? 24 : 28),
              decoration: BoxDecoration(
                color: cs.primary,
                shape: BoxShape.circle,
                border: Border.all(color: borderBg, width: 2),
              ),
              child: Icon(
                Icons.camera_alt_rounded,
                size: compact ? 11.5 : (diameter < 80 ? 14 : 16),
                color: cs.onPrimary,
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
    switch (act.kind) {
      case ActivityKind.online:
        return Container(
          width: compact ? 15 : 26,
          height: compact ? 15 : 26,
          decoration: BoxDecoration(
            color: const Color(0xFF3DDC84),
            shape: BoxShape.circle,
            border: Border.all(color: borderBg, width: compact ? 2.5 : 5),
          ),
        );
      case ActivityKind.listening:
        return Container(
          width: compact ? 16 : 22,
          height: compact ? 16 : 22,
          decoration: BoxDecoration(
            color: cs.primary,
            shape: BoxShape.circle,
            border: Border.all(color: borderBg, width: compact ? 2 : 4),
          ),
          child: Icon(Icons.music_note_rounded, size: compact ? 10 : 12, color: cs.onPrimary),
        );
      case ActivityKind.offline:
        return null;
    }
  }

  Widget _buildCounters(ColorScheme cs) {
    final p = widget.profile;
    final cPad = _isBaseline ? 16.0 : (MediaQuery.sizeOf(context).width < 365 ? 6.0 : 12.0);
    final blocks = <Widget>[];

    if (p.friendsCount != null) {
      blocks.add(GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onOpenFriends ?? () {},
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: 8, horizontal: cPad),
          child: Column(
            children: [
              Text(
                _formatNumber(p.friendsCount!),
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
              ),
              Text(
                _pluralLabel(p.friendsCount!, 'друг', 'друга', 'друзей', 'friend', 'friends'),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ));
    }
    if (p.followersCount != null) {
      blocks.add(GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onOpenFollowers ?? () {},
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: 8, horizontal: cPad),
          child: Column(
            children: [
              Text(
                _formatNumber(p.followersCount!),
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
              ),
              Text(
                _pluralLabel(p.followersCount!, 'подписчик', 'подписчика', 'подписчиков', 'follower', 'followers'),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ));
    }
    if (p.followingCount != null) {
      blocks.add(GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onOpenFollowing ?? () {},
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: 8, horizontal: cPad),
          child: Column(
            children: [
              Text(
                _formatNumber(p.followingCount!),
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
              ),
              Text(
                _pluralLabel(p.followingCount!, 'подписка', 'подписки', 'подписок', 'following', 'following'),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ));
    }

    if (blocks.isEmpty) return const SizedBox.shrink();
    final children = <Widget>[];
    for (var i = 0; i < blocks.length; i++) {
      if (i > 0) children.add(const SizedBox(width: 4));
      // Flexible + scaleDown: three counters always fit, even on a narrow phone.
      children.add(Flexible(child: FittedBox(fit: BoxFit.scaleDown, child: blocks[i])));
    }
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: children,
    );
  }

  String _formatNumber(int n) {
    if (n >= 1000) {
      final k = n / 1000;
      final str = k.toStringAsFixed(1);
      final base = str.endsWith('.0') ? str.substring(0, str.length - 2) : str;
      if (appLang.value == 'ru') {
        return '${base.replaceAll('.', ',')}K';
      }
      return '$base K';
    }
    return '$n';
  }

  String _pluralLabel(int n, String one, String few, String many, String enOne, String enMany) {
    if (appLang.value == 'ru') {
      return pluralRu(n, one, few, many);
    }
    return n == 1 ? enOne : enMany;
  }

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
    final canTapName = widget.own && widget.editing && widget.onEditName != null;
    Widget content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Flexible(
              child: Text(
                p.name,
                style: const TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.4,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (p.tester) ...[
              const SizedBox(width: 8),
              const Flexible(
                flex: 0,
                child: BetaBadge(size: 34),
              ),
            ],
            if (canTapName) ...[
              const SizedBox(width: 6),
              Icon(Icons.edit_rounded, size: 17, color: cs.primary),
            ],
          ],
        ),
        if (p.username != null && p.username!.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '@${p.username}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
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
    final pad = _hPad;

    if (act.kind == ActivityKind.listening && act.track != null) {
      final track = act.track!;
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: pad).copyWith(top: 10),
        child: GestureDetector(
          onTap: () => widget.onPlayTrack?.call(track),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.graphic_eq_rounded, size: 14, color: cs.primary),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  tr('Слушает: {track}').replaceAll('{track}', '${track.title} — ${track.artist}'),
                  style: TextStyle(fontSize: 13, color: cs.primary),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      );
    } else if (act.kind == ActivityKind.online) {
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: pad).copyWith(top: 10),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: const BoxDecoration(
                color: Color(0xFF3DDC84),
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                tr('В сети'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
            ),
          ],
        ),
      );
    } else {
      final t = act.lastSeen != null ? relTime(act.lastSeen!) : '';
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: pad).copyWith(top: 10),
        child: Text(
          tr('Был(а) в сети {t}').replaceAll('{t}', t),
          style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
        ),
      );
    }
  }

  Widget _buildBio(ColorScheme cs) {
    final bio = widget.profile.bio ?? '';
    final pad = _hPad;
    final isShort = MediaQuery.sizeOf(context).height < 460;
    if (widget.own && widget.editing) {
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: pad).copyWith(top: isShort ? 10 : 16),
        child: GestureDetector(
          onTap: widget.onEditBio ?? () {},
          child: Container(
            padding: EdgeInsets.all(isShort ? 12 : 16),
            decoration: BoxDecoration(
              color: cs.surfaceContainer,
              borderRadius: BorderRadius.circular(isShort ? 20 : 24),
              border: Border.all(color: cs.outline, style: BorderStyle.solid),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    bio.trim().isEmpty ? tr('Добавить описание') : bio,
                    style: TextStyle(
                      fontSize: isShort ? 14 : 15,
                      height: 1.45,
                      color: bio.trim().isEmpty ? cs.onSurfaceVariant : cs.onSurface,
                    ),
                    maxLines: isShort ? 2 : 4,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                Icon(Icons.edit_rounded, size: 18, color: cs.onSurfaceVariant),
              ],
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: pad).copyWith(top: isShort ? 10 : 16),
      child: _ExpandableText(text: bio),
    );
  }

  Widget _buildActionRow(ColorScheme cs) {
    final baseline = _isBaseline;
    final compact = !baseline && MediaQuery.sizeOf(context).width < 340;
    final btnStyle = baseline
        ? null
        : FilledButton.styleFrom(
            padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 16),
          );
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: 12),
      child: Row(
        children: [
          Expanded(
            child: widget.own
                ? FilledButton.tonalIcon(
                    style: btnStyle,
                    onPressed: widget.onEdit ?? () {},
                    icon: Icon(widget.editing ? Icons.check_rounded : Icons.edit_rounded),
                    label: Text(
                      widget.editing ? tr('Готово') : tr('Изменить'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  )
                : _buildFriendButton(cs, btnStyle),
          ),
          if (!widget.own && widget.profile.friendState == FriendState.friends && widget.onListenTogether != null) ...[
            const SizedBox(width: 8),
            IconButton.filledTonal(
              style: IconButton.styleFrom(
                fixedSize: const Size.square(44),
                minimumSize: const Size.square(44),
              ),
              tooltip: widget.friendInRoom ? tr('Присоединиться к комнате') : tr('Слушать вместе'),
              onPressed: widget.onListenTogether,
              icon: Badge(
                isLabelVisible: widget.friendInRoom,
                smallSize: 9,
                backgroundColor: cs.primary,
                child: const Icon(Icons.headphones_rounded, size: 20),
              ),
            ),
          ],
          const SizedBox(width: 8),
          IconButton.filledTonal(
            tooltip: tr('Поделиться'),
            onPressed: widget.onShare,
            icon: const Icon(Icons.share_rounded),
          ),
        ],
      ),
    );
  }

  Widget _buildFriendButton(ColorScheme cs, [ButtonStyle? style]) {
    switch (widget.profile.friendState) {
      case FriendState.none:
        return FilledButton.icon(
          style: style,
          onPressed: widget.onFriendAction ?? () {},
          icon: const Icon(Icons.person_add_rounded),
          label: Text(tr('В друзья'), maxLines: 1, overflow: TextOverflow.ellipsis),
        );
      case FriendState.outgoing:
        return FilledButton.tonal(
          style: style,
          onPressed: widget.onFriendAction ?? () {},
          child: Text(tr('Заявка отправлена'), maxLines: 1, overflow: TextOverflow.ellipsis),
        );
      case FriendState.incoming:
        return FilledButton.icon(
          style: style,
          onPressed: widget.onFriendAction ?? () {},
          icon: const Icon(Icons.check_rounded),
          label: Text(tr('Принять'), maxLines: 1, overflow: TextOverflow.ellipsis),
        );
      case FriendState.friends:
        return FilledButton.tonalIcon(
          style: style,
          onPressed: widget.onFriendAction ?? () {},
          icon: const Icon(Icons.people_rounded),
          label: Text(tr('Друзья'), maxLines: 1, overflow: TextOverflow.ellipsis),
        );
    }
  }

  Widget _buildShowcase(ColorScheme cs) {
    final p = widget.profile;
    final showcase = p.showcase!;
    if (showcase.isEmpty && !widget.own) return const SizedBox.shrink();
    final isShort = MediaQuery.sizeOf(context).height < 460;

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: isShort ? 14 : 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _Section(
            title: tr('Витрина'),
            trailing: (widget.own && widget.editing)
                ? TextButton(onPressed: widget.onEditShowcase, child: Text(tr('Изменить')))
                : null,
          ),
          SizedBox(height: isShort ? 8 : 12),
          if (showcase.isEmpty)
            _buildShowcaseEmpty(cs)
          else if (showcase.isNotEmpty) ...[
            _buildShowcaseMainCard(cs, showcase.first),
            const SizedBox(height: 8),
            for (int i = 1; i < showcase.length; i++) ...[
              _buildShowcaseRow(cs, showcase[i]),
              if (i < showcase.length - 1) const SizedBox(height: 8),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildShowcaseEmpty(ColorScheme cs) {
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Column(
        children: [
          Icon(Icons.push_pin_rounded, size: 40, color: cs.onSurfaceVariant),
          const SizedBox(height: 12),
          Text(
            tr('Закрепи любимые треки — их увидят все, кто откроет профиль'),
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 16),
          FilledButton.tonal(
            onPressed: widget.onEditShowcase ?? () {},
            child: Text(tr('Выбрать треки')),
          ),
        ],
      ),
    );
  }

  Widget _buildShowcaseMainCard(ColorScheme cs, ProfileTrack track) {
    final menuBtn = widget.onTrackMenu == null
        ? null
        : IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: tr('Ещё'),
            icon: Icon(Icons.more_vert_rounded, size: 20, color: cs.onSurfaceVariant),
            onPressed: () => widget.onTrackMenu!(track),
          );
    if (_isBaseline) {
      return GestureDetector(
        onTap: () => widget.onPlayTrack?.call(track),
        onLongPress: widget.onTrackMenu == null ? null : () => widget.onTrackMenu!(track),
        child: Container(
          height: 112,
          decoration: BoxDecoration(
            color: cs.surfaceContainer,
            borderRadius: BorderRadius.circular(28),
          ),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: const BorderRadius.horizontal(left: Radius.circular(28)),
                child: _Artwork(url: track.artwork, size: 112),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        track.title,
                        style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        track.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: EdgeInsets.only(right: menuBtn != null ? 4 : 16),
                child: Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: cs.primary,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(Icons.play_arrow_rounded, color: cs.onPrimary),
                ),
              ),
              if (menuBtn != null)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: menuBtn,
                ),
            ],
          ),
        ),
      );
    }

    final mq = MediaQuery.of(context);
    final w = mq.size.width;
    final isShort = mq.size.height < 460;
    final cardH = isShort
        ? math.max(84.0, mq.textScaler.scale(48.0) + 24.0)
        : math.max(w < 330 ? 96.0 : 112.0, mq.textScaler.scale(68.0) + 32.0);
    final artW = isShort ? 84.0 : (w < 315 ? 84.0 : (w < 360 ? 96.0 : 112.0));
    final radius = isShort ? 22.0 : 28.0;
    final playS = isShort || w < 330 ? 38.0 : 44.0;
    final textPad = isShort ? 12.0 : (w < 330 ? 10.0 : 16.0);
    return GestureDetector(
      onTap: () => widget.onPlayTrack?.call(track),
      onLongPress: widget.onTrackMenu == null ? null : () => widget.onTrackMenu!(track),
      child: Container(
        height: cardH,
        decoration: BoxDecoration(
          color: cs.surfaceContainer,
          borderRadius: BorderRadius.circular(radius),
        ),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.horizontal(left: Radius.circular(radius)),
              child: SizedBox(
                width: artW,
                height: cardH,
                child: FittedBox(
                  fit: BoxFit.cover,
                  clipBehavior: Clip.hardEdge,
                  child: _Artwork(url: track.artwork, size: math.max(artW, cardH)),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: textPad),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      track.title,
                      style: TextStyle(fontSize: isShort || w < 330 ? 15.5 : 17, fontWeight: FontWeight.w800),
                      maxLines: isShort ? 1 : 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    SizedBox(height: isShort ? 2 : 4),
                    Text(
                      track.artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: isShort || w < 330 ? 13 : 14, color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.only(right: menuBtn != null ? 2 : (isShort ? 12 : (w < 330 ? 10 : 16))),
              child: Container(
                width: playS,
                height: playS,
                decoration: BoxDecoration(
                  color: cs.primary,
                  shape: BoxShape.circle,
                ),
                child: Icon(Icons.play_arrow_rounded, size: isShort || w < 330 ? 22 : 24, color: cs.onPrimary),
              ),
            ),
            if (menuBtn != null)
              Padding(
                padding: EdgeInsets.only(right: w < 330 ? 2 : 6),
                child: menuBtn,
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildShowcaseRow(ColorScheme cs, ProfileTrack track) {
    final baseline = _isBaseline;
    final rowH = baseline ? 64.0 : math.max(64.0, MediaQuery.textScalerOf(context).scale(42.0) + 22.0);
    return GestureDetector(
      onTap: () => widget.onPlayTrack?.call(track),
      onLongPress: widget.onTrackMenu == null ? null : () => widget.onTrackMenu!(track),
      child: Container(
        height: rowH,
        decoration: BoxDecoration(
          color: cs.surfaceContainer,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 8),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: _Artwork(url: track.artwork, size: 48),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    track.title,
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    track.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Padding(
              padding: EdgeInsets.only(
                right: widget.onTrackMenu != null
                    ? 2
                    : (!baseline && MediaQuery.sizeOf(context).width < 330 ? 12 : 16),
              ),
              child: Text(
                _formatDuration(track.durationSec),
                maxLines: 1,
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
            ),
            if (widget.onTrackMenu != null)
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: tr('Ещё'),
                  icon: Icon(Icons.more_vert_rounded, size: 19, color: cs.onSurfaceVariant),
                  onPressed: () => widget.onTrackMenu!(track),
                ),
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

  Widget _buildStats(ColorScheme cs) {
    final p = widget.profile;
    final editing = widget.own && widget.editing;
    final isShort = MediaQuery.sizeOf(context).height < 460;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: isShort ? 14 : 24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _Section(
          title: tr('Статистика'),
          subtitle: editing ? tr('Тяни — переставить · нажми — размер') : null,
        ),
        SizedBox(height: isShort ? 8 : 12),
        if (editing && p.stats!.plays == 0)
          Text(tr('Послушай что-нибудь — здесь появится статистика'), style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant))
        else
          StatsSection(
            stats: p.stats!,
            layout: widget.statsLayout,
            editing: editing,
            onLayout: widget.onStatsLayout,
            playlists: p.playlists?.length,
            likes: widget.likesCount,
            coverUrl: widget.statsCover ?? p.activity?.track?.artwork ?? p.showcase?.firstOrNull?.artwork,
            playing: widget.playing,
          ),
      ]),
    );
  }

  Widget _buildPlaylists(ColorScheme cs) {
    final p = widget.profile;
    final playlists = p.playlists!;
    final baseline = _isBaseline;
    final mqSize = MediaQuery.sizeOf(context);
    final isShort = mqSize.height < 460;
    final cardW = baseline ? 140.0 : (isShort ? 118.0 : (mqSize.width < 320 ? 124.0 : 140.0));
    final listH = baseline ? 196.0 : math.max(isShort ? 172.0 : 196.0, cardW + 8.0 + MediaQuery.textScalerOf(context).scale(48.0));

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: isShort ? 14 : 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _Section(
            title: tr('Плейлисты'),
            count: playlists.isNotEmpty ? '${playlists.length}' : null,
          ),
          SizedBox(height: isShort ? 8 : 12),
          if (playlists.isEmpty && widget.own && widget.editing)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                tr('Публичных плейлистов пока нет'),
                style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
              ),
            )
          else if (playlists.isNotEmpty)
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

  Widget _buildPlaylistCard(ColorScheme cs, ProfilePlaylist pl, [double size = 140]) {
    return GestureDetector(
      onTap: () => widget.onOpenPlaylist?.call(pl),
      child: SizedBox(
        width: size,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(24),
              child: _PlaylistCover(artworks: pl.artworks, size: size),
            ),
            const SizedBox(height: 8),
            Text(
              pl.name,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            Text(
              '${pl.trackCount} ${plural(pl.trackCount, 'трек', 'трека', 'треков', 'track', 'tracks')}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildComments(ColorScheme cs) {
    final p = widget.profile;
    final isShort = MediaQuery.sizeOf(context).height < 460;

    if (p.commentsClosed) {
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: isShort ? 14 : 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _Section(
              title: tr('Комментарии'),
            ),
            SizedBox(height: isShort ? 8 : 12),
            Container(
              padding: EdgeInsets.all(isShort ? 16 : 24),
              decoration: BoxDecoration(
                color: cs.surfaceContainer,
                borderRadius: BorderRadius.circular(24),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.comments_disabled_rounded, color: cs.onSurfaceVariant),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Text(
                      tr('Комментарии закрыты'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 15, color: cs.onSurfaceVariant),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    final commentKey = p.handle.isNotEmpty ? p.handle : p.username;
    final comments = withOptimistic(commentKey, p.comments ?? []);
    final sending = comments.where((c) => c.id < 0).length;
    final showInput = widget.own || p.canComment;

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: _hPad).copyWith(top: isShort ? 14 : 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _Section(
            title: tr('Комментарии'),
            count: p.commentsTotal != null ? '${p.commentsTotal! + sending}' : null,
          ),
          SizedBox(height: isShort ? 8 : 12),
          if (showInput) ...[
            _CommentBox(
              onPost: widget.onPostComment,
            ),
            const SizedBox(height: 16),
          ],
          if (comments.isEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                widget.own
                    ? tr('Здесь друзья смогут оставить тебе пару слов')
                    : tr('Пока никто ничего не написал. Будь первым!'),
                style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
              ),
            )
          else
            Column(
              children: [
                for (int i = 0; i < comments.length; i++) ...[
                  if (i > 0) const SizedBox(height: 16),
                  _buildComment(cs, comments[i]),
                ],
              ],
            ),
          if (p.commentsTotal != null && p.commentsTotal! + sending > comments.length)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Align(
                alignment: Alignment.center,
                child: TextButton(
                  onPressed: widget.onAllComments,
                  child: Text(
                    tr('Показать все ({n})').replaceAll('{n}', '${p.commentsTotal}'),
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
    String dateStr;
    if (appLang.value == 'ru') {
      const months = [
        'января', 'февраля', 'марта', 'апреля', 'мая', 'июня',
        'июля', 'августа', 'сентября', 'октября', 'ноября', 'декабря'
      ];
      dateStr = '${months[joined.month - 1]} ${joined.year}';
    } else {
      const months = [
        'January', 'February', 'March', 'April', 'May', 'June',
        'July', 'August', 'September', 'October', 'November', 'December'
      ];
      dateStr = '${months[joined.month - 1]} ${joined.year}';
    }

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
    this.subtitle,
    this.count,
    this.trailing,
  });

  final String title;
  final String? subtitle;
  final String? count;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
                    ),
                  ),
                  if (count != null) ...[
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        count!,
                        style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                      ),
                    ),
                  ],
                ],
              ),
              if (subtitle != null)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    subtitle!,
                    style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                  ),
                ),
            ],
          ),
        ),
        if (trailing != null) Flexible(flex: 0, child: trailing!),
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
    final cs = Theme.of(context).colorScheme;
    final hasText = _controller.text.trim().isNotEmpty;

    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: _controller,
            maxLength: 500,
            // The send button follows the text.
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
              filled: true,
              fillColor: cs.surfaceContainerHigh,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(20),
                borderSide: BorderSide.none,
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(20),
                borderSide: BorderSide.none,
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(20),
                borderSide: BorderSide.none,
              ),
              counterText: '',
            ),
          ),
        ),
        const SizedBox(width: 8),
        IconButton.filled(
          onPressed: hasText
              ? () {
                  final text = _controller.text.trim();
                  widget.onPost?.call(text);
                  _controller.clear();
                  setState(() {});
                }
              : null,
          icon: const Icon(Icons.arrow_upward_rounded),
        ),
      ],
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
  await showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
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
                ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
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
    final screenW = MediaQuery.sizeOf(context).width;

    final list = ListView(
      padding: EdgeInsets.all(screenW < 340 ? 12 : 16),
      children: [
        Text(
          tr('Выбери, что видно в твоём профиле. Имя, аватар, обложка и описание видны всем.'),
          style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 16),
        Material(
          color: cs.surfaceContainer,
          borderRadius: BorderRadius.circular(28),
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              _PrivacyRow(
                icon: Icons.graphic_eq_rounded,
                title: tr('Статус активности'),
                subtitle: _visLabel(_privacy.activity),
                onTap: () => _showPicker(context, tr('Статус активности'), _privacy.activity, (v) => _update('activity', v)),
              ),
              Divider(height: 1, thickness: 0.5, indent: 66, endIndent: 20, color: cs.outlineVariant.withValues(alpha: .35)),
              _PrivacyRow(
                icon: Icons.insights_rounded,
                title: tr('Статистика'),
                subtitle: _visLabel(_privacy.stats),
                onTap: () => _showPicker(context, tr('Статистика'), _privacy.stats, (v) => _update('stats', v)),
              ),
              Divider(height: 1, thickness: 0.5, indent: 66, endIndent: 20, color: cs.outlineVariant.withValues(alpha: .35)),
              _PrivacyRow(
                icon: Icons.push_pin_rounded,
                title: tr('Витрина'),
                subtitle: _visLabel(_privacy.showcase),
                onTap: () => _showPicker(context, tr('Витрина'), _privacy.showcase, (v) => _update('showcase', v)),
              ),
              Divider(height: 1, thickness: 0.5, indent: 66, endIndent: 20, color: cs.outlineVariant.withValues(alpha: .35)),
              _PrivacyRow(
                icon: Icons.queue_music_rounded,
                title: tr('Плейлисты'),
                subtitle: _visLabel(_privacy.playlists),
                onTap: () => _showPicker(context, tr('Плейлисты'), _privacy.playlists, (v) => _update('playlists', v)),
              ),
              Divider(height: 1, thickness: 0.5, indent: 66, endIndent: 20, color: cs.outlineVariant.withValues(alpha: .35)),
              _PrivacyRow(
                icon: Icons.people_rounded,
                title: tr('Друзья и подписки'),
                subtitle: _visLabel(_privacy.social),
                onTap: () => _showPicker(context, tr('Друзья и подписки'), _privacy.social, (v) => _update('social', v)),
              ),
              Divider(height: 1, thickness: 0.5, indent: 66, endIndent: 20, color: cs.outlineVariant.withValues(alpha: .35)),
              _PrivacyRow(
                icon: Icons.person_pin_circle_rounded,
                title: tr('Подписки на артистов'),
                subtitle: _visLabel(_privacy.follows),
                onTap: () => _showPicker(context, tr('Подписки на артистов'), _privacy.follows, (v) => _update('follows', v)),
              ),
              Divider(height: 1, thickness: 0.5, indent: 66, endIndent: 20, color: cs.outlineVariant.withValues(alpha: .35)),
              _PrivacyRow(
                icon: Icons.forum_rounded,
                title: tr('Комментарии'),
                subtitle: _visLabel(_privacy.comments, isComments: true),
                onTap: () => _showPicker(context, tr('Комментарии'), _privacy.comments, (v) => _update('comments', v), isComments: true),
              ),
              Divider(height: 1, thickness: 0.5, indent: 66, endIndent: 20, color: cs.outlineVariant.withValues(alpha: .35)),
              _PrivacyRow(
                icon: Icons.cake_rounded,
                title: tr('Дата регистрации'),
                subtitle: _visLabel(_privacy.joined),
                onTap: () => _showPicker(context, tr('Дата регистрации'), _privacy.joined, (v) => _update('joined', v)),
              ),
              if (widget.showLobbyPrivacy ?? Api.instance.signedIn) ...[
                Divider(height: 1, thickness: 0.5, indent: 66, endIndent: 20, color: cs.outlineVariant.withValues(alpha: .35)),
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
          ),
        ),
        const SizedBox(height: 24),
        FilledButton.tonal(
          onPressed: widget.onPreview ?? () {},
          child: Text(tr('Посмотреть, как видят другие'), textAlign: TextAlign.center),
        ),
      ],
    );

    return Scaffold(
      appBar: AppBar(title: Text(tr('Конфиденциальность'))),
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
    showModalBottomSheet(
      context: context,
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
    return ListTile(
      tileColor: Colors.transparent,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
      leading: Container(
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
        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
      ),
      subtitle: Text(
        subtitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
      ),
      trailing: const Icon(Icons.chevron_right_rounded),
      onTap: onTap,
    );
  }
}

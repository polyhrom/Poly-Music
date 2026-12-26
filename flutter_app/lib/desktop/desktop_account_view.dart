import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import '../poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../api.dart';
import '../art.dart' show artProvider;
import '../avatar.dart';
import '../brand_icons.dart';
import '../confirm_dialog.dart';
import '../country_flag_picker.dart';
import '../crop_page.dart';
import '../i18n.dart';
import '../player_extras.dart';
import '../profile_page.dart';
import '../profile_theme_source_card.dart';
import '../social.dart';
import '../src/rust/api/library.dart';
import '../sync.dart';
import '../together.dart' show Together;
import 'desktop_dialogs.dart' show desktopSolidDialogTheme;
import 'desktop_motion.dart';
import 'desktop_qr_login_dialog.dart';
import 'desktop_theme_tokens.dart';

bool get _inWidgetTest =>
    WidgetsBinding.instance.runtimeType.toString().contains('Test');

bool get _isDesktopNative =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux);

String get _desktopDeviceName {
  if (kIsWeb) return 'Web';
  return switch (defaultTargetPlatform) {
    TargetPlatform.linux => 'Linux',
    TargetPlatform.macOS => 'macOS',
    _ => 'Windows',
  };
}

String get _desktopSessionSubtitle {
  if (kIsWeb) return 'Web';
  return switch (defaultTargetPlatform) {
    TargetPlatform.windows => 'Windows Desktop',
    TargetPlatform.linux => 'Linux Desktop',
    TargetPlatform.macOS => 'macOS Desktop',
    _ => 'App',
  };
}

/// 1:1 `/desktop` M3 Dark Account view (`V.account`).
class DesktopAccountView extends StatefulWidget {
  const DesktopAccountView({super.key, required this.nav});

  final DesktopNavController nav;

  @override
  State<DesktopAccountView> createState() => _DesktopAccountViewState();
}

class _DesktopAccountViewState extends State<DesktopAccountView> {
  int _favCount = 0;
  int _playlistCount = 0;
  String _bio = '';
  bool _syncing = false;
  bool _loadingSessions = false;
  List<Map<String, dynamic>> _sessions = const [];
  bool _emailAuthAvailable = false;
  int _sessionsSeq = 0;
  int? _lastAccountId = Api.instance.account.value?.id;

  @override
  void initState() {
    super.initState();
    favoritesVersion.addListener(_onLibraryChanged);
    Api.instance.account.addListener(_onAccountChanged);
    _load();
  }

  @override
  void dispose() {
    favoritesVersion.removeListener(_onLibraryChanged);
    Api.instance.account.removeListener(_onAccountChanged);
    super.dispose();
  }

  void _onAccountChanged() {
    final nextId = Api.instance.account.value?.id;
    if (nextId == _lastAccountId) return;
    _lastAccountId = nextId;
    if (nextId == null) {
      if (mounted) {
        setState(() {
          _sessions = const [];
          _bio = '';
          _favCount = 0;
          _playlistCount = 0;
          _loadingSessions = false;
        });
      }
      return;
    }
    unawaited(_load());
  }

  void _onLibraryChanged() {
    if (!_inWidgetTest) {
      unawaited(_loadCounts());
    }
  }

  Future<void> _load() async {
    if (_inWidgetTest) return;
    unawaited(_loadCounts());
    unawaited(_loadBio());
    unawaited(_loadAuthMethods());
    if (Api.instance.signedIn) {
      await _refreshMeAndSessions();
    }
  }

  Future<void> _loadCounts() async {
    final epoch = Api.instance.sessionGeneration;
    try {
      final favs = await favorites();
      final pls = await playlists();
      if (!mounted || epoch != Api.instance.sessionGeneration) return;
      setState(() {
        _favCount = favs.length;
        _playlistCount = pls.length;
      });
    } catch (_) {}
  }

  Future<void> _loadBio() async {
    final epoch = Api.instance.sessionGeneration;
    try {
      final raw = await getSetting(key: 'profile_bio_v1');
      if (!mounted || epoch != Api.instance.sessionGeneration) return;
      setState(() => _bio = (raw ?? '').trim());
    } catch (_) {}
  }

  Future<void> _loadAuthMethods() async {
    final epoch = Api.instance.sessionGeneration;
    try {
      final m = await Api.instance.authMethods();
      if (!mounted || epoch != Api.instance.sessionGeneration) return;
      setState(() {
        _emailAuthAvailable = m['email'] == true;
      });
    } catch (_) {}
  }

  Future<void> _refreshMeAndSessions() async {
    if (_inWidgetTest || !Api.instance.signedIn) return;
    final epoch = Api.instance.sessionGeneration;
    final seq = ++_sessionsSeq;
    if (mounted) setState(() => _loadingSessions = true);
    try {
      final r = await Api.instance.refreshMe(refresh: true);
      final rawSessions = r['sessions'];
      final parsed = <Map<String, dynamic>>[];
      if (rawSessions is List) {
        for (final item in rawSessions) {
          if (item is Map) {
            parsed.add(Map<String, dynamic>.from(item));
          }
        }
      }
      if (!mounted ||
          seq != _sessionsSeq ||
          epoch != Api.instance.sessionGeneration) {
        return;
      }
      setState(() {
        _sessions = parsed;
        if (r['mail_available'] == true) {
          _emailAuthAvailable = true;
        }
        _loadingSessions = false;
      });
    } catch (_) {
      if (mounted &&
          seq == _sessionsSeq &&
          epoch == Api.instance.sessionGeneration) {
        setState(() => _loadingSessions = false);
      }
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(msg),
          behavior: SnackBarBehavior.floating,
          width: 360,
        ),
      );
  }

  Future<void> _runSync() async {
    if (_syncing || _inWidgetTest) return;
    setState(() => _syncing = true);
    try {
      await syncNow();
      await _loadCounts();
      await _loadBio();
      _snack(tr('Синхронизация завершена'));
    } catch (e) {
      _snack('${tr('Ошибка синхронизации')}: $e');
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _openEditProfile(Account acc) async {
    final saved = await showDialog<bool>(
      context: context,
      builder: (_) => _DesktopEditProfileDialog(
        account: acc,
        initialBio: _bio,
      ),
    );
    if (saved == true && mounted) {
      profileVersion.value++;
      invalidateProfileCache();
      await _loadBio();
      if (mounted) setState(() {});
    }
  }

  Future<void> _confirmLogout() async {
    final ok = await showPolyConfirmDialog(
      context,
      title: tr('Выйти из аккаунта?'),
      message: tr('Локальные данные этого аккаунта на устройстве будут очищены — при следующем входе они снова загрузятся из облака.'),
      yesLabel: tr('Выйти'),
      isDanger: true,
    );
    if (!ok || !mounted) return;
    try {
      if (Together.instance.active) {
        await Together.instance.leave();
      }
      await flushPendingSyncBeforeLogout();
      await Api.instance.logout();
      if (mounted) {
        setState(() {
          _sessions = const [];
          _bio = '';
          _favCount = 0;
          _playlistCount = 0;
        });
      }
    } catch (e) {
      _snack('${tr('Ошибка')}: $e');
    }
  }

  Future<void> _openTelegramDialog({required bool linking}) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _DesktopTelegramDialog(linking: linking),
    );
    if (ok == true && mounted) {
      unawaited(_load());
      _snack(
        linking ? tr('Telegram привязан') : tr('Вход через Telegram выполнен'),
      );
    }
  }

  Future<void> _unlinkTelegram() async {
    final ok = await showPolyConfirmDialog(
      context,
      title: tr('Отвязать Telegram?'),
      message: tr('Убедитесь, что у вас настроен другой способ входа.'),
      yesLabel: tr('Отвязать'),
      isDanger: true,
    );
    if (!ok) return;
    try {
      await Api.instance.unlink('telegram');
      await _refreshMeAndSessions();
      _snack(tr('Telegram отвязан'));
    } catch (e) {
      _snack('${tr('Ошибка')}: $e');
    }
  }

  Future<void> _unlinkGoogle() async {
    final ok = await showPolyConfirmDialog(
      context,
      title: tr('Отвязать Google?'),
      message: tr('Убедитесь, что у вас настроен другой способ входа.'),
      yesLabel: tr('Отвязать'),
      isDanger: true,
    );
    if (!ok) return;
    try {
      await Api.instance.unlink('google');
      await _refreshMeAndSessions();
      _snack(tr('Google отвязан'));
    } catch (e) {
      _snack('${tr('Ошибка')}: $e');
    }
  }

  Future<void> _openPasswordDialog(Account acc) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _DesktopPasswordDialog(hasPassword: acc.hasPassword),
    );
    if (ok == true) {
      unawaited(_refreshMeAndSessions());
      _snack(tr('Пароль обновлён'));
    }
  }

  Future<void> _openQrSecurityDialog() async {
    final res = await showDialog<String>(
      context: context,
      builder: (_) => const _DesktopQrConfirmDialog(),
    );
    if (res == 'show_qr' && mounted) {
      await showDesktopQrLoginDialog(context);
    }
  }

  Future<void> _openCredentialsDialog({required bool register}) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _DesktopCredentialsDialog(
        register: register,
        emailAvailable: _emailAuthAvailable,
      ),
    );
    if (ok == true) {
      unawaited(_load());
    }
  }

  Future<void> _renameSession(int id, String currentName) async {
    final next = await showRenameDeviceDialog(
      context,
      currentName: currentName,
      desktop: true,
    );
    if (next == null || next == currentName.trim() || !mounted) return;
    try {
      await Api.instance.renameSession(id, next);
      if (!mounted) return;
      setState(() {
        _sessions = [
          for (final s in _sessions)
            if ((s['id'] as num?)?.toInt() == id)
              {...s, 'device': next}
            else
              s,
        ];
      });
      _snack(tr('Название устройства обновлено'));
    } catch (e) {
      _snack(
        e is ApiException && e.code != 'network'
            ? e.message
            : tr('Не получилось — проверь интернет'),
      );
    }
  }

  Future<void> _revokeSession(int id) async {
    final ok = await showPolyConfirmDialog(
      context,
      title: tr('Выйти на этом устройстве?'),
      message: tr('Сессия на выбранном устройстве будет завершена.'),
      yesLabel: tr('Завершить'),
      isDanger: true,
    );
    if (!ok) return;
    try {
      await Api.instance.revokeSession(id);
      await _refreshMeAndSessions();
      _snack(tr('Сессия завершена'));
    } catch (e) {
      _snack('${tr('Ошибка')}: $e');
    }
  }

  Future<void> _openDeleteAccountDialog(Account acc) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _DesktopDeleteAccountDialog(account: acc),
    );
    if (ok == true) {
      _snack(tr('Аккаунт удалён'));
      if (mounted) setState(() => _sessions = const []);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: appLang,
      builder: (_, _, _) => ValueListenableBuilder<Account?>(
        valueListenable: Api.instance.account,
        builder: (_, acc, _) {
          if (acc == null) {
            return _buildSignedOut(context);
          }
          return _buildSignedIn(context, acc);
        },
      ),
    );
  }

  Widget _buildSignedOut(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(28),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: DesktopCascadeItem(
            index: 0,
            child: Container(
              padding: const EdgeInsets.all(28),
              decoration: DesktopTokens.panelDecoration(
                context,
                color: DesktopTokens.cardSurface(context),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 64,
                      height: 64,
                      decoration: BoxDecoration(
                        color: cs.primaryContainer,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.person_rounded,
                        size: 32,
                        color: cs.onPrimaryContainer,
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),
                  Text(
                    tr('Аккаунт Poly Music'),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.4,
                      color: cs.onSurface,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    tr(
                      'Синхронизируйте любимые треки, плейлисты, историю и профиль на всех устройствах',
                    ),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13.5,
                      height: 1.4,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 24),
                  FilledButton.icon(
                    onPressed: () => _openTelegramDialog(linking: false),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(13),
                      ),
                    ),
                    icon: const TelegramBrandIcon(size: 18),
                    label: Text(tr('Войти через Telegram')),
                  ),
                  const SizedBox(height: 10),
                  FilledButton.tonalIcon(
                    onPressed: () => showDesktopQrLoginDialog(context),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(13),
                      ),
                    ),
                    icon: const Icon(Icons.qr_code_2_rounded, size: 19),
                    label: Text(tr('Войти по QR-коду с телефона')),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () =>
                              _openCredentialsDialog(register: false),
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 13),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          child: Text(tr('Войти по логину')),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () =>
                              _openCredentialsDialog(register: true),
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 13),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          child: Text(tr('Регистрация')),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _accButton({
    required BuildContext context,
    required String label,
    required VoidCallback? onTap,
    bool primary = false,
    bool danger = false,
    bool ghost = false,
    Widget? leading,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final dangerColor = const Color(0xFFE25C5C);
    final bg = primary
        ? ink
        : danger
            ? dangerColor.withValues(alpha: isDark ? 0.08 : 0.09)
            : ghost
                ? Colors.transparent
                : (isDark
                    ? const Color(0xFF08080A)
                    : const Color(0xFF111214).withValues(alpha: 0.055));
    final fg = primary
        ? (isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE))
        : danger
            ? dangerColor
            : (ghost ? ink : ink.withValues(alpha: 0.90));
    final border = primary || ghost
        ? null
        : Border.all(
            color: danger
                ? dangerColor.withValues(alpha: 0.24)
                : (isDark
                    ? Colors.white.withValues(alpha: 0.12)
                    : const Color(0xFF111214).withValues(alpha: 0.09)),
            width: 1,
          );
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(10),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          height: 33,
          padding: EdgeInsets.symmetric(horizontal: ghost ? 10 : 14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: border,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (leading != null) ...[
                leading,
                const SizedBox(width: 7),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 12.2,
                  fontWeight: FontWeight.w600,
                  color: onTap == null ? fg.withValues(alpha: 0.45) : fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSignedIn(BuildContext context, Account acc) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final canvasBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.105);

    final uname = acc.username ?? '';
    final dname = acc.displayName ?? '';
    final displayName =
        dname.isNotEmpty ? dname : (uname.isNotEmpty ? '@$uname' : acc.title);
    final hasBanner = acc.bannerUrl != null && acc.bannerUrl!.trim().isNotEmpty;
    final tgLinked = acc.telegram != null && acc.telegram!.isNotEmpty;
    final googleLinked = acc.google;

    final subLine = [
      if (uname.isNotEmpty) '@$uname',
      if (acc.email != null && acc.email!.isNotEmpty) acc.email!,
    ].join(' · ');

    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth.isFinite ? constraints.maxWidth : 900.0;
        final compact = w < 720;
        final hPad = compact ? 22.0 : 34.0;
        final banH = hasBanner ? (compact ? 148.0 : 178.0) : 0.0;

        final actionRow = Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _accButton(
              context: context,
              label: tr('Открыть профиль'),
              primary: true,
              onTap: () => widget.nav.selectTab(DesktopNavTab.profile),
            ),
            _accButton(
              context: context,
              label: tr('Изменить'),
              onTap: () => _openEditProfile(acc),
            ),
            _accButton(
              context: context,
              label: tr('Выйти'),
              danger: true,
              onTap: _confirmLogout,
            ),
          ],
        );

        final identityBlock = Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Container(
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: canvasBg,
                shape: BoxShape.circle,
              ),
              child: AccountAvatar(account: acc, radius: compact ? 34 : 38),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    tr('АККАУНТ · POLY ID'),
                    style: TextStyle(
                      fontSize: 9.8,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1.35,
                      color: ink3,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          displayName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: compact ? 24 : 28,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.9,
                            height: 1.08,
                            color: ink,
                          ),
                        ),
                      ),
                      if (acc.tester) ...[
                        const SizedBox(width: 8),
                        const BetaBadge(size: 24),
                      ],
                    ],
                  ),
                  if (subLine.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      subLine,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.6, color: ink2),
                    ),
                  ],
                  if (_bio.isNotEmpty) ...[
                    const SizedBox(height: 5),
                    Text(
                      _bio,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.6, color: ink2),
                    ),
                  ],
                ],
              ),
            ),
          ],
        );

        return SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: 44),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Full-bleed edge-to-edge editorial hero (banner dissolves cleanly into canvas)
              DesktopCascadeItem(
                index: 0,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    if (hasBanner)
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        height: banH,
                        child: RepaintBoundary(
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              _inWidgetTest
                                  ? ColoredBox(color: canvasBg)
                                  : Image(
                                      image: artProvider(
                                        acc.bannerUrl!,
                                        size: 1200,
                                      ),
                                      fit: BoxFit.cover,
                                      alignment: const Alignment(0, -0.15),
                                      filterQuality: FilterQuality.medium,
                                      gaplessPlayback: true,
                                      errorBuilder: (_, _, _) =>
                                          ColoredBox(color: canvasBg),
                                    ),
                              DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    stops: const [0.0, 0.28, 0.72, 1.0],
                                    colors: [
                                      canvasBg.withValues(
                                        alpha: isDark ? 0.24 : 0.10,
                                      ),
                                      Colors.transparent,
                                      canvasBg.withValues(
                                        alpha: isDark ? 0.74 : 0.78,
                                      ),
                                      canvasBg,
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    Padding(
                      padding: EdgeInsets.fromLTRB(
                        hPad,
                        hasBanner ? (banH - 42) : 24,
                        hPad,
                        0,
                      ),
                      child: Container(
                        padding: const EdgeInsets.only(bottom: 20),
                        decoration: BoxDecoration(
                          border: Border(
                            bottom: BorderSide(color: hairline, width: 1),
                          ),
                        ),
                        child: compact
                            ? Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  identityBlock,
                                  const SizedBox(height: 16),
                                  actionRow,
                                ],
                              )
                            : Row(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  Expanded(child: identityBlock),
                                  const SizedBox(width: 20),
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 4),
                                    child: actionRow,
                                  ),
                                ],
                              ),
                      ),
                    ),
                  ],
                ),
              ),

              Padding(
                padding: EdgeInsets.fromLTRB(hPad, 22, hPad, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Синхронизация
                    DesktopCascadeItem(
                      index: 1,
                      child: _AccSection(
                        title: tr('Синхронизация'),
                        children: [
                          ValueListenableBuilder<DateTime?>(
                            valueListenable: lastSync,
                            builder: (_, dt, _) {
                              final syncText = dt == null
                                  ? tr('Ещё не выполнялась')
                                  : _formatSyncTime(dt);
                              return _AccRow(
                                leading: _iconBox(
                                  Icons.cloud_outlined,
                                  ink2,
                                ),
                                title: tr('Облако Poly Music'),
                                subtitle:
                                    '$_favCount ${plural(_favCount, 'трек', 'трека', 'треков', 'track', 'tracks')} · $_playlistCount ${plural(_playlistCount, 'плейлист', 'плейлиста', 'плейлистов', 'playlist', 'playlists')} · $syncText',
                                trailing: _accButton(
                                  context: context,
                                  label: tr('Синхронизировать'),
                                  onTap: _syncing ? null : _runSync,
                                  leading: _syncing
                                      ? const SizedBox(
                                          width: 14,
                                          height: 14,
                                          child: PolyLiquidLoader(
                                            strokeWidth: 2,
                                          ),
                                        )
                                      : Icon(
                                          Icons.sync_rounded,
                                          size: 14.5,
                                          color: ink2,
                                        ),
                                ),
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 22),

                    // Вход и безопасность
                    DesktopCascadeItem(
                      index: 2,
                      child: _AccSection(
                        title: tr('Вход и безопасность'),
                        children: [
                          _AccRow(
                            leading: SizedBox(
                              width: 22,
                              height: 22,
                              child: Center(
                                child: TelegramBrandIcon(
                                  size: 16,
                                  badge: false,
                                  color: ink2,
                                ),
                              ),
                            ),
                            title: 'Telegram',
                            subtitle: tgLinked
                                ? '${_formatTelegramAccount(acc.telegram!)} · ${tr('Привязан')}'
                                : tr('Не привязан'),
                            trailing: tgLinked
                                ? _accButton(
                                    context: context,
                                    label: tr('Отвязать'),
                                    ghost: true,
                                    onTap: _unlinkTelegram,
                                  )
                                : _accButton(
                                    context: context,
                                    label: tr('Привязать'),
                                    onTap: () =>
                                        _openTelegramDialog(linking: true),
                                  ),
                          ),
                          _AccRow(
                            leading: SizedBox(
                              width: 22,
                              height: 22,
                              child: const Center(
                                child: GoogleBrandIcon(size: 15.5),
                              ),
                            ),
                            title: 'Google',
                            subtitle: googleLinked
                                ? tr('Привязан')
                                : (_isDesktopNative
                                    ? tr(
                                        'Не привязан (привязка доступна в мобильной/веб-версии)',
                                      )
                                    : tr('Не привязан')),
                            trailing: googleLinked
                                ? _accButton(
                                    context: context,
                                    label: tr('Отвязать'),
                                    ghost: true,
                                    onTap: _unlinkGoogle,
                                  )
                                : null,
                          ),
                          if (acc.email != null && acc.email!.isNotEmpty)
                            _AccRow(
                              leading: _iconBox(
                                Icons.alternate_email_rounded,
                                ink2,
                              ),
                              title: tr('Электронная почта'),
                              subtitle: acc.email!,
                            ),
                          _AccRow(
                            leading: _iconBox(Icons.lock_outline_rounded, ink2),
                            title: tr('Пароль'),
                            subtitle: acc.hasPassword
                                ? tr('Пароль установлен')
                                : tr('Пароль не задан'),
                            trailing: _accButton(
                              context: context,
                              label: acc.hasPassword
                                  ? tr('Изменить')
                                  : tr('Установить'),
                              onTap: () => _openPasswordDialog(acc),
                            ),
                          ),
                          _AccRow(
                            leading: _iconBox(Icons.qr_code_2_rounded, ink2),
                            title: tr('Вход по QR-коду'),
                            subtitle: tr(
                              'Подтвердить вход на другом устройстве или открыть QR',
                            ),
                            trailing: Icon(
                              Icons.chevron_right_rounded,
                              size: 18,
                              color: ink3,
                            ),
                            onTap: _openQrSecurityDialog,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 22),

                    // Активные сессии
                    DesktopCascadeItem(
                      index: 3,
                      child: _AccSection(
                        title: tr('Активные сессии'),
                        children: [
                          if (_loadingSessions)
                            const Padding(
                              padding: EdgeInsets.all(20),
                              child: Center(child: PolyLiquidLoader()),
                            )
                          else if (_sessions.isEmpty)
                            _AccRow(
                              leading: _iconBox(Icons.devices_rounded, ink2),
                              title: tr('Текущее устройство'),
                              subtitle: _desktopSessionSubtitle,
                            )
                          else
                            for (final s in _sessions) _buildSessionRow(s),
                        ],
                      ),
                    ),
                    const SizedBox(height: 22),

                    // Опасная зона
                    DesktopCascadeItem(
                      index: 4,
                      child: _AccSection(
                        title: tr('Управление аккаунтом'),
                        children: [
                          _AccRow(
                            leading: _iconBox(
                              Icons.delete_outline_rounded,
                              const Color(0xFFE25C5C),
                            ),
                            title: tr('Удалить аккаунт'),
                            subtitle: tr(
                              'Безвозвратно удалит профиль, плейлисты и облачные данные',
                            ),
                            trailing: _accButton(
                              context: context,
                              label: tr('Удалить'),
                              danger: true,
                              onTap: () => _openDeleteAccountDialog(acc),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSessionRow(Map<String, dynamic> s) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final isCurrent = s['current'] == true;
    final isOnline = s['online'] == true;
    final sid = (s['id'] as num?)?.toInt();
    final lastMs = (s['last_seen'] as num?)?.toInt() ?? 0;
    final ip = (s['ip'] as String?) ?? '';
    final dev = (s['device'] ?? s['name'] ?? tr('Устройство')).toString();

    final subTail = <String>[
      if (isCurrent) tr('Это устройство'),
      if (!isCurrent && !isOnline && lastMs > 0) _formatSessionDate(lastMs),
      if (ip.isNotEmpty) ip,
    ].join(' · ');

    final Widget? subWidget = isOnline
        ? Row(
            children: [
              buildSessionOnlineDot(),
              const SizedBox(width: 6),
              Text(
                tr('Онлайн'),
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: kSessionOnlineColor,
                ),
              ),
              if (subTail.isNotEmpty) ...[
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    '· $subTail',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: ink2),
                  ),
                ),
              ],
            ],
          )
        : null;

    return _AccRow(
      leading: _iconBox(sessionDeviceIcon(dev), ink2),
      title: dev,
      subtitle: isOnline ? null : subTail,
      subtitleWidget: subWidget,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (sid != null)
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: tr('Переименовать'),
              onPressed: () => _renameSession(sid, dev),
              icon: Icon(Icons.edit_outlined, size: 16, color: ink2),
            ),
          if (isCurrent)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: const Color(0xFF67D994).withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                tr('Активна'),
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF67D994),
                ),
              ),
            )
          else if (sid != null)
            _accButton(
              context: context,
              label: tr('Завершить'),
              ghost: true,
              onTap: () => _revokeSession(sid),
            ),
        ],
      ),
    );
  }

  Widget _iconBox(IconData icon, Color color) {
    return SizedBox(
      width: 22,
      height: 22,
      child: Center(child: Icon(icon, size: 17.5, color: color)),
    );
  }

  String _formatTelegramAccount(Map<String, dynamic> tg) {
    final username = tg['username'];
    if (username is String && username.isNotEmpty) {
      return '@$username';
    }
    final name = tg['name'];
    if (name is String && name.isNotEmpty) {
      return name;
    }
    final id = tg['id'];
    return 'Telegram ID ${id ?? ''}';
  }

  String _formatSessionDate(int ms) {
    final dt = DateTime.fromMillisecondsSinceEpoch(ms);
    final d = dt.day.toString().padLeft(2, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final y = dt.year;
    final h = dt.hour.toString().padLeft(2, '0');
    final min = dt.minute.toString().padLeft(2, '0');
    return '$d.$m.$y $h:$min';
  }

  String _formatSyncTime(DateTime dt) {
    final diff = DateTime.now().difference(dt);
    if (diff.inSeconds < 60) return tr('Синхронизировано только что');
    if (diff.inMinutes < 60) {
      return '${tr('Синхронизировано')} ${diff.inMinutes} ${tr('мин назад')}';
    }
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '${tr('Синхронизировано в')} $hh:$mm';
  }
}

class _AccSection extends StatelessWidget {
  const _AccSection({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.105);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(
            title.toUpperCase(),
            style: TextStyle(
              fontSize: 10.2,
              fontWeight: FontWeight.w700,
              letterSpacing: 1.3,
              color: ink3,
            ),
          ),
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < children.length; i++) ...[
              if (i > 0) Divider(height: 1, thickness: 1, color: hairline),
              children[i],
            ],
          ],
        ),
      ],
    );
  }
}

class _AccRow extends StatelessWidget {
  const _AccRow({
    required this.leading,
    required this.title,
    this.subtitle,
    this.subtitleWidget,
    this.trailing,
    this.onTap,
  });

  final Widget leading;
  final String title;
  final String? subtitle;
  final Widget? subtitleWidget;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final body = Padding(
      padding: const EdgeInsets.symmetric(vertical: 13),
      child: Row(
        children: [
          leading,
          const SizedBox(width: 13),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13.4,
                    fontWeight: FontWeight.w600,
                    color: ink,
                  ),
                ),
                if (subtitleWidget != null) ...[
                  const SizedBox(height: 2),
                  subtitleWidget!,
                ] else if (subtitle != null && subtitle!.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle!,
                    style: TextStyle(fontSize: 11.8, color: ink2),
                  ),
                ],
              ],
            ),
          ),
          if (trailing != null) ...[
            const SizedBox(width: 12),
            trailing!,
          ],
        ],
      ),
    );
    if (onTap == null) return body;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        hoverColor: ink.withValues(alpha: 0.03),
        child: body,
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Desktop Account Dialogs
// ---------------------------------------------------------------------------

Widget _buildAccountDialog(
  BuildContext context, {
  required double maxWidth,
  required Widget child,
}) {
  return Theme(
    data: desktopSolidDialogTheme(context),
    child: Dialog(
      backgroundColor: DesktopTokens.dialogSurface(context),
      surfaceTintColor: Colors.transparent,
      shape: DesktopTokens.dialogShape(context),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Padding(
          padding: const EdgeInsets.all(22),
          child: child,
        ),
      ),
    ),
  );
}

class _DesktopEditProfileDialog extends StatefulWidget {
  const _DesktopEditProfileDialog({
    required this.account,
    required this.initialBio,
  });

  final Account account;
  final String initialBio;

  @override
  State<_DesktopEditProfileDialog> createState() =>
      _DesktopEditProfileDialogState();
}

class _DesktopEditProfileDialogState extends State<_DesktopEditProfileDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.account.displayName ?? '',
  );
  late final TextEditingController _username = TextEditingController(
    text: widget.account.username ?? '',
  );
  late final TextEditingController _bio = TextEditingController(
    text: widget.initialBio,
  );
  bool _saving = false;
  bool _busyMedia = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _username.dispose();
    _bio.dispose();
    super.dispose();
  }

  Future<void> _pickAvatar() async {
    if (_busyMedia) return;
    setState(() {
      _busyMedia = true;
      _error = null;
    });
    try {
      final path = await pickAndCrop(
        context,
        shape: CropShape.circle,
        aspectRatio: 1,
        maxWidth: 512,
        maxHeight: 512,
      );
      if (path != null) {
        if (!mounted) {
          await cleanupTempCropFile(path);
          return;
        }
        try {
          final bytes = await File(path).readAsBytes();
          await Api.instance.uploadAvatar(bytes);
        } finally {
          await cleanupTempCropFile(path);
        }
      }
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busyMedia = false);
    }
  }

  Future<void> _pickBanner() async {
    if (_busyMedia) return;
    setState(() {
      _busyMedia = true;
      _error = null;
    });
    try {
      final path = await pickAndCrop(
        context,
        shape: CropShape.rect,
        aspectRatio: 3,
        maxWidth: 1024,
        maxHeight: 1024,
      );
      if (path != null) {
        if (!mounted) {
          await cleanupTempCropFile(path);
          return;
        }
        try {
          final bytes = await File(path).readAsBytes();
          await Api.instance.uploadBanner(bytes);
        } finally {
          await cleanupTempCropFile(path);
        }
      }
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busyMedia = false);
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    final epoch = Api.instance.sessionGeneration;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final dname = _name.text.trim();
      final uname = _username.text.trim();
      await Api.instance.updateProfile(
        displayName: dname,
        username: uname.isNotEmpty ? uname : null,
      );
      if (epoch != Api.instance.sessionGeneration) return;
      await setSetting(key: 'profile_bio_v1', value: _bio.text.trim());
      if (!_inWidgetTest && epoch == Api.instance.sessionGeneration) {
        unawaited(syncNow());
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return _buildAccountDialog(
      context,
      maxWidth: 480,
      child: ValueListenableBuilder<Account?>(
            valueListenable: Api.instance.account,
            builder: (_, acc, _) {
              final cur = acc ?? widget.account;
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.edit_rounded, size: 20),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          tr('Редактировать профиль'),
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      IconButton(
                        onPressed: () => Navigator.of(context).pop(),
                        icon: const Icon(Icons.close_rounded, size: 20),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      AccountAvatar(account: cur, radius: 27),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            FilledButton.tonalIcon(
                              onPressed: _busyMedia ? null : _pickAvatar,
                              icon: const Icon(
                                Icons.photo_camera_rounded,
                                size: 16,
                              ),
                              label: Text(tr('Сменить аватар')),
                            ),
                            if (cur.avatarUrl != null &&
                                cur.avatarUrl!.isNotEmpty)
                              TextButton(
                                onPressed: _busyMedia
                                    ? null
                                    : () async {
                                        setState(() {
                                          _busyMedia = true;
                                          _error = null;
                                        });
                                        try {
                                          await Api.instance.removeAvatar();
                                        } on ApiException catch (e) {
                                          if (mounted) {
                                            setState(() => _error = e.message);
                                          }
                                        } catch (e) {
                                          if (mounted) {
                                            setState(() => _error = '$e');
                                          }
                                        } finally {
                                          if (mounted) {
                                            setState(() => _busyMedia = false);
                                          }
                                        }
                                      },
                                child: Text(tr('Удалить')),
                              ),
                            FilledButton.tonalIcon(
                              onPressed: _busyMedia ? null : _pickBanner,
                              icon: const Icon(Icons.panorama_rounded, size: 16),
                              label: Text(tr('Баннер')),
                            ),
                            if (cur.bannerUrl != null &&
                                cur.bannerUrl!.isNotEmpty)
                              TextButton(
                                onPressed: _busyMedia
                                    ? null
                                    : () async {
                                        setState(() {
                                          _busyMedia = true;
                                          _error = null;
                                        });
                                        try {
                                          await Api.instance.removeBanner();
                                        } on ApiException catch (e) {
                                          if (mounted) {
                                            setState(() => _error = e.message);
                                          }
                                        } catch (e) {
                                          if (mounted) {
                                            setState(() => _error = '$e');
                                          }
                                        } finally {
                                          if (mounted) {
                                            setState(() => _busyMedia = false);
                                          }
                                        }
                                      },
                                child: Text(tr('Убрать баннер')),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: _name,
                    decoration: InputDecoration(
                      labelText: tr('Отображаемое имя'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _username,
                    decoration: InputDecoration(
                      labelText: tr('Короткое имя (@handle)'),
                      prefixText: '@',
                      border: const OutlineInputBorder(),
                      isDense: true,
                      suffixIcon: CountryFlagSuffixButton(controller: _username),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _bio,
                    maxLines: 3,
                    maxLength: 160,
                    decoration: InputDecoration(
                      labelText: tr('О себе'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      _error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                        fontSize: 12.5,
                      ),
                    ),
                  ],
                  const SizedBox(height: 14),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: Text(tr('Отмена')),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed: _saving ? null : _save,
                        child: Text(
                          _saving ? tr('Сохранение...') : tr('Сохранить'),
                        ),
                      ),
                    ],
                  ),
                ],
              );
            },
          ),
    );
  }
}

class _DesktopTelegramDialog extends StatefulWidget {
  const _DesktopTelegramDialog({required this.linking});

  final bool linking;

  @override
  State<_DesktopTelegramDialog> createState() => _DesktopTelegramDialogState();
}

class _DesktopTelegramDialogState extends State<_DesktopTelegramDialog> {
  TgAttempt? _attempt;
  String? _error;
  Timer? _pollTimer;
  bool _starting = true;
  bool _inFlight = false;
  bool _closed = false;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void dispose() {
    _cancelPolling();
    super.dispose();
  }

  void _cancelPolling() {
    _closed = true;
    _attempt?.cancel();
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  Future<void> _start() async {
    if (_inWidgetTest) {
      setState(() => _starting = false);
      return;
    }
    try {
      final a = await Api.instance.telegramStart(
        _desktopDeviceName,
        link: widget.linking,
      );
      if (!mounted || _closed) {
        a.cancel();
        return;
      }
      if (!Api.isValidTelegramAuthUrl(a.link)) {
        a.cancel();
        throw ApiException('bad_link');
      }
      setState(() {
        _attempt = a;
        _starting = false;
      });
      try {
        await launchUrl(
          Uri.parse(a.link),
          mode: LaunchMode.externalApplication,
        );
      } catch (_) {
        // Non-fatal: user can still open the link via the retry button.
      }
      if (!mounted || _closed) {
        a.cancel();
        return;
      }
      _pollTimer?.cancel();
      _pollTimer = Timer.periodic(const Duration(seconds: 2), (t) async {
        if (!mounted || _closed) {
          _attempt?.cancel();
          t.cancel();
          return;
        }
        if (_inFlight) return;
        final att = _attempt;
        if (att == null) return;
        _inFlight = true;
        try {
          final status = await Api.instance.telegramPoll(
            att,
            isCancelled: () => _closed || !mounted,
          );
          if (!mounted || _closed || status == 'cancelled') {
            t.cancel();
            return;
          }
          if (status == 'pending') return;
          t.cancel();
          _pollTimer = null;
          if (status == 'ok') {
            _closed = true;
            Navigator.of(context).pop(true);
          } else {
            setState(() {
              _error = switch (status) {
                'denied' => tr('Вход отклонён в Telegram'),
                'expired' => tr('Срок действия запроса истёк'),
                'telegram_taken' =>
                  tr('Этот Telegram уже привязан к другому аккаунту'),
                _ => tr('Не удалось завершить вход через Telegram'),
              };
            });
          }
        } catch (e) {
          if (!mounted || _closed) {
            t.cancel();
            return;
          }
          if (e is ApiException && e.code != 'network') {
            t.cancel();
            _pollTimer = null;
            setState(() => _error = e.message);
          }
        } finally {
          _inFlight = false;
        }
      });
    } on ApiException catch (e) {
      if (mounted && !_closed) {
        setState(() {
          _error = e.message;
          _starting = false;
        });
      }
    } catch (e) {
      if (mounted && !_closed) {
        setState(() {
          _error = '$e';
          _starting = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return PopScope(
      onPopInvokedWithResult: (_, _) => _cancelPolling(),
      child: _buildAccountDialog(
        context,
        maxWidth: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const TelegramBrandIcon(size: 20),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    widget.linking
                        ? tr('Привязка Telegram')
                        : tr('Вход через Telegram'),
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                IconButton(
                  onPressed: () {
                    _cancelPolling();
                    Navigator.of(context).pop();
                  },
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ],
            ),
            const SizedBox(height: 16),
            if (_starting)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 28),
                child: Center(child: PolyLiquidLoader()),
              )
            else if (_error != null)
              Text(
                _error!,
                style: TextStyle(color: cs.error),
              )
            else ...[
              Text(
                tr(
                  'Подтвердите запрос в боте Telegram и сверьте код подтверждения:',
                ),
                style: TextStyle(
                  fontSize: 13.5,
                  color: cs.onSurfaceVariant,
                ),
              ),
              if (_attempt != null) ...[
                if (_attempt!.confirm.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    decoration: BoxDecoration(
                      color: cs.onSurface.withValues(alpha: isDark ? 0.06 : 0.05),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: cs.onSurface.withValues(alpha: 0.10),
                      ),
                    ),
                    alignment: Alignment.center,
                    child: Text(
                      _attempt!.confirm,
                      style: TextStyle(
                        fontSize: 26,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 6,
                        color: cs.onSurface,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                FilledButton.tonalIcon(
                  onPressed: () {
                    final link = _attempt?.link ?? '';
                    if (!Api.isValidTelegramAuthUrl(link)) return;
                    unawaited(
                      launchUrl(
                        Uri.parse(link),
                        mode: LaunchMode.externalApplication,
                      ).catchError((_) => false),
                    );
                  },
                  icon: const Icon(Icons.open_in_new_rounded, size: 17),
                  label: Text(tr('Открыть Telegram ещё раз')),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _DesktopPasswordDialog extends StatefulWidget {
  const _DesktopPasswordDialog({required this.hasPassword});

  final bool hasPassword;

  @override
  State<_DesktopPasswordDialog> createState() => _DesktopPasswordDialogState();
}

class _DesktopPasswordDialogState extends State<_DesktopPasswordDialog> {
  final TextEditingController _oldCtrl = TextEditingController();
  final TextEditingController _newCtrl = TextEditingController();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _oldCtrl.dispose();
    _newCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    if (_newCtrl.text.length < 8) {
      setState(() => _error = tr('Минимум 8 символов'));
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await Api.instance.setPassword(
        widget.hasPassword ? _oldCtrl.text : null,
        _newCtrl.text,
      );
      if (mounted) Navigator.of(context).pop(true);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return _buildAccountDialog(
      context,
      maxWidth: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
              Text(
                widget.hasPassword ? tr('Сменить пароль') : tr('Задать пароль'),
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 14),
              if (widget.hasPassword) ...[
                TextField(
                  controller: _oldCtrl,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: tr('Текущий пароль'),
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 12),
              ],
              TextField(
                controller: _newCtrl,
                obscureText: true,
                onSubmitted: (_) => _submit(),
                decoration: InputDecoration(
                  labelText: tr('Новый пароль'),
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: TextStyle(color: cs.error, fontSize: 12.5),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(tr('Отмена')),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _saving ? null : _submit,
                    child: Text(tr('Сохранить')),
                  ),
                ],
              ),
            ],
          ),
    );
  }
}

class _DesktopQrConfirmDialog extends StatefulWidget {
  const _DesktopQrConfirmDialog();

  @override
  State<_DesktopQrConfirmDialog> createState() =>
      _DesktopQrConfirmDialogState();
}

class _DesktopQrConfirmDialogState extends State<_DesktopQrConfirmDialog> {
  final TextEditingController _tokenCtrl = TextEditingController();
  final TextEditingController _codeCtrl = TextEditingController();
  Map<String, dynamic>? _peeked;
  bool _busy = false;
  String? _error;
  String? _status;

  @override
  void dispose() {
    _tokenCtrl.dispose();
    _codeCtrl.dispose();
    super.dispose();
  }

  String _extractToken(String raw) {
    final t = raw.trim();
    if (t.length >= 7 && t.substring(0, 7).toUpperCase() == 'POLYQR:') {
      return t.substring(7).trim();
    }
    final idx = t.indexOf('token=');
    if (idx != -1) {
      final rawTok = t.substring(idx + 6).split('&').first;
      try {
        return Uri.decodeComponent(rawTok).trim();
      } catch (_) {
        return rawTok.trim();
      }
    }
    return t;
  }

  Future<void> _deny() async {
    if (_busy) return;
    final token = _extractToken(_tokenCtrl.text);
    if (token.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await Api.instance.qrDeny(token);
      if (mounted) {
        setState(() {
          _peeked = null;
          _status = tr('Вход отклонён');
        });
      }
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _peek() async {
    final token = _extractToken(_tokenCtrl.text);
    if (token.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
      _status = null;
    });
    try {
      final info = await Api.instance.qrPeek(token);
      if (mounted) setState(() => _peeked = info);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirm() async {
    final token = _extractToken(_tokenCtrl.text);
    final code = _codeCtrl.text.trim();
    if (token.isEmpty || code.length < 4) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await Api.instance.qrConfirm(token, code);
      if (mounted) {
        setState(() {
          _status = tr('Вход подтверждён');
          _peeked = null;
        });
      }
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final okColor = isDark ? DesktopTokens.ok : const Color(0xFF198754);
    return _buildAccountDialog(
      context,
      maxWidth: 460,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
              Row(
                children: [
                  const Icon(Icons.qr_code_2_rounded, size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      tr('Вход по QR-коду'),
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                tr('Вставьте ссылку или токен с другого устройства, чтобы подтвердить вход, либо откройте QR-код для входа.'),
                style: TextStyle(
                  fontSize: 12.5,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _tokenCtrl,
                      decoration: InputDecoration(
                        labelText: tr('QR-токен или ссылка'),
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonal(
                    onPressed: _busy ? null : _peek,
                    child: Text(tr('Проверить')),
                  ),
                ],
              ),
              if (_peeked != null) ...[
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: cs.onSurface.withValues(alpha: isDark ? 0.05 : 0.04),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: cs.onSurface.withValues(alpha: 0.10),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        '${tr('Устройство')}: ${_peeked!['device'] ?? 'Desktop'}',
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 10),
                      TextField(
                        controller: _codeCtrl,
                        keyboardType: TextInputType.number,
                        inputFormatters: [
                          FilteringTextInputFormatter.digitsOnly,
                          LengthLimitingTextInputFormatter(4),
                        ],
                        decoration: InputDecoration(
                          labelText: tr('4-значный код с экрана'),
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          TextButton(
                            onPressed: _busy ? null : _deny,
                            child: Text(tr('Отклонить')),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            onPressed: _busy ? null : _confirm,
                            child: Text(tr('Подтвердить')),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  style: TextStyle(color: cs.error, fontSize: 12.5),
                ),
              ],
              if (_status != null) ...[
                const SizedBox(height: 10),
                Text(
                  _status!,
                  style: TextStyle(color: okColor, fontSize: 13),
                ),
              ],
              const SizedBox(height: 14),
              Divider(color: cs.onSurface.withValues(alpha: 0.10)),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: () => Navigator.of(context).pop('show_qr'),
                icon: const Icon(Icons.qr_code_rounded, size: 18),
                label: Text(tr('Показать QR-код для входа')),
              ),
            ],
          ),
    );
  }
}

class _DesktopCredentialsDialog extends StatefulWidget {
  const _DesktopCredentialsDialog({
    required this.register,
    required this.emailAvailable,
  });

  final bool register;
  final bool emailAvailable;

  @override
  State<_DesktopCredentialsDialog> createState() =>
      _DesktopCredentialsDialogState();
}

class _DesktopCredentialsDialogState extends State<_DesktopCredentialsDialog> {
  final TextEditingController _handle = TextEditingController();
  final TextEditingController _pass = TextEditingController();
  final TextEditingController _name = TextEditingController();
  final TextEditingController _code = TextEditingController();
  late bool _register = widget.register;
  bool _emailMode = false;
  bool _codeSent = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _handle.dispose();
    _pass.dispose();
    _name.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final h = _handle.text.trim();
    if (h.isEmpty) return;
    if (!_emailMode) {
      final p = _pass.text;
      if (p.isEmpty) return;
      if (_register && p.length < 8) {
        setState(() => _error = tr('Минимум 8 символов'));
        return;
      }
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_emailMode) {
        if (!_codeSent) {
          await Api.instance.emailStart(h, 'login');
          if (mounted) setState(() => _codeSent = true);
          return;
        }
        await Api.instance.emailVerify(
          h,
          _code.text.trim(),
          _desktopDeviceName,
        );
        if (mounted) Navigator.of(context).pop(true);
        return;
      }

      final p = _pass.text;
      final handle = (_register || h.startsWith('@'))
          ? h.replaceFirst(RegExp(r'^@+'), '')
          : h;
      if (handle.isEmpty) return;
      if (_register) {
        final dname = _name.text.trim();
        await Api.instance.register(
          handle,
          p,
          _desktopDeviceName,
          displayName: dname.isNotEmpty ? dname : null,
        );
      } else {
        await Api.instance.login(handle, p, _desktopDeviceName);
      }
      if (mounted) Navigator.of(context).pop(true);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return _buildAccountDialog(
      context,
      maxWidth: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _emailMode
                          ? tr('Вход по почте')
                          : (_register ? tr('Регистрация') : tr('Вход в аккаунт')),
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              if (_register && !_emailMode) ...[
                TextField(
                  controller: _name,
                  decoration: InputDecoration(
                    labelText: tr('Имя (необязательно)'),
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 12),
              ],
              TextField(
                controller: _handle,
                decoration: InputDecoration(
                  labelText: _emailMode
                      ? tr('Электронная почта')
                      : (_register
                          ? tr('Логин (@handle)')
                          : tr('Логин или email')),
                  border: const OutlineInputBorder(),
                  isDense: true,
                  suffixIcon: (_register && !_emailMode)
                      ? CountryFlagSuffixButton(controller: _handle)
                      : null,
                ),
              ),
              const SizedBox(height: 12),
              if (_emailMode) ...[
                if (_codeSent)
                  TextField(
                    controller: _code,
                    onSubmitted: (_) => _submit(),
                    decoration: InputDecoration(
                      labelText: tr('Код из письма'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
              ] else
                TextField(
                  controller: _pass,
                  obscureText: true,
                  onSubmitted: (_) => _submit(),
                  decoration: InputDecoration(
                    labelText: tr('Пароль'),
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                    fontSize: 12.5,
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (!_emailMode)
                        TextButton(
                          onPressed: () => setState(() {
                            _register = !_register;
                            _error = null;
                          }),
                          child: Text(
                            _register
                                ? tr('Уже есть аккаунт')
                                : tr('Создать аккаунт'),
                          ),
                        ),
                      if (widget.emailAvailable)
                        TextButton(
                          onPressed: () => setState(() {
                            _emailMode = !_emailMode;
                            _codeSent = false;
                            _error = null;
                          }),
                          child: Text(
                            _emailMode ? tr('По паролю') : tr('По почте'),
                          ),
                        ),
                    ],
                  ),
                  FilledButton(
                    onPressed: _busy ? null : _submit,
                    child: Text(
                      _emailMode
                          ? (_codeSent ? tr('Войти') : tr('Отправить код'))
                          : (_register ? tr('Создать') : tr('Войти')),
                    ),
                  ),
                ],
              ),
            ],
          ),
    );
  }
}

class _DesktopDeleteAccountDialog extends StatefulWidget {
  const _DesktopDeleteAccountDialog({required this.account});

  final Account account;

  @override
  State<_DesktopDeleteAccountDialog> createState() =>
      _DesktopDeleteAccountDialogState();
}

class _DesktopDeleteAccountDialogState
    extends State<_DesktopDeleteAccountDialog> {
  final TextEditingController _pass = TextEditingController();
  final TextEditingController _code = TextEditingController();
  bool _codeSent = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _pass.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _sendCode() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await Api.instance.deleteStart();
      if (mounted) setState(() => _codeSent = true);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (Together.instance.active) {
        await Together.instance.leave();
      }
      await Api.instance.deleteAccount(
        password: widget.account.hasPassword ? _pass.text : null,
        code: !widget.account.hasPassword &&
                widget.account.email != null &&
                widget.account.email!.isNotEmpty
            ? _code.text.trim()
            : null,
      );
      await forgetSyncState();
      if (mounted) Navigator.of(context).pop(true);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final needsPass = widget.account.hasPassword;
    final needsEmailCode = !needsPass &&
        widget.account.email != null &&
        widget.account.email!.isNotEmpty;

    return _buildAccountDialog(
      context,
      maxWidth: 440,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
              Text(
                tr('Удалить аккаунт?'),
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: cs.error,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                tr('Все данные, плейлисты и облачная синхронизация будут удалены безвозвратно.'),
                style: TextStyle(
                  fontSize: 13,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              if (needsPass)
                TextField(
                  controller: _pass,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: tr('Текущий пароль'),
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                )
              else if (needsEmailCode) ...[
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _code,
                        decoration: InputDecoration(
                          labelText: tr('Код из письма'),
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.tonal(
                      onPressed: _busy ? null : _sendCode,
                      child: Text(
                        _codeSent ? tr('Повторить') : tr('Отправить'),
                      ),
                    ),
                  ],
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: TextStyle(color: cs.error, fontSize: 12.5),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(tr('Отмена')),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _busy ? null : _delete,
                    style: FilledButton.styleFrom(
                      backgroundColor: cs.error,
                      foregroundColor: cs.onError,
                    ),
                    child: Text(tr('Удалить навсегда')),
                  ),
                ],
              ),
            ],
          ),
    );
  }
}

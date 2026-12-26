import 'dart:async';

import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:url_launcher/url_launcher.dart';

import 'api.dart';
import 'avatar.dart';
import 'brand_icons.dart';
import 'confirm_dialog.dart';
import 'country_flag_picker.dart';
import 'crop_page.dart' show changeAvatar;
import 'i18n.dart';
import 'poly_minimal_icons.dart';
import 'poly_settings_controls.dart' show PolySettingsButton;
import 'profile_theme_source_card.dart';
import 'qr_login_page.dart';
import 'settings_page.dart' show SettingsGroup, SettingsIcon, settingsDivider;
import 'sync.dart';
import 'theme.dart' show isFlowSurfacePreset;
import 'together.dart' show Together;

class AccountPage extends StatefulWidget {
  const AccountPage({super.key});

  @override
  State<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends State<AccountPage> {
  late Future<Map<String, dynamic>> me = Api.instance.refreshMe(refresh: true);
  bool _syncing = false;
  /// The e-mail row stays hidden while e-mail sign-in is off (no mail server yet).
  static const _showEmail = false;

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    Api.instance.account.addListener(_changed);
  }

  @override
  void dispose() {
    Api.instance.account.removeListener(_changed);
    super.dispose();
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _refresh() async {
    try {
      final r = await Api.instance.refreshMe(refresh: true);
      if (mounted) setState(() => me = Future.value(r));
    } on ApiException catch (e) {
      _snack(e.message);
    }
  }

  String _telegramSub(Account acc) {
    final tg = acc.telegram;
    if (tg == null) return tr('не привязан');
    final u = (tg['username'] as String?)?.trim();
    if (u != null && u.isNotEmpty) return u.startsWith('@') ? u : '@$u';
    final n = (tg['name'] as String?)?.trim();
    if (n != null && n.isNotEmpty) {
      return (n.startsWith('@') || n.contains(' ')) ? n : '@$n';
    }
    return tr('привязан');
  }

  Future<void> _editProfile() async {
    final acc = Api.instance.account.value;
    if (acc == null) return;
    final res = await showDialog<(String, String)>(
      context: context,
      builder: (_) => _AccountEditProfileDialog(
        initialName: acc.displayName ?? '',
        initialUser: acc.username ?? '',
      ),
    );
    if (res == null || !mounted) return;
    final (displayName, username) = res;
    try {
      await Api.instance.updateProfile(
        displayName: displayName.isEmpty ? null : displayName,
        username: username.isEmpty ? null : username,
      );
      await _refresh();
    } on ApiException catch (e) {
      _snack(e.message);
    }
  }

  Future<void> _linkEmail() async {
    try {
      final m = await Api.instance.authMethods();
      if (m['email'] != true) {
        _snack(tr('Привязка почты пока недоступна. Gmail-адрес привяжется сам, если привязать Google'));
        return;
      }
    } catch (_) {}
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _LinkEmailDialog(onSnack: _snack),
    );
    if (ok == true && mounted) await _refresh();
  }

  Future<void> _unlinkEmail() async {
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Отвязать почту?'),
      message: tr('Ты больше не сможешь входить по этой почте.'),
    )) {
      return;
    }
    try {
      await Api.instance.unlink('email');
      await _refresh();
    } on ApiException catch (e) {
      _snack(e.message);
    }
  }

  Future<void> _linkTelegram() async {
    TgAttempt? attempt;
    Timer? timer;
    var starting = false;
    var closed = false;
    var inFlight = false;

    void stopPolling() {
      closed = true;
      attempt?.cancel();
      timer?.cancel();
      timer = null;
    }

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => PopScope(
        canPop: true,
        onPopInvokedWithResult: (_, _) => stopPolling(),
        child: StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            scrollable: true,
            title: Text(tr('Привязать Telegram')),
            content: Column(mainAxisSize: MainAxisSize.min, children: [
              if (attempt == null)
                FilledButton.icon(
                  onPressed: starting
                      ? null
                      : () async {
                          setDialogState(() => starting = true);
                          try {
                            final a = await Api.instance.telegramStart('Android', link: true);
                            if (closed || !ctx.mounted) {
                              a.cancel();
                              return;
                            }
                            if (!Api.isValidTelegramAuthUrl(a.link)) {
                              a.cancel();
                              throw ApiException('bad_link');
                            }
                            final launched = await launchUrl(
                              Uri.parse(a.link),
                              mode: LaunchMode.externalApplication,
                            );
                            if (closed || !ctx.mounted) {
                              a.cancel();
                              return;
                            }
                            if (!launched) {
                              a.cancel();
                              _snack(tr('Не удалось открыть Telegram'));
                              return;
                            }
                            setDialogState(() => attempt = a);
                            timer?.cancel();
                            timer = Timer.periodic(const Duration(seconds: 2), (t) async {
                              if (closed || !mounted || !ctx.mounted) {
                                a.cancel();
                                t.cancel();
                                return;
                              }
                              if (inFlight) return;
                              inFlight = true;
                              try {
                                final status = await Api.instance.telegramPoll(
                                  a,
                                  isCancelled: () => closed || !mounted || !ctx.mounted,
                                );
                                if (closed || !mounted || !ctx.mounted || status == 'cancelled') {
                                  t.cancel();
                                  return;
                                }
                                if (status == 'pending') return;
                                stopPolling();
                                Navigator.pop(ctx, status == 'ok');
                                if (status == 'denied') {
                                  _snack(tr('Вход отменён'));
                                } else if (status == 'expired') {
                                  _snack(tr('Время вышло, попробуй ещё раз'));
                                } else if (status == 'telegram_taken') {
                                  _snack(tr('Этот Telegram уже привязан к другому аккаунту'));
                                }
                              } catch (_) {
                              } finally {
                                inFlight = false;
                              }
                            });
                          } on ApiException catch (e) {
                            _snack(e.message);
                          } catch (_) {
                            _snack(tr('Не удалось открыть Telegram'));
                          } finally {
                            if (!closed && ctx.mounted) {
                              setDialogState(() => starting = false);
                            }
                          }
                        },
                  icon: starting
                      ? const SizedBox(width: 18, height: 18, child: PolyLiquidLoader(strokeWidth: 2))
                      : const TelegramBrandIcon(size: 18, badge: false),
                  label: Text(tr('Открыть Telegram')),
                  style: FilledButton.styleFrom(shape: const StadiumBorder()),
                )
              else ...[
                Text(
                  attempt!.confirm,
                  style: Theme.of(ctx).textTheme.displaySmall?.copyWith(fontWeight: FontWeight.w800, letterSpacing: 8),
                ),
                const SizedBox(height: 12),
                Text(tr('Нажми в боте „Да“, если там тот же код'), style: Theme.of(ctx).textTheme.bodySmall),
                const SizedBox(height: 16),
                const PolyLiquidLoader(),
              ],
            ]),
            actions: [
              TextButton(
                onPressed: () {
                  stopPolling();
                  Navigator.pop(ctx, false);
                },
                child: Text(tr('Отмена')),
              ),
            ],
          ),
        ),
      ),
    ).whenComplete(stopPolling);
    if (ok == true && mounted) await _refresh();
  }

  Future<void> _unlinkTelegram() async {
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Отвязать Telegram?'),
      message: tr('Ты больше не сможешь входить через Telegram.'),
    )) {
      return;
    }
    try {
      await Api.instance.unlink('telegram');
      await _refresh();
    } on ApiException catch (e) {
      _snack(e.message);
    }
  }

  Future<void> _linkGoogle() async {
    try {
      final m = await Api.instance.authMethods();
      final client = m['google'];
      if (client is! String) {
        _snack(tr('Вход через Google пока недоступен'));
        return;
      }
      await Api.instance.googleLink(client);
      await _refresh();
    } on ApiException catch (e) {
      if (e.code != 'google_cancelled') _snack(e.message);
    }
  }

  Future<void> _unlinkGoogle() async {
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Отвязать Google?'),
      message: tr('Ты больше не сможешь входить через Google.'),
    )) {
      return;
    }
    try {
      await Api.instance.unlink('google');
      await _refresh();
    } on ApiException catch (e) {
      _snack(e.message);
    }
  }

  Future<void> _setPassword() async {
    final acc = Api.instance.account.value;
    if (acc == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _SetPasswordDialog(
        hasPassword: acc.hasPassword,
        onSnack: _snack,
      ),
    );
    if (ok == true && mounted) await _refresh();
  }

  Future<void> _syncNow() async {
    if (_syncing) return;
    setState(() => _syncing = true);
    try {
      await syncNow();
      _snack(tr('Готово'));
    } catch (e) {
      _snack(e.toString());
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _renameSession(int id, String currentName) async {
    final next = await showRenameDeviceDialog(
      context,
      currentName: currentName,
      desktop: false,
    );
    if (next == null || next == currentName.trim() || !mounted) return;
    try {
      await Api.instance.renameSession(id, next);
      await _refresh();
      _snack(tr('Название устройства обновлено'));
    } on ApiException catch (e) {
      _snack(e.message);
    }
  }

  Future<void> _revokeSession(int id) async {
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Выйти на этом устройстве?'),
      message: tr('Сессия на выбранном устройстве будет завершена.'),
    )) {
      return;
    }
    try {
      await Api.instance.revokeSession(id);
      await _refresh();
    } on ApiException catch (e) {
      _snack(e.message);
    }
  }

  Future<void> _logout() async {
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Выйти из аккаунта?'),
      message: tr('Локальные данные этого аккаунта на устройстве будут очищены — при следующем входе они снова загрузятся из облака.'),
    )) {
      return;
    }
    await flushPendingSyncBeforeLogout();
    await Api.instance.logout();
    if (mounted) Navigator.of(context).popUntil((r) => r.isFirst);
  }

  Future<void> _deleteAccount() async {
    final acc = Api.instance.account.value;
    if (acc == null) return;

    String? password;
    String? code;

    if (acc.hasPassword) {
      final res = await showDialog<String>(
        context: context,
        builder: (_) => const _DeleteAccountPasswordDialog(),
      );
      if (res == null || !mounted) return;
      password = res;
    } else if (acc.email != null) {
      final res = await showDialog<String>(
        context: context,
        builder: (_) => _DeleteAccountEmailDialog(onSnack: _snack),
      );
      if (res == null || !mounted) return;
      code = res;
    } else {
      if (!await showPolyConfirmDialog(
        context,
        title: tr('Удалить аккаунт?'),
        message: tr('Все данные будут удалены безвозвратно.'),
      )) {
        return;
      }
      if (!mounted) return;
    }

    try {
      if (Together.instance.active) {
        try {
          await Together.instance.leave();
        } catch (_) {}
      }
      await Api.instance.deleteAccount(password: password, code: code);
      await forgetSyncState();
      if (mounted) Navigator.of(context).popUntil((r) => r.isFirst);
    } on ApiException catch (e) {
      _snack(e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flow = isFlowSurfacePreset();
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final bg = flow ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE)) : null;
    final mq = MediaQuery.of(context);
    final w = mq.size.width;
    final tsFactor = mq.textScaler.scale(1.0);
    final narrow = w < 395 || tsFactor > 1.1;
    final stackSync = w < 420 || tsFactor > 1.12;
    final acc = Api.instance.account.value ?? Account(const {'id': 0});
    final pillBtn = FilledButton.styleFrom(
      visualDensity: VisualDensity.compact,
      shape: const StadiumBorder(),
      padding: EdgeInsets.symmetric(horizontal: narrow ? 10 : 14, vertical: 6),
    );
    final textBtn = TextButton.styleFrom(
      visualDensity: narrow ? VisualDensity.compact : VisualDensity.standard,
      padding: EdgeInsets.symmetric(horizontal: narrow ? 8 : 12),
    );

    Widget actionPill(String label, VoidCallback onTap, {bool primary = false, bool subtleText = false}) {
      if (flow) {
        return PolySettingsButton(
          label: label,
          primary: primary,
          height: 31,
          onPressed: onTap,
        );
      }
      if (subtleText) {
        return TextButton(style: textBtn, onPressed: onTap, child: Text(label));
      }
      return FilledButton.tonal(style: pillBtn, onPressed: onTap, child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis));
    }

    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        title: Text(tr('Аккаунт')),
      ),
      body: RefreshIndicator(
        onRefresh: _refresh,
        child: FutureBuilder<Map<String, dynamic>>(
          future: me,
          builder: (context, snap) {
            if (snap.connectionState == ConnectionState.waiting && !snap.hasData) {
              return const Center(child: PolyLiquidLoader());
            }
            final data = snap.data ?? {};
            final sessions = (data['sessions'] as List<dynamic>?) ?? [];

            final list = ListTileTheme(
              data: flow
                  ? const ListTileThemeData(
                      contentPadding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                      horizontalTitleGap: 12,
                      minLeadingWidth: 22,
                    )
                  : (narrow
                      ? const ListTileThemeData(
                          contentPadding: EdgeInsets.symmetric(horizontal: 12),
                          horizontalTitleGap: 10,
                          minLeadingWidth: 20,
                        )
                      : const ListTileThemeData(contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 2))),
              child: ListView(
                padding: EdgeInsets.fromLTRB(narrow ? 12 : 16, 0, narrow ? 12 : 16, 32),
                children: [
                  // 1. Header card
                  SettingsGroup(
                    title: tr('Профиль'),
                    rows: [
                      ListTile(
                        tileColor: Colors.transparent,
                        contentPadding: EdgeInsets.symmetric(horizontal: flow ? 4 : (narrow ? 12 : 16), vertical: 8),
                        leading: AccountAvatar(account: acc, radius: narrow ? 22 : 28, onTap: () => changeAvatar(context)),
                        title: AccountName(account: acc, style: Theme.of(context).textTheme.titleLarge),
                        subtitle: (acc.username != null || acc.email != null)
                            ? Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (acc.username != null && acc.username!.isNotEmpty)
                                    Text('@${acc.username}', maxLines: 1, overflow: TextOverflow.ellipsis),
                                  if (acc.email != null && acc.email!.isNotEmpty)
                                    Text(acc.email!, maxLines: 1, overflow: TextOverflow.ellipsis),
                                ],
                              )
                            : null,
                        trailing: flow
                            ? PolySettingsButton(
                                label: tr('Изменить'),
                                height: 31,
                                onPressed: _editProfile,
                              )
                            : IconButton.filledTonal(
                                icon: const Icon(Icons.edit_rounded, size: 20),
                                onPressed: _editProfile,
                              ),
                      ),
                    ],
                  ),

                  // 2. Ways to sign in
                  SettingsGroup(
                    title: tr('Способы входа'),
                    rows: [
                      if (_showEmail) ...[
                        ListTile(
                          tileColor: Colors.transparent,
                          leading: const SettingsIcon(Icons.email_rounded),
                          title: Text(tr('Почта')),
                          subtitle: Text(acc.email ?? tr('не привязана'), maxLines: 1, overflow: TextOverflow.ellipsis),
                          trailing: acc.email == null
                              ? actionPill(tr('Привязать'), _linkEmail)
                              : actionPill(tr('Отвязать'), _unlinkEmail, subtleText: true),
                        ),
                        settingsDivider(cs),
                      ],
                      ListTile(
                        tileColor: Colors.transparent,
                        leading: const SettingsBrandIcon(
                          child: TelegramBrandIcon(size: 22),
                        ),
                        title: Text(tr('Telegram')),
                        subtitle: Text(_telegramSub(acc), maxLines: 1, overflow: TextOverflow.ellipsis),
                        trailing: acc.telegram == null
                            ? actionPill(tr('Привязать'), _linkTelegram)
                            : actionPill(tr('Отвязать'), _unlinkTelegram, subtleText: true),
                      ),
                      settingsDivider(cs),
                      ListTile(
                        tileColor: Colors.transparent,
                        leading: const SettingsBrandIcon(
                          child: GoogleBrandIcon(size: 20),
                        ),
                        title: const Text('Google'),
                        subtitle: Text(acc.google ? tr('привязан') : tr('не привязан')),
                        trailing: acc.google
                            ? actionPill(tr('Отвязать'), _unlinkGoogle, subtleText: true)
                            : actionPill(tr('Привязать'), _linkGoogle),
                      ),
                      settingsDivider(cs),
                      ListTile(
                        tileColor: Colors.transparent,
                        leading: const SettingsIcon(Icons.lock_rounded),
                        title: Text(tr('Пароль')),
                        subtitle: Text(acc.hasPassword ? tr('Задан') : tr('Не задан')),
                        trailing: actionPill(acc.hasPassword ? tr('Сменить') : tr('Задать'), _setPassword),
                      ),
                      settingsDivider(cs),
                      ListTile(
                        tileColor: Colors.transparent,
                        leading: const SettingsIcon(Icons.qr_code_scanner_rounded),
                        title: Text(tr('Вход по QR')),
                        subtitle: Text(tr('Отсканировать QR-код на другом устройстве')),
                        trailing: flow
                            ? PolyMinimalIcon(PolyIconKind.chevronRight, size: 16, color: cs.onSurfaceVariant)
                            : Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(builder: (_) => const QrLoginPage()),
                        ),
                      ),
                    ],
                  ),

                  // 3. Sync
                  SettingsGroup(
                    title: tr('Синхронизация'),
                    rows: [
                      ValueListenableBuilder<DateTime?>(
                        valueListenable: lastSync,
                        builder: (context, dt, _) {
                          String label;
                          if (dt == null) {
                            label = tr('Ещё не было');
                          } else {
                            final h = dt.hour.toString().padLeft(2, '0');
                            final m = dt.minute.toString().padLeft(2, '0');
                            label = tr('Последняя: {t}').replaceAll('{t}', '$h:$m');
                          }
                          final actionBtn = _syncing
                              ? const SizedBox(width: 20, height: 20, child: PolyLiquidLoader(strokeWidth: 2))
                              : actionPill(tr('Синхронизировать сейчас'), _syncNow, primary: true);
                          if (stackSync) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                ListTile(
                                  tileColor: Colors.transparent,
                                  leading: const SettingsIcon(Icons.sync_rounded),
                                  title: Text(label),
                                ),
                                Padding(
                                  padding: EdgeInsets.fromLTRB(flow ? 4 : (narrow ? 12 : 16), 0, flow ? 4 : (narrow ? 12 : 16), 12),
                                  child: Align(alignment: Alignment.centerLeft, child: actionBtn),
                                ),
                              ],
                            );
                          }
                          return ListTile(
                            tileColor: Colors.transparent,
                            leading: const SettingsIcon(Icons.sync_rounded),
                            title: Text(label),
                            trailing: actionBtn,
                          );
                        },
                      ),
                    ],
                  ),

                  // 4. Devices
                  if (sessions.isNotEmpty)
                    SettingsGroup(
                      title: tr('Устройства'),
                      rows: [
                        for (var i = 0; i < sessions.length; i++) ...[
                          if (i > 0) settingsDivider(cs),
                          Builder(builder: (context) {
                            final s = sessions[i] as Map;
                            final sid = (s['id'] as num?)?.toInt();
                            final isCurrent = s['current'] == true;
                            final isOnline = s['online'] == true;
                            final dev = (s['device'] as String? ?? '').trim();
                            final displayDev = dev.isEmpty ? tr('Устройство') : dev;
                            final ip = (s['ip'] as String? ?? '').trim();

                            Widget? sub;
                            if (isOnline) {
                              sub = Row(
                                children: [
                                  buildSessionOnlineDot(),
                                  const SizedBox(width: 5),
                                  Text(
                                    tr('Онлайн'),
                                    style: const TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      color: kSessionOnlineColor,
                                    ),
                                  ),
                                  if (!isCurrent && ip.isNotEmpty) ...[
                                    const SizedBox(width: 5),
                                    Flexible(
                                      child: Text(
                                        '· $ip',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ],
                                ],
                              );
                            } else if (!isCurrent) {
                              final off = formatSessionOfflineStatus(s['last_seen']);
                              sub = Text(
                                ip.isNotEmpty ? '$off · $ip' : off,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              );
                            }

                            return ListTile(
                              tileColor: Colors.transparent,
                              leading: SettingsIcon(sessionDeviceIcon(displayDev)),
                              title: Text(displayDev, maxLines: 1, overflow: TextOverflow.ellipsis),
                              subtitle: sub,
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (sid != null)
                                    IconButton(
                                      visualDensity: VisualDensity.compact,
                                      constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                                      padding: const EdgeInsets.all(4),
                                      icon: const Icon(Icons.edit_rounded, size: 19),
                                      tooltip: tr('Переименовать'),
                                      onPressed: () => _renameSession(sid, displayDev),
                                    ),
                                  if (isCurrent)
                                    Container(
                                      padding: EdgeInsets.symmetric(horizontal: narrow ? 8 : 11, vertical: 5),
                                      decoration: ShapeDecoration(
                                        color: flow ? ink.withValues(alpha: isDark ? 0.08 : 0.06) : cs.secondaryContainer,
                                        shape: StadiumBorder(
                                          side: flow
                                              ? BorderSide(color: ink.withValues(alpha: 0.14), width: 1)
                                              : BorderSide.none,
                                        ),
                                      ),
                                      child: Text(
                                        tr('Это устройство'),
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w600,
                                          color: flow ? ink : cs.onSecondaryContainer,
                                        ),
                                      ),
                                    )
                                  else if (sid != null)
                                    IconButton(
                                      visualDensity: VisualDensity.compact,
                                      icon: const Icon(Icons.logout_rounded),
                                      tooltip: tr('Выйти на этом устройстве'),
                                      onPressed: () => _revokeSession(sid),
                                    ),
                                ],
                              ),
                            );
                          }),
                        ],
                      ],
                    ),

                  const SizedBox(height: 24),
                  // 5. Bottom actions
                  OutlinedButton(
                    onPressed: _logout,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: flow ? ink : null,
                      side: flow ? BorderSide(color: ink.withValues(alpha: 0.18), width: 1) : null,
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                    child: Text(tr('Выйти из аккаунта')),
                  ),
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed: _deleteAccount,
                    style: TextButton.styleFrom(
                      foregroundColor: flow ? const Color(0xFFE5484D) : cs.error,
                    ),
                    child: Text(tr('Удалить аккаунт')),
                  ),
                ],
              ),
            );

            if (w >= 680) {
              return Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 680), child: list),
              );
            }
            return list;
          },
        ),
      ),
    );
  }
}


class _AccountEditProfileDialog extends StatefulWidget {
  const _AccountEditProfileDialog({
    required this.initialName,
    required this.initialUser,
  });

  final String initialName;
  final String initialUser;

  @override
  State<_AccountEditProfileDialog> createState() =>
      _AccountEditProfileDialogState();
}

class _AccountEditProfileDialogState extends State<_AccountEditProfileDialog> {
  late final TextEditingController _nameCtrl =
      TextEditingController(text: widget.initialName);
  late final TextEditingController _userCtrl =
      TextEditingController(text: widget.initialUser);

  @override
  void dispose() {
    _nameCtrl.dispose();
    _userCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: Text(tr('Редактировать профиль')),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        TextField(
          controller: _nameCtrl,
          decoration: InputDecoration(
            labelText: tr('Имя'),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _userCtrl,
          decoration: InputDecoration(
            labelText: tr('Имя пользователя'),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
            suffixIcon: CountryFlagSuffixButton(controller: _userCtrl),
          ),
        ),
      ]),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('Отмена')),
        ),
        FilledButton(
          onPressed: () =>
              Navigator.pop(context, (_nameCtrl.text.trim(), _userCtrl.text.trim())),
          child: Text(tr('Сохранить')),
        ),
      ],
    );
  }
}

class _LinkEmailDialog extends StatefulWidget {
  const _LinkEmailDialog({required this.onSnack});

  final ValueChanged<String> onSnack;

  @override
  State<_LinkEmailDialog> createState() => _LinkEmailDialogState();
}

class _LinkEmailDialogState extends State<_LinkEmailDialog> {
  final _emailCtrl = TextEditingController();
  final _codeCtrl = TextEditingController();
  bool _codeSent = false;
  bool _busy = false;
  int _cooldown = 0;
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    _emailCtrl.dispose();
    _codeCtrl.dispose();
    super.dispose();
  }

  Future<void> _sendCode() async {
    if (_busy || _cooldown > 0) return;
    final email = _emailCtrl.text.trim();
    if (email.isEmpty) return;
    setState(() => _busy = true);
    try {
      await Api.instance.linkEmailStart(email);
      if (!mounted) return;
      setState(() {
        _codeSent = true;
        _cooldown = 60;
      });
      _timer?.cancel();
      _timer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (!mounted) {
          t.cancel();
          return;
        }
        setState(() {
          if (_cooldown > 0) _cooldown--;
          if (_cooldown == 0) t.cancel();
        });
      });
    } on ApiException catch (e) {
      widget.onSnack(e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _verifyCode() async {
    if (_busy) return;
    final email = _emailCtrl.text.trim();
    final code = _codeCtrl.text.trim();
    if (email.isEmpty || code.isEmpty) return;
    setState(() => _busy = true);
    try {
      await Api.instance.linkEmailVerify(email, code);
      if (mounted) Navigator.pop(context, true);
    } on ApiException catch (e) {
      widget.onSnack(e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final sendLabel = _cooldown > 0
        ? '$_cooldown ${tr('с')}'
        : (_codeSent ? tr('Отправить ещё раз') : tr('Получить код'));
    return AlertDialog(
      scrollable: true,
      title: Text(tr('Привязать почту')),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        TextField(
          controller: _emailCtrl,
          decoration: InputDecoration(
            labelText: tr('Почта'),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
          ),
          keyboardType: TextInputType.emailAddress,
        ),
        const SizedBox(height: 12),
        FilledButton.tonal(
          onPressed: (_busy || _cooldown > 0) ? null : _sendCode,
          style: FilledButton.styleFrom(shape: const StadiumBorder()),
          child: _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: PolyLiquidLoader(strokeWidth: 2),
                )
              : Text(sendLabel),
        ),
        if (_codeSent) ...[
          const SizedBox(height: 12),
          TextField(
            controller: _codeCtrl,
            decoration: InputDecoration(
              labelText: tr('Код'),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
            ),
            keyboardType: TextInputType.number,
            autofocus: true,
            maxLength: 6,
          ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: _busy ? null : _verifyCode,
            style: FilledButton.styleFrom(shape: const StadiumBorder()),
            child: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: PolyLiquidLoader(strokeWidth: 2),
                  )
                : Text(tr('Подтвердить')),
          ),
        ],
      ]),
      actions: [
        TextButton(
          onPressed: () {
            _timer?.cancel();
            Navigator.pop(context, false);
          },
          child: Text(tr('Отмена')),
        ),
      ],
    );
  }
}

class _SetPasswordDialog extends StatefulWidget {
  const _SetPasswordDialog({
    required this.hasPassword,
    required this.onSnack,
  });

  final bool hasPassword;
  final ValueChanged<String> onSnack;

  @override
  State<_SetPasswordDialog> createState() => _SetPasswordDialogState();
}

class _SetPasswordDialogState extends State<_SetPasswordDialog> {
  final _oldCtrl = TextEditingController();
  final _newCtrl = TextEditingController();
  final _new2Ctrl = TextEditingController();
  bool _showOld = false;
  bool _showNew = false;
  bool _showNew2 = false;
  bool _busy = false;

  @override
  void dispose() {
    _oldCtrl.dispose();
    _newCtrl.dispose();
    _new2Ctrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final newPass = _newCtrl.text;
    final newPass2 = _new2Ctrl.text;
    if (newPass.isEmpty || newPass2.isEmpty) return;
    if (newPass != newPass2) {
      widget.onSnack(tr('Пароли не совпадают'));
      return;
    }
    setState(() => _busy = true);
    try {
      await Api.instance.setPassword(widget.hasPassword ? _oldCtrl.text : null, newPass);
      if (mounted) Navigator.pop(context, true);
    } on ApiException catch (e) {
      widget.onSnack(e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: Text(widget.hasPassword ? tr('Сменить пароль') : tr('Задать пароль')),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        if (widget.hasPassword) ...[
          TextField(
            controller: _oldCtrl,
            decoration: InputDecoration(
              labelText: tr('Старый пароль'),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
              suffixIcon: IconButton(
                icon: Icon(_showOld ? Icons.visibility_rounded : Icons.visibility_off_rounded),
                onPressed: () => setState(() => _showOld = !_showOld),
              ),
            ),
            obscureText: !_showOld,
          ),
          const SizedBox(height: 12),
        ],
        TextField(
          controller: _newCtrl,
          decoration: InputDecoration(
            labelText: tr('Новый пароль'),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
            suffixIcon: IconButton(
              icon: Icon(_showNew ? Icons.visibility_rounded : Icons.visibility_off_rounded),
              onPressed: () => setState(() => _showNew = !_showNew),
            ),
          ),
          obscureText: !_showNew,
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _new2Ctrl,
          decoration: InputDecoration(
            labelText: tr('Повторить пароль'),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
            suffixIcon: IconButton(
              icon: Icon(_showNew2 ? Icons.visibility_rounded : Icons.visibility_off_rounded),
              onPressed: () => setState(() => _showNew2 = !_showNew2),
            ),
          ),
          obscureText: !_showNew2,
        ),
      ]),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(tr('Отмена')),
        ),
        FilledButton(
          onPressed: _busy ? null : _submit,
          child: _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: PolyLiquidLoader(strokeWidth: 2),
                )
              : Text(tr('Сохранить')),
        ),
      ],
    );
  }
}

class _DeleteAccountPasswordDialog extends StatefulWidget {
  const _DeleteAccountPasswordDialog();

  @override
  State<_DeleteAccountPasswordDialog> createState() =>
      _DeleteAccountPasswordDialogState();
}

class _DeleteAccountPasswordDialogState
    extends State<_DeleteAccountPasswordDialog> {
  final _passCtrl = TextEditingController();
  bool _showPass = false;

  @override
  void dispose() {
    _passCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      scrollable: true,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(28),
        side: BorderSide(color: cs.error.withValues(alpha: 0.30)),
      ),
      title: Text(tr('Удалить аккаунт?')),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        Text(tr('Все данные будут удалены безвозвратно.')),
        const SizedBox(height: 12),
        TextField(
          controller: _passCtrl,
          decoration: InputDecoration(
            labelText: tr('Пароль'),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
            suffixIcon: IconButton(
              icon: Icon(_showPass ? Icons.visibility_rounded : Icons.visibility_off_rounded),
              onPressed: () => setState(() => _showPass = !_showPass),
            ),
          ),
          obscureText: !_showPass,
        ),
      ]),
      actions: [
        TextButton(
          style: TextButton.styleFrom(shape: const StadiumBorder()),
          onPressed: () => Navigator.pop(context),
          child: Text(tr('Нет')),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: cs.error,
            foregroundColor: cs.onError,
            shape: const StadiumBorder(),
          ),
          onPressed: () => Navigator.pop(context, _passCtrl.text),
          child: Text(tr('Да')),
        ),
      ],
    );
  }
}

class _DeleteAccountEmailDialog extends StatefulWidget {
  const _DeleteAccountEmailDialog({required this.onSnack});

  final ValueChanged<String> onSnack;

  @override
  State<_DeleteAccountEmailDialog> createState() =>
      _DeleteAccountEmailDialogState();
}

class _DeleteAccountEmailDialogState extends State<_DeleteAccountEmailDialog> {
  final _codeCtrl = TextEditingController();
  bool _codeSent = false;
  bool _busy = false;
  int _cooldown = 0;
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    _codeCtrl.dispose();
    super.dispose();
  }

  Future<void> _sendCode() async {
    if (_busy || _cooldown > 0) return;
    setState(() => _busy = true);
    try {
      await Api.instance.deleteStart();
      if (!mounted) return;
      setState(() {
        _codeSent = true;
        _cooldown = 60;
      });
      _timer?.cancel();
      _timer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (!mounted) {
          t.cancel();
          return;
        }
        setState(() {
          if (_cooldown > 0) _cooldown--;
          if (_cooldown == 0) t.cancel();
        });
      });
    } on ApiException catch (e) {
      widget.onSnack(e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sendLabel = _cooldown > 0
        ? '$_cooldown ${tr('с')}'
        : (_codeSent ? tr('Отправить ещё раз') : tr('Получить код'));
    return AlertDialog(
      scrollable: true,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(28),
        side: BorderSide(color: cs.error.withValues(alpha: 0.30)),
      ),
      title: Text(tr('Удалить аккаунт?')),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        Text(tr('Все данные будут удалены безвозвратно.')),
        const SizedBox(height: 12),
        FilledButton.tonal(
          onPressed: (_busy || _cooldown > 0) ? null : _sendCode,
          style: FilledButton.styleFrom(shape: const StadiumBorder()),
          child: _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: PolyLiquidLoader(strokeWidth: 2),
                )
              : Text(sendLabel),
        ),
        if (_codeSent) ...[
          const SizedBox(height: 12),
          TextField(
            controller: _codeCtrl,
            decoration: InputDecoration(
              labelText: tr('Код'),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
            ),
            keyboardType: TextInputType.number,
            autofocus: true,
            maxLength: 6,
          ),
        ],
      ]),
      actions: [
        TextButton(
          style: TextButton.styleFrom(shape: const StadiumBorder()),
          onPressed: () {
            _timer?.cancel();
            Navigator.pop(context);
          },
          child: Text(tr('Нет')),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: cs.error,
            foregroundColor: cs.onError,
            shape: const StadiumBorder(),
          ),
          onPressed: _codeSent ? () => Navigator.pop(context, _codeCtrl.text.trim()) : null,
          child: Text(tr('Да')),
        ),
      ],
    );
  }
}

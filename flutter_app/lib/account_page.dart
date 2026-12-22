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
    final nameCtrl = TextEditingController(text: acc.displayName ?? '');
    final userCtrl = TextEditingController(text: acc.username ?? '');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(tr('Редактировать профиль')),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
            controller: nameCtrl,
            decoration: InputDecoration(
              labelText: tr('Имя'),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: userCtrl,
            decoration: InputDecoration(
              labelText: tr('Имя пользователя'),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
              suffixIcon: CountryFlagSuffixButton(controller: userCtrl),
            ),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr('Сохранить')),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await Api.instance.updateProfile(
        displayName: nameCtrl.text.trim().isEmpty ? null : nameCtrl.text.trim(),
        username: userCtrl.text.trim().isEmpty ? null : userCtrl.text.trim(),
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
    final emailCtrl = TextEditingController();
    final codeCtrl = TextEditingController();
    var codeSent = false;
    var busy = false;
    var cooldown = 0;
    Timer? timer;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          scrollable: true,
          title: Text(tr('Привязать почту')),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(
              controller: emailCtrl,
              decoration: InputDecoration(
                labelText: tr('Почта'),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
              ),
              keyboardType: TextInputType.emailAddress,
            ),
            const SizedBox(height: 12),
            FilledButton.tonal(
              onPressed: busy
                  ? null
                  : () async {
                      final email = emailCtrl.text.trim();
                      if (email.isEmpty) return;
                      setDialogState(() => busy = true);
                      try {
                        await Api.instance.linkEmailStart(email);
                        setDialogState(() {
                          codeSent = true;
                          cooldown = 60;
                        });
                        timer?.cancel();
                        timer = Timer.periodic(const Duration(seconds: 1), (t) {
                          if (!mounted) {
                            t.cancel();
                            return;
                          }
                          setDialogState(() {
                            if (cooldown > 0) cooldown--;
                            if (cooldown == 0) t.cancel();
                          });
                        });
                      } on ApiException catch (e) {
                        _snack(e.message);
                      } finally {
                        setDialogState(() => busy = false);
                      }
                    },
              style: FilledButton.styleFrom(shape: const StadiumBorder()),
              child: busy
                  ? const SizedBox(width: 18, height: 18, child: PolyLiquidLoader(strokeWidth: 2))
                  : Text(tr('Получить код')),
            ),
            if (codeSent) ...[
              const SizedBox(height: 12),
              TextField(
                controller: codeCtrl,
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
                onPressed: busy
                    ? null
                    : () async {
                        final email = emailCtrl.text.trim();
                        final code = codeCtrl.text.trim();
                        if (email.isEmpty || code.isEmpty) return;
                        setDialogState(() => busy = true);
                        try {
                          await Api.instance.linkEmailVerify(email, code);
                          if (ctx.mounted) Navigator.pop(ctx, true);
                        } on ApiException catch (e) {
                          _snack(e.message);
                        } finally {
                          if (ctx.mounted) setDialogState(() => busy = false);
                        }
                      },
                style: FilledButton.styleFrom(shape: const StadiumBorder()),
                child: busy
                    ? const SizedBox(width: 18, height: 18, child: PolyLiquidLoader(strokeWidth: 2))
                    : Text(tr('Подтвердить')),
              ),
            ],
          ]),
          actions: [
            TextButton(
              onPressed: () {
                timer?.cancel();
                Navigator.pop(ctx, false);
              },
              child: Text(tr('Отмена')),
            ),
          ],
        ),
      ),
    );
    timer?.cancel();
    if (ok == true) await _refresh();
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

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          scrollable: true,
          title: Text(tr('Привязать Telegram')),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            if (attempt == null)
              FilledButton.icon(
                onPressed: () async {
                  try {
                    final a = await Api.instance.telegramStart('Android', link: true);
                    if (!ctx.mounted) return;
                    setDialogState(() => attempt = a);
                    await launchUrl(Uri.parse(a.link), mode: LaunchMode.externalApplication);
                    if (!ctx.mounted) return;
                    timer?.cancel();
                    timer = Timer.periodic(const Duration(seconds: 2), (_) async {
                      try {
                        final status = await Api.instance.telegramPoll(a);
                        if (status == 'pending') return;
                        timer?.cancel();
                        if (!ctx.mounted) return;
                        Navigator.pop(ctx, status == 'ok');
                      } catch (_) {}
                    });
                  } on ApiException catch (e) {
                    _snack(e.message);
                  }
                },
                icon: const TelegramBrandIcon(size: 18, badge: false),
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
                timer?.cancel();
                Navigator.pop(ctx, false);
              },
              child: Text(tr('Отмена')),
            ),
          ],
        ),
      ),
    );
    timer?.cancel();
    if (ok == true) await _refresh();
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
    final oldCtrl = TextEditingController();
    final newCtrl = TextEditingController();
    final new2Ctrl = TextEditingController();
    var showOld = false;
    var showNew = false;
    var showNew2 = false;
    var busy = false;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          scrollable: true,
          title: Text(acc.hasPassword ? tr('Сменить пароль') : tr('Задать пароль')),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            if (acc.hasPassword)
              TextField(
                controller: oldCtrl,
                decoration: InputDecoration(
                  labelText: tr('Старый пароль'),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
                  suffixIcon: IconButton(
                    icon: Icon(showOld ? Icons.visibility_rounded : Icons.visibility_off_rounded),
                    onPressed: () => setDialogState(() => showOld = !showOld),
                  ),
                ),
                obscureText: !showOld,
              ),
            if (acc.hasPassword) const SizedBox(height: 12),
            TextField(
              controller: newCtrl,
              decoration: InputDecoration(
                labelText: tr('Новый пароль'),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
                suffixIcon: IconButton(
                  icon: Icon(showNew ? Icons.visibility_rounded : Icons.visibility_off_rounded),
                  onPressed: () => setDialogState(() => showNew = !showNew),
                ),
              ),
              obscureText: !showNew,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: new2Ctrl,
              decoration: InputDecoration(
                labelText: tr('Повторить пароль'),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
                suffixIcon: IconButton(
                  icon: Icon(showNew2 ? Icons.visibility_rounded : Icons.visibility_off_rounded),
                  onPressed: () => setDialogState(() => showNew2 = !showNew2),
                ),
              ),
              obscureText: !showNew2,
            ),
          ]),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('Отмена')),
            ),
            FilledButton(
              onPressed: busy
                  ? null
                  : () async {
                      final newPass = newCtrl.text;
                      final newPass2 = new2Ctrl.text;
                      if (newPass.isEmpty || newPass2.isEmpty) return;
                      if (newPass != newPass2) {
                        _snack(tr('Пароли не совпадают'));
                        return;
                      }
                      setDialogState(() => busy = true);
                      try {
                        await Api.instance.setPassword(acc.hasPassword ? oldCtrl.text : null, newPass);
                        if (ctx.mounted) Navigator.pop(ctx, true);
                      } on ApiException catch (e) {
                        _snack(e.message);
                      } finally {
                        if (ctx.mounted) setDialogState(() => busy = false);
                      }
                    },
              child: busy
                  ? const SizedBox(width: 18, height: 18, child: PolyLiquidLoader(strokeWidth: 2))
                  : Text(tr('Сохранить')),
            ),
          ]),
      ),
    );
    if (ok == true) await _refresh();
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
      final passCtrl = TextEditingController();
      var showPass = false;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          final cs = Theme.of(ctx).colorScheme;
          return StatefulBuilder(
            builder: (ctx, setDialogState) => AlertDialog(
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
                  controller: passCtrl,
                  decoration: InputDecoration(
                    labelText: tr('Пароль'),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
                    suffixIcon: IconButton(
                      icon: Icon(showPass ? Icons.visibility_rounded : Icons.visibility_off_rounded),
                      onPressed: () => setDialogState(() => showPass = !showPass),
                    ),
                  ),
                  obscureText: !showPass,
                ),
              ]),
              actions: [
                TextButton(
                  style: TextButton.styleFrom(shape: const StadiumBorder()),
                  onPressed: () => Navigator.pop(ctx, false),
                  child: Text(tr('Нет')),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: cs.error,
                    foregroundColor: cs.onError,
                    shape: const StadiumBorder(),
                  ),
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text(tr('Да')),
                ),
              ],
            ),
          );
        },
      );
      if (ok != true) return;
      password = passCtrl.text;
    } else if (acc.email != null) {
      final codeCtrl = TextEditingController();
      var codeSent = false;
      var busy = false;
      var cooldown = 0;
      Timer? timer;

      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          final cs = Theme.of(ctx).colorScheme;
          return StatefulBuilder(
            builder: (ctx, setDialogState) => AlertDialog(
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
                  onPressed: busy
                      ? null
                      : () async {
                          setDialogState(() => busy = true);
                          try {
                            await Api.instance.deleteStart();
                            setDialogState(() {
                              codeSent = true;
                              cooldown = 60;
                            });
                            timer?.cancel();
                            timer = Timer.periodic(const Duration(seconds: 1), (t) {
                              if (!mounted) {
                                t.cancel();
                                return;
                              }
                              setDialogState(() {
                                if (cooldown > 0) cooldown--;
                                if (cooldown == 0) t.cancel();
                              });
                            });
                          } on ApiException catch (e) {
                            _snack(e.message);
                          } finally {
                            setDialogState(() => busy = false);
                          }
                        },
                  style: FilledButton.styleFrom(shape: const StadiumBorder()),
                  child: busy
                      ? const SizedBox(width: 18, height: 18, child: PolyLiquidLoader(strokeWidth: 2))
                      : Text(tr('Получить код')),
                ),
                if (codeSent) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: codeCtrl,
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
                    timer?.cancel();
                    Navigator.pop(ctx, false);
                  },
                  child: Text(tr('Нет')),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: cs.error,
                    foregroundColor: cs.onError,
                    shape: const StadiumBorder(),
                  ),
                  onPressed: codeSent ? () => Navigator.pop(ctx, true) : null,
                  child: Text(tr('Да')),
                ),
              ],
            ),
          );
        },
      );
      timer?.cancel();
      if (ok != true) return;
      code = codeCtrl.text.trim();
    } else {
      if (!await showPolyConfirmDialog(
        context,
        title: tr('Удалить аккаунт?'),
        message: tr('Все данные будут удалены безвозвратно.'),
      )) {
        return;
      }
    }

    try {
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

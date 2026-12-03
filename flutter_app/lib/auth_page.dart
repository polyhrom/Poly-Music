import 'dart:async';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'api.dart';
import 'brand_icons.dart';
import 'country_flag_picker.dart';
import 'desktop/desktop_qr_login_dialog.dart';
import 'i18n.dart';

class AuthPage extends StatefulWidget {
  const AuthPage({super.key});

  @override
  State<AuthPage> createState() => _AuthPageState();
}

class _AuthPageState extends State<AuthPage> {
  // Telegram
  Timer? _tgTimer;
  bool _tgBusy = false;

  // Method: 0 = email, 1 = login. E-mail only when the server can send mail.
  int _method = 1;
  bool _mail = false;
  String? _googleClient; // the server's Google web client id, null = no Google sign-in
  bool _googleBusy = false;

  // Email login
  final _emailCtrl = TextEditingController();
  final _emailCodeCtrl = TextEditingController();
  bool _emailBusy = false;
  bool _emailCodeSent = false;
  int _emailCooldown = 0;
  Timer? _emailTimer;

  // Login / Register
  int _loginTab = 0; // 0 = login, 1 = register
  final _loginCtrl = TextEditingController();
  final _loginPassCtrl = TextEditingController();
  final _regUserCtrl = TextEditingController();
  final _regPassCtrl = TextEditingController();
  final _regPass2Ctrl = TextEditingController();
  bool _loginBusy = false;
  bool _regBusy = false;

  // Reset password
  bool _showReset = false;
  final _resetEmailCtrl = TextEditingController();
  final _resetCodeCtrl = TextEditingController();
  final _resetPassCtrl = TextEditingController();
  bool _resetBusy = false;
  bool _resetCodeSent = false;
  int _resetCooldown = 0;
  Timer? _resetTimer;

  // Password visibility
  bool _showPass = false;
  bool _showRegPass = false;
  bool _showRegPass2 = false;
  bool _showResetPass = false;

  String get _deviceName {
    if (kIsWeb) return 'Web';
    return switch (defaultTargetPlatform) {
      TargetPlatform.windows => 'Windows',
      TargetPlatform.macOS => 'macOS',
      TargetPlatform.linux => 'Linux',
      TargetPlatform.iOS => 'iOS',
      _ => 'Android',
    };
  }

  bool get _supportsGoogleSignIn =>
      kIsWeb ||
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.macOS;

  Future<void> _googleLogin() async {
    if (!_supportsGoogleSignIn) return;
    setState(() => _googleBusy = true);
    try {
      await Api.instance.googleSignIn(_googleClient!, _deviceName);
    } on ApiException catch (e) {
      if (mounted && e.code != 'google_cancelled') {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
      }
    } finally {
      if (mounted) setState(() => _googleBusy = false);
    }
  }

  @override
  void initState() {
    super.initState();
    Api.instance.authMethods().then((m) {
      if (!mounted) return;
      setState(() {
        _mail = m['email'] == true;
        _googleClient = m['google'] is String ? m['google'] as String : null;
      });
    }).catchError((_) {});
  }

  @override
  void dispose() {
    _tgTimer?.cancel();
    _emailTimer?.cancel();
    _resetTimer?.cancel();
    _emailCtrl.dispose();
    _emailCodeCtrl.dispose();
    _loginCtrl.dispose();
    _loginPassCtrl.dispose();
    _regUserCtrl.dispose();
    _regPassCtrl.dispose();
    _regPass2Ctrl.dispose();
    _resetEmailCtrl.dispose();
    _resetCodeCtrl.dispose();
    _resetPassCtrl.dispose();
    super.dispose();
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _telegramLogin() async {
    if (_tgBusy) return;
    setState(() => _tgBusy = true);
    try {
      final attempt = await Api.instance.telegramStart(_deviceName);
      if (!mounted) return;
      await launchUrl(Uri.parse(attempt.link), mode: LaunchMode.externalApplication);
      if (!mounted) return;
      _showTgDialog(attempt);
    } on ApiException catch (e) {
      _snack(e.message);
    } catch (_) {
      _snack(tr('Что-то пошло не так — попробуй ещё раз'));
    } finally {
      if (mounted) setState(() => _tgBusy = false);
    }
  }

  void _showTgDialog(TgAttempt attempt) {
    _tgTimer?.cancel();
    _tgTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      try {
        final status = await Api.instance.telegramPoll(attempt);
        if (status == 'pending') return;
        _tgTimer?.cancel();
        if (!mounted) return;
        Navigator.of(context, rootNavigator: true).pop();
        if (status == 'ok') {
          // app switches itself
        } else if (status == 'denied') {
          _snack(tr('Вход отменён'));
        } else if (status == 'expired') {
          _snack(tr('Время вышло, попробуй ещё раз'));
        } else if (status == 'telegram_taken') {
          _snack(tr('Этот Telegram уже привязан к другому аккаунту'));
        } else if (status == 'too_many_accounts') {
          _snack(tr('С этого интернета уже создано много аккаунтов. Войди в свой или попробуй позже'));
        }
      } catch (_) {
        // ignore poll errors
      }
    });

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          scrollable: true,
          title: Text(tr('Код подтверждения')),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                attempt.confirm,
                style: Theme.of(ctx).textTheme.displaySmall?.copyWith(fontWeight: FontWeight.w800, letterSpacing: 8),
              ),
            ),
            const SizedBox(height: 12),
            Text(tr('Нажми в боте „Да“, если там тот же код'), textAlign: TextAlign.center, style: Theme.of(ctx).textTheme.bodySmall),
            const SizedBox(height: 16),
            const CircularProgressIndicator(),
          ]),
          actions: [
            TextButton(
              onPressed: () {
                _tgTimer?.cancel();
                Navigator.of(ctx).pop();
              },
              child: Text(tr('Отмена')),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _emailStart() async {
    if (_emailBusy) return;
    final email = _emailCtrl.text.trim();
    if (email.isEmpty) return;
    setState(() => _emailBusy = true);
    try {
      await Api.instance.emailStart(email, 'login');
      if (!mounted) return;
      setState(() {
        _emailCodeSent = true;
        _emailCooldown = 60;
      });
      _emailTimer?.cancel();
      _emailTimer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (!mounted) {
          t.cancel();
          return;
        }
        setState(() {
          if (_emailCooldown > 0) _emailCooldown--;
          if (_emailCooldown == 0) t.cancel();
        });
      });
    } on ApiException catch (e) {
      _snack(e.message);
    } catch (_) {
      _snack(tr('Что-то пошло не так — попробуй ещё раз'));
    } finally {
      if (mounted) setState(() => _emailBusy = false);
    }
  }

  Future<void> _emailVerify() async {
    if (_emailBusy) return;
    final email = _emailCtrl.text.trim();
    final code = _emailCodeCtrl.text.trim();
    if (email.isEmpty || code.isEmpty) return;
    setState(() => _emailBusy = true);
    try {
      await Api.instance.emailVerify(email, code, _deviceName);
      // app switches itself
    } on ApiException catch (e) {
      _snack(e.message);
    } catch (_) {
      _snack(tr('Что-то пошло не так — попробуй ещё раз'));
    } finally {
      if (mounted) setState(() => _emailBusy = false);
    }
  }

  Future<void> _login() async {
    if (_loginBusy) return;
    var login = _loginCtrl.text.trim();
    if (login.startsWith('@')) {
      login = login.replaceFirst(RegExp(r'^@+'), '');
    }
    final pass = _loginPassCtrl.text;
    if (login.isEmpty || pass.isEmpty) return;
    setState(() => _loginBusy = true);
    try {
      await Api.instance.login(login, pass, _deviceName);
    } on ApiException catch (e) {
      _snack(e.message);
    } catch (_) {
      _snack(tr('Что-то пошло не так — попробуй ещё раз'));
    } finally {
      if (mounted) setState(() => _loginBusy = false);
    }
  }

  Future<void> _register() async {
    if (_regBusy) return;
    final user = _regUserCtrl.text.trim().replaceFirst(RegExp(r'^@+'), '');
    final pass = _regPassCtrl.text;
    final pass2 = _regPass2Ctrl.text;
    if (user.isEmpty || pass.isEmpty || pass2.isEmpty) return;
    if (pass != pass2) {
      _snack(tr('Пароли не совпадают'));
      return;
    }
    setState(() => _regBusy = true);
    try {
      await Api.instance.register(user, pass, _deviceName);
    } on ApiException catch (e) {
      _snack(e.message);
    } catch (_) {
      _snack(tr('Что-то пошло не так — попробуй ещё раз'));
    } finally {
      if (mounted) setState(() => _regBusy = false);
    }
  }

  Future<void> _resetStart() async {
    if (_resetBusy) return;
    final email = _resetEmailCtrl.text.trim();
    if (email.isEmpty) return;
    setState(() => _resetBusy = true);
    try {
      await Api.instance.emailStart(email, 'reset');
      if (!mounted) return;
      setState(() {
        _resetCodeSent = true;
        _resetCooldown = 60;
      });
      _resetTimer?.cancel();
      _resetTimer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (!mounted) {
          t.cancel();
          return;
        }
        setState(() {
          if (_resetCooldown > 0) _resetCooldown--;
          if (_resetCooldown == 0) t.cancel();
        });
      });
    } on ApiException catch (e) {
      _snack(e.message);
    } catch (_) {
      _snack(tr('Что-то пошло не так — попробуй ещё раз'));
    } finally {
      if (mounted) setState(() => _resetBusy = false);
    }
  }

  Future<void> _resetVerify() async {
    if (_resetBusy) return;
    final email = _resetEmailCtrl.text.trim();
    final code = _resetCodeCtrl.text.trim();
    final pass = _resetPassCtrl.text;
    if (email.isEmpty || code.isEmpty || pass.isEmpty) return;
    setState(() => _resetBusy = true);
    try {
      await Api.instance.resetPassword(email, code, pass, _deviceName);
    } on ApiException catch (e) {
      _snack(e.message);
    } catch (_) {
      _snack(tr('Что-то пошло не так — попробуй ещё раз'));
    } finally {
      if (mounted) setState(() => _resetBusy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ts = Theme.of(context).textTheme;
    final mq = MediaQuery.of(context);
    final narrowW = mq.size.width < 350;
    final shortH = mq.size.height < 640 || mq.viewInsets.bottom > 80;
    final veryShortH = mq.size.height < 460;
    final hPad = mq.size.width < 310 ? 12.0 : (narrowW ? 16.0 : 24.0);
    final vPad = veryShortH ? 10.0 : (shortH ? 16.0 : 24.0);
    final spacerLg = veryShortH ? 10.0 : (shortH ? 18.0 : 32.0);
    final segStyle = narrowW
        ? const ButtonStyle(
            visualDensity: VisualDensity.compact,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          )
        : null;

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: EdgeInsets.symmetric(horizontal: hPad, vertical: vPad),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(height: spacerLg),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('Poly Music', style: ts.headlineLarge?.copyWith(fontWeight: FontWeight.w800), textAlign: TextAlign.center),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    tr('Войди, чтобы лайки и плейлисты были с тобой на любом телефоне'),
                    style: ts.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
                    textAlign: TextAlign.center,
                  ),
                  SizedBox(height: spacerLg),
                  FilledButton.icon(
                    onPressed: _tgBusy ? null : _telegramLogin,
                    icon: _tgBusy
                        ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                        : const TelegramBrandIcon(size: 20, badge: false),
                    label: Text(
                      _tgBusy ? tr('Подключение…') : tr('Войти через Telegram'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    style: FilledButton.styleFrom(
                      padding: EdgeInsets.symmetric(vertical: veryShortH ? 12 : 16, horizontal: narrowW ? 12 : 20),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
                    ),
                  ),
                  if (!kIsWeb &&
                      (defaultTargetPlatform == TargetPlatform.windows ||
                          defaultTargetPlatform == TargetPlatform.linux)) ...[
                    const SizedBox(height: 12),
                    FilledButton.tonalIcon(
                      onPressed: () => showDesktopQrLoginDialog(context),
                      icon: const Icon(Icons.qr_code_2_rounded, size: 20),
                      label: Text(
                        tr('Войти по QR с телефона'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      style: FilledButton.styleFrom(
                        padding: EdgeInsets.symmetric(vertical: veryShortH ? 12 : 16, horizontal: narrowW ? 12 : 20),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
                      ),
                    ),
                  ],
                  if (_googleClient != null && _supportsGoogleSignIn) ...[
                    const SizedBox(height: 12),
                    FilledButton.tonalIcon(
                      onPressed: _googleBusy ? null : _googleLogin,
                      icon: _googleBusy
                          ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                          : const GoogleBrandIcon(size: 20),
                      label: Text(
                        tr('Войти через Google'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      style: FilledButton.styleFrom(
                        padding: EdgeInsets.symmetric(vertical: veryShortH ? 12 : 16, horizontal: narrowW ? 12 : 20),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
                      ),
                    ),
                  ],
                  SizedBox(height: veryShortH ? 14 : 24),
                  if (_mail) ...[
                    SegmentedButton<int>(
                      showSelectedIcon: !narrowW,
                      style: segStyle,
                      segments: [
                        ButtonSegment(value: 0, label: FittedBox(fit: BoxFit.scaleDown, child: Text(tr('Почта'), maxLines: 1))),
                        ButtonSegment(value: 1, label: FittedBox(fit: BoxFit.scaleDown, child: Text(tr('Логин'), maxLines: 1))),
                      ],
                      selected: {_method},
                      onSelectionChanged: (s) => setState(() => _method = s.first),
                    ),
                    SizedBox(height: veryShortH ? 12 : 20),
                  ],
                  if (_mail && _method == 0) ..._buildEmailSection(cs, ts, narrowW) else ..._buildLoginSection(cs, ts, narrowW, segStyle),
                  SizedBox(height: veryShortH ? 12 : (shortH ? 20 : 40)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _buildEmailSection(ColorScheme cs, TextTheme ts, bool narrowW) {
    return [
      TextField(
        controller: _emailCtrl,
        decoration: InputDecoration(
          labelText: tr('Почта'),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
        ),
        keyboardType: TextInputType.emailAddress,
      ),
      const SizedBox(height: 12),
      LayoutBuilder(builder: (context, c) {
        final stackBtns = _emailCodeSent && c.maxWidth < 340;
        final getBtn = FilledButton.tonal(
          onPressed: _emailBusy ? null : _emailStart,
          style: FilledButton.styleFrom(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28))),
          child: _emailBusy
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : Text(tr('Получить код'), maxLines: 1, overflow: TextOverflow.ellipsis),
        );
        if (!_emailCodeSent) return getBtn;
        final resendBtn = FilledButton.tonal(
          onPressed: _emailCooldown > 0 || _emailBusy ? null : _emailStart,
          style: FilledButton.styleFrom(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28))),
          child: Text(_emailCooldown > 0 ? '$_emailCooldown с' : tr('Отправить ещё раз'), maxLines: 1, overflow: TextOverflow.ellipsis),
        );
        if (stackBtns) {
          return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            getBtn,
            const SizedBox(height: 8),
            resendBtn,
          ]);
        }
        return Row(children: [
          Expanded(child: getBtn),
          const SizedBox(width: 8),
          Expanded(child: resendBtn),
        ]);
      }),
      if (_emailCodeSent) ...[
        const SizedBox(height: 12),
        TextField(
          controller: _emailCodeCtrl,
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
          onPressed: _emailBusy ? null : _emailVerify,
          style: FilledButton.styleFrom(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28))),
          child: _emailBusy
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : Text(tr('Войти')),
        ),
      ],
      const SizedBox(height: 8),
      Text(tr('Нет аккаунта — он создастся сам'), style: ts.bodySmall?.copyWith(color: cs.onSurfaceVariant), textAlign: TextAlign.center),
    ];
  }

  List<Widget> _buildLoginSection(ColorScheme cs, TextTheme ts, bool narrowW, ButtonStyle? segStyle) {
    return [
      SegmentedButton<int>(
        showSelectedIcon: !narrowW,
        style: segStyle,
        segments: [
          ButtonSegment(value: 0, label: FittedBox(fit: BoxFit.scaleDown, child: Text(tr('Вход'), maxLines: 1))),
          ButtonSegment(value: 1, label: FittedBox(fit: BoxFit.scaleDown, child: Text(tr('Регистрация'), maxLines: 1))),
        ],
        selected: {_loginTab},
        onSelectionChanged: (s) => setState(() => _loginTab = s.first),
      ),
      const SizedBox(height: 16),
      if (_loginTab == 0) ...[
        if (_showReset) ...[
          TextField(
            controller: _resetEmailCtrl,
            decoration: InputDecoration(
              labelText: tr('Почта'),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
            ),
            keyboardType: TextInputType.emailAddress,
          ),
          const SizedBox(height: 12),
          FilledButton.tonal(
            onPressed: _resetBusy ? null : _resetStart,
            style: FilledButton.styleFrom(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28))),
            child: _resetBusy
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : Text(tr('Получить код')),
          ),
          if (_resetCodeSent) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _resetCodeCtrl,
              decoration: InputDecoration(
                labelText: tr('Код'),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
              ),
              keyboardType: TextInputType.number,
              autofocus: true,
              maxLength: 6,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _resetPassCtrl,
              decoration: InputDecoration(
                labelText: tr('Новый пароль'),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
                suffixIcon: IconButton(
                  icon: Icon(_showResetPass ? Icons.visibility_rounded : Icons.visibility_off_rounded),
                  onPressed: () => setState(() => _showResetPass = !_showResetPass),
                ),
              ),
              obscureText: !_showResetPass,
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _resetBusy ? null : _resetVerify,
              style: FilledButton.styleFrom(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28))),
              child: _resetBusy
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : Text(tr('Сменить пароль')),
            ),
            const SizedBox(height: 8),
            TextButton(
              onPressed: () => setState(() => _showReset = false),
              child: Text(tr('Отмена')),
            ),
          ],
        ] else ...[
          TextField(
            controller: _loginCtrl,
            decoration: InputDecoration(
              labelText: tr('Логин или почта'),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _loginPassCtrl,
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
          const SizedBox(height: 8),
          if (_mail) Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: () => setState(() => _showReset = true),
              child: Text(tr('Забыли пароль?')),
            ),
          ),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: _loginBusy ? null : _login,
            style: FilledButton.styleFrom(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28))),
            child: _loginBusy
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : Text(tr('Войти')),
          ),
        ],
      ] else ...[
        TextField(
          controller: _regUserCtrl,
          decoration: InputDecoration(
            labelText: tr('Имя пользователя'),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
            suffixIcon: CountryFlagSuffixButton(controller: _regUserCtrl),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _regPassCtrl,
          decoration: InputDecoration(
            labelText: tr('Пароль'),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
            suffixIcon: IconButton(
              icon: Icon(_showRegPass ? Icons.visibility_rounded : Icons.visibility_off_rounded),
              onPressed: () => setState(() => _showRegPass = !_showRegPass),
            ),
          ),
          obscureText: !_showRegPass,
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _regPass2Ctrl,
          decoration: InputDecoration(
            labelText: tr('Повторить пароль'),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
            suffixIcon: IconButton(
              icon: Icon(_showRegPass2 ? Icons.visibility_rounded : Icons.visibility_off_rounded),
              onPressed: () => setState(() => _showRegPass2 = !_showRegPass2),
            ),
          ),
          obscureText: !_showRegPass2,
        ),
        const SizedBox(height: 16),
        FilledButton(
          onPressed: _regBusy ? null : _register,
          style: FilledButton.styleFrom(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28))),
          child: _regBusy
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : Text(tr('Зарегистрироваться')),
        ),
      ],
    ];
  }
}

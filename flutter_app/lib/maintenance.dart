// Global «Тех. работы» banner + info dialog explaining what works locally vs
// what requires the home server (music.polyhrome.online).
//
// Activates automatically in TWO cases:
//   1. Server explicitly signals `maintenance.active == true` (admin toggle).
//   2. Home server is unreachable (Cloudflare 502/503/504/52x or repeated network errors),
//      e.g. when the home server is powered off for maintenance.
import 'dart:async';

import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;

import 'api.dart';
import 'desktop/desktop_dialogs.dart' show desktopSolidDialogTheme;
import 'desktop/desktop_theme_tokens.dart' show DesktopTokens;
import 'i18n.dart';
import 'settings_page.dart' show tick;

@immutable
class MaintenanceState {
  const MaintenanceState({
    this.serverFlagActive = false,
    this.serverUnreachable = false,
    this.message = '',
    this.dismissed = false,
  });

  final bool serverFlagActive;
  final bool serverUnreachable;
  final String message;
  final bool dismissed;

  bool get isActive => serverFlagActive || serverUnreachable;
  bool get shouldShowBanner => isActive && !dismissed;

  MaintenanceState copyWith({
    bool? serverFlagActive,
    bool? serverUnreachable,
    String? message,
    bool? dismissed,
  }) =>
      MaintenanceState(
        serverFlagActive: serverFlagActive ?? this.serverFlagActive,
        serverUnreachable: serverUnreachable ?? this.serverUnreachable,
        message: message ?? this.message,
        dismissed: dismissed ?? this.dismissed,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MaintenanceState &&
          serverFlagActive == other.serverFlagActive &&
          serverUnreachable == other.serverUnreachable &&
          message == other.message &&
          dismissed == other.dismissed;

  @override
  int get hashCode =>
      Object.hash(serverFlagActive, serverUnreachable, message, dismissed);
}

class MaintenanceController extends ChangeNotifier {
  MaintenanceController._();
  static final instance = MaintenanceController._();

  MaintenanceState _state = const MaintenanceState();
  MaintenanceState get state => _state;

  int _consecutiveNetworkErrors = 0;
  bool _monitoringStarted = false;
  bool _probeInFlight = false;
  Timer? _initialTimer;
  Timer? _periodicTimer;

  @visibleForTesting
  bool debugAllowMonitoringInTests = false;

  bool get _inWidgetTest =>
      WidgetsBinding.instance.runtimeType.toString().contains('Test');

  void _update(MaintenanceState next) {
    if (next == _state) return;
    final wasActive = _state.isActive;
    final adjusted = (!wasActive && next.isActive)
        ? next.copyWith(dismissed: false)
        : next;
    if (adjusted == _state) return;
    _state = adjusted;
    notifyListeners();
    if (_monitoringStarted && (!_inWidgetTest || debugAllowMonitoringInTests)) {
      _reschedulePeriodic();
    }
  }

  /// Called on any valid `< 500` JSON response from `music.polyhrome.online`.
  void recordServerSuccess({Map<String, dynamic>? payload}) {
    _consecutiveNetworkErrors = 0;
    var nextFlag = _state.serverFlagActive;
    var nextMsg = _state.message;
    if (payload != null && payload['maintenance'] is Map) {
      final m = payload['maintenance'] as Map;
      nextFlag = m['active'] == true;
      final rawMsg = m['message'];
      nextMsg = rawMsg is String ? rawMsg.trim() : '';
    }
    _update(
      _state.copyWith(
        serverFlagActive: nextFlag,
        serverUnreachable: false,
        message: nextMsg,
        dismissed: (!nextFlag) ? false : _state.dismissed,
      ),
    );
  }

  /// Called on HTTP status >= 500 from `music.polyhrome.online` / Cloudflare Tunnel.
  void recordServerHttpError(int statusCode) {
    final isOriginDown = statusCode == 502 ||
        statusCode == 503 ||
        statusCode == 504 ||
        (statusCode >= 520 && statusCode <= 530);
    if (!isOriginDown) return;
    _update(_state.copyWith(serverUnreachable: true));
  }

  /// Called when an HTTP call to `music.polyhrome.online` fails at transport/timeout level.
  void recordServerNetworkError() {
    _consecutiveNetworkErrors++;
    if (_consecutiveNetworkErrors >= 2) {
      _update(_state.copyWith(serverUnreachable: true));
    }
  }

  /// Hides the banner for the current outage; automatically resets once maintenance
  /// ends and starts again later.
  void dismiss() {
    if (!_state.isActive) return;
    _update(_state.copyWith(dismissed: true));
  }

  /// Actively checks `/api/app/status` once. Returns `true` when the server is
  /// reachable and NOT in maintenance mode.
  Future<bool> checkNow() async {
    if (_probeInFlight) return !_state.isActive;
    _probeInFlight = true;
    try {
      final res = await Api.instance.serverStatus();
      recordServerSuccess(payload: res);
      return !_state.isActive;
    } on ApiException catch (e) {
      if (e.code == 'network' || _isOriginHttpCode(e.code)) {
        _consecutiveNetworkErrors = 2;
        _update(_state.copyWith(serverUnreachable: true));
      }
      return false;
    } catch (_) {
      return !_state.isActive;
    } finally {
      _probeInFlight = false;
    }
  }

  static bool _isOriginHttpCode(String code) {
    if (!code.startsWith('http_')) return false;
    final n = int.tryParse(code.substring(5));
    if (n == null) return false;
    return n == 502 || n == 503 || n == 504 || (n >= 520 && n <= 530);
  }

  /// Starts lightweight background monitoring (safe to call from both Desktop and Mobile shells).
  void startMonitoring() {
    if (_inWidgetTest && !debugAllowMonitoringInTests) return;
    if (_monitoringStarted) return;
    _monitoringStarted = true;
    _initialTimer?.cancel();
    _initialTimer = Timer(const Duration(seconds: 3), () {
      unawaited(checkNow());
    });
    _reschedulePeriodic();
  }

  void _reschedulePeriodic() {
    _periodicTimer?.cancel();
    final interval = _state.isActive
        ? const Duration(seconds: 60)
        : const Duration(minutes: 5);
    _periodicTimer = Timer.periodic(interval, (_) {
      unawaited(checkNow());
    });
  }

  @visibleForTesting
  void setDebugState({
    bool? serverFlagActive,
    bool? serverUnreachable,
    String? message,
    bool? dismissed,
  }) {
    _state = _state.copyWith(
      serverFlagActive: serverFlagActive,
      serverUnreachable: serverUnreachable,
      message: message,
      dismissed: dismissed,
    );
    notifyListeners();
  }

  @visibleForTesting
  void resetForTest() {
    _initialTimer?.cancel();
    _periodicTimer?.cancel();
    _initialTimer = null;
    _periodicTimer = null;
    _monitoringStarted = false;
    _probeInFlight = false;
    _consecutiveNetworkErrors = 0;
    debugAllowMonitoringInTests = false;
    _state = const MaintenanceState();
    notifyListeners();
  }
}

/// Compact non-blocking top banner shown whenever server maintenance is active
/// or the home server is temporarily offline.
class MaintenanceBanner extends StatelessWidget {
  const MaintenanceBanner({
    super.key,
    this.desktop = false,
  });

  final bool desktop;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: MaintenanceController.instance,
      builder: (context, _) {
        final st = MaintenanceController.instance.state;
        if (!st.shouldShowBanner) return const SizedBox.shrink();

        final theme = Theme.of(context);
        final isDark = theme.brightness == Brightness.dark;
        const accent = Color(0xFFFFB74D);
        final fg = isDark ? const Color(0xFFFFE0B2) : const Color(0xFF5D3A00);
        final subFg =
            isDark ? const Color(0xFFD7BE9B) : const Color(0xFF7A5210);
        final bg = isDark
            ? const Color(0xFF2B2112).withValues(alpha: 0.94)
            : const Color(0xFFFFF3E0);
        final border = accent.withValues(alpha: isDark ? 0.36 : 0.55);

        final subtitle = st.message.isNotEmpty
            ? st.message
            : tr('Музыка работает, сервер временно недоступен');

        final content = Material(
          color: bg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(desktop ? 14 : 16),
            side: BorderSide(color: border, width: 1),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const ValueKey('maintenance_banner_tap'),
            onTap: () {
              tick();
              unawaited(showMaintenanceInfoDialog(context, desktop: desktop));
            },
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: desktop ? 12 : 12,
                vertical: desktop ? 6 : 7,
              ),
              child: LayoutBuilder(
                builder: (context, c) {
                  final wide = c.maxWidth >= 460;
                  return Row(
                    children: [
                      Container(
                        width: 26,
                        height: 26,
                        decoration: BoxDecoration(
                          color: accent.withValues(alpha: isDark ? 0.18 : 0.24),
                          shape: BoxShape.circle,
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          Icons.engineering_rounded,
                          size: 16,
                          color: isDark ? accent : fg,
                        ),
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: wide
                            ? Row(
                                children: [
                                  Text(
                                    tr('Тех. работы'),
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w800,
                                      color: fg,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      '· $subtitle',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        color: subFg,
                                      ),
                                    ),
                                  ),
                                ],
                              )
                            : Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    tr('Тех. работы'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w800,
                                      color: fg,
                                    ),
                                  ),
                                  Text(
                                    subtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: subFg,
                                    ),
                                  ),
                                ],
                              ),
                      ),
                      const SizedBox(width: 6),
                      Tooltip(
                        message: tr('Что работает?'),
                        child: InkWell(
                          key: const ValueKey('maintenance_info_btn'),
                          customBorder: const CircleBorder(),
                          onTap: () {
                            tick();
                            unawaited(
                              showMaintenanceInfoDialog(
                                context,
                                desktop: desktop,
                              ),
                            );
                          },
                          child: Container(
                            width: 28,
                            height: 28,
                            decoration: BoxDecoration(
                              color: accent.withValues(
                                alpha: isDark ? 0.22 : 0.30,
                              ),
                              shape: BoxShape.circle,
                            ),
                            alignment: Alignment.center,
                            child: Icon(
                              Icons.help_outline_rounded,
                              size: 17,
                              color: isDark ? accent : fg,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Tooltip(
                        message: tr('Скрыть'),
                        child: InkWell(
                          key: const ValueKey('maintenance_dismiss_btn'),
                          customBorder: const CircleBorder(),
                          onTap: () {
                            tick();
                            MaintenanceController.instance.dismiss();
                          },
                          child: SizedBox.square(
                            dimension: 26,
                            child: Icon(
                              Icons.close_rounded,
                              size: 16,
                              color: subFg,
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );

        return Padding(
          padding: desktop
              ? const EdgeInsets.only(bottom: DesktopTokens.shellGap)
              : const EdgeInsets.fromLTRB(12, 6, 12, 4),
          child: content,
        );
      },
    );
  }
}

/// Opens a clear dialog explaining what continues to work locally vs what
/// temporarily pauses while the Poly Music home server is undergoing maintenance.
Future<void> showMaintenanceInfoDialog(
  BuildContext context, {
  bool desktop = false,
}) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => _MaintenanceInfoDialog(desktop: desktop),
  );
}

class _MaintenanceInfoDialog extends StatefulWidget {
  const _MaintenanceInfoDialog({required this.desktop});

  final bool desktop;

  @override
  State<_MaintenanceInfoDialog> createState() => _MaintenanceInfoDialogState();
}

class _MaintenanceInfoDialogState extends State<_MaintenanceInfoDialog> {
  bool _checking = false;
  String? _probeHint;

  Future<void> _checkServer() async {
    if (_checking) return;
    tick();
    setState(() {
      _checking = true;
      _probeHint = null;
    });
    final ok = await MaintenanceController.instance.checkNow();
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _checking = false;
      _probeHint = tr('Сервер пока на обслуживании — попробуй позже');
    });
  }

  @override
  Widget build(BuildContext context) {
    final baseTheme = widget.desktop
        ? desktopSolidDialogTheme(context)
        : Theme.of(context);
    final cs = baseTheme.colorScheme;
    final st = MaintenanceController.instance.state;
    final isDark = baseTheme.brightness == Brightness.dark;

    const okColor = Color(0xFF4ADE80);
    const warnColor = Color(0xFFFFB74D);

    final workingItems = <String>[
      tr('Поиск и прослушивание музыки (SoundCloud, YouTube Music, Bandcamp)'),
      tr('Альбомы, исполнители и тексты песен'),
      tr('Избранное, плейлисты и история на этом устройстве'),
      tr('Моя волна, локальные треки, офлайн-кеш и эквалайзер'),
    ];
    final pausedItems = <String>[
      tr('Синхронизация медиатеки между устройствами'),
      tr('Вход в аккаунт, регистрация и изменение профиля'),
      tr('Друзья, комментарии и «Слушать вместе»'),
      tr('Уведомления, автообновления и обратная связь'),
    ];

    Widget section({
      required String title,
      required IconData icon,
      required Color accent,
      required List<String> items,
    }) {
      return Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: accent.withValues(alpha: isDark ? 0.09 : 0.11),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: accent.withValues(alpha: isDark ? 0.24 : 0.35),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(icon, size: 18, color: accent),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w800,
                      color: cs.onSurface,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            for (var i = 0; i < items.length; i++) ...[
              if (i > 0) const SizedBox(height: 7),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Icon(
                      icon,
                      size: 14,
                      color: accent.withValues(alpha: 0.90),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      items[i],
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.32,
                        color: cs.onSurface.withValues(alpha: 0.90),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      );
    }

    final intro = st.message.isNotEmpty
        ? st.message
        : tr(
            'Домашний сервер Poly Music временно отключён на обслуживание. Вы можете продолжать слушать музыку — основные функции работают без сервера.',
          );

    final mobileDialogBg = Color.alphaBlend(
      cs.surfaceContainerHigh.withValues(alpha: 0.96),
      const Color(0xFF14121B),
    );
    return Theme(
      data: baseTheme,
      child: Dialog(
        backgroundColor: widget.desktop
            ? DesktopTokens.dialogSurface(context)
            : mobileDialogBg,
        surfaceTintColor: Colors.transparent,
        shape: widget.desktop
            ? DesktopTokens.dialogShape(context)
            : RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(24),
                side: BorderSide(
                  color: cs.outlineVariant.withValues(alpha: 0.28),
                ),
              ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 480,
            maxHeight: MediaQuery.sizeOf(context).height * 0.85,
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(22, 18, 22, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: warnColor.withValues(alpha: 0.16),
                        shape: BoxShape.circle,
                      ),
                      alignment: Alignment.center,
                      child: const Icon(
                        Icons.engineering_rounded,
                        size: 20,
                        color: warnColor,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        tr('Технические работы'),
                        style: baseTheme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          intro,
                          style: TextStyle(
                            fontSize: 13.5,
                            height: 1.36,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 12),
                        section(
                          title: tr('Что работает'),
                          icon: Icons.check_circle_rounded,
                          accent: okColor,
                          items: workingItems,
                        ),
                        const SizedBox(height: 10),
                        section(
                          title: tr('Временно недоступно'),
                          icon: Icons.pause_circle_outline_rounded,
                          accent: warnColor,
                          items: pausedItems,
                        ),
                        if (_probeHint != null) ...[
                          const SizedBox(height: 10),
                          Text(
                            _probeHint!,
                            style: const TextStyle(
                              fontSize: 12.5,
                              color: warnColor,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton.icon(
                      onPressed: _checking ? null : _checkServer,
                      icon: _checking
                          ? const SizedBox.square(
                              dimension: 14,
                              child: PolyLiquidLoader(strokeWidth: 2),
                            )
                          : const Icon(Icons.refresh_rounded, size: 17),
                      label: Text(tr('Проверить связь')),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: () {
                        tick();
                        Navigator.of(context).pop();
                      },
                      child: Text(tr('Понятно')),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

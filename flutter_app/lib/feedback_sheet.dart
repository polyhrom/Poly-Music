import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'account_page.dart' show AccountPage;
import 'api.dart' show Account, Api, ApiException;
import 'audio.dart' show PolyAudioHandler;
import 'auth_page.dart' show AuthPage;
import 'brand_icons.dart' show TelegramBrandIcon;
import 'desktop/desktop_theme_tokens.dart' show DesktopNavScope, DesktopTokens;
import 'i18n.dart' show appLang;
import 'main.dart' show audio, startupReport;
import 'player_extras.dart' show PillSwitch;
import 'profile_view.dart' show relTime;
import 'responsive.dart' show ClampedTextScale;
import 'settings_page.dart' show tick;
import 'updater.dart' show localAppBuild;

const String _kTelegramBotFallbackUrl = 'https://t.me/Poly_Music_UPD_bot';

String _fbTr(String ru, String en) => appLang.value == 'en' ? en : ru;

PolyAudioHandler? _safeAudio() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

String _stripSimpleHtml(String raw) => raw
    .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
    .replaceAll(RegExp(r'</?[a-zA-Z0-9]+(?:\s[^>]*)?>'), '')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&amp;', '&')
    .trim();

String _capChars(String s, int max) {
  final t = s.trim();
  if (t.characters.length <= max) return t;
  return t.characters.take(max).toString();
}

String _detectDeviceLabel(Size screenSize) {
  final dims = '${screenSize.width.round()}x${screenSize.height.round()}';
  if (kIsWeb) return 'Web ($dims)';
  try {
    final osRaw = Platform.operatingSystem;
    final os = osRaw.isEmpty
        ? 'Device'
        : '${osRaw[0].toUpperCase()}${osRaw.substring(1)}';
    final ver = Platform.operatingSystemVersion
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return _capChars('$os $ver ($dims)', 80);
  } catch (_) {
    return 'Android ($dims)';
  }
}

class _TechSnapshot {
  const _TechSnapshot({
    required this.appVersion,
    required this.device,
    required this.track,
    required this.logs,
  });

  final String appVersion;
  final String device;
  final String? track;
  final String logs;
}

/// Opens the responsive Poly Music Feedback & Support bottom sheet.
///
/// [initialKind]: `'bug'`, `'idea'`, or `'my'` (tickets view when signed in).
/// [initialTicketId]: when set (and signed in), opens directly on «Мои обращения»
/// with that ticket expanded.
Future<void> showFeedbackSheet(
  BuildContext context, {
  String initialKind = 'bug',
  int? initialTicketId,
}) {
  tick();
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (_) => _FeedbackSheet(
      initialKind: initialKind,
      initialTicketId: initialTicketId,
    ),
  );
}

ThemeData _solidDarkFeedbackTheme(BuildContext context) {
  final base = Theme.of(context);
  final cs = base.colorScheme;
  return base.copyWith(
    colorScheme: cs.copyWith(
      surface: DesktopTokens.dialogSurface(context),
      surfaceContainerLowest: DesktopTokens.solidSurfaceLowest(context),
      surfaceContainerLow: DesktopTokens.solidSurfaceLow(context),
      surfaceContainer: DesktopTokens.solidSurface(context),
      surfaceContainerHigh: DesktopTokens.solidSurfaceHigh(context),
      surfaceContainerHighest: DesktopTokens.solidSurfaceHighest(context),
      primaryContainer: cs.primaryContainer.withValues(alpha: 1.0),
      secondaryContainer: cs.secondaryContainer.withValues(alpha: 1.0),
      tertiaryContainer: cs.tertiaryContainer.withValues(alpha: 1.0),
      outlineVariant: cs.outlineVariant.withValues(alpha: 1.0),
    ),
  );
}

/// Centered modal dialog variant for Desktop (`Windows`) matching `/desktop`'s
/// `dialog.fb-dlg` instead of a mobile bottom sheet.
Future<void> showDesktopFeedbackDialog(
  BuildContext context, {
  String initialKind = 'bug',
  int? initialTicketId,
}) {
  tick();
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) => Dialog(
      backgroundColor: DesktopTokens.dialogSurface(ctx),
      surfaceTintColor: Colors.transparent,
      shape: DesktopTokens.dialogShape(ctx),
      clipBehavior: Clip.antiAlias,
      child: Theme(
        data: _solidDarkFeedbackTheme(ctx),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 540, maxHeight: 740),
          child: Padding(
            padding: const EdgeInsets.only(top: 18),
            child: _FeedbackSheet(
              initialKind: initialKind,
              initialTicketId: initialTicketId,
              showCloseButton: true,
            ),
          ),
        ),
      ),
    ),
  );
}

/// Signature native M3 Expressive card for `SettingsPage` («Нашли баг или есть идея?»).
class FeedbackSettingsCard extends StatelessWidget {
  const FeedbackSettingsCard({super.key});

  void _openFeedback(BuildContext context, String kind) {
    if (DesktopNavScope.peek(context) != null) {
      showDesktopFeedbackDialog(context, initialKind: kind);
    } else {
      showFeedbackSheet(context, initialKind: kind);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: appLang,
      builder: (context, _, _) => ValueListenableBuilder<Account?>(
        valueListenable: Api.instance.account,
        builder: (context, _, _) {
          final cs = Theme.of(context).colorScheme;
          final signedIn = Api.instance.signedIn;
          final mq = MediaQuery.of(context);
          final narrow = mq.size.width < 365 || mq.textScaler.scale(1.0) > 1.12;

          return Padding(
            padding: const EdgeInsets.only(top: 20),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: cs.surfaceContainer,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(
                  color: cs.outlineVariant.withValues(alpha: 0.28),
                  width: 1,
                ),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(24),
                child: Padding(
                  padding: EdgeInsets.all(narrow ? 14 : 18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            width: 38,
                            height: 38,
                            decoration: BoxDecoration(
                              color: cs.primaryContainer,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            alignment: Alignment.center,
                            child: Icon(
                              Icons.rate_review_rounded,
                              size: 20,
                              color: cs.onPrimaryContainer,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  _fbTr(
                                    'Нашли баг или есть идея?',
                                    'Found a bug or have an idea?',
                                  ),
                                  style: TextStyle(
                                    fontSize: narrow ? 15 : 16,
                                    fontWeight: FontWeight.w800,
                                    color: cs.onSurface,
                                    height: 1.2,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  _fbTr(
                                    'Напишите прямо из приложения или пришлите скриншот боту — ответим лично',
                                    'Send right from the app or share media via Telegram — we read everything',
                                  ),
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: cs.onSurfaceVariant,
                                    height: 1.32,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (signedIn && !narrow) ...[
                            const SizedBox(width: 8),
                            _MyTicketsPill(
                              compact: true,
                              onTap: () => _openFeedback(context, 'my'),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 14),
                      LayoutBuilder(
                        builder: (context, c) {
                          final stackButtons = c.maxWidth < 312;
                          final bugBtn = _QuickActionPill(
                            icon: Icons.bug_report_rounded,
                            label: _fbTr('Сообщить о баге', 'Report a bug'),
                            filled: true,
                            onTap: () => _openFeedback(context, 'bug'),
                          );
                          final ideaBtn = _QuickActionPill(
                            icon: Icons.lightbulb_rounded,
                            label: _fbTr('Предложить идею', 'Suggest an idea'),
                            filled: false,
                            onTap: () => _openFeedback(context, 'idea'),
                          );
                          if (stackButtons) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                bugBtn,
                                const SizedBox(height: 8),
                                ideaBtn,
                              ],
                            );
                          }
                          return Row(
                            children: [
                              Expanded(child: bugBtn),
                              const SizedBox(width: 10),
                              Expanded(child: ideaBtn),
                            ],
                          );
                        },
                      ),
                      if (signedIn && narrow) ...[
                        const SizedBox(height: 10),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: _MyTicketsPill(
                            compact: false,
                            onTap: () => _openFeedback(context, 'my'),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _QuickActionPill extends StatelessWidget {
  const _QuickActionPill({
    required this.icon,
    required this.label,
    required this.filled,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool filled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bg = filled ? cs.primary : cs.secondaryContainer;
    final fg = filled ? cs.onPrimary : cs.onSecondaryContainer;
    return Material(
      color: bg,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 17, color: fg),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: fg,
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

class _MyTicketsPill extends StatelessWidget {
  const _MyTicketsPill({required this.compact, required this.onTap});

  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surfaceContainerHigh,
      shape: StadiumBorder(
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.28)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 11 : 12,
            vertical: compact ? 7 : 8,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.inbox_rounded, size: 15, color: cs.primary),
              const SizedBox(width: 6),
              Text(
                _fbTr('Мои обращения', 'My tickets'),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurface,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FeedbackSheet extends StatefulWidget {
  const _FeedbackSheet({
    required this.initialKind,
    this.initialTicketId,
    this.showCloseButton = false,
  });

  final String initialKind;
  final int? initialTicketId;
  final bool showCloseButton;

  @override
  State<_FeedbackSheet> createState() => _FeedbackSheetState();
}

class _FeedbackSheetState extends State<_FeedbackSheet> {
  late String _tab; // 'bug' | 'idea' | 'my'
  final TextEditingController _textCtrl = TextEditingController();
  bool _touched = false;
  bool _attachTech = true;
  bool _previewExpanded = false;
  bool _submitting = false;
  bool _openingTg = false;
  String? _submitError;
  int? _submittedTicketId;

  String _appVersion = '1.4.60+86';

  // «Мои обращения» state
  List<Map<String, dynamic>>? _tickets;
  bool _ticketsLoading = false;
  bool _ticketsError = false;
  final Set<int> _expandedTicketIds = <int>{};

  @override
  void initState() {
    super.initState();
    final wantTickets = widget.initialKind == 'my' ||
        widget.initialKind == 'tickets' ||
        widget.initialTicketId != null;
    if (wantTickets && Api.instance.signedIn) {
      _tab = 'my';
      if (widget.initialTicketId != null && widget.initialTicketId! > 0) {
        _expandedTicketIds.add(widget.initialTicketId!);
      }
      _loadTickets();
    } else if (widget.initialKind == 'idea') {
      _tab = 'idea';
    } else {
      _tab = 'bug';
    }
    _resolveVersion();
    Api.instance.account.addListener(_onAccountChanged);
  }

  @override
  void dispose() {
    Api.instance.account.removeListener(_onAccountChanged);
    _textCtrl.dispose();
    super.dispose();
  }

  void _onAccountChanged() {
    if (!mounted) return;
    if (!Api.instance.signedIn && _tab == 'my') {
      setState(() => _tab = 'bug');
    } else {
      setState(() {});
    }
  }

  Future<void> _resolveVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (!mounted) return;
      final ver = info.version.trim();
      final build = localAppBuild(info.buildNumber);
      if (ver.isNotEmpty) {
        final suffix = build > 0
            ? '$build'
            : (info.buildNumber.isNotEmpty ? info.buildNumber : '86');
        setState(() {
          _appVersion = '$ver+$suffix${kIsWeb ? " (web)" : ""}';
        });
      }
    } catch (_) {}
  }

  _TechSnapshot _captureSnapshot(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final device = _detectDeviceLabel(size);
    final h = _safeAudio();
    final cur = h?.current;
    final track = cur != null
        ? _capChars('${cur.artist} — ${cur.title} [${cur.source}:${cur.id}]', 160)
        : null;
    final summary = h?.diagnosticSummary() ??
        _fbTr('Плеер не активен', 'Player idle');
    final fullLogs = startupReport.isNotEmpty
        ? _capChars('startup: $startupReport\n$summary', 890)
        : _capChars(summary, 890);
    return _TechSnapshot(
      appVersion: _capChars(_appVersion, 48),
      device: device,
      track: track,
      logs: fullLogs,
    );
  }

  Future<void> _loadTickets() async {
    if (!Api.instance.signedIn) {
      setState(() {
        _tickets = const [];
        _ticketsLoading = false;
        _ticketsError = false;
      });
      return;
    }
    setState(() {
      _ticketsLoading = true;
      _ticketsError = false;
    });
    try {
      final list = await Api.instance.myFeedbackTickets();
      if (!mounted) return;
      setState(() {
        _tickets = list;
        _ticketsLoading = false;
        _ticketsError = false;
        if (_expandedTicketIds.isEmpty && list.isNotEmpty) {
          final firstId = (list.first['id'] as num?)?.toInt();
          if (firstId != null && firstId > 0) _expandedTicketIds.add(firstId);
        }
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _ticketsLoading = false;
        _ticketsError = true;
      });
    }
  }

  String get _activeKind => _tab == 'idea' ? 'idea' : 'bug';

  Future<void> _submitDirect(_TechSnapshot snap) async {
    if (_submitting) return;
    final trimmed = _textCtrl.text.trim();
    if (trimmed.characters.length < 4) {
      setState(() => _touched = true);
      return;
    }
    tick();
    FocusScope.of(context).unfocus();
    setState(() {
      _submitting = true;
      _submitError = null;
    });
    try {
      final ticketId = await Api.instance.submitFeedback(
        kind: _activeKind,
        text: _capChars(trimmed, 2000),
        appVersion: _attachTech ? snap.appVersion : null,
        device: _attachTech ? snap.device : null,
        track: _attachTech ? snap.track : null,
        logs: _attachTech ? snap.logs : null,
      );
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _submittedTicketId = ticketId;
        _textCtrl.clear();
        _touched = false;
      });
      if (ticketId > 0) {
        _expandedTicketIds
          ..clear()
          ..add(ticketId);
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _submitError = e.message;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _submitError = _fbTr(
          'Не удалось отправить — проверьте интернет',
          'Could not send — check your internet connection',
        );
      });
    }
  }

  Future<void> _openTelegramBot(_TechSnapshot snap) async {
    if (_openingTg) return;
    tick();
    setState(() => _openingTg = true);
    var targetUrl = _kTelegramBotFallbackUrl;
    if (Api.instance.signedIn) {
      try {
        targetUrl = await Api.instance.createFeedbackContext(
          kind: _activeKind,
          appVersion: _attachTech ? snap.appVersion : null,
          device: _attachTech ? snap.device : null,
          track: _attachTech ? snap.track : null,
          logs: _attachTech ? snap.logs : null,
          timeout: const Duration(seconds: 4),
        );
      } catch (_) {
        targetUrl = _kTelegramBotFallbackUrl;
      }
    }
    try {
      final uri = Uri.parse(targetUrl);
      final launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!launched) {
        await launchUrl(
          Uri.parse(_kTelegramBotFallbackUrl),
          mode: LaunchMode.externalApplication,
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              _fbTr(
                'Не удалось открыть Telegram (@Poly_Music_UPD_bot)',
                'Could not open Telegram (@Poly_Music_UPD_bot)',
              ),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _openingTg = false);
    }
  }

  void _openSignIn() {
    tick();
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const _FeedbackAccountGateway(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: appLang,
      builder: (context, _, _) => ValueListenableBuilder<Account?>(
        valueListenable: Api.instance.account,
        builder: (context, _, _) {
          final mq = MediaQuery.of(context);
          final cs = Theme.of(context).colorScheme;
          final signedIn = Api.instance.signedIn;
          final narrow = mq.size.width < 360;
          final hPad = narrow ? 14.0 : 20.0;
          final snap = _captureSnapshot(context);

          final segItems = <(IconData?, String)>[
            (Icons.bug_report_rounded, _fbTr('Баг', 'Bug')),
            (Icons.lightbulb_rounded, _fbTr('Идея', 'Idea')),
            if (signedIn)
              (Icons.inbox_rounded, _fbTr('Мои обращения', 'My tickets')),
          ];
          final segIndex = switch (_tab) {
            'idea' => 1,
            'my' when signedIn => 2,
            _ => 0,
          };

          return Padding(
            padding: EdgeInsets.only(bottom: mq.viewInsets.bottom),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: mq.size.height * 0.90),
              child: ClampedTextScale.chrome(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 12),
                      child: Row(
                        children: [
                          Container(
                            width: 38,
                            height: 38,
                            decoration: BoxDecoration(
                              color: cs.primaryContainer,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            alignment: Alignment.center,
                            child: Icon(
                              _tab == 'my'
                                  ? Icons.inbox_rounded
                                  : (_tab == 'idea'
                                      ? Icons.lightbulb_rounded
                                      : Icons.bug_report_rounded),
                              size: 20,
                              color: cs.onPrimaryContainer,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              _fbTr('Обратная связь', 'Feedback & Ideas'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: narrow ? 19 : 21,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                          if (_tab == 'my' && signedIn)
                            IconButton(
                              tooltip: _fbTr('Обновить', 'Refresh'),
                              onPressed: _ticketsLoading ? null : _loadTickets,
                              icon: const Icon(Icons.refresh_rounded, size: 20),
                            ),
                          if (widget.showCloseButton)
                            IconButton(
                              tooltip: _fbTr('Закрыть', 'Close'),
                              style: IconButton.styleFrom(
                                backgroundColor: cs.surfaceContainerHigh,
                              ),
                              onPressed: () => Navigator.of(context).pop(),
                              icon: const Icon(Icons.close_rounded, size: 20),
                            ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: hPad),
                      child: PillSwitch(
                        items: segItems,
                        selected: segIndex,
                        onChanged: (i) {
                          final next = i == 0
                              ? 'bug'
                              : (i == 1 ? 'idea' : 'my');
                          if (next == _tab) return;
                          tick();
                          setState(() {
                            _tab = next;
                            _submitError = null;
                            if (next != 'my') _submittedTicketId = null;
                          });
                          if (next == 'my') _loadTickets();
                        },
                      ),
                    ),
                    const SizedBox(height: 12),
                    Flexible(
                      child: _tab == 'my' && signedIn
                          ? _buildMyTicketsView(context, hPad)
                          : SingleChildScrollView(
                              padding: EdgeInsets.fromLTRB(hPad, 2, hPad, 20),
                              child: _submittedTicketId != null
                                  ? _buildSuccessCard(context, _submittedTicketId!)
                                  : _buildComposeBody(context, snap, signedIn),
                            ),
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

  Widget _buildSuccessCard(BuildContext context, int ticketId) {
    final cs = Theme.of(context).colorScheme;
    final isIdea = _activeKind == 'idea';
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: cs.primary.withValues(alpha: 0.28)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 54,
            height: 54,
            decoration: BoxDecoration(
              color: cs.primaryContainer,
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: Icon(
              Icons.check_rounded,
              size: 30,
              color: cs.onPrimaryContainer,
            ),
          ),
          const SizedBox(height: 14),
          if (ticketId > 0)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              decoration: ShapeDecoration(
                color: cs.primary.withValues(alpha: 0.14),
                shape: const StadiumBorder(),
              ),
              child: Text(
                _fbTr('Обращение #$ticketId', 'Ticket #$ticketId'),
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: cs.primary,
                ),
              ),
            ),
          const SizedBox(height: 10),
          Text(
            isIdea
                ? _fbTr('Идея отправлена!', 'Idea submitted!')
                : _fbTr('Баг-репорт отправлен!', 'Bug report submitted!'),
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 6),
          Text(
            _fbTr(
              'Команда Poly Music получит ваше сообщение. Когда статус изменится или придёт ответ, вы увидите уведомление.',
              'The Poly Music team has received your message. You will get a notification when the status changes or a reply arrives.',
            ),
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              color: cs.onSurfaceVariant,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 18),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              if (Api.instance.signedIn)
                FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(shape: const StadiumBorder()),
                  onPressed: () {
                    tick();
                    setState(() {
                      _submittedTicketId = null;
                      _tab = 'my';
                    });
                    _loadTickets();
                  },
                  icon: const Icon(Icons.inbox_rounded, size: 18),
                  label: Text(_fbTr('Мои обращения', 'My tickets')),
                ),
              FilledButton(
                style: FilledButton.styleFrom(shape: const StadiumBorder()),
                onPressed: () => Navigator.of(context).pop(),
                child: Text(_fbTr('Готово', 'Done')),
              ),
            ],
          ),
          const SizedBox(height: 6),
          TextButton(
            onPressed: () {
              tick();
              setState(() => _submittedTicketId = null);
            },
            child: Text(_fbTr('Отправить ещё', 'Send another')),
          ),
        ],
      ),
    );
  }

  Widget _buildComposeBody(
    BuildContext context,
    _TechSnapshot snap,
    bool signedIn,
  ) {
    final cs = Theme.of(context).colorScheme;
    final isIdea = _activeKind == 'idea';
    final trimmedLen = _textCtrl.text.trim().characters.length;
    final showShortHint = _touched && trimmedLen < 4;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Flow A: Direct in-app compose OR unauthenticated sign-in prompt
        if (signedIn) ...[
          TextField(
            controller: _textCtrl,
            minLines: 3,
            maxLines: 6,
            maxLength: 2000,
            textCapitalization: TextCapitalization.sentences,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              hintText: isIdea
                  ? _fbTr(
                      'Расскажите, какую функцию или улучшение хочется увидеть в Poly Music…',
                      'Describe the feature or improvement you would love to see in Poly Music…',
                    )
                  : _fbTr(
                      'Опишите, что пошло не так, на каком экране и как это повторить…',
                      'Describe what went wrong, on which screen, and how to reproduce it…',
                    ),
              hintMaxLines: 3,
              errorText: showShortHint
                  ? _fbTr(
                      'Введите хотя бы 4 символа',
                      'Please enter at least 4 characters',
                    )
                  : null,
              filled: true,
              fillColor: cs.surfaceContainerHigh,
              contentPadding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(22),
                borderSide: BorderSide(
                  color: cs.outlineVariant.withValues(alpha: 0.35),
                ),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(22),
                borderSide: BorderSide(
                  color: cs.outlineVariant.withValues(alpha: 0.35),
                ),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(22),
                borderSide: BorderSide(color: cs.primary, width: 1.6),
              ),
            ),
          ),
        ] else ...[
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(22),
              border: Border.all(
                color: cs.primary.withValues(alpha: 0.26),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.account_circle_rounded, color: cs.primary, size: 22),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _fbTr(
                          'Войдите для отправки прямо из приложения',
                          'Sign in to submit directly inside the app',
                        ),
                        style: const TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  _fbTr(
                    'С аккаунтом вы сможете отправлять обращения в один тап и получать уведомления об ответах команды. Или напишите боту в Telegram ниже без входа.',
                    'Signing in lets you submit in one tap and get reply notifications in the app — or use the Telegram bot below right away.',
                  ),
                  style: TextStyle(
                    fontSize: 12.5,
                    color: cs.onSurfaceVariant,
                    height: 1.35,
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(shape: const StadiumBorder()),
                  onPressed: _openSignIn,
                  icon: const Icon(Icons.login_rounded, size: 18),
                  label: Text(_fbTr('Войти в аккаунт', 'Sign in')),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],

        // Diagnostics switch + expandable preview (shared by Flow A & authenticated Flow B)
        const SizedBox(height: 6),
        Material(
          color: cs.surfaceContainer,
          borderRadius: BorderRadius.circular(22),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SwitchListTile(
                tileColor: Colors.transparent,
                contentPadding: const EdgeInsets.symmetric(horizontal: 14),
                title: Text(
                  _fbTr('Прикрепить техданные', 'Attach technical data'),
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                subtitle: Text(
                  _fbTr(
                    'Версия, система, текущий трек и диагностика плеера',
                    'App version, OS, current track & player diagnostics',
                  ),
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
                value: _attachTech,
                onChanged: (v) {
                  tick();
                  setState(() => _attachTech = v);
                },
              ),
              if (_attachTech) ...[
                Divider(
                  height: 1,
                  thickness: 0.5,
                  indent: 14,
                  endIndent: 14,
                  color: cs.outlineVariant.withValues(alpha: 0.35),
                ),
                InkWell(
                  onTap: () {
                    tick();
                    setState(() => _previewExpanded = !_previewExpanded);
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.terminal_rounded,
                          size: 16,
                          color: cs.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _previewExpanded
                                ? _fbTr(
                                    'Скрыть предпросмотр данных',
                                    'Hide attached data preview',
                                  )
                                : _fbTr(
                                    'Показать, что будет отправлено',
                                    'Preview attached diagnostics',
                                  ),
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: cs.primary,
                            ),
                          ),
                        ),
                        Icon(
                          _previewExpanded
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          size: 20,
                          color: cs.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
                ),
                if (_previewExpanded)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                    child: _TechPreviewBox(snap: snap),
                  ),
              ],
            ],
          ),
        ),

        if (_submitError != null) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: cs.errorContainer.withValues(alpha: 0.75),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Row(
              children: [
                Icon(Icons.error_outline_rounded, size: 18, color: cs.onErrorContainer),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _submitError!,
                    style: TextStyle(fontSize: 12.5, color: cs.onErrorContainer),
                  ),
                ),
              ],
            ),
          ),
        ],

        if (signedIn) ...[
          const SizedBox(height: 12),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(48),
              shape: const StadiumBorder(),
            ),
            onPressed: _submitting ? null : () => _submitDirect(snap),
            icon: _submitting
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2.2),
                  )
                : const Icon(Icons.send_rounded, size: 18),
            label: Text(
              _submitting
                  ? _fbTr('Отправляю…', 'Sending…')
                  : (isIdea
                      ? _fbTr('Отправить идею', 'Submit idea')
                      : _fbTr('Отправить баг-репорт', 'Submit bug report')),
              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14.5),
            ),
          ),
        ],

        const SizedBox(height: 14),

        // Flow B: Separate dedicated card/button -> @Poly_Music_UPD_bot
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: cs.surfaceContainer,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(
              color: cs.outlineVariant.withValues(alpha: 0.28),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: cs.primaryContainer,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    alignment: Alignment.center,
                    child: TelegramBrandIcon(
                      size: 18,
                      badge: false,
                      color: cs.onPrimaryContainer,
                    ),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _fbTr(
                            'Нужно приложить скриншот или видео?',
                            'Need to attach screenshots or video?',
                          ),
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          _fbTr(
                            'Откройте @Poly_Music_UPD_bot — удобно для фото, записи экрана и получения личного ответа в Telegram.',
                            'Open @Poly_Music_UPD_bot to attach photos, screen recordings, or receive a personal DM reply in Telegram.',
                          ),
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                            height: 1.32,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(44),
                  backgroundColor: cs.secondaryContainer,
                  foregroundColor: cs.onSecondaryContainer,
                  shape: const StadiumBorder(),
                ),
                onPressed: _openingTg ? null : () => _openTelegramBot(snap),
                icon: _openingTg
                    ? SizedBox(
                        width: 17,
                        height: 17,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: cs.onSecondaryContainer,
                        ),
                      )
                    : TelegramBrandIcon(
                        size: 17,
                        badge: false,
                        color: cs.onSecondaryContainer,
                      ),
                label: Text(
                  _openingTg
                      ? _fbTr('Открываю Telegram…', 'Opening Telegram…')
                      : _fbTr(
                          'Написать в @Poly_Music_UPD_bot',
                          'Open @Poly_Music_UPD_bot',
                        ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildMyTicketsView(BuildContext context, double hPad) {
    final cs = Theme.of(context).colorScheme;
    if (_ticketsLoading && _tickets == null) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 42),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_ticketsError && (_tickets == null || _tickets!.isEmpty)) {
      return Padding(
        padding: EdgeInsets.fromLTRB(hPad, 24, hPad, 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off_rounded, size: 36, color: cs.onSurfaceVariant),
            const SizedBox(height: 10),
            Text(
              _fbTr(
                'Не удалось загрузить обращения',
                'Could not load your tickets',
              ),
              textAlign: TextAlign.center,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              style: FilledButton.styleFrom(shape: const StadiumBorder()),
              onPressed: _loadTickets,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: Text(_fbTr('Повторить', 'Retry')),
            ),
          ],
        ),
      );
    }
    final list = _tickets ?? const <Map<String, dynamic>>[];
    if (list.isEmpty) {
      return Padding(
        padding: EdgeInsets.fromLTRB(hPad, 28, hPad, 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.mark_chat_read_rounded,
              size: 40,
              color: cs.onSurfaceVariant.withValues(alpha: 0.75),
            ),
            const SizedBox(height: 10),
            Text(
              _fbTr('Обращений пока нет', 'No tickets yet'),
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 4),
            Text(
              _fbTr(
                'Отправленные баг-репорты, идеи и ответы команды появятся здесь.',
                'Your submitted bug reports, feature ideas, and team replies will appear here.',
              ),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 16),
            FilledButton.tonalIcon(
              style: FilledButton.styleFrom(shape: const StadiumBorder()),
              onPressed: () {
                tick();
                setState(() => _tab = 'bug');
              },
              icon: const Icon(Icons.add_comment_rounded, size: 18),
              label: Text(_fbTr('Создать обращение', 'New feedback')),
            ),
          ],
        ),
      );
    }

    return ListView.separated(
      shrinkWrap: true,
      padding: EdgeInsets.fromLTRB(hPad, 2, hPad, 24),
      itemCount: list.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, idx) {
        final item = list[idx];
        final id = (item['id'] as num?)?.toInt() ?? 0;
        final expanded = _expandedTicketIds.contains(id);
        return _TicketCard(
          ticket: item,
          expanded: expanded,
          highlighted: widget.initialTicketId != null && widget.initialTicketId == id,
          onToggle: () {
            tick();
            setState(() {
              if (expanded) {
                _expandedTicketIds.remove(id);
              } else {
                _expandedTicketIds.add(id);
              }
            });
          },
        );
      },
    );
  }
}

class _TechPreviewBox extends StatelessWidget {
  const _TechPreviewBox({required this.snap});

  final _TechSnapshot snap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final trackLabel = snap.track ?? _fbTr('Ничего не играет', 'Nothing playing');
    final fullText = [
      'app_version: ${snap.appVersion}',
      'device: ${snap.device}',
      'track: $trackLabel',
      snap.logs,
    ].join('\n');

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${snap.appVersion} · ${snap.device}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurface,
                  ),
                ),
              ),
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () {
                  tick();
                  Clipboard.setData(ClipboardData(text: fullText));
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        _fbTr('Техданные скопированы', 'Diagnostics copied'),
                      ),
                    ),
                  );
                },
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    Icons.copy_rounded,
                    size: 15,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '${_fbTr('Трек', 'Track')}: $trackLabel',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 120),
            child: SingleChildScrollView(
              child: SelectableText(
                snap.logs,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11,
                  height: 1.32,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TicketStatusStyle {
  const _TicketStatusStyle({
    required this.label,
    required this.icon,
    required this.bg,
    required this.fg,
  });

  final String label;
  final IconData icon;
  final Color bg;
  final Color fg;
}

_TicketStatusStyle _resolveTicketStatus(String rawStatus, ColorScheme cs) {
  final isDark = cs.brightness == Brightness.dark;
  Color blendStatus(Color tint) => Color.alphaBlend(
        tint.withValues(alpha: isDark ? 0.22 : 0.30),
        cs.surfaceContainerHighest,
      );
  switch (rawStatus.toLowerCase()) {
    case 'in_progress':
    case 'work':
    case 'working':
      return _TicketStatusStyle(
        label: _fbTr('В работе', 'In progress'),
        icon: Icons.timelapse_rounded,
        bg: blendStatus(const Color(0xFFFFC145)),
        fg: isDark ? const Color(0xFFFFD56B) : const Color(0xFF6B4C00),
      );
    case 'planned':
    case 'plan':
      return _TicketStatusStyle(
        label: _fbTr('В планах', 'Planned'),
        icon: Icons.bookmark_added_rounded,
        bg: cs.primaryContainer,
        fg: cs.onPrimaryContainer,
      );
    case 'beta_check':
    case 'beta':
    case 'testing':
    case 'review':
      return _TicketStatusStyle(
        label: _fbTr('На проверке', 'In review'),
        icon: Icons.science_rounded,
        bg: cs.tertiaryContainer,
        fg: cs.onTertiaryContainer,
      );
    case 'resolved':
    case 'fixed':
    case 'done':
      return _TicketStatusStyle(
        label: _fbTr('Готово', 'Done'),
        icon: Icons.check_circle_rounded,
        bg: blendStatus(const Color(0xFF34D399)),
        fg: isDark ? const Color(0xFF7CE8AE) : const Color(0xFF0E5A34),
      );
    case 'closed':
    case 'rejected':
      return _TicketStatusStyle(
        label: _fbTr('Закрыт', 'Closed'),
        icon: Icons.archive_rounded,
        bg: cs.surfaceContainerHighest,
        fg: cs.onSurfaceVariant,
      );
    case 'open':
    default:
      return _TicketStatusStyle(
        label: _fbTr('Открыт', 'Open'),
        icon: Icons.radio_button_checked_rounded,
        bg: cs.secondaryContainer,
        fg: cs.onSecondaryContainer,
      );
  }
}

DateTime? _parseEpoch(Object? v) {
  if (v is! num) return null;
  final n = v.toInt();
  if (n <= 0) return null;
  return DateTime.fromMillisecondsSinceEpoch(n < 100000000000 ? n * 1000 : n);
}

class _ThreadMsg {
  const _ThreadMsg({
    required this.isAdmin,
    required this.body,
    required this.hasMedia,
    this.at,
  });

  final bool isAdmin;
  final String body;
  final bool hasMedia;
  final DateTime? at;
}

List<_ThreadMsg> _extractThreadMessages(Map<String, dynamic> ticket) {
  final out = <_ThreadMsg>[];
  final topText = _stripSimpleHtml((ticket['text'] as String?) ?? '');
  final createdAt = _parseEpoch(ticket['created_at']);
  final rawMsgs = ticket['messages'];

  var hasUserOpening = false;
  if (rawMsgs is List) {
    for (final raw in rawMsgs) {
      if (raw is! Map) continue;
      final sender = ((raw['sender'] as String?) ?? '').toLowerCase();
      final isAdmin = sender == 'admin' ||
          sender == 'support' ||
          sender == 'system' ||
          raw['is_admin'] == true;
      if (!isAdmin) hasUserOpening = true;
      final body = _stripSimpleHtml(
        (raw['body'] as String?) ?? (raw['text'] as String?) ?? '',
      );
      final hasMedia = raw['has_media'] == true || raw['media_kind'] != null;
      if (body.isEmpty && !hasMedia) continue;
      out.add(
        _ThreadMsg(
          isAdmin: isAdmin,
          body: body,
          hasMedia: hasMedia,
          at: _parseEpoch(raw['created_at']),
        ),
      );
    }
  }

  if (!hasUserOpening && (topText.isNotEmpty || ticket['media_kind'] != null)) {
    out.insert(
      0,
      _ThreadMsg(
        isAdmin: false,
        body: topText,
        hasMedia: ticket['media_kind'] != null,
        at: createdAt,
      ),
    );
  }

  final fallbackReply = _stripSimpleHtml(
    (ticket['admin_reply'] as String?) ?? (ticket['reply'] as String?) ?? '',
  );
  if (fallbackReply.isNotEmpty && !out.any((m) => m.isAdmin && m.body == fallbackReply)) {
    out.add(
      _ThreadMsg(
        isAdmin: true,
        body: fallbackReply,
        hasMedia: false,
        at: _parseEpoch(ticket['updated_at']),
      ),
    );
  }

  return out;
}

class _TicketCard extends StatelessWidget {
  const _TicketCard({
    required this.ticket,
    required this.expanded,
    required this.highlighted,
    required this.onToggle,
  });

  final Map<String, dynamic> ticket;
  final bool expanded;
  final bool highlighted;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final id = (ticket['id'] as num?)?.toInt() ?? 0;
    final kind = (ticket['kind'] as String?) == 'idea' ? 'idea' : 'bug';
    final statusRaw = (ticket['status'] as String?) ?? 'open';
    final st = _resolveTicketStatus(statusRaw, cs);
    final updatedAt = _parseEpoch(ticket['updated_at']) ?? _parseEpoch(ticket['created_at']);
    final thread = _extractThreadMessages(ticket);
    final previewText = thread.isNotEmpty
        ? (thread.first.body.isNotEmpty
            ? thread.first.body
            : _fbTr('Вложение в Telegram', 'Media attachment in Telegram'))
        : _fbTr('Без текста', 'No text');
    final adminCount = thread.where((m) => m.isAdmin).length;

    return Material(
      color: cs.surfaceContainer,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(
          color: highlighted
              ? cs.primary.withValues(alpha: 0.55)
              : cs.outlineVariant.withValues(alpha: 0.30),
          width: highlighted ? 1.4 : 0.8,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        kind == 'idea'
                            ? Icons.lightbulb_rounded
                            : Icons.bug_report_rounded,
                        size: 17,
                        color: cs.primary,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        id > 0 ? '#$id' : (kind == 'idea' ? _fbTr('Идея', 'Idea') : _fbTr('Баг', 'Bug')),
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      if (updatedAt != null) ...[
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            '· ${relTime(updatedAt)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ] else
                        const Spacer(),
                      if (updatedAt != null) const Spacer(),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 4,
                        ),
                        decoration: ShapeDecoration(
                          color: st.bg,
                          shape: const StadiumBorder(),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(st.icon, size: 12, color: st.fg),
                            const SizedBox(width: 4),
                            Text(
                              st.label,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w800,
                                color: st.fg,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        expanded
                            ? Icons.expand_less_rounded
                            : Icons.expand_more_rounded,
                        size: 20,
                        color: cs.onSurfaceVariant,
                      ),
                    ],
                  ),
                  if (!expanded) ...[
                    const SizedBox(height: 6),
                    Text(
                      previewText,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: cs.onSurface,
                        height: 1.3,
                      ),
                    ),
                    if (adminCount > 0) ...[
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          Icon(
                            Icons.support_agent_rounded,
                            size: 14,
                            color: cs.primary,
                          ),
                          const SizedBox(width: 5),
                          Flexible(
                            child: Text(
                              _fbTr(
                                'Есть ответ от команды ($adminCount)',
                                'Team reply ($adminCount)',
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: cs.primary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ),
          if (expanded) ...[
            Divider(
              height: 1,
              thickness: 0.5,
              color: cs.outlineVariant.withValues(alpha: 0.35),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < thread.length; i++) ...[
                    if (i > 0) const SizedBox(height: 10),
                    _ThreadBubble(msg: thread[i]),
                  ],
                  if ((ticket['track'] as String?)?.isNotEmpty == true) ...[
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Icon(
                          Icons.music_note_rounded,
                          size: 14,
                          color: cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            ticket['track'] as String,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: cs.onSurfaceVariant,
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
        ],
      ),
    );
  }
}

class _ThreadBubble extends StatelessWidget {
  const _ThreadBubble({required this.msg});

  final _ThreadMsg msg;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bg = msg.isAdmin
        ? Color.alphaBlend(
            cs.primaryContainer.withValues(alpha: 0.52),
            cs.surfaceContainerHigh,
          )
        : cs.surfaceContainerHigh;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(16),
        border: msg.isAdmin
            ? Border.all(color: cs.primary.withValues(alpha: 0.28))
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                msg.isAdmin ? Icons.support_agent_rounded : Icons.person_rounded,
                size: 15,
                color: msg.isAdmin ? cs.primary : cs.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  msg.isAdmin
                      ? _fbTr('Команда Poly Music', 'Poly Music Team')
                      : _fbTr('Вы', 'You'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    color: msg.isAdmin ? cs.primary : cs.onSurfaceVariant,
                  ),
                ),
              ),
              if (msg.at != null)
                Text(
                  relTime(msg.at!),
                  style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                ),
            ],
          ),
          if (msg.body.isNotEmpty) ...[
            const SizedBox(height: 5),
            SelectableText(
              msg.body,
              style: TextStyle(
                fontSize: 13,
                color: cs.onSurface,
                height: 1.35,
              ),
            ),
          ],
          if (msg.hasMedia) ...[
            const SizedBox(height: 5),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.attachment_rounded, size: 14, color: cs.primary),
                const SizedBox(width: 4),
                Text(
                  _fbTr('Медиафайл в Telegram', 'Media attached via Telegram'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: cs.primary,
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Navigates to [AccountPage] when signed in, or shows [AuthPage] with a clean
/// back button and auto-returns to the feedback sheet once authentication completes.
class _FeedbackAccountGateway extends StatefulWidget {
  const _FeedbackAccountGateway();

  @override
  State<_FeedbackAccountGateway> createState() => _FeedbackAccountGatewayState();
}

class _FeedbackAccountGatewayState extends State<_FeedbackAccountGateway> {
  late final bool _startedUnauthed = !Api.instance.signedIn;

  @override
  void initState() {
    super.initState();
    Api.instance.account.addListener(_onAuth);
  }

  @override
  void dispose() {
    Api.instance.account.removeListener(_onAuth);
    super.dispose();
  }

  void _onAuth() {
    if (_startedUnauthed && Api.instance.signedIn && mounted) {
      Navigator.of(context).maybePop();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_startedUnauthed && Api.instance.signedIn) {
      return const AccountPage();
    }
    return Stack(
      children: [
        const AuthPage(),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: IconButton.filledTonal(
              onPressed: () => Navigator.of(context).maybePop(),
              icon: const Icon(Icons.arrow_back_rounded),
              tooltip: _fbTr('Назад', 'Back'),
            ),
          ),
        ),
      ],
    );
  }
}

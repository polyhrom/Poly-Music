import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'account_page.dart' show AccountPage;
import 'api.dart' show Account, Api, ApiException;
import 'audio.dart' show PolyAudioHandler;
import 'auth_page.dart' show AuthPage;
import 'desktop/desktop_theme_tokens.dart' show DesktopNavScope, DesktopTokens;
import 'flow_surface.dart'
    show FlowPlasmaTarget, FlowSurfaceCanvas, FlowSurfaceMode;
import 'i18n.dart' show appLang;
import 'main.dart' show audio, startupReport;
import 'poly_settings_controls.dart' show PolySettingsSwitch;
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
  final dark = Theme.of(context).brightness == Brightness.dark;
  final sheetBg = dark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
  final borderCol = (dark ? Colors.white : const Color(0xFF101012))
      .withValues(alpha: dark ? 0.13 : 0.12);
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    backgroundColor: sheetBg,
    shape: RoundedRectangleBorder(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
      side: BorderSide(color: borderCol, width: 1),
    ),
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

/// Centered modal dialog variant for Desktop (`Windows`) matching Flow Surface.
Future<void> showDesktopFeedbackDialog(
  BuildContext context, {
  String initialKind = 'bug',
  int? initialTicketId,
}) {
  tick();
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) {
      final dark = Theme.of(ctx).brightness == Brightness.dark;
      final bg = dark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
      final borderCol = dark
          ? Colors.white.withValues(alpha: 0.10)
          : Colors.black.withValues(alpha: 0.10);
      final body = Theme(
        data: _solidDarkFeedbackTheme(ctx),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 500, maxHeight: 700),
          child: _FeedbackSheet(
            initialKind: initialKind,
            initialTicketId: initialTicketId,
            showCloseButton: true,
          ),
        ),
      );
      return Dialog(
        backgroundColor: bg,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: borderCol, width: 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: body,
      );
    },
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
          final isDark = Theme.of(context).brightness == Brightness.dark;
          final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
          final inkSoft = ink.withValues(alpha: isDark ? 0.48 : 0.56);
          final inkMute = ink.withValues(alpha: isDark ? 0.38 : 0.44);
          final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);
          final signedIn = Api.instance.signedIn;

          return Padding(
            padding: const EdgeInsets.only(top: 16),
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 18),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: hairline, width: 1),
                  bottom: BorderSide(color: hairline, width: 1),
                ),
              ),
              child: LayoutBuilder(
                builder: (context, c) {
                  final wide = c.maxWidth >= 560;
                  final info = Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _fbTr('ПОДДЕРЖКА', 'SUPPORT'),
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.6,
                          color: inkMute,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _fbTr(
                          'Нашли баг или есть идея?',
                          'Found a bug or have an idea?',
                        ),
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: ink,
                          height: 1.2,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        _fbTr(
                          'Напишите прямо из приложения или пришлите скриншот боту — ответим лично',
                          'Send right from the app or share media via Telegram — we read everything',
                        ),
                        style: TextStyle(
                          fontSize: 12.2,
                          color: inkSoft,
                          height: 1.35,
                        ),
                      ),
                    ],
                  );

                  final actions = Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      _QuickActionPill(
                        label: _fbTr('Сообщить о баге', 'Report a bug'),
                        filled: true,
                        onTap: () => _openFeedback(context, 'bug'),
                      ),
                      _QuickActionPill(
                        label: _fbTr('Предложить идею', 'Suggest an idea'),
                        filled: false,
                        onTap: () => _openFeedback(context, 'idea'),
                      ),
                      if (signedIn)
                        _MyTicketsPill(
                          onTap: () => _openFeedback(context, 'my'),
                        ),
                    ],
                  );

                  if (wide) {
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(child: info),
                        const SizedBox(width: 20),
                        actions,
                      ],
                    );
                  }
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      info,
                      const SizedBox(height: 14),
                      actions,
                    ],
                  );
                },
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
    required this.label,
    required this.filled,
    required this.onTap,
  });

  final String label;
  final bool filled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final bg = filled ? ink : ink.withValues(alpha: isDark ? 0.06 : 0.05);
    final fg = filled
        ? (isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF))
        : ink.withValues(alpha: 0.88);
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        hoverColor: filled ? null : ink.withValues(alpha: 0.10),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: filled ? 18 : 16,
            vertical: 9,
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.6,
              fontWeight: FontWeight.w600,
              color: fg,
            ),
          ),
        ),
      ),
    );
  }
}

class _MyTicketsPill extends StatelessWidget {
  const _MyTicketsPill({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    return Material(
      color: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(999),
        side: BorderSide(color: ink.withValues(alpha: isDark ? 0.13 : 0.14)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        hoverColor: ink.withValues(alpha: 0.06),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 9),
          child: Text(
            _fbTr('Мои обращения', 'My tickets'),
            style: TextStyle(
              fontSize: 12.6,
              fontWeight: FontWeight.w600,
              color: ink.withValues(alpha: 0.84),
            ),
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
    final curId = cur == null
        ? null
        : (cur.source == 'local' ? '<redacted>' : cur.id);
    final track = cur != null
        ? _capChars('${cur.artist} — ${cur.title} [${cur.source}:$curId]', 160)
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
        final candidate = await Api.instance.createFeedbackContext(
          kind: _activeKind,
          appVersion: _attachTech ? snap.appVersion : null,
          device: _attachTech ? snap.device : null,
          track: _attachTech ? snap.track : null,
          logs: _attachTech ? snap.logs : null,
          timeout: const Duration(seconds: 4),
        );
        if (Api.isValidTelegramAuthUrl(candidate)) {
          targetUrl = candidate;
        }
      } catch (_) {
        targetUrl = _kTelegramBotFallbackUrl;
      }
    }
    try {
      final safeUrl = Api.isValidTelegramAuthUrl(targetUrl)
          ? targetUrl
          : _kTelegramBotFallbackUrl;
      final uri = Uri.parse(safeUrl);
      final launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!launched && safeUrl != _kTelegramBotFallbackUrl) {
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
          final dark = Theme.of(context).brightness == Brightness.dark;
          final bg = dark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
          final ink = dark ? Colors.white : const Color(0xFF101012);
          final inkSoft = ink.withValues(alpha: dark ? 0.56 : 0.58);
          final borderCol = ink.withValues(alpha: dark ? 0.09 : 0.10);
          final subtleBg = ink.withValues(alpha: dark ? 0.055 : 0.05);
          final signedIn = Api.instance.signedIn;
          final narrow = mq.size.width < 360;
          final hPad = narrow ? 16.0 : 26.0;
          final snap = _captureSnapshot(context);
          final isMyTab = _tab == 'my' && signedIn;

          final tabItems = <(String, String)>[
            ('bug', _fbTr('Баг', 'Bug')),
            ('idea', _fbTr('Идея', 'Idea')),
            if (signedIn) ('my', _fbTr('Мои обращения', 'My tickets')),
          ];

          final plasmaTarget = FlowPlasmaTarget(
            centerX: 0.86,
            centerY: 0.07,
            spread: 0.54,
            intensity: isMyTab ? 0.64 : 0.72,
            paletteMix: isMyTab ? 1.0 : 0.0,
            safeLeftPx: 270,
            minSafeLeft: 0.54,
            maxSafeLeft: 0.68,
          );

          return Padding(
            padding: EdgeInsets.only(bottom: mq.viewInsets.bottom),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: mq.size.height * 0.90),
              child: ClampedTextScale.chrome(
                child: ColoredBox(
                  color: bg,
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: IgnorePointer(
                          child: FlowSurfaceCanvas(
                            mode: FlowSurfaceMode.halftoneWave,
                            isLight: !dark,
                            plasmaTarget: plasmaTarget,
                          ),
                        ),
                      ),
                      Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Padding(
                            padding: EdgeInsets.fromLTRB(
                              hPad,
                              widget.showCloseButton ? 24 : 6,
                              hPad,
                              16,
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Expanded(
                                  child: Text(
                                    _fbTr('Обратная связь', 'Feedback & Ideas'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: narrow ? 20 : 22,
                                      fontWeight: FontWeight.w800,
                                      letterSpacing: -0.55,
                                      color: ink,
                                    ),
                                  ),
                                ),
                                if (isMyTab) ...[
                                  Material(
                                    color: subtleBg,
                                    shape: const CircleBorder(),
                                    clipBehavior: Clip.antiAlias,
                                    child: InkWell(
                                      onTap: _ticketsLoading ? null : _loadTickets,
                                      child: SizedBox(
                                        width: 30,
                                        height: 30,
                                        child: Icon(
                                          Icons.refresh_rounded,
                                          size: 15,
                                          color: inkSoft,
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                if (widget.showCloseButton)
                                  Material(
                                    color: subtleBg,
                                    shape: const CircleBorder(),
                                    clipBehavior: Clip.antiAlias,
                                    child: InkWell(
                                      onTap: () => Navigator.of(context).pop(),
                                      child: SizedBox(
                                        width: 30,
                                        height: 30,
                                        child: Icon(
                                          Icons.close_rounded,
                                          size: 15,
                                          color: inkSoft,
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          // Exact _SideModeSwitch monochrome tabs (pure text + crisp 2px ink bar)
                          Container(
                            margin: EdgeInsets.symmetric(horizontal: hPad),
                            decoration: BoxDecoration(
                              border: Border(
                                bottom: BorderSide(color: borderCol, width: 1),
                              ),
                            ),
                            child: Row(
                              children: [
                                for (var i = 0; i < tabItems.length; i++) ...[
                                  if (i > 0) const SizedBox(width: 18),
                                  _FlowUnderlineTab(
                                    label: tabItems[i].$2,
                                    active: _tab == tabItems[i].$1,
                                    onTap: () {
                                      final next = tabItems[i].$1;
                                      if (next == _tab) return;
                                      tick();
                                      setState(() {
                                        _tab = next;
                                        _submitError = null;
                                        if (next != 'my') {
                                          _submittedTicketId = null;
                                        }
                                      });
                                      if (next == 'my') _loadTickets();
                                    },
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(height: 18),
                          Flexible(
                            child: isMyTab
                                ? _buildMyTicketsView(context, hPad)
                                : SingleChildScrollView(
                                    padding:
                                        EdgeInsets.fromLTRB(hPad, 0, hPad, 24),
                                    child: _submittedTicketId != null
                                        ? _buildSuccessCard(
                                            context, _submittedTicketId!)
                                        : _buildComposeBody(
                                            context, snap, signedIn),
                                  ),
                          ),
                        ],
                      ),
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

  Widget _buildSuccessCard(BuildContext context, int ticketId) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ink = dark ? Colors.white : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: dark ? 0.52 : 0.58);
    final borderCol = ink.withValues(alpha: dark ? 0.09 : 0.10);
    final subtleBg = ink.withValues(alpha: dark ? 0.06 : 0.05);
    final priBg = ink;
    final priFg = dark ? const Color(0xFF050506) : Colors.white;
    final isIdea = _activeKind == 'idea';

    return Container(
      padding: const EdgeInsets.fromLTRB(20, 24, 20, 20),
      decoration: BoxDecoration(
        color: ink.withValues(alpha: dark ? 0.03 : 0.025),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: borderCol, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: priBg,
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: Icon(Icons.check_rounded, size: 24, color: priFg),
          ),
          const SizedBox(height: 14),
          if (ticketId > 0)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
              decoration: BoxDecoration(
                color: subtleBg,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: borderCol),
              ),
              child: Text(
                _fbTr('Обращение #$ticketId', 'Ticket #$ticketId'),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: ink,
                ),
              ),
            ),
          const SizedBox(height: 10),
          Text(
            isIdea
                ? _fbTr('Идея отправлена', 'Idea submitted')
                : _fbTr('Баг-репорт отправлен', 'Bug report submitted'),
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.4,
              color: ink,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            _fbTr(
              'Команда Poly Music получит ваше сообщение. Когда статус изменится или придёт ответ, вы увидите уведомление.',
              'The Poly Music team has received your message. You will get a notification when the status changes or a reply arrives.',
            ),
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.6, color: inkSoft, height: 1.42),
          ),
          const SizedBox(height: 20),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              if (Api.instance.signedIn)
                Material(
                  color: subtleBg,
                  borderRadius: BorderRadius.circular(999),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () {
                      tick();
                      setState(() {
                        _submittedTicketId = null;
                        _tab = 'my';
                      });
                      _loadTickets();
                    },
                    borderRadius: BorderRadius.circular(999),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      child: Text(
                        _fbTr('Мои обращения', 'My tickets'),
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: ink,
                        ),
                      ),
                    ),
                  ),
                ),
              Material(
                color: priBg,
                borderRadius: BorderRadius.circular(999),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () => Navigator.of(context).pop(),
                  borderRadius: BorderRadius.circular(999),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 10,
                    ),
                    child: Text(
                      _fbTr('Готово', 'Done'),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: priFg,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: () {
              tick();
              setState(() => _submittedTicketId = null);
            },
            style: TextButton.styleFrom(foregroundColor: inkSoft),
            child: Text(
              _fbTr('Отправить ещё', 'Send another'),
              style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
            ),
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
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ink = dark ? Colors.white : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: dark ? 0.46 : 0.54);
    final fieldBg = dark ? Colors.white.withValues(alpha: 0.03) : Colors.white;
    final subtleBg = ink.withValues(alpha: dark ? 0.06 : 0.05);
    final borderCol = ink.withValues(alpha: dark ? 0.095 : 0.10);
    final focusCol = ink.withValues(alpha: dark ? 0.28 : 0.34);
    final primaryBg = ink;
    final primaryFg = dark ? const Color(0xFF050506) : Colors.white;
    final isIdea = _activeKind == 'idea';
    final trimmedLen = _textCtrl.text.trim().characters.length;
    final showShortHint = _touched && trimmedLen < 4;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (signedIn) ...[
          TextField(
            controller: _textCtrl,
            minLines: 4,
            maxLines: 6,
            maxLength: 2000,
            textCapitalization: TextCapitalization.sentences,
            onChanged: (_) => setState(() {}),
            style: TextStyle(fontSize: 13.2, color: ink, height: 1.48),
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
              hintStyle: TextStyle(color: inkSoft, fontSize: 13.2),
              hintMaxLines: 3,
              counterStyle: TextStyle(
                fontSize: 11,
                color: ink.withValues(alpha: 0.32),
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
              errorText: showShortHint
                  ? _fbTr(
                      'Введите хотя бы 4 символа',
                      'Please enter at least 4 characters',
                    )
                  : null,
              filled: true,
              fillColor: fieldBg,
              contentPadding: const EdgeInsets.fromLTRB(15, 13, 15, 13),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: borderCol, width: 1),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: borderCol, width: 1),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: focusCol, width: 1.2),
              ),
            ),
          ),
        ] else ...[
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: fieldBg,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: borderCol),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _fbTr(
                    'Войдите для отправки прямо из приложения',
                    'Sign in to submit directly inside the app',
                  ),
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: ink,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  _fbTr(
                    'С аккаунтом вы сможете отправлять обращения в один клик и получать уведомления об ответах команды. Или напишите боту в Telegram ниже.',
                    'Signing in lets you submit in one tap and get reply notifications in the app — or use the Telegram bot below.',
                  ),
                  style: TextStyle(
                    fontSize: 12.5,
                    color: inkSoft,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 14),
                Material(
                  color: primaryBg,
                  borderRadius: BorderRadius.circular(999),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: _openSignIn,
                    borderRadius: BorderRadius.circular(999),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 10,
                      ),
                      child: Text(
                        _fbTr('Войти в аккаунт', 'Sign in'),
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: primaryFg,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],

        // Clean hairline-top & hairline-bottom diagnostics toggle (no nested grey box)
        const SizedBox(height: 8),
        Container(
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: borderCol, width: 1),
              bottom: BorderSide(color: borderCol, width: 1),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 11),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _fbTr('Прикрепить техданные', 'Attach technical data'),
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: ink,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _fbTr(
                              'Версия, система, текущий трек и диагностика',
                              'App version, OS, current track & diagnostics',
                            ),
                            style: TextStyle(fontSize: 11.5, color: inkSoft),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    PolySettingsSwitch(
                      value: _attachTech,
                      onChanged: (v) {
                        tick();
                        setState(() => _attachTech = v);
                      },
                    ),
                  ],
                ),
              ),
              if (_attachTech) ...[
                InkWell(
                  onTap: () {
                    tick();
                    setState(() => _previewExpanded = !_previewExpanded);
                  },
                  borderRadius: BorderRadius.circular(6),
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 10, top: 2),
                    child: Row(
                      children: [
                        Icon(Icons.terminal_rounded, size: 14, color: inkSoft),
                        const SizedBox(width: 7),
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
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: ink.withValues(alpha: 0.64),
                            ),
                          ),
                        ),
                        Icon(
                          _previewExpanded
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          size: 17,
                          color: inkSoft,
                        ),
                      ],
                    ),
                  ),
                ),
                if (_previewExpanded)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: _TechPreviewBox(snap: snap),
                  ),
              ],
            ],
          ),
        ),

        if (_submitError != null) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: cs.errorContainer.withValues(alpha: 0.75),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              children: [
                Icon(Icons.error_outline_rounded,
                    size: 17, color: cs.onErrorContainer),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _submitError!,
                    style:
                        TextStyle(fontSize: 12.5, color: cs.onErrorContainer),
                  ),
                ),
              ],
            ),
          ),
        ],

        if (signedIn) ...[
          const SizedBox(height: 18),
          Align(
            alignment: Alignment.centerLeft,
            child: Container(
              decoration: BoxDecoration(
                color: primaryBg,
                borderRadius: BorderRadius.circular(999),
                boxShadow: [
                  BoxShadow(
                    color: ink.withValues(alpha: dark ? 0.10 : 0.12),
                    blurRadius: 12,
                  ),
                ],
              ),
              child: Material(
                color: Colors.transparent,
                borderRadius: BorderRadius.circular(999),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: _submitting ? null : () => _submitDirect(snap),
                  borderRadius: BorderRadius.circular(999),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 22,
                      vertical: 11,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_submitting) ...[
                          SizedBox(
                            width: 15,
                            height: 15,
                            child: PolyLiquidLoader(
                              strokeWidth: 2.0,
                              color: primaryFg,
                            ),
                          ),
                          const SizedBox(width: 8),
                        ],
                        Text(
                          _submitting
                              ? _fbTr('Отправляю…', 'Sending…')
                              : (isIdea
                                  ? _fbTr('Отправить идею', 'Submit idea')
                                  : _fbTr(
                                      'Отправить баг-репорт',
                                      'Submit bug report',
                                    )),
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.1,
                            color: primaryFg,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],

        const SizedBox(height: 20),

        // Clean hairline-top Telegram bot footer
        Container(
          padding: const EdgeInsets.only(top: 14),
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: borderCol, width: 1)),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _fbTr(
                        'Нужно приложить скриншот или видео?',
                        'Need to attach screenshots or video?',
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.2,
                        fontWeight: FontWeight.w600,
                        color: ink.withValues(alpha: 0.84),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _fbTr(
                        '@Poly_Music_UPD_bot в Telegram',
                        '@Poly_Music_UPD_bot on Telegram',
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.2, color: inkSoft),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Material(
                color: subtleBg,
                borderRadius: BorderRadius.circular(999),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: _openingTg ? null : () => _openTelegramBot(snap),
                  borderRadius: BorderRadius.circular(999),
                  hoverColor: ink.withValues(alpha: 0.10),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 15,
                      vertical: 8,
                    ),
                    child: _openingTg
                        ? SizedBox(
                            width: 14,
                            height: 14,
                            child: PolyLiquidLoader(
                              strokeWidth: 2,
                              color: ink,
                            ),
                          )
                        : Text(
                            _fbTr('Открыть', 'Open'),
                            style: TextStyle(
                              fontSize: 12.2,
                              fontWeight: FontWeight.w600,
                              color: ink.withValues(alpha: 0.88),
                            ),
                          ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildMyTicketsView(BuildContext context, double hPad) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ink = dark ? Colors.white : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: dark ? 0.50 : 0.56);
    final inkMute = ink.withValues(alpha: dark ? 0.36 : 0.42);
    final borderCol = ink.withValues(alpha: dark ? 0.09 : 0.10);
    final subtleBg = ink.withValues(alpha: dark ? 0.06 : 0.05);

    if (_ticketsLoading && _tickets == null) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 42),
        child: Center(child: PolyLiquidLoader()),
      );
    }
    if (_ticketsError && (_tickets == null || _tickets!.isEmpty)) {
      return Padding(
        padding: EdgeInsets.fromLTRB(hPad, 28, hPad, 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off_rounded, size: 32, color: inkMute),
            const SizedBox(height: 10),
            Text(
              _fbTr(
                'Не удалось загрузить обращения',
                'Could not load your tickets',
              ),
              textAlign: TextAlign.center,
              style: TextStyle(fontWeight: FontWeight.w700, color: ink),
            ),
            const SizedBox(height: 14),
            Material(
              color: subtleBg,
              borderRadius: BorderRadius.circular(999),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: _loadTickets,
                borderRadius: BorderRadius.circular(999),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 9,
                  ),
                  child: Text(
                    _fbTr('Повторить', 'Retry'),
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: ink,
                    ),
                  ),
                ),
              ),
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
            Icon(Icons.inbox_outlined, size: 34, color: inkMute),
            const SizedBox(height: 10),
            Text(
              _fbTr('Обращений пока нет', 'No tickets yet'),
              style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w700,
                color: ink,
              ),
            ),
            const SizedBox(height: 5),
            Text(
              _fbTr(
                'Отправленные баг-репорты, идеи и ответы команды появятся здесь.',
                'Your submitted bug reports, feature ideas, and team replies will appear here.',
              ),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.5, color: inkSoft, height: 1.4),
            ),
            const SizedBox(height: 16),
            Material(
              color: ink,
              borderRadius: BorderRadius.circular(999),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () {
                  tick();
                  setState(() => _tab = 'bug');
                },
                borderRadius: BorderRadius.circular(999),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 10,
                  ),
                  child: Text(
                    _fbTr('Создать обращение', 'New feedback'),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: dark ? const Color(0xFF050506) : Colors.white,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }

    return ListView.separated(
      shrinkWrap: true,
      padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 24),
      itemCount: list.length,
      separatorBuilder: (_, _) => Divider(height: 1, thickness: 1, color: borderCol),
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
          onReplied: _loadTickets,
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
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ink = dark ? Colors.white : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: dark ? 0.50 : 0.56);
    final borderCol = ink.withValues(alpha: dark ? 0.09 : 0.10);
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
        color: ink.withValues(alpha: dark ? 0.03 : 0.025),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: borderCol, width: 1),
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
                    fontWeight: FontWeight.w600,
                    color: ink,
                  ),
                ),
              ),
              InkWell(
                borderRadius: BorderRadius.circular(6),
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
                  child: Icon(Icons.copy_rounded, size: 14, color: inkSoft),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '${_fbTr('Трек', 'Track')}: $trackLabel',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11.5, color: inkSoft),
          ),
          const SizedBox(height: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 110),
            child: SingleChildScrollView(
              child: SelectableText(
                snap.logs,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11,
                  height: 1.32,
                  color: inkSoft,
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
    required this.onReplied,
  });

  final Map<String, dynamic> ticket;
  final bool expanded;
  final bool highlighted;
  final VoidCallback onToggle;
  final Future<void> Function() onReplied;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ink = dark ? Colors.white : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: dark ? 0.56 : 0.62);
    final inkMute = ink.withValues(alpha: dark ? 0.38 : 0.44);
    final borderCol = ink.withValues(alpha: dark ? 0.10 : 0.11);
    final id = (ticket['id'] as num?)?.toInt() ?? 0;
    final kind = (ticket['kind'] as String?) == 'idea' ? 'idea' : 'bug';
    final statusRaw = ((ticket['status'] as String?) ?? 'open').toLowerCase();
    final st = _resolveTicketStatus(statusRaw, cs);
    final isClosed = statusRaw == 'closed' || statusRaw == 'rejected';
    final isDone = statusRaw == 'resolved' ||
        statusRaw == 'fixed' ||
        statusRaw == 'done' ||
        isClosed;
    final updatedAt =
        _parseEpoch(ticket['updated_at']) ?? _parseEpoch(ticket['created_at']);
    final thread = _extractThreadMessages(ticket);
    final previewText = thread.isNotEmpty
        ? (thread.first.body.isNotEmpty
            ? thread.first.body
            : _fbTr('Вложение в Telegram', 'Media attachment in Telegram'))
        : _fbTr('Без текста', 'No text');
    final adminCount = thread.where((m) => m.isAdmin).length;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: onToggle,
            borderRadius: BorderRadius.circular(10),
            splashFactory: NoSplash.splashFactory,
            highlightColor: Colors.transparent,
            hoverColor: ink.withValues(alpha: 0.025),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Text(
                      id > 0
                          ? '#$id'
                          : (kind == 'idea'
                              ? _fbTr('Идея', 'Idea')
                              : _fbTr('Баг', 'Bug')),
                      style: TextStyle(
                        fontSize: 13.2,
                        fontWeight: FontWeight.w700,
                        color: ink,
                      ),
                    ),
                    if (updatedAt != null) ...[
                      const SizedBox(width: 7),
                      Flexible(
                        child: Text(
                          '· ${relTime(updatedAt)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.6, color: inkMute),
                        ),
                      ),
                    ],
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 3.5,
                      ),
                      decoration: BoxDecoration(
                        color: isDone
                            ? Colors.transparent
                            : ink.withValues(alpha: dark ? 0.06 : 0.05),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: isDone
                              ? ink.withValues(alpha: 0.08)
                              : borderCol,
                          width: 1,
                        ),
                      ),
                      child: Text(
                        st.label,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: isDone
                              ? inkMute
                              : ink.withValues(alpha: 0.80),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      expanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      size: 18,
                      color: inkMute,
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
                      fontSize: 12.6,
                      color: inkSoft,
                      height: 1.42,
                    ),
                  ),
                  if (adminCount > 0) ...[
                    const SizedBox(height: 6),
                    Text(
                      _fbTr(
                        'Есть ответ от команды ($adminCount)',
                        'Team reply ($adminCount)',
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: ink.withValues(alpha: 0.86),
                      ),
                    ),
                  ],
                ],
              ],
            ),
          ),
          if (expanded) ...[
            const SizedBox(height: 12),
            for (var i = 0; i < thread.length; i++) ...[
              if (i > 0) const SizedBox(height: 10),
              _ThreadBubble(msg: thread[i]),
            ],
            if ((ticket['track'] as String?)?.isNotEmpty == true) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  Icon(Icons.music_note_rounded, size: 13, color: inkMute),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Text(
                      ticket['track'] as String,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: inkMute),
                    ),
                  ),
                ],
              ),
            ],
            if (id > 0) ...[
              const SizedBox(height: 12),
              _TicketReplyComposer(
                key: ValueKey('ticket_reply_$id'),
                ticketId: id,
                isClosed: isClosed,
                onReplied: onReplied,
              ),
            ],
          ],
        ],
      ),
    );
  }
}

class _TicketReplyComposer extends StatefulWidget {
  const _TicketReplyComposer({
    super.key,
    required this.ticketId,
    required this.isClosed,
    required this.onReplied,
  });

  final int ticketId;
  final bool isClosed;
  final Future<void> Function() onReplied;

  @override
  State<_TicketReplyComposer> createState() => _TicketReplyComposerState();
}

class _TicketReplyComposerState extends State<_TicketReplyComposer> {
  final TextEditingController _ctrl = TextEditingController();
  final FocusNode _focus = FocusNode();
  bool _sending = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocusChanged);
    _ctrl.addListener(_onTextChanged);
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  void _onTextChanged() {
    if (!mounted) return;
    if (_error != null && _ctrl.text.trim().characters.length >= 2) {
      setState(() => _error = null);
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocusChanged);
    _ctrl.removeListener(_onTextChanged);
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    if (_sending) return;
    final trimmed = _ctrl.text.trim();
    if (trimmed.characters.length < 2) {
      setState(() {
        _error = _fbTr(
          'Введите хотя бы 2 символа',
          'Enter at least 2 characters',
        );
      });
      return;
    }
    tick();
    FocusScope.of(context).unfocus();
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      await Api.instance.replyFeedbackTicket(
        ticketId: widget.ticketId,
        text: _capChars(trimmed, 2000),
      );
      if (!mounted) return;
      _ctrl.clear();
      setState(() {
        _sending = false;
        _error = null;
      });
      await widget.onReplied();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _error = e.message;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _error = _fbTr(
          'Не удалось отправить ответ — проверьте интернет',
          'Could not send reply — check your connection',
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ink = dark ? Colors.white : const Color(0xFF101012);
    final inkMute = ink.withValues(alpha: dark ? 0.42 : 0.48);
    final focused = _focus.hasFocus;
    final fill = ink.withValues(alpha: dark ? 0.045 : 0.035);
    final border = ink.withValues(
      alpha: focused ? (dark ? 0.34 : 0.36) : (dark ? 0.11 : 0.12),
    );
    final canSend = !_sending && _ctrl.text.trim().characters.length >= 2;
    final hint = widget.isClosed
        ? _fbTr('Написать ответ (обращение откроется снова)…', 'Write a reply (reopens ticket)…')
        : _fbTr('Написать ответ…', 'Write a reply…');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          decoration: BoxDecoration(
            color: fill,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: border, width: 1),
          ),
          padding: const EdgeInsets.fromLTRB(12, 4, 6, 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: TextField(
                  controller: _ctrl,
                  focusNode: _focus,
                  enabled: !_sending,
                  minLines: 1,
                  maxLines: 4,
                  maxLength: 2000,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => unawaited(_send()),
                  style: TextStyle(
                    fontSize: 12.8,
                    height: 1.38,
                    color: ink,
                  ),
                  decoration: InputDecoration(
                    border: InputBorder.none,
                    counterText: '',
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(vertical: 8),
                    hintText: hint,
                    hintStyle: TextStyle(
                      fontSize: 12.6,
                      color: inkMute,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Tooltip(
                  message: _fbTr('Отправить ответ', 'Send reply'),
                  child: Material(
                    color: canSend
                        ? ink
                        : ink.withValues(alpha: dark ? 0.10 : 0.09),
                    shape: const CircleBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: _sending ? null : () => unawaited(_send()),
                      customBorder: const CircleBorder(),
                      child: SizedBox(
                        width: 30,
                        height: 30,
                        child: Center(
                          child: _sending
                              ? SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: PolyLiquidLoader(
                                    strokeWidth: 2,
                                    color: dark
                                        ? Colors.white
                                        : const Color(0xFF101012),
                                  ),
                                )
                              : Icon(
                                  Icons.arrow_upward_rounded,
                                  size: 16,
                                  color: canSend
                                      ? (dark
                                          ? const Color(0xFF050506)
                                          : Colors.white)
                                      : ink.withValues(alpha: 0.34),
                                ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 5),
          Text(
            _error!,
            style: TextStyle(
              fontSize: 11.4,
              fontWeight: FontWeight.w500,
              color: dark
                  ? const Color(0xFFFF8A8A)
                  : const Color(0xFFC62828),
            ),
          ),
        ],
      ],
    );
  }
}

class _ThreadBubble extends StatelessWidget {
  const _ThreadBubble({required this.msg});

  final _ThreadMsg msg;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ink = dark ? Colors.white : const Color(0xFF101012);
    final inkMute = ink.withValues(alpha: dark ? 0.40 : 0.46);

    return Container(
      padding: const EdgeInsets.only(left: 12, top: 1, bottom: 1),
      decoration: BoxDecoration(
        border: Border(
          left: BorderSide(
            color: msg.isAdmin ? ink : ink.withValues(alpha: 0.18),
            width: msg.isAdmin ? 2.0 : 1.0,
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  msg.isAdmin
                      ? _fbTr('Команда Poly Music', 'Poly Music Team')
                      : _fbTr('Вы', 'You'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: msg.isAdmin ? ink : inkMute,
                  ),
                ),
              ),
              if (msg.at != null)
                Text(
                  relTime(msg.at!),
                  style: TextStyle(fontSize: 10.8, color: inkMute),
                ),
            ],
          ),
          if (msg.body.isNotEmpty) ...[
            const SizedBox(height: 4),
            SelectableText(
              msg.body,
              style: TextStyle(
                fontSize: 12.5,
                color: msg.isAdmin
                    ? ink.withValues(alpha: 0.94)
                    : ink.withValues(alpha: 0.68),
                height: 1.44,
              ),
            ),
          ],
          if (msg.hasMedia) ...[
            const SizedBox(height: 4),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.attachment_rounded, size: 13, color: inkMute),
                const SizedBox(width: 4),
                Text(
                  _fbTr('Медиафайл в Telegram', 'Media attached via Telegram'),
                  style: TextStyle(
                    fontSize: 11.2,
                    fontWeight: FontWeight.w500,
                    color: inkMute,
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
        const AuthPage(skipIntro: true),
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

class _FlowUnderlineTab extends StatelessWidget {
  const _FlowUnderlineTab({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ink = dark ? Colors.white : const Color(0xFF101012);
    final fg = active ? ink : ink.withValues(alpha: dark ? 0.46 : 0.50);

    return InkWell(
      onTap: onTap,
      splashFactory: NoSplash.splashFactory,
      highlightColor: Colors.transparent,
      hoverColor: Colors.transparent,
      child: Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AnimatedDefaultTextStyle(
              duration: const Duration(milliseconds: 160),
              curve: Curves.easeOutCubic,
              style: DefaultTextStyle.of(context).style.copyWith(
                    fontSize: 13.5,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                    letterSpacing: -0.15,
                    color: fg,
                  ),
              child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
            const SizedBox(height: 9),
            AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              height: 2.0,
              width: active ? 28.0 : 0.0,
              decoration: BoxDecoration(
                color: ink,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;

import 'api.dart';
import 'app_gradient.dart' show AppGradient, appGradient;
import 'desktop/desktop_dialogs.dart' show desktopSolidDialogTheme;
import 'desktop/desktop_theme_tokens.dart' show DesktopTokens;
import 'i18n.dart';
import 'profile_page.dart' show profileVersion;
import 'profile_view.dart' show relTime;
import 'settings_page.dart' show SettingsIcon, tick;
import 'social.dart' show invalidateProfileCache;
import 'theme.dart' show resolveAccentColor, themeAccent, wallpaperSeed;

const Color kSessionOnlineColor = Color(0xFF34D399);

IconData sessionDeviceIcon(String device) {
  final d = device.toLowerCase();
  if (d.contains('android') ||
      d.contains('phone') ||
      d.contains('mobile') ||
      d.contains('pixel') ||
      d.contains('samsung') ||
      d.contains('xiaomi') ||
      d.contains('redmi') ||
      d.contains('poco') ||
      d.contains('oneplus') ||
      d.contains('iphone')) {
    return Icons.smartphone_rounded;
  }
  if (d.contains('ipad') || d.contains('tablet')) {
    return Icons.tablet_rounded;
  }
  if (d.contains('web') ||
      d.contains('browser') ||
      d.contains('chrome') ||
      d.contains('firefox') ||
      d.contains('safari') ||
      d.contains('edge')) {
    return Icons.language_rounded;
  }
  if (d.contains('windows')) {
    return Icons.desktop_windows_rounded;
  }
  if (d.contains('linux') ||
      d.contains('ubuntu') ||
      d.contains('debian') ||
      d.contains('arch') ||
      d.contains('fedora')) {
    return Icons.computer_rounded;
  }
  if (d.contains('mac') || d.contains('osx')) {
    return Icons.laptop_mac_rounded;
  }
  return Icons.devices_rounded;
}

DateTime? sessionLastSeenDateTime(Object? raw) {
  if (raw is! num) return null;
  final v = raw.toInt();
  if (v <= 0) return null;
  final ms = v < 100000000000 ? v * 1000 : v;
  return DateTime.fromMillisecondsSinceEpoch(ms);
}

Widget buildSessionOnlineDot({double size = 7}) {
  return Container(
    width: size,
    height: size,
    decoration: const BoxDecoration(
      color: kSessionOnlineColor,
      shape: BoxShape.circle,
    ),
  );
}

String formatSessionOfflineStatus(Object? rawLastSeen) {
  final dt = sessionLastSeenDateTime(rawLastSeen);
  if (dt == null) return tr('Не в сети');
  return tr('Был(а) в сети {t}').replaceAll('{t}', relTime(dt));
}

Future<String?> showRenameDeviceDialog(
  BuildContext context, {
  required String currentName,
  bool desktop = false,
}) async {
  final ctrl = TextEditingController(text: currentName);
  try {
    return await showDialog<String>(
      context: context,
      builder: (ctx) {
        final content = AlertDialog(
          shape: desktop
              ? DesktopTokens.dialogShape(ctx)
              : RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
          backgroundColor: desktop ? DesktopTokens.dialogSurface(ctx) : null,
          surfaceTintColor: desktop ? Colors.transparent : null,
          title: Text(tr('Переименовать устройство')),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 380),
            child: TextField(
              controller: ctrl,
              autofocus: true,
              maxLength: 64,
              textInputAction: TextInputAction.done,
              onSubmitted: (v) {
                final clean = v.trim();
                if (clean.isNotEmpty) Navigator.of(ctx).pop(clean);
              },
              decoration: InputDecoration(
                labelText: tr('Название устройства'),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(desktop ? 16 : 24),
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(tr('Отмена')),
            ),
            FilledButton(
              onPressed: () {
                final clean = ctrl.text.trim();
                if (clean.isEmpty) return;
                Navigator.of(ctx).pop(clean);
              },
              child: Text(tr('Сохранить')),
            ),
          ],
        );
        return desktop
            ? Theme(data: desktopSolidDialogTheme(ctx), child: content)
            : content;
      },
    );
  } finally {
    ctrl.dispose();
  }
}

/// Settings card for selecting which signed-in device provides the public
/// profile theme, displaying online badges, last-seen times, theme swatches,
/// and inline device renaming.
class ProfileThemeSourcePanel extends StatefulWidget {
  const ProfileThemeSourcePanel({super.key, this.desktop = false});

  final bool desktop;

  @override
  State<ProfileThemeSourcePanel> createState() =>
      _ProfileThemeSourcePanelState();
}

class _ProfileThemeSourcePanelState extends State<ProfileThemeSourcePanel> {
  bool _loading = false;
  bool _loadFailed = false;
  int? _themeSessionId;
  int? _busySessionId;
  List<Map<String, dynamic>> _sessions = const [];

  bool get _inTest =>
      WidgetsBinding.instance.runtimeType.toString().contains('Test');

  @override
  void initState() {
    super.initState();
    Api.instance.account.addListener(_onAccountChanged);
    appGradient.addListener(_onLocalThemeChanged);
    themeAccent.addListener(_onLocalThemeChanged);
    if (!_inTest && Api.instance.signedIn) {
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    Api.instance.account.removeListener(_onAccountChanged);
    appGradient.removeListener(_onLocalThemeChanged);
    themeAccent.removeListener(_onLocalThemeChanged);
    super.dispose();
  }

  void _onAccountChanged() {
    if (!mounted) return;
    if (!Api.instance.signedIn) {
      setState(() {
        _sessions = const [];
        _themeSessionId = null;
        _loadFailed = false;
        _loading = false;
      });
    } else if (!_inTest) {
      unawaited(_load());
    }
  }

  void _onLocalThemeChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    if (!Api.instance.signedIn || _loading) return;
    if (mounted) {
      setState(() {
        _loading = true;
        _loadFailed = false;
      });
    }
    try {
      final r = await Api.instance.me();
      final rawSessions = r['sessions'];
      final parsed = <Map<String, dynamic>>[];
      if (rawSessions is List) {
        for (final item in rawSessions) {
          if (item is Map) {
            parsed.add(Map<String, dynamic>.from(item));
          }
        }
      }
      final topId = (r['theme_session_id'] as num?)?.toInt();
      final userId = r['user'] is Map
          ? ((r['user'] as Map)['theme_session_id'] as num?)?.toInt()
          : null;
      if (!mounted) return;
      setState(() {
        _sessions = parsed;
        _themeSessionId = topId ?? userId;
        _loading = false;
        _loadFailed = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(msg),
          behavior: SnackBarBehavior.floating,
          width: widget.desktop ? 360 : null,
        ),
      );
  }

  Future<void> _selectSource(int id) async {
    if (_busySessionId != null) return;
    if (_themeSessionId == id) return;
    tick();
    final prev = _themeSessionId;
    setState(() {
      _themeSessionId = id;
      _busySessionId = id;
    });
    try {
      final r = await Api.instance.setProfileThemeSource(id);
      if (!mounted) return;
      final serverId = (r['theme_session_id'] as num?)?.toInt() ?? id;
      setState(() {
        _themeSessionId = serverId;
        _busySessionId = null;
      });
      invalidateProfileCache();
      profileVersion.value++;
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _themeSessionId = prev;
        _busySessionId = null;
      });
      _snack(
        e is ApiException && e.code != 'network'
            ? e.message
            : tr('Не получилось — проверь интернет'),
      );
    }
  }

  Future<void> _rename(int id, String currentName) async {
    final next = await showRenameDeviceDialog(
      context,
      currentName: currentName,
      desktop: widget.desktop,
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

  Color? _swatchFor(Map<String, dynamic> s) {
    final raw = s['theme'];
    Color? remote;
    if (raw is Map) {
      final g = AppGradient.fromJson(raw);
      remote = (g.mode == 'color' ? g.color : null) ?? g.accent ?? g.color;
    }
    if (s['current'] == true) {
      final g = appGradient.value;
      if (g.mode == 'color' && g.color != null) return g.color;
      final accId = themeAccent.value;
      if (accId == 'system') {
        return wallpaperSeed ?? g.accent ?? remote;
      }
      return resolveAccentColor(accId);
    }
    return remote;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final desktop = widget.desktop;
    final signedIn = Api.instance.signedIn;

    return Padding(
      padding: desktop
          ? const EdgeInsets.symmetric(horizontal: 18, vertical: 14)
          : const EdgeInsets.fromLTRB(16, 14, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (desktop)
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Icon(
                    Icons.devices_rounded,
                    size: 19,
                    color: cs.primary,
                  ),
                )
              else
                const SettingsIcon(Icons.devices_rounded),
              SizedBox(width: desktop ? 14 : 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      tr('Тема профиля с устройства'),
                      style: TextStyle(
                        fontSize: desktop ? 14.5 : 16,
                        fontWeight: desktop ? FontWeight.w600 : FontWeight.w700,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      tr('Выберите устройство, чья тема будет видна в вашем профиле'),
                      style: TextStyle(
                        fontSize: desktop ? 12.5 : 13,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (signedIn)
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: tr('Обновить'),
                  onPressed: _loading ? null : _load,
                  icon: _loading && _sessions.isNotEmpty
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: PolyLiquidLoader(strokeWidth: 2),
                        )
                      : Icon(
                          Icons.refresh_rounded,
                          size: 19,
                          color: cs.onSurfaceVariant,
                        ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          if (!signedIn)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: desktop
                    ? DesktopTokens.elevatedSurface(context).withValues(alpha: 0.55)
                    : cs.surfaceContainerHigh.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Text(
                tr('Войдите в аккаунт, чтобы выбрать устройство для темы профиля'),
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
            )
          else if (_loading && _sessions.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 18),
              child: Center(
                child: SizedBox(
                  width: 22,
                  height: 22,
                  child: PolyLiquidLoader(strokeWidth: 2.2),
                ),
              ),
            )
          else if (_loadFailed && _sessions.isEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: desktop
                    ? DesktopTokens.elevatedSurface(context).withValues(alpha: 0.55)
                    : cs.surfaceContainerHigh.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      tr('Нет связи с сервером'),
                      style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                    ),
                  ),
                  TextButton(
                    onPressed: _load,
                    child: Text(tr('Повторить')),
                  ),
                ],
              ),
            )
          else if (_sessions.isEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: desktop
                    ? DesktopTokens.elevatedSurface(context).withValues(alpha: 0.55)
                    : cs.surfaceContainerHigh.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Text(
                tr('Активные устройства не найдены'),
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
            )
          else if (desktop)
            LayoutBuilder(
              builder: (context, c) {
                final cols = c.maxWidth >= 1220 && _sessions.length >= 3
                    ? 3
                    : (c.maxWidth >= 680 && _sessions.length >= 2 ? 2 : 1);
                if (cols == 1) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var i = 0; i < _sessions.length; i++) ...[
                        if (i > 0) const SizedBox(height: 8),
                        _buildDeviceRow(context, _sessions[i]),
                      ],
                    ],
                  );
                }
                final rows = <Widget>[];
                for (var i = 0; i < _sessions.length; i += cols) {
                  if (i > 0) rows.add(const SizedBox(height: 10));
                  rows.add(
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (var j = 0; j < cols; j++) ...[
                          if (j > 0) const SizedBox(width: 10),
                          if (i + j < _sessions.length)
                            Expanded(
                              child: _buildDeviceRow(
                                context,
                                _sessions[i + j],
                              ),
                            )
                          else
                            const Expanded(child: SizedBox.shrink()),
                        ],
                      ],
                    ),
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: rows,
                );
              },
            )
          else
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < _sessions.length; i++) ...[
                  if (i > 0) const SizedBox(height: 8),
                  _buildDeviceRow(context, _sessions[i]),
                ],
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildDeviceRow(BuildContext context, Map<String, dynamic> s) {
    final cs = Theme.of(context).colorScheme;
    final desktop = widget.desktop;
    final sid = (s['id'] as num?)?.toInt();
    final isCurrent = s['current'] == true;
    final isOnline = s['online'] == true;
    final dev = ((s['device'] ?? s['name'] ?? '') as Object).toString().trim();
    final displayName = dev.isEmpty ? tr('Устройство') : dev;
    final swatch = _swatchFor(s);
    final isSelected = _themeSessionId != null
        ? (sid != null && sid == _themeSessionId)
        : isCurrent;
    final isBusy = sid != null && _busySessionId == sid;

    final rowBg = isSelected
        ? cs.primaryContainer.withValues(alpha: desktop ? 0.34 : 0.42)
        : (desktop
            ? DesktopTokens.elevatedSurface(context).withValues(alpha: 0.52)
            : cs.surfaceContainerHigh.withValues(alpha: 0.65));

    return Material(
      color: rowBg,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: sid == null ? null : () => _selectSource(sid),
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: desktop ? 14 : 12,
            vertical: desktop ? 11 : 10,
          ),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: isSelected
                  ? cs.primary.withValues(alpha: 0.72)
                  : cs.outlineVariant.withValues(alpha: 0.22),
              width: isSelected ? 1.4 : 1.0,
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: isSelected
                      ? cs.primary.withValues(alpha: 0.20)
                      : cs.onSurface.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(10),
                ),
                alignment: Alignment.center,
                child: Icon(
                  sessionDeviceIcon(displayName),
                  size: 18,
                  color: isSelected ? cs.primary : cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w700,
                              color: cs.onSurface,
                            ),
                          ),
                        ),
                        if (swatch != null) ...[
                          const SizedBox(width: 6),
                          Container(
                            width: 10,
                            height: 10,
                            decoration: BoxDecoration(
                              color: swatch,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.55),
                                width: 1.0,
                              ),
                            ),
                          ),
                        ],
                        if (isCurrent) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: cs.secondaryContainer.withValues(alpha: 0.85),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              tr('Это устройство'),
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: cs.onSecondaryContainer,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        if (isOnline) ...[
                          buildSessionOnlineDot(),
                          const SizedBox(width: 5),
                          Text(
                            tr('Онлайн'),
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: kSessionOnlineColor,
                            ),
                          ),
                        ] else
                          Flexible(
                            child: Text(
                              formatSessionOfflineStatus(s['last_seen']),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              if (sid != null)
                IconButton(
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                  padding: const EdgeInsets.all(6),
                  tooltip: tr('Переименовать'),
                  onPressed: () => _rename(sid, displayName),
                  icon: Icon(
                    Icons.edit_rounded,
                    size: 17,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              const SizedBox(width: 4),
              if (isBusy)
                const SizedBox(
                  width: 20,
                  height: 20,
                  child: PolyLiquidLoader(strokeWidth: 2),
                )
              else
                AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: isSelected ? cs.primary : Colors.transparent,
                    border: Border.all(
                      color: isSelected
                          ? cs.primary
                          : cs.outline.withValues(alpha: 0.7),
                      width: 1.8,
                    ),
                  ),
                  child: isSelected
                      ? Icon(Icons.check_rounded, size: 14, color: cs.onPrimary)
                      : null,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

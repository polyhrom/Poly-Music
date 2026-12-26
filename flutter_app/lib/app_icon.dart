// The launcher icon: the ink star in one of four styles (a–d) and five colours, set
// apart from the app's own colour. Each style × colour is an <activity-alias> in the
// manifest; MainActivity's "setIcon" enables one and disables the rest.
//
// Switching aliases makes Android close the running app (the alias it was started
// from goes away), so a new choice is only applied once the app is in the background
// with nothing playing — never under the user's fingers or mid-song.
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'i18n.dart';
import 'main.dart' show audio;
import 'src/rust/api/library.dart' show getSetting, setSetting;
import 'theme.dart' show accents;

const iconStyles = ['a', 'b', 'c', 'd'];
const iconColors = ['mono', 'violet', 'blue', 'green', 'pink', 'orange'];
final iconStyle = ValueNotifier<String>('b');
final iconColor = ValueNotifier<String>('mono');

const _channel = MethodChannel('poly/install');
String? _applied;
bool _observerRegistered = false;
bool _applying = false;
final _IconSwitcher _iconSwitcher = _IconSwitcher();

String iconName() => 'Icon_${iconStyle.value}_${iconColor.value}';

bool get _supportsAppIconSwitch => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// Whether the chosen icon still waits for the app to go to the background.
bool get iconPending => _supportsAppIconSwitch && iconName() != _applied;

Future<void> loadIconSettings() async {
  if (!_supportsAppIconSwitch) return;
  _applied = await getSetting(key: 'ui_icon_applied') ?? 'Icon_b_mono';
  // Unset choices take what is on the home screen now (default: B&W Icon_b_mono).
  final now = _applied!.split('_');
  iconStyle.value = await getSetting(key: 'ui_icon_style') ?? (now.length == 3 ? now[1] : 'b');
  iconColor.value = await getSetting(key: 'ui_icon_color') ?? (now.length == 3 ? now[2] : 'mono');
  if (!_observerRegistered) {
    _observerRegistered = true;
    WidgetsBinding.instance.addObserver(_iconSwitcher);
  }
}

class _IconSwitcher with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) _applyNow();
  }
}

Future<void> _applyNow() async {
  if (_applying || !iconPending) return;
  // Mid-song the switch would stop the music: wait for a quiet moment in the background.
  try {
    if (audio.player.playing) return;
  } catch (_) {}
  _applying = true;
  final prevApplied = _applied;
  final name = iconName();
  try {
    _applied = name;
    await setSetting(key: 'ui_icon_applied', value: name);
    await _channel.invokeMethod('setIcon', {
      'name': name,
      'all': [for (final s in iconStyles) for (final c in iconColors) 'Icon_${s}_$c'],
    });
  } catch (_) {
    _applied = prevApplied;
    if (prevApplied != null) {
      try {
        await setSetting(key: 'ui_icon_applied', value: prevApplied);
      } catch (_) {}
    }
  } finally {
    _applying = false;
  }
}

/// Settings → Интерфейс: the icon's style and colour (independent of the app's colour).
class IconPicker extends StatelessWidget {
  const IconPicker({super.key});

  void _pick(String key, ValueNotifier<String> n, String v) {
    HapticFeedback.selectionClick();
    n.value = v;
    setSetting(key: key, value: v);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: Listenable.merge([iconStyle, iconColor]),
      builder: (context, _) {
        final color = iconColor.value;
        return ListTile(
          tileColor: Colors.transparent,
          title: Text(tr('Иконка приложения')),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                for (final s in iconStyles)
                  Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: GestureDetector(
                      onTap: () => _pick('ui_icon_style', iconStyle, s),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 180),
                        padding: const EdgeInsets.all(3),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(color: iconStyle.value == s ? cs.onSurface : Colors.transparent, width: 2),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(14),
                          child: Image.asset('assets/icons/${s}_$color.png', width: 52, height: 52, filterQuality: FilterQuality.medium),
                        ),
                      ),
                    ),
                  ),
              ]),
              const SizedBox(height: 12),
              Wrap(spacing: 12, children: [
                for (final c in iconColors)
                  GestureDetector(
                    onTap: () => _pick('ui_icon_color', iconColor, c),
                    child: Container(
                      width: 36,
                      height: 36,
                      padding: const EdgeInsets.all(3),
                      decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: color == c ? cs.onSurface : Colors.transparent, width: 2)),
                      child: c == 'mono'
                          ? DecoratedBox(
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: const LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  stops: [0.5, 0.5],
                                  colors: [Color(0xFF0A0A0B), Color(0xFFF4F3EE)],
                                ),
                                border: Border.all(color: cs.outline.withValues(alpha: 0.45), width: 1),
                              ),
                            )
                          : DecoratedBox(decoration: BoxDecoration(shape: BoxShape.circle, color: accents[c])),
                    ),
                  ),
              ]),
              const SizedBox(height: 8),
              Text(
                iconPending
                    ? tr('Новая иконка появится, когда свернёшь приложение (если музыка не играет).')
                    : tr('Иконка настраивается отдельно от цвета приложения.'),
                style: TextStyle(fontSize: 12, color: iconPending ? cs.primary : cs.onSurfaceVariant),
              ),
            ]),
          ),
        );
      },
    );
  }
}

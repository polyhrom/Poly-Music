// Desktop global & in-app customizable hotkeys:
// Win32 Virtual-Key (VK) & modifier mapping, Cyrillic/non-Latin physical-key
// fallback, JSON persistence, and native registration status parsing.
import 'dart:convert';

import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:flutter/services.dart'
    show
        KeyDownEvent,
        KeyEvent,
        KeyRepeatEvent,
        LogicalKeyboardKey,
        PhysicalKeyboardKey;

import '../src/rust/api/library.dart' show getSetting, setSetting;

/// Win32 RegisterHotKey modifier flags.
const int kWinModAlt = 0x0001;
const int kWinModControl = 0x0002;
const int kWinModShift = 0x0004;
const int kWinModWin = 0x0008;
const int kWinModMask = kWinModAlt | kWinModControl | kWinModShift | kWinModWin;

/// Customizable system-wide global hotkeys (work outside the Poly Music window).
enum GlobalHotkeyAction {
  playPause('playPause', 'Воспроизвести / пауза'),
  nextTrack('nextTrack', 'Следующий трек'),
  prevTrack('prevTrack', 'Предыдущий трек'),
  volumeUp('volumeUp', 'Громче'),
  volumeDown('volumeDown', 'Тише'),
  mute('mute', 'Без звука'),
  likeTrack('likeTrack', 'Лайк текущего трека'),
  toggleMiniPlayer('toggleMiniPlayer', 'Мини-плеер (вкл / выкл)'),
  toggleMiniPlayerClickThrough(
    'toggleMiniPlayerClickThrough',
    'Сквозные клики мини-плеера (в игре)',
  );

  const GlobalHotkeyAction(this.id, this.ruLabel);

  final String id;
  final String ruLabel;

  static GlobalHotkeyAction? fromId(String id) {
    for (final a in values) {
      if (a.id == id) return a;
    }
    return null;
  }
}

/// Customizable in-app desktop hotkeys (work while the Poly Music window is active).
enum LocalHotkeyAction {
  playPause('playPause', 'Воспроизведение / пауза'),
  prevTrack('prevTrack', 'Предыдущий трек'),
  nextTrack('nextTrack', 'Следующий трек'),
  seekBack('seekBack', 'Перемотка назад (−5 с)'),
  seekForward('seekForward', 'Перемотка вперёд (+5 с)'),
  volumeUp('volumeUp', 'Громкость выше'),
  volumeDown('volumeDown', 'Громкость ниже'),
  mute('mute', 'Включить / выключить звук'),
  likeTrack('likeTrack', 'Лайк текущего трека'),
  quickSearch('quickSearch', 'Быстрый поиск'),
  toggleSidebar('toggleSidebar', 'Скрыть / показать панель');

  const LocalHotkeyAction(this.id, this.ruLabel);

  final String id;
  final String ruLabel;

  static LocalHotkeyAction? fromId(String id) {
    for (final a in values) {
      if (a.id == id) return a;
    }
    return null;
  }
}

/// A portable keybinding represented by a Win32 Virtual-Key code and modifier
/// bitmask (`MOD_ALT | MOD_CONTROL | MOD_SHIFT | MOD_WIN`).
class DesktopHotkeyCombo {
  const DesktopHotkeyCombo({
    required this.vk,
    this.modifiers = 0,
    String? label,
  }) : _customLabel = label;

  final int vk;
  final int modifiers;
  final String? _customLabel;

  String get label =>
      (_customLabel != null && _customLabel.isNotEmpty)
          ? _customLabel
          : formatHotkeyLabel(modifiers, vk);

  bool get hasCtrl => (modifiers & kWinModControl) != 0;
  bool get hasAlt => (modifiers & kWinModAlt) != 0;
  bool get hasShift => (modifiers & kWinModShift) != 0;
  bool get hasWin => (modifiers & kWinModWin) != 0;

  /// True when the combo includes Ctrl, Alt, or Win (safe to trigger even while
  /// an [EditableText] has focus, unlike bare typing keys or Shift+letter).
  bool get hasCommandModifier => (modifiers & (kWinModControl | kWinModAlt | kWinModWin)) != 0;

  Map<String, Object> toJson() => {
        'vk': vk,
        'modifiers': modifiers & kWinModMask,
        'label': label,
      };

  static DesktopHotkeyCombo? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final vkRaw = raw['vk'];
    final modRaw = raw['modifiers'];
    final vk = vkRaw is int ? vkRaw : (vkRaw is num ? vkRaw.toInt() : null);
    if (vk == null || vk <= 0 || vk > 0xFE) return null;
    final mods =
        (modRaw is int ? modRaw : (modRaw is num ? modRaw.toInt() : 0)) &
            kWinModMask;
    final rawLabel = raw['label'];
    final label =
        rawLabel is String && rawLabel.trim().isNotEmpty ? rawLabel.trim() : null;
    return DesktopHotkeyCombo(vk: vk, modifiers: mods, label: label);
  }

  /// Returns true if [event] with the given modifier flags matches this combo.
  bool matchesEvent(
    KeyEvent event, {
    required bool ctrl,
    required bool alt,
    required bool shift,
    required bool meta,
  }) {
    final eventVk = winVkFromKeys(
      logicalKey: event.logicalKey,
      physicalKey: event.physicalKey,
    );
    if (eventVk == null || eventVk != vk) return false;
    final eventMods = buildWinModifiers(
      ctrl: ctrl,
      alt: alt,
      shift: shift,
      meta: meta,
    );
    return eventMods == (modifiers & kWinModMask);
  }

  @override
  bool operator ==(Object other) =>
      other is DesktopHotkeyCombo &&
      other.vk == vk &&
      (other.modifiers & kWinModMask) == (modifiers & kWinModMask);

  @override
  int get hashCode => Object.hash(vk, modifiers & kWinModMask);

  @override
  String toString() => 'DesktopHotkeyCombo($label, vk=0x${vk.toRadixString(16)}, mods=0x${modifiers.toRadixString(16)})';
}

typedef GlobalHotkeyCombo = DesktopHotkeyCombo;

int buildWinModifiers({
  bool ctrl = false,
  bool alt = false,
  bool shift = false,
  bool meta = false,
}) {
  var mask = 0;
  if (alt) mask |= kWinModAlt;
  if (ctrl) mask |= kWinModControl;
  if (shift) mask |= kWinModShift;
  if (meta) mask |= kWinModWin;
  return mask;
}

bool isModifierOnlyKey(LogicalKeyboardKey key) {
  return key == LogicalKeyboardKey.control ||
      key == LogicalKeyboardKey.controlLeft ||
      key == LogicalKeyboardKey.controlRight ||
      key == LogicalKeyboardKey.alt ||
      key == LogicalKeyboardKey.altLeft ||
      key == LogicalKeyboardKey.altRight ||
      key == LogicalKeyboardKey.shift ||
      key == LogicalKeyboardKey.shiftLeft ||
      key == LogicalKeyboardKey.shiftRight ||
      key == LogicalKeyboardKey.meta ||
      key == LogicalKeyboardKey.metaLeft ||
      key == LogicalKeyboardKey.metaRight ||
      key == LogicalKeyboardKey.superKey ||
      key == LogicalKeyboardKey.capsLock ||
      key == LogicalKeyboardKey.numLock;
}

/// Maps a Flutter [PhysicalKeyboardKey] / [LogicalKeyboardKey] pair to a Win32
/// Virtual-Key code (`VK_*`). Uses [physicalKey] for standard alphanumeric and
/// OEM keys so non-Latin keyboard layouts (e.g. Cyrillic) map cleanly to the
/// physical key's Win32 VK code.
int? winVkFromKeys({
  LogicalKeyboardKey? logicalKey,
  PhysicalKeyboardKey? physicalKey,
}) {
  if (logicalKey != null && isModifierOnlyKey(logicalKey)) {
    return null;
  }
  if (physicalKey != null) {
    final physVk = _physicalKeyToWinVk[physicalKey];
    if (physVk != null) return physVk;
  }
  if (logicalKey != null) {
    final logVk = _logicalKeyToWinVk[logicalKey];
    if (logVk != null) return logVk;
    // Fallback for ASCII letter/digit logical keys when physicalKey is synthetic
    // (such as in widget tests using LogicalKeyboardKey directly).
    final id = logicalKey.keyId;
    if (id >= 0x00000061 && id <= 0x0000007A) {
      return id - 0x20; // 'a'..'z' -> 'A'..'Z' (0x41..0x5A)
    }
    if (id >= 0x00000041 && id <= 0x0000005A) {
      return id;
    }
    if (id >= 0x00000030 && id <= 0x00000039) {
      return id;
    }
  }
  return null;
}

/// Captures a [DesktopHotkeyCombo] from a [KeyEvent]. Returns null for pure
/// modifier key presses or unmappable keys.
DesktopHotkeyCombo? comboFromKeyEvent(
  KeyEvent event, {
  required bool ctrl,
  required bool alt,
  required bool shift,
  required bool meta,
}) {
  if (event is! KeyDownEvent && event is! KeyRepeatEvent) return null;
  if (isModifierOnlyKey(event.logicalKey)) return null;
  final vk = winVkFromKeys(
    logicalKey: event.logicalKey,
    physicalKey: event.physicalKey,
  );
  if (vk == null) return null;
  final mods = buildWinModifiers(
    ctrl: ctrl,
    alt: alt,
    shift: shift,
    meta: meta,
  );
  return DesktopHotkeyCombo(
    vk: vk,
    modifiers: mods,
    label: formatHotkeyLabel(mods, vk),
  );
}

/// Formats a Win32 modifier mask + VK code into a clean keycap label
/// (e.g. `Ctrl + Alt + →`, `F8`, `Space`).
String formatHotkeyLabel(int modifiers, int vk) {
  final parts = <String>[];
  if ((modifiers & kWinModControl) != 0) parts.add('Ctrl');
  if ((modifiers & kWinModAlt) != 0) parts.add('Alt');
  if ((modifiers & kWinModShift) != 0) parts.add('Shift');
  if ((modifiers & kWinModWin) != 0) parts.add('Win');
  parts.add(winVkName(vk));
  return parts.join(' + ');
}

String winVkName(int vk) {
  final named = _winVkNames[vk];
  if (named != null) return named;
  if (vk >= 0x41 && vk <= 0x5A) return String.fromCharCode(vk);
  if (vk >= 0x30 && vk <= 0x39) return String.fromCharCode(vk);
  if (vk >= 0x70 && vk <= 0x87) return 'F${vk - 0x6F}';
  if (vk >= 0x60 && vk <= 0x69) return 'Num ${vk - 0x60}';
  return 'Key 0x${vk.toRadixString(16).toUpperCase()}';
}

/// Default system-wide global hotkeys.
Map<GlobalHotkeyAction, DesktopHotkeyCombo?> defaultGlobalHotkeys() => {
      GlobalHotkeyAction.playPause: const DesktopHotkeyCombo(
        vk: 0x20, // VK_SPACE
        modifiers: kWinModControl | kWinModAlt,
      ),
      GlobalHotkeyAction.nextTrack: const DesktopHotkeyCombo(
        vk: 0x27, // VK_RIGHT
        modifiers: kWinModControl | kWinModAlt,
      ),
      GlobalHotkeyAction.prevTrack: const DesktopHotkeyCombo(
        vk: 0x25, // VK_LEFT
        modifiers: kWinModControl | kWinModAlt,
      ),
      GlobalHotkeyAction.volumeUp: const DesktopHotkeyCombo(
        vk: 0x26, // VK_UP
        modifiers: kWinModControl | kWinModAlt,
      ),
      GlobalHotkeyAction.volumeDown: const DesktopHotkeyCombo(
        vk: 0x28, // VK_DOWN
        modifiers: kWinModControl | kWinModAlt,
      ),
      GlobalHotkeyAction.mute: const DesktopHotkeyCombo(
        vk: 0x4D, // 'M'
        modifiers: kWinModControl | kWinModAlt,
      ),
      GlobalHotkeyAction.likeTrack: const DesktopHotkeyCombo(
        vk: 0x4C, // 'L'
        modifiers: kWinModControl | kWinModAlt,
      ),
      GlobalHotkeyAction.toggleMiniPlayer: const DesktopHotkeyCombo(
        vk: 0x50, // 'P'
        modifiers: kWinModControl | kWinModAlt,
      ),
      GlobalHotkeyAction.toggleMiniPlayerClickThrough: const DesktopHotkeyCombo(
        vk: 0x4F, // 'O'
        modifiers: kWinModControl | kWinModAlt,
      ),
    };

/// Default in-app desktop hotkeys.
Map<LocalHotkeyAction, DesktopHotkeyCombo?> defaultLocalHotkeys() => {
      LocalHotkeyAction.playPause: const DesktopHotkeyCombo(vk: 0x20), // Space
      LocalHotkeyAction.prevTrack: const DesktopHotkeyCombo(
        vk: 0x25, // ←
        modifiers: kWinModShift,
      ),
      LocalHotkeyAction.nextTrack: const DesktopHotkeyCombo(
        vk: 0x27, // →
        modifiers: kWinModShift,
      ),
      LocalHotkeyAction.seekBack: const DesktopHotkeyCombo(vk: 0x25), // ←
      LocalHotkeyAction.seekForward: const DesktopHotkeyCombo(vk: 0x27), // →
      LocalHotkeyAction.volumeUp: const DesktopHotkeyCombo(vk: 0x26), // ↑
      LocalHotkeyAction.volumeDown: const DesktopHotkeyCombo(vk: 0x28), // ↓
      LocalHotkeyAction.mute: const DesktopHotkeyCombo(vk: 0x4D), // M
      LocalHotkeyAction.likeTrack: const DesktopHotkeyCombo(vk: 0x4C), // L
      LocalHotkeyAction.quickSearch: const DesktopHotkeyCombo(
        vk: 0x4B, // K
        modifiers: kWinModControl,
      ),
      LocalHotkeyAction.toggleSidebar: const DesktopHotkeyCombo(
        vk: 0x42, // B
        modifiers: kWinModControl,
      ),
    };

String encodeGlobalHotkeys(
  Map<GlobalHotkeyAction, DesktopHotkeyCombo?> bindings,
) {
  final map = <String, Object?>{};
  for (final action in GlobalHotkeyAction.values) {
    final combo = bindings[action];
    map[action.id] = combo?.toJson();
  }
  return jsonEncode(map);
}

Map<GlobalHotkeyAction, DesktopHotkeyCombo?> decodeGlobalHotkeys(String? raw) {
  final result = defaultGlobalHotkeys();
  if (raw == null || raw.trim().isEmpty) return result;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return result;
    for (final action in GlobalHotkeyAction.values) {
      if (!decoded.containsKey(action.id)) continue;
      final val = decoded[action.id];
      if (val == null) {
        result[action] = null;
      } else {
        final combo = DesktopHotkeyCombo.fromJson(val);
        if (combo != null) {
          result[action] = combo;
        }
      }
    }
  } catch (_) {}
  return result;
}

String encodeLocalHotkeys(
  Map<LocalHotkeyAction, DesktopHotkeyCombo?> bindings,
) {
  final map = <String, Object?>{};
  for (final action in LocalHotkeyAction.values) {
    final combo = bindings[action];
    map[action.id] = combo?.toJson();
  }
  return jsonEncode(map);
}

Map<LocalHotkeyAction, DesktopHotkeyCombo?> decodeLocalHotkeys(String? raw) {
  final result = defaultLocalHotkeys();
  if (raw == null || raw.trim().isEmpty) return result;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return result;
    for (final action in LocalHotkeyAction.values) {
      if (!decoded.containsKey(action.id)) continue;
      final val = decoded[action.id];
      if (val == null) {
        result[action] = null;
      } else {
        final combo = DesktopHotkeyCombo.fromJson(val);
        if (combo != null) {
          result[action] = combo;
        }
      }
    }
  } catch (_) {}
  return result;
}

List<Map<String, Object>> toNativeGlobalBindingsPayload(
  Map<GlobalHotkeyAction, DesktopHotkeyCombo?> bindings,
) {
  final list = <Map<String, Object>>[];
  for (final action in GlobalHotkeyAction.values) {
    final combo = bindings[action];
    if (combo == null) continue;
    list.add({
      'action': action.id,
      'vk': combo.vk,
      'modifiers': combo.modifiers & kWinModMask,
    });
  }
  return list;
}

Map<GlobalHotkeyAction, bool> parseNativeHotkeyStatus(Object? raw) {
  final out = <GlobalHotkeyAction, bool>{};
  if (raw is! Map) return out;
  for (final entry in raw.entries) {
    final key = entry.key;
    final val = entry.value;
    if (key is String && val is bool) {
      final action = GlobalHotkeyAction.fromId(key);
      if (action != null) {
        out[action] = val;
      }
    }
  }
  return out;
}

/// Manages persistent customizable in-app hotkeys for DesktopShell.
class DesktopLocalHotkeys {
  DesktopLocalHotkeys._();
  static final DesktopLocalHotkeys instance = DesktopLocalHotkeys._();

  static const String settingsKey = 'desktop_local_hotkeys_v1';

  final ValueNotifier<Map<LocalHotkeyAction, DesktopHotkeyCombo?>> bindings =
      ValueNotifier<Map<LocalHotkeyAction, DesktopHotkeyCombo?>>(
        defaultLocalHotkeys(),
      );

  bool _loaded = false;

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final raw = await getSetting(key: settingsKey);
      bindings.value = decodeLocalHotkeys(raw);
    } catch (_) {}
  }

  Future<void> setBinding(
    LocalHotkeyAction action,
    DesktopHotkeyCombo? combo,
  ) async {
    final next = Map<LocalHotkeyAction, DesktopHotkeyCombo?>.of(bindings.value);
    if (combo != null) {
      for (final other in LocalHotkeyAction.values) {
        if (other != action && next[other] == combo) {
          next[other] = null;
        }
      }
    }
    next[action] = combo;
    bindings.value = next;
    try {
      await setSetting(key: settingsKey, value: encodeLocalHotkeys(next));
    } catch (_) {}
  }

  Future<void> resetDefaults() async {
    final defaults = defaultLocalHotkeys();
    bindings.value = defaults;
    try {
      await setSetting(key: settingsKey, value: encodeLocalHotkeys(defaults));
    } catch (_) {}
  }

  /// Matches an incoming [KeyEvent] to a configured [LocalHotkeyAction].
  /// When [inEditable] is true, only bindings with a command modifier
  /// (Ctrl / Alt / Win) are matched so typing inside text fields is unaffected.
  LocalHotkeyAction? matchEvent(
    KeyEvent event, {
    required bool ctrl,
    required bool alt,
    required bool shift,
    required bool meta,
    required bool inEditable,
  }) {
    final map = bindings.value;
    for (final action in LocalHotkeyAction.values) {
      final combo = map[action];
      if (combo == null) continue;
      if (inEditable && !combo.hasCommandModifier) continue;
      if (combo.matchesEvent(
        event,
        ctrl: ctrl,
        alt: alt,
        shift: shift,
        meta: meta,
      )) {
        return action;
      }
    }
    return null;
  }

  @visibleForTesting
  void resetForTest() {
    _loaded = false;
    bindings.value = defaultLocalHotkeys();
  }
}

final Map<PhysicalKeyboardKey, int> _physicalKeyToWinVk = {
  PhysicalKeyboardKey.keyA: 0x41,
  PhysicalKeyboardKey.keyB: 0x42,
  PhysicalKeyboardKey.keyC: 0x43,
  PhysicalKeyboardKey.keyD: 0x44,
  PhysicalKeyboardKey.keyE: 0x45,
  PhysicalKeyboardKey.keyF: 0x46,
  PhysicalKeyboardKey.keyG: 0x47,
  PhysicalKeyboardKey.keyH: 0x48,
  PhysicalKeyboardKey.keyI: 0x49,
  PhysicalKeyboardKey.keyJ: 0x4A,
  PhysicalKeyboardKey.keyK: 0x4B,
  PhysicalKeyboardKey.keyL: 0x4C,
  PhysicalKeyboardKey.keyM: 0x4D,
  PhysicalKeyboardKey.keyN: 0x4E,
  PhysicalKeyboardKey.keyO: 0x4F,
  PhysicalKeyboardKey.keyP: 0x50,
  PhysicalKeyboardKey.keyQ: 0x51,
  PhysicalKeyboardKey.keyR: 0x52,
  PhysicalKeyboardKey.keyS: 0x53,
  PhysicalKeyboardKey.keyT: 0x54,
  PhysicalKeyboardKey.keyU: 0x55,
  PhysicalKeyboardKey.keyV: 0x56,
  PhysicalKeyboardKey.keyW: 0x57,
  PhysicalKeyboardKey.keyX: 0x58,
  PhysicalKeyboardKey.keyY: 0x59,
  PhysicalKeyboardKey.keyZ: 0x5A,
  PhysicalKeyboardKey.digit0: 0x30,
  PhysicalKeyboardKey.digit1: 0x31,
  PhysicalKeyboardKey.digit2: 0x32,
  PhysicalKeyboardKey.digit3: 0x33,
  PhysicalKeyboardKey.digit4: 0x34,
  PhysicalKeyboardKey.digit5: 0x35,
  PhysicalKeyboardKey.digit6: 0x36,
  PhysicalKeyboardKey.digit7: 0x37,
  PhysicalKeyboardKey.digit8: 0x38,
  PhysicalKeyboardKey.digit9: 0x39,
  PhysicalKeyboardKey.semicolon: 0xBA,
  PhysicalKeyboardKey.equal: 0xBB,
  PhysicalKeyboardKey.comma: 0xBC,
  PhysicalKeyboardKey.minus: 0xBD,
  PhysicalKeyboardKey.period: 0xBE,
  PhysicalKeyboardKey.slash: 0xBF,
  PhysicalKeyboardKey.backquote: 0xC0,
  PhysicalKeyboardKey.bracketLeft: 0xDB,
  PhysicalKeyboardKey.backslash: 0xDC,
  PhysicalKeyboardKey.bracketRight: 0xDD,
  PhysicalKeyboardKey.quote: 0xDE,
  PhysicalKeyboardKey.numpad0: 0x60,
  PhysicalKeyboardKey.numpad1: 0x61,
  PhysicalKeyboardKey.numpad2: 0x62,
  PhysicalKeyboardKey.numpad3: 0x63,
  PhysicalKeyboardKey.numpad4: 0x64,
  PhysicalKeyboardKey.numpad5: 0x65,
  PhysicalKeyboardKey.numpad6: 0x66,
  PhysicalKeyboardKey.numpad7: 0x67,
  PhysicalKeyboardKey.numpad8: 0x68,
  PhysicalKeyboardKey.numpad9: 0x69,
  PhysicalKeyboardKey.numpadMultiply: 0x6A,
  PhysicalKeyboardKey.numpadAdd: 0x6B,
  PhysicalKeyboardKey.numpadSubtract: 0x6D,
  PhysicalKeyboardKey.numpadDecimal: 0x6E,
  PhysicalKeyboardKey.numpadDivide: 0x6F,
};

final Map<LogicalKeyboardKey, int> _logicalKeyToWinVk = {
  LogicalKeyboardKey.space: 0x20,
  LogicalKeyboardKey.enter: 0x0D,
  LogicalKeyboardKey.numpadEnter: 0x0D,
  LogicalKeyboardKey.tab: 0x09,
  LogicalKeyboardKey.backspace: 0x08,
  LogicalKeyboardKey.pause: 0x13,
  LogicalKeyboardKey.pageUp: 0x21,
  LogicalKeyboardKey.pageDown: 0x22,
  LogicalKeyboardKey.end: 0x23,
  LogicalKeyboardKey.home: 0x24,
  LogicalKeyboardKey.arrowLeft: 0x25,
  LogicalKeyboardKey.arrowUp: 0x26,
  LogicalKeyboardKey.arrowRight: 0x27,
  LogicalKeyboardKey.arrowDown: 0x28,
  LogicalKeyboardKey.printScreen: 0x2C,
  LogicalKeyboardKey.insert: 0x2D,
  LogicalKeyboardKey.delete: 0x2E,
  LogicalKeyboardKey.scrollLock: 0x91,
  LogicalKeyboardKey.f1: 0x70,
  LogicalKeyboardKey.f2: 0x71,
  LogicalKeyboardKey.f3: 0x72,
  LogicalKeyboardKey.f4: 0x73,
  LogicalKeyboardKey.f5: 0x74,
  LogicalKeyboardKey.f6: 0x75,
  LogicalKeyboardKey.f7: 0x76,
  LogicalKeyboardKey.f8: 0x77,
  LogicalKeyboardKey.f9: 0x78,
  LogicalKeyboardKey.f10: 0x79,
  LogicalKeyboardKey.f11: 0x7A,
  LogicalKeyboardKey.f12: 0x7B,
  LogicalKeyboardKey.f13: 0x7C,
  LogicalKeyboardKey.f14: 0x7D,
  LogicalKeyboardKey.f15: 0x7E,
  LogicalKeyboardKey.f16: 0x7F,
  LogicalKeyboardKey.f17: 0x80,
  LogicalKeyboardKey.f18: 0x81,
  LogicalKeyboardKey.f19: 0x82,
  LogicalKeyboardKey.f20: 0x83,
  LogicalKeyboardKey.f21: 0x84,
  LogicalKeyboardKey.f22: 0x85,
  LogicalKeyboardKey.f23: 0x86,
  LogicalKeyboardKey.f24: 0x87,
  LogicalKeyboardKey.numpad0: 0x60,
  LogicalKeyboardKey.numpad1: 0x61,
  LogicalKeyboardKey.numpad2: 0x62,
  LogicalKeyboardKey.numpad3: 0x63,
  LogicalKeyboardKey.numpad4: 0x64,
  LogicalKeyboardKey.numpad5: 0x65,
  LogicalKeyboardKey.numpad6: 0x66,
  LogicalKeyboardKey.numpad7: 0x67,
  LogicalKeyboardKey.numpad8: 0x68,
  LogicalKeyboardKey.numpad9: 0x69,
  LogicalKeyboardKey.numpadMultiply: 0x6A,
  LogicalKeyboardKey.numpadAdd: 0x6B,
  LogicalKeyboardKey.numpadSubtract: 0x6D,
  LogicalKeyboardKey.numpadDecimal: 0x6E,
  LogicalKeyboardKey.numpadDivide: 0x6F,
  LogicalKeyboardKey.semicolon: 0xBA,
  LogicalKeyboardKey.equal: 0xBB,
  LogicalKeyboardKey.comma: 0xBC,
  LogicalKeyboardKey.minus: 0xBD,
  LogicalKeyboardKey.period: 0xBE,
  LogicalKeyboardKey.slash: 0xBF,
  LogicalKeyboardKey.backquote: 0xC0,
  LogicalKeyboardKey.bracketLeft: 0xDB,
  LogicalKeyboardKey.backslash: 0xDC,
  LogicalKeyboardKey.bracketRight: 0xDD,
  LogicalKeyboardKey.quoteSingle: 0xDE,
  LogicalKeyboardKey.audioVolumeMute: 0xAD,
  LogicalKeyboardKey.audioVolumeDown: 0xAE,
  LogicalKeyboardKey.audioVolumeUp: 0xAF,
  LogicalKeyboardKey.mediaTrackNext: 0xB0,
  LogicalKeyboardKey.mediaTrackPrevious: 0xB1,
  LogicalKeyboardKey.mediaStop: 0xB2,
  LogicalKeyboardKey.mediaPlayPause: 0xB3,
};

const Map<int, String> _winVkNames = {
  0x08: 'Backspace',
  0x09: 'Tab',
  0x0D: 'Enter',
  0x13: 'Pause',
  0x20: 'Space',
  0x21: 'PgUp',
  0x22: 'PgDn',
  0x23: 'End',
  0x24: 'Home',
  0x25: '←',
  0x26: '↑',
  0x27: '→',
  0x28: '↓',
  0x2C: 'PrtSc',
  0x2D: 'Ins',
  0x2E: 'Del',
  0x6A: 'Num *',
  0x6B: 'Num +',
  0x6D: 'Num -',
  0x6E: 'Num .',
  0x6F: 'Num /',
  0x91: 'ScrLk',
  0xAD: 'Vol Mute',
  0xAE: 'Vol Down',
  0xAF: 'Vol Up',
  0xB0: 'Media Next',
  0xB1: 'Media Prev',
  0xB2: 'Media Stop',
  0xB3: 'Media Play',
  0xBA: ';',
  0xBB: '=',
  0xBC: ',',
  0xBD: '-',
  0xBE: '.',
  0xBF: '/',
  0xC0: '`',
  0xDB: '[',
  0xDC: r'\',
  0xDD: ']',
  0xDE: "'",
};

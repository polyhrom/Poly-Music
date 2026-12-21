import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/services.dart';

import 'api.dart';
import 'brand_icons.dart' show parseSvgPathData;
import 'confirm_dialog.dart';
import 'desktop/desktop_theme_tokens.dart'
    show DesktopNavController, DesktopNavScope, DesktopNavTab, DesktopTokens;
import 'flow_surface.dart'
    show FlowPlasmaTarget, FlowSurfaceCanvas, FlowSurfaceMode;
import 'i18n.dart';
import 'library_page.dart' show playlistsVersion;
import 'player_extras.dart' show favoritesVersion;
import 'poly_settings_controls.dart' show PolySettingsSwitch;
import 'src/rust/api/core.dart' show Track, trackFromLink;
import 'src/rust/api/import.dart';
import 'src/rust/api/library.dart';
import 'theme.dart' show isFlowSurfacePreset;

String friendlyImportError(Object e) {
  final s = e.toString();
  final start = s.startsWith('AnyhowException(') ? 'AnyhowException('.length : 0;
  var end = s.length;
  if (end > start && s[end - 1] == ')') end--;
  return s.substring(start, end);
}

/// Whether a failed direct [importFetch] should transparently retry via the
/// Poly Music server (e.g. when Spotify or another service geo-blocks/throttles
/// a mobile carrier IP while the link itself is valid).
@visibleForTesting
bool shouldTryServerImportFallback(String link, Object err) {
  final lower = link.toLowerCase();
  final looksSupported = lower.contains('spotify') ||
      lower.contains('spoti.fi') ||
      lower.contains('youtube.com') ||
      lower.contains('youtu.be') ||
      lower.contains('soundcloud.com') ||
      lower.contains('music.yandex.') ||
      lower.contains('yandex.ru/music') ||
      lower.contains('yandex.com/music') ||
      lower.contains('vk.com/') ||
      lower.contains('vk.ru/') ||
      lower.contains('vk.cc/');
  if (!looksSupported) return false;
  final msg = friendlyImportError(err);
  if (msg.contains('Вставь ссылку') ||
      msg.contains('Не похоже на ссылку') ||
      msg.contains('Поддерживаются YouTube') ||
      msg.contains('Поддерживаются VK')) {
    return false;
  }
  return true;
}

/// Converts a `/api/music/import/fetch` JSON payload into a native [ImportList].
@visibleForTesting
ImportList parseServerImportList(Map<String, dynamic> raw) {
  final err = raw['error'];
  if (err is String && err.trim().isNotEmpty) {
    throw Exception(err.trim());
  }
  final service = (raw['service'] as String?)?.trim() ?? '';
  final name = (raw['name'] as String?)?.trim() ?? '';
  final rawItems = raw['items'];
  if (service.isEmpty || rawItems is! List || rawItems.isEmpty) {
    throw Exception(tr('Плейлист закрыт или не найден'));
  }
  final items = <ImportItem>[];
  for (final entry in rawItems) {
    if (entry is! Map) continue;
    final title = (entry['title'] as String?)?.trim() ?? '';
    if (title.isEmpty) continue;
    final artist = (entry['artist'] as String?)?.trim() ?? '';
    final dur = (entry['duration_sec'] as num?)?.toDouble() ?? 0.0;
    Track? directTrack;
    final trk = entry['track'];
    if (trk is Map) {
      final src = (trk['source'] as String?)?.trim() ?? '';
      final id = (trk['id'] as String?)?.trim() ?? '';
      if (src.isNotEmpty && id.isNotEmpty) {
        directTrack = Track(
          source: src,
          id: id,
          title: (trk['title'] as String?)?.trim() ?? title,
          artist: (trk['artist'] as String?)?.trim() ?? artist,
          artwork: trk['artwork'] is String ? trk['artwork'] as String : null,
          durationSec: (trk['duration_sec'] as num?)?.toDouble() ?? dur,
          url: '',
        );
      }
    }
    items.add(
      ImportItem(
        title: title,
        artist: artist,
        durationSec: dur,
        track: directTrack,
      ),
    );
  }
  if (items.isEmpty) {
    throw Exception(tr('В плейлисте нет доступных треков'));
  }
  return ImportList(
    service: service,
    name: name.isEmpty ? service : name,
    items: items,
  );
}

bool _isDesktopImportContext(BuildContext context) =>
    DesktopNavScope.peek(context) != null ||
    (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux ||
            defaultTargetPlatform == TargetPlatform.macOS));

ThemeData _solidDarkImportTheme(BuildContext context) {
  final base = Theme.of(context);
  final cs = base.colorScheme;
  return base.copyWith(
    colorScheme: cs.copyWith(
      surface: DesktopTokens.s2,
      surfaceContainerLowest: DesktopTokens.s1,
      surfaceContainerLow: DesktopTokens.s2,
      surfaceContainer: DesktopTokens.s3,
      surfaceContainerHigh: DesktopTokens.s4,
      surfaceContainerHighest: const Color(0xFF3E3B44),
      primaryContainer: cs.primaryContainer.withValues(alpha: 1.0),
      secondaryContainer: cs.secondaryContainer.withValues(alpha: 1.0),
      tertiaryContainer: cs.tertiaryContainer.withValues(alpha: 1.0),
      outlineVariant: cs.outlineVariant.withValues(alpha: 1.0),
    ),
  );
}

Future<void> openImport(BuildContext context, {bool onboarding = false}) {
  if (_isDesktopImportContext(context)) {
    return showDesktopImportDialog(context, onboarding: onboarding);
  }
  return Navigator.of(context).push(
    MaterialPageRoute(builder: (_) => ImportPage(onboarding: onboarding)),
  );
}

Future<void> showDesktopImportDialog(
  BuildContext context, {
  bool onboarding = false,
}) {
  final nav = DesktopNavScope.peek(context);
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) {
      final isDark = Theme.of(ctx).brightness == Brightness.dark;
      final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
      final borderCol = isDark
          ? Colors.white.withValues(alpha: 0.10)
          : Colors.black.withValues(alpha: 0.10);
      Widget content = Theme(
        data: _solidDarkImportTheme(ctx),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 510, maxHeight: 640),
          child: _ImportFlowView(
            onboarding: onboarding,
            desktopModal: true,
            nav: nav,
          ),
        ),
      );
      if (nav != null) {
        content = DesktopNavScope(nav: nav, child: content);
      }
      return Dialog(
        backgroundColor: bg,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: borderCol, width: 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: content,
      );
    },
  );
}

class ImportPage extends StatelessWidget {
  const ImportPage({super.key, this.onboarding = false});

  final bool onboarding;

  @override
  Widget build(BuildContext context) {
    if (_isDesktopImportContext(context)) {
      final nav = DesktopNavScope.peek(context);
      void dismissRoute() {
        if (onboarding) {
          setSetting(key: 'import_offered', value: '1');
        }
        Navigator.of(context).maybePop();
      }

      return Theme(
        data: _solidDarkImportTheme(context),
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.escape): dismissRoute,
          },
          child: Focus(
            autofocus: true,
            child: Material(
              color: Colors.black.withValues(alpha: 0.56),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: dismissRoute,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: 20,
                    ),
                    child: GestureDetector(
                      onTap: () {},
                      child: Builder(
                        builder: (ctx) {
                          final isDark =
                              Theme.of(ctx).brightness == Brightness.dark;
                          return Material(
                            color: isDark
                                ? const Color(0xFF000000)
                                : const Color(0xFFF4F3EE),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(18),
                              side: BorderSide(
                                color: isDark
                                    ? Colors.white.withValues(alpha: 0.13)
                                    : const Color(0xFF101012)
                                        .withValues(alpha: 0.11),
                                width: 1,
                              ),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(
                                maxWidth: 520,
                                maxHeight: 650,
                              ),
                              child: _ImportFlowView(
                                onboarding: onboarding,
                                desktopModal: true,
                                nav: nav,
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }
    return _ImportFlowView(
      onboarding: onboarding,
      desktopModal: false,
      nav: null,
    );
  }
}

class _ImportFlowView extends StatefulWidget {
  const _ImportFlowView({
    required this.onboarding,
    required this.desktopModal,
    required this.nav,
  });

  final bool onboarding;
  final bool desktopModal;
  final DesktopNavController? nav;

  @override
  State<_ImportFlowView> createState() => _ImportFlowViewState();
}

enum _Step { input, preview, progress, done }

class _ImportFlowViewState extends State<_ImportFlowView> {
  _Step _step = _Step.input;

  final TextEditingController _linkCtrl = TextEditingController();
  final TextEditingController _nameCtrl = TextEditingController();
  bool _busy = false;
  String? _error;
  bool _fav = false;
  bool _offeredMarked = false;
  String _selectedSource = 'yandex';

  ImportList? _list;

  /// The import runs in the core (keeps going when the app is in the background);
  /// this screen only shows it.
  ImportJob? _job;
  Timer? _poll;

  void _syncSourceFromText(String raw) {
    final s = raw.toLowerCase();
    String? detected;
    if (s.contains('vk.com') || s.contains('vk.ru') || s.contains('vk.cc')) {
      detected = 'vk';
    } else if (s.contains('yandex')) {
      detected = 'yandex';
    } else if (s.contains('spotify') || s.contains('spoti.fi')) {
      detected = 'spotify';
    } else if (s.contains('youtube') || s.contains('youtu.be')) {
      detected = 'youtube';
    } else if (s.contains('soundcloud')) {
      detected = 'soundcloud';
    }
    if (detected != null && detected != _selectedSource && mounted) {
      setState(() => _selectedSource = detected!);
    }
  }

  (String, String) _sourceHint(String id) {
    switch (id) {
      case 'yandex':
        return (
          'Яндекс Музыка',
          tr('ссылка на открытый плейлист, альбом или коллекцию «Мне нравится» (music.yandex.ru/…).'),
        );
      case 'spotify':
        return (
          'Spotify',
          tr('ссылка на публичный плейлист или альбом (open.spotify.com/…). Приватные плейлисты можно вставить списком или .txt файлом.'),
        );
      case 'youtube':
        return (
          'YouTube Music',
          tr('ссылка на плейлист или альбом YouTube / YouTube Music (music.youtube.com/…).'),
        );
      case 'soundcloud':
        return (
          'SoundCloud',
          tr('ссылка на плейлист, альбом или лайки профиля SoundCloud (soundcloud.com/…).'),
        );
      case 'vk':
      default:
        return (
          'VK Музыка',
          tr('ссылка на плейлист, альбом или открытые аудиозаписи (vk.com/audios…). Если профиль закрыт — вставь треки списком или выбери .txt файл.'),
        );
    }
  }

  @override
  void initState() {
    super.initState();
    _linkCtrl.addListener(() => _syncSourceFromText(_linkCtrl.text));
    // An import already running (or just finished) → show it.
    importStatus().then((j) {
      if (!mounted || j == null) return;
      setState(() {
        _job = j;
        _step = j.running ? _Step.progress : _Step.done;
      });
      if (j.running) _startPolling();
    }).catchError((_) {});
  }

  void _startPolling() {
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(milliseconds: 600), (_) async {
      final j = await importStatus();
      if (!mounted || j == null) return;
      setState(() => _job = j);
      if (!j.running) {
        _poll?.cancel();
        playlistsVersion.value++;
        favoritesVersion.value++;
        setState(() => _step = _Step.done);
      }
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    _linkCtrl.dispose();
    _nameCtrl.dispose();
    super.dispose();
  }

  void _markOnboardingOffered() {
    if (widget.onboarding && !_offeredMarked) {
      _offeredMarked = true;
      setSetting(key: 'import_offered', value: '1');
    }
  }

  void _exit() {
    _markOnboardingOffered();
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData('text/plain');
    final text = data?.text;
    if (text == null || text.isEmpty) return;
    setState(() {
      _linkCtrl.text = text.trim();
      _error = null;
    });
  }

  Future<void> _pickTextFile() async {
    if (_busy) return;
    try {
      final files = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['txt', 'csv', 'm3u', 'm3u8'],
      );
      if (files.isEmpty) return;
      final f = files.first;
      final raw = await f.readAsBytes();
      final content = utf8.decode(raw, allowMalformed: true).trim();
      if (content.isEmpty || !mounted) return;
      setState(() {
        _linkCtrl.text = content;
        _error = null;
      });
      await _fetch();
    } catch (e) {
      if (mounted) setState(() => _error = friendlyImportError(e));
    }
  }

  Future<ImportList> _hydrateServerImportTracks(ImportList list) async {
    var needsHydration = false;
    for (final it in list.items) {
      if (it.track != null && it.track!.url.isEmpty) {
        needsHydration = true;
        break;
      }
    }
    if (!needsHydration) return list;
    final hydrated = <ImportItem>[];
    for (final it in list.items) {
      final t = it.track;
      if (t != null && t.url.isEmpty) {
        try {
          final rebuilt = await trackFromLink(
            source: t.source,
            id: t.id,
            title: t.title,
            artist: t.artist,
            artwork: t.artwork,
          );
          hydrated.add(
            ImportItem(
              title: it.title,
              artist: it.artist,
              durationSec: it.durationSec,
              track: rebuilt.durationSec > 0 || it.durationSec <= 0
                  ? rebuilt
                  : Track(
                      source: rebuilt.source,
                      id: rebuilt.id,
                      title: rebuilt.title,
                      artist: rebuilt.artist,
                      artwork: rebuilt.artwork,
                      durationSec: it.durationSec,
                      url: rebuilt.url,
                    ),
            ),
          );
          continue;
        } catch (_) {}
      }
      hydrated.add(it);
    }
    return ImportList(service: list.service, name: list.name, items: hydrated);
  }

  Future<void> _fetch() async {
    final link = _linkCtrl.text.trim();
    if (link.isEmpty) {
      setState(() => _error = tr('Вставь ссылку'));
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      ImportList list;
      try {
        list = await importFetch(link: link);
      } catch (localErr) {
        if (Api.instance.signedIn &&
            shouldTryServerImportFallback(link, localErr)) {
          try {
            final raw = await Api.instance.importFetchServer(link);
            list = await _hydrateServerImportTracks(parseServerImportList(raw));
          } catch (serverErr) {
            // If server itself is down/offline, preserve the clearer local error.
            if (serverErr is ApiException &&
                (serverErr.code == 'network' || serverErr.code == 'timeout')) {
              throw localErr;
            }
            rethrow;
          }
        } else {
          rethrow;
        }
      }
      if (!mounted) return;
      _list = list;
      _nameCtrl.text = list.name;
      _fav = false;
      setState(() => _step = _Step.preview);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = friendlyImportError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _transfer() async {
    final list = _list;
    if (list == null) return;
    try {
      await importStart(list: list, name: _nameCtrl.text.trim(), like: _fav);
      final j = await importStatus();
      if (!mounted) return;
      setState(() {
        _job = j;
        _error = null;
        _step = _Step.progress;
      });
      _startPolling();
    } catch (e) {
      if (mounted) setState(() => _error = friendlyImportError(e));
    }
  }

  Widget _input(bool desktop) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.48 : 0.56);
    final inkMute = ink.withValues(alpha: isDark ? 0.38 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);
    final fieldBg = isDark
        ? Colors.white.withValues(alpha: 0.032)
        : Colors.white;
    final priFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final hintPair = _sourceHint(_selectedSource);

    const sources = <(String, String)>[
      ('yandex', 'Яндекс'),
      ('spotify', 'Spotify'),
      ('vk', 'VK'),
      ('youtube', 'YouTube'),
      ('soundcloud', 'SC'),
    ];

    final children = <Widget>[
      Text(
        tr('Вставь ссылку на плейлист, альбом или лайки — перенесём треки вместе с названием.'),
        style: TextStyle(
          fontSize: desktop ? 12.6 : 13.5,
          color: inkSoft,
          height: 1.46,
        ),
      ),
      SizedBox(height: desktop ? 16 : 18),
      // Variant 2: Sleek monochrome source tabs with vector brand logos + white underline
      Container(
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: hairline, width: 1)),
        ),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (var i = 0; i < sources.length; i++) ...[
                if (i > 0) const SizedBox(width: 16),
                _ImportSourceTab(
                  id: sources[i].$1,
                  label: sources[i].$2,
                  active: _selectedSource == sources[i].$1,
                  onTap: () => setState(() => _selectedSource = sources[i].$1),
                ),
              ],
            ],
          ),
        ),
      ),
      SizedBox(height: desktop ? 18 : 20),
      TextField(
        controller: _linkCtrl,
        minLines: 1,
        maxLines: 4,
        textInputAction: TextInputAction.search,
        onSubmitted: (_) {
          if (!_busy) _fetch();
        },
        style: TextStyle(fontSize: 13, color: ink),
        decoration: InputDecoration(
          hintText: tr('Ссылка на плейлист или список треков'),
          hintStyle: TextStyle(fontSize: 13, color: inkMute),
          filled: true,
          fillColor: fieldBg,
          contentPadding: const EdgeInsets.fromLTRB(15, 13, 10, 13),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: hairline, width: 1),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: hairline, width: 1),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: ink.withValues(alpha: 0.30), width: 1.2),
          ),
          suffixIcon: Padding(
            padding: const EdgeInsets.only(right: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _ImportFieldIconBtn(
                  tooltip: tr('Из файла (.txt)'),
                  icon: Icons.upload_file_outlined,
                  onTap: _busy ? null : _pickTextFile,
                ),
                const SizedBox(width: 4),
                _ImportFieldIconBtn(
                  tooltip: tr('Вставить'),
                  icon: Icons.content_paste_rounded,
                  onTap: _busy ? null : _paste,
                ),
              ],
            ),
          ),
        ),
      ),
      if (_error != null) ...[
        const SizedBox(height: 8),
        Text(
          _error!,
          style: TextStyle(color: cs.error, fontSize: 12.5),
        ),
      ],
      const SizedBox(height: 18),
      Align(
        alignment: Alignment.centerLeft,
        child: Container(
          decoration: BoxDecoration(
            color: ink,
            borderRadius: BorderRadius.circular(999),
            boxShadow: [
              BoxShadow(
                color: ink.withValues(alpha: isDark ? 0.10 : 0.12),
                blurRadius: 12,
              ),
            ],
          ),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(999),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _busy ? null : _fetch,
              borderRadius: BorderRadius.circular(999),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 11),
                child: _busy
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: PolyLiquidLoader(strokeWidth: 2, color: priFg),
                      )
                    : Text(
                        tr('Найти'),
                        style: TextStyle(
                          fontSize: 13.4,
                          fontWeight: FontWeight.w600,
                          color: priFg,
                        ),
                      ),
              ),
            ),
          ),
        ),
      ),
      SizedBox(height: desktop ? 24 : 20),
      Container(
        padding: const EdgeInsets.only(top: 14),
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: hairline, width: 1)),
        ),
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: '${hintPair.$1}: ',
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: ink.withValues(alpha: 0.78),
                ),
              ),
              TextSpan(text: hintPair.$2),
            ],
          ),
          style: TextStyle(fontSize: 11.4, color: inkMute, height: 1.46),
        ),
      ),
    ];

    if (desktop) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(26, 2, 26, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 32),
      children: children,
    );
  }

  Widget _preview(bool desktop) {
    final list = _list!;
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.48 : 0.56);
    final inkMute = ink.withValues(alpha: isDark ? 0.38 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);
    final subtleBg = ink.withValues(alpha: isDark ? 0.06 : 0.05);
    final fieldBg = isDark
        ? Colors.white.withValues(alpha: 0.032)
        : Colors.white;
    final priFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final total = list.items.length;
    final first = list.items.take(5).toList();
    final rest = total - first.length;

    final children = <Widget>[
      Container(
        padding: const EdgeInsets.symmetric(vertical: 14),
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: hairline, width: 1),
            bottom: BorderSide(color: hairline, width: 1),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _serviceName(list.service).toUpperCase(),
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.4,
                color: inkMute,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              list.name,
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.35,
                color: ink,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              tr('{n} треков').replaceAll('{n}', '$total'),
              style: TextStyle(fontSize: 12, color: inkSoft),
            ),
          ],
        ),
      ),
      const SizedBox(height: 14),
      TextField(
        controller: _nameCtrl,
        onSubmitted: (_) => _transfer(),
        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: ink),
        decoration: InputDecoration(
          labelText: tr('Название плейлиста'),
          labelStyle: TextStyle(fontSize: 12.5, color: inkSoft),
          filled: true,
          fillColor: fieldBg,
          contentPadding: const EdgeInsets.symmetric(horizontal: 15, vertical: 13),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: hairline, width: 1),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: hairline, width: 1),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: ink.withValues(alpha: 0.30), width: 1.2),
          ),
        ),
      ),
      const SizedBox(height: 6),
      Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: hairline, width: 1)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                tr('Ещё и в Любимое'),
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: ink),
              ),
            ),
            PolySettingsSwitch(
              value: _fav,
              onChanged: (v) => setState(() => _fav = v),
            ),
          ],
        ),
      ),
      const SizedBox(height: 10),
      for (final it in first)
        Container(
          padding: const EdgeInsets.symmetric(vertical: 6),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: ink.withValues(alpha: isDark ? 0.055 : 0.07),
                width: 1,
              ),
            ),
          ),
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: it.artist,
                  style: TextStyle(fontWeight: FontWeight.w600, color: ink),
                ),
                TextSpan(
                  text: ' — ${it.title}',
                  style: TextStyle(color: inkSoft),
                ),
              ],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12.2),
          ),
        ),
      if (rest > 0)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            tr('и ещё {n}').replaceAll('{n}', '$rest'),
            style: TextStyle(fontSize: 11.5, color: inkMute),
          ),
        ),
      if (_error != null) ...[
        const SizedBox(height: 10),
        Text(_error!, style: TextStyle(color: cs.error, fontSize: 12.5)),
      ],
      const SizedBox(height: 18),
      Row(
        children: [
          Material(
            color: subtleBg,
            borderRadius: BorderRadius.circular(999),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => setState(() {
                _step = _Step.input;
                _error = null;
              }),
              borderRadius: BorderRadius.circular(999),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                child: Text(
                  tr('Назад'),
                  style: TextStyle(
                    fontSize: 12.6,
                    fontWeight: FontWeight.w600,
                    color: ink.withValues(alpha: 0.86),
                  ),
                ),
              ),
            ),
          ),
          const Spacer(),
          Material(
            color: ink,
            borderRadius: BorderRadius.circular(999),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _transfer,
              borderRadius: BorderRadius.circular(999),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 11),
                child: Text(
                  tr('Перенести'),
                  style: TextStyle(
                    fontSize: 13.4,
                    fontWeight: FontWeight.w600,
                    color: priFg,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ];

    if (desktop) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(26, 2, 26, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 32),
      children: children,
    );
  }

  Widget _progress(bool desktop) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.50 : 0.56);
    final inkMute = ink.withValues(alpha: isDark ? 0.38 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.14 : 0.12);
    final cardBg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final subtleBg = ink.withValues(alpha: isDark ? 0.06 : 0.05);
    final j = _job;
    final total = j?.total ?? 0;
    final done = j?.done ?? 0;
    final fraction = total == 0 ? 0.0 : done / total;
    final content = Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: hairline, width: 1),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  tr('АКТИВНЫЙ ПЕРЕНОС').toUpperCase(),
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.4,
                    color: inkMute,
                  ),
                ),
              ),
              const SizedBox(
                width: 26,
                height: 26,
                child: PolyLiquidLoader(size: 26),
              ),
            ],
          ),
          const SizedBox(height: 14),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              value: fraction,
              minHeight: 4,
              backgroundColor: ink.withValues(alpha: 0.12),
              valueColor: AlwaysStoppedAnimation<Color>(ink),
            ),
          ),
          const SizedBox(height: 18),
          Text(
            tr('Переношу… {done} из {total}')
                .replaceAll('{done}', '$done')
                .replaceAll('{total}', '$total'),
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.4,
              color: ink,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(height: 6),
          Text(
            tr('Найдено: {x} · Не найдено: {y}')
                .replaceAll('{x}', '${j?.found ?? 0}')
                .replaceAll('{y}', '${j?.notFound.length ?? 0}'),
            style: TextStyle(
              fontSize: 12.6,
              color: inkSoft,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          if (j?.waiting == true) ...[
            const SizedBox(height: 8),
            Text(
              tr('Нет связи — жду и продолжу сам'),
              style: TextStyle(fontSize: 12.2, color: inkSoft),
            ),
          ],
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: Text(
                  tr('Можно свернуть приложение — перенос продолжится'),
                  style: TextStyle(fontSize: 11.4, color: inkMute, height: 1.35),
                ),
              ),
              const SizedBox(width: 12),
              Material(
                color: subtleBg,
                shape: StadiumBorder(side: BorderSide(color: hairline, width: 1)),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () async {
                    if (!await showPolyConfirmDialog(
                      context,
                      title: tr('Остановить перенос?'),
                      message: tr('Перенос оставшихся треков будет прерван.'),
                    )) {
                      return;
                    }
                    await importCancel();
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: Text(
                      tr('Отмена'),
                      style: TextStyle(
                        fontSize: 12.4,
                        fontWeight: FontWeight.w600,
                        color: ink.withValues(alpha: 0.88),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );

    if (desktop) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(26, 20, 26, 26),
        child: content,
      );
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: content,
      ),
    );
  }

  Widget _doneView(bool desktop) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.50 : 0.56);
    final subtleBg = ink.withValues(alpha: isDark ? 0.06 : 0.05);
    final priFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final j = _job;
    final total = j?.total ?? 0;
    final name = j?.name ?? _list?.name ?? '';
    final missing = j?.notFound ?? const <String>[];
    final failed = j?.failed ?? const <String>[];

    final children = <Widget>[
      SizedBox(height: desktop ? 10 : 36),
      Center(
        child: Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(color: ink, shape: BoxShape.circle),
          alignment: Alignment.center,
          child: Icon(Icons.check_rounded, size: 26, color: priFg),
        ),
      ),
      SizedBox(height: desktop ? 16 : 22),
      Text(
        tr('Готово! Перенесено {x} из {y} треков в «{name}»')
            .replaceAll('{x}', '${j?.found ?? 0}')
            .replaceAll('{y}', '$total')
            .replaceAll('{name}', name),
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 17.5,
          fontWeight: FontWeight.w800,
          letterSpacing: -0.35,
          color: ink,
        ),
      ),
      SizedBox(height: desktop ? 16 : 22),
      if (missing.isNotEmpty)
        ExpansionTile(
          shape: const Border(),
          collapsedShape: const Border(),
          title: Text(
            tr('Не нашлось ({n})').replaceAll('{n}', '${missing.length}'),
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: ink),
          ),
          children: [
            for (final it in missing)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(it, style: TextStyle(fontSize: 12, color: inkSoft)),
              ),
          ],
        ),
      if (failed.isNotEmpty)
        ExpansionTile(
          shape: const Border(),
          collapsedShape: const Border(),
          title: Text(
            tr('Не удалось проверить — не было связи ({n})')
                .replaceAll('{n}', '${failed.length}'),
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: ink),
          ),
          children: [
            for (final it in failed)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(it, style: TextStyle(fontSize: 12, color: inkSoft)),
              ),
          ],
        ),
      SizedBox(height: desktop ? 18 : 24),
      Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Material(
            color: subtleBg,
            borderRadius: BorderRadius.circular(999),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () {
                _markOnboardingOffered();
                importClear();
                setState(() {
                  _step = _Step.input;
                  _error = null;
                  _job = null;
                });
              },
              borderRadius: BorderRadius.circular(999),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                child: Text(
                  tr('Перенести ещё'),
                  style: TextStyle(
                    fontSize: 12.6,
                    fontWeight: FontWeight.w600,
                    color: ink.withValues(alpha: 0.86),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Material(
            color: ink,
            borderRadius: BorderRadius.circular(999),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () {
                _markOnboardingOffered();
                final nav = widget.nav ?? DesktopNavScope.peek(context);
                if (widget.desktopModal || nav != null) {
                  Navigator.of(context).pop();
                  nav?.selectTab(DesktopNavTab.library);
                } else {
                  Navigator.of(context).popUntil((r) => r.isFirst);
                }
              },
              borderRadius: BorderRadius.circular(999),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                child: Text(
                  tr('Открыть медиатеку'),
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
    ];

    if (desktop) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(26, 8, 26, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 32),
      children: children,
    );
  }

  String _serviceName(String service) {
    switch (service) {
      case 'youtube':
        return 'YouTube Music';
      case 'soundcloud':
        return 'SoundCloud';
      case 'spotify':
        return 'Spotify';
      case 'yandex':
        return 'Яндекс Музыка';
      case 'vk':
        return 'VK Музыка';
      case 'text':
        return tr('Список треков');
      default:
        return service;
    }
  }

  Widget _desktopHeader(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    final subtleBg = ink.withValues(alpha: isDark ? 0.055 : 0.05);
    return Padding(
      padding: const EdgeInsets.fromLTRB(26, 24, 24, 10),
      child: Row(
        children: [
          Expanded(
            child: Text(
              tr('Перенос музыки'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.55,
                height: 1.15,
                color: ink,
              ),
            ),
          ),
          if (widget.onboarding) ...[
            TextButton(
              onPressed: _exit,
              style: TextButton.styleFrom(foregroundColor: inkSoft),
              child: Text(tr('Пропустить')),
            ),
            const SizedBox(width: 6),
          ],
          Material(
            color: subtleBg,
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _exit,
              child: SizedBox(
                width: 30,
                height: 30,
                child: Icon(Icons.close_rounded, size: 15, color: inkSoft),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final body = switch (_step) {
      _Step.input => _input(widget.desktopModal),
      _Step.preview => _preview(widget.desktopModal),
      _Step.progress => _progress(widget.desktopModal),
      _Step.done => _doneView(widget.desktopModal),
    };

    if (widget.desktopModal) {
      final plasmaTarget = FlowPlasmaTarget(
        centerX: 0.86,
        centerY: 0.07,
        spread: 0.54,
        intensity: _step == _Step.progress ? 0.72 : 0.64,
        paletteMix: _step == _Step.progress ? 0.0 : 1.0,
        safeLeftPx: 270,
        minSafeLeft: 0.54,
        maxSafeLeft: 0.68,
      );
      return PopScope(
        canPop: true,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) _markOnboardingOffered();
        },
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.escape): _exit,
          },
          child: ColoredBox(
            color: bg,
            child: Stack(
              children: [
                Positioned.fill(
                  child: IgnorePointer(
                    child: FlowSurfaceCanvas(
                      mode: FlowSurfaceMode.halftoneWave,
                      isLight: !isDark,
                      plasmaTarget: plasmaTarget,
                    ),
                  ),
                ),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _desktopHeader(context),
                    Flexible(child: body),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    final isFlow = isFlowSurfacePreset();
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    const mobilePlasma = FlowPlasmaTarget(
      centerX: 0.90,
      centerY: 0.08,
      spread: 0.44,
      intensity: 0.56,
      paletteMix: 1.0,
      safeLeftPx: 255,
      minSafeLeft: 0.66,
      maxSafeLeft: 0.76,
    );
    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        title: Text(
          tr('Перенос музыки'),
          style: TextStyle(
            fontSize: 21,
            fontWeight: FontWeight.w800,
            letterSpacing: -0.55,
            color: ink,
          ),
        ),
        automaticallyImplyLeading: !widget.onboarding,
        actions: widget.onboarding
            ? [
                TextButton(
                  onPressed: _exit,
                  child: Text(tr('Пропустить')),
                ),
              ]
            : const [],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (isFlow)
            Positioned.fill(
              child: IgnorePointer(
                child: FlowSurfaceCanvas(
                  mode: FlowSurfaceMode.halftoneWave,
                  isLight: !isDark,
                  plasmaTarget: mobilePlasma,
                ),
              ),
            ),
          body,
        ],
      ),
    );
  }
}

class _ImportFieldIconBtn extends StatelessWidget {
  const _ImportFieldIconBtn({
    required this.tooltip,
    required this.icon,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    return Tooltip(
      message: tooltip,
      child: Material(
        color: ink.withValues(alpha: isDark ? 0.055 : 0.05),
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(8),
          child: SizedBox(
            width: 30,
            height: 30,
            child: Icon(
              icon,
              size: 15,
              color: ink.withValues(alpha: onTap == null ? 0.25 : 0.68),
            ),
          ),
        ),
      ),
    );
  }
}

class _ImportSourceTab extends StatelessWidget {
  const _ImportSourceTab({
    required this.id,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String id;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final fg = active ? ink : ink.withValues(alpha: isDark ? 0.46 : 0.52);

    return InkWell(
      onTap: onTap,
      splashFactory: NoSplash.splashFactory,
      highlightColor: Colors.transparent,
      hoverColor: Colors.transparent,
      child: IntrinsicWidth(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2, bottom: 9),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _ServiceVectorGlyph(id: id, size: 14, color: fg),
                  const SizedBox(width: 6),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 12.8,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                      letterSpacing: -0.15,
                      color: fg,
                    ),
                  ),
                ],
              ),
            ),
            AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              height: 2.0,
              decoration: BoxDecoration(
                color: active ? ink : Colors.transparent,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ServiceVectorGlyph extends StatelessWidget {
  const _ServiceVectorGlyph({
    required this.id,
    required this.size,
    required this.color,
  });

  final String id;
  final double size;
  final Color color;

  static final Map<String, Path> _cache = <String, Path>{};

  static const Map<String, String> _svgPaths = {
    'vk':
        'M12.77 17.6c-6.25 0-9.82-4.28-9.96-11.4h3.13c.1 5.22 2.4 7.43 4.22 7.88V6.2h2.95v4.5c1.8-.19 3.69-2.25 4.33-4.5h2.95c-.49 2.77-2.54 4.83-4 5.68 1.46.69 3.79 2.48 4.68 5.72h-3.25c-.7-2.18-2.44-3.87-4.71-4.1v4.1h-.35z',
    'yandex':
        'M12 2.5a9.5 9.5 0 1 0 0 19 9.5 9.5 0 0 0 0-19zm-1.1 13.6V9.2c-1.4.4-2.4 1.5-2.4 3.1 0 1.4.8 2.4 2.4 3.8zm2.2.2V8.8h2.1v7.5h-2.1z',
    'spotify':
        'M12 2.5a9.5 9.5 0 1 0 0 19 9.5 9.5 0 0 0 0-19zm4.35 13.7a.72.72 0 0 1-1 .24c-2.72-1.66-6.15-2.04-10.18-1.11a.72.72 0 0 1-.32-1.4c4.42-1.01 8.2-.57 11.26 1.29.34.2.45.65.24.98zm1.16-2.59a.9.9 0 0 1-1.24.3c-3.12-1.92-7.87-2.47-11.56-1.35a.9.9 0 0 1-.52-1.72c4.22-1.28 9.46-.66 13.02 1.53.42.26.56.82.3 1.24zm.1-2.7C13.87 8.69 7.7 8.49 4.13 9.57a1.08 1.08 0 0 1-.63-2.07c4.1-1.24 10.92-1 15.22 1.55a1.08 1.08 0 0 1-1.11 1.86z',
    'youtube':
        'M12 2.5a9.5 9.5 0 1 0 0 19 9.5 9.5 0 0 0 0-19zm0 15.6a6.1 6.1 0 1 1 0-12.2 6.1 6.1 0 0 1 0 12.2zm-2.2-9.2v6.2l5.4-3.1-5.4-3.1z',
    'soundcloud':
        'M17.9 10.5c-.4 0-.8.08-1.15.22-.35-2.32-2.35-4.1-4.77-4.1-.6 0-1.18.12-1.7.33-.2.08-.26.17-.26.34v9.42c0 .18.14.33.32.35h7.56a3.28 3.28 0 0 0 0-6.56zM8.3 8.1c-.3 0-.55.25-.55.55v7.9c0 .3.25.55.55.55s.55-.25.55-.55v-7.9c0-.3-.25-.55-.55-.55zm-2.1 2c-.3 0-.55.25-.55.55v5.9c0 .3.25.55.55.55s.55-.25.55-.55v-5.9c0-.3-.25-.55-.55-.55zm-2.1 2.2c-.3 0-.55.25-.55.55v3.7c0 .3.25.55.55.55s.55-.25.55-.55v-3.7c0-.3-.25-.55-.55-.55z',
  };

  Path _pathFor(String key) => _cache.putIfAbsent(
        key,
        () => parseSvgPathData(_svgPaths[key] ?? _svgPaths['vk']!),
      );

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(
        painter: _SvgGlyphPainter(path: _pathFor(id), color: color),
      ),
    );
  }
}

class _SvgGlyphPainter extends CustomPainter {
  const _SvgGlyphPainter({required this.path, required this.color});

  final Path path;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24.0, size.height / 24.0);
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _SvgGlyphPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.path != path;
}

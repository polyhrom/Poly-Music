import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'api.dart';
import 'confirm_dialog.dart';
import 'desktop/desktop_theme_tokens.dart'
    show DesktopNavController, DesktopNavScope, DesktopNavTab, DesktopTokens;
import 'i18n.dart';
import 'library_page.dart' show playlistsVersion;
import 'player_extras.dart' show favoritesVersion;
import 'src/rust/api/core.dart' show Track, trackFromLink;
import 'src/rust/api/import.dart';
import 'src/rust/api/library.dart';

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
      lower.contains('yandex.com/music');
  if (!looksSupported) return false;
  final msg = friendlyImportError(err);
  if (msg.contains('Вставь ссылку') ||
      msg.contains('Не похоже на ссылку') ||
      msg.contains('Поддерживаются YouTube')) {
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
      Widget content = Theme(
        data: _solidDarkImportTheme(ctx),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520, maxHeight: 650),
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
        backgroundColor: DesktopTokens.dialogSurface(ctx),
        surfaceTintColor: Colors.transparent,
        shape: DesktopTokens.dialogShape(ctx),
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
                      child: Material(
                        color: DesktopTokens.dialogSurface(context),
                        shape: DesktopTokens.dialogShape(context),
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

  ImportList? _list;

  /// The import runs in the core (keeps going when the app is in the background);
  /// this screen only shows it.
  ImportJob? _job;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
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
        if (_fav) favoritesVersion.value++;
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
    final children = <Widget>[
      Text(
        tr('Вставь ссылку на плейлист, альбом или лайки — перенесём треки к нам вместе с названием плейлиста.'),
        style: desktop
            ? Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.38,
                )
            : Theme.of(context).textTheme.bodyLarge,
      ),
      SizedBox(height: desktop ? 14 : 16),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          _chip(Icons.play_circle_outline_rounded, 'YouTube Music', desktop),
          _chip(Icons.podcasts_rounded, 'SoundCloud', desktop),
          _chip(Icons.music_note_rounded, 'Spotify', desktop),
          _chip(Icons.radio_rounded, 'Яндекс Музыка', desktop),
        ],
      ),
      SizedBox(height: desktop ? 16 : 20),
      TextField(
        controller: _linkCtrl,
        textInputAction: TextInputAction.search,
        onSubmitted: (_) {
          if (!_busy) _fetch();
        },
        decoration: InputDecoration(
          hintText: tr('Ссылка на плейлист'),
          filled: desktop,
          fillColor: desktop ? cs.surfaceContainerLowest : null,
          contentPadding: desktop
              ? const EdgeInsets.symmetric(horizontal: 16, vertical: 14)
              : null,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(desktop ? 18 : 28),
          ),
          enabledBorder: desktop
              ? OutlineInputBorder(
                  borderRadius: BorderRadius.circular(18),
                  borderSide: BorderSide(
                    color: cs.outlineVariant.withValues(alpha: 0.40),
                  ),
                )
              : null,
          suffixIcon: IconButton(
            tooltip: tr('Вставить'),
            icon: const Icon(Icons.paste_rounded),
            onPressed: _paste,
          ),
        ),
      ),
      if (_error != null) ...[
        const SizedBox(height: 8),
        Text(
          _error!,
          style: TextStyle(color: cs.error, fontSize: desktop ? 13 : null),
        ),
      ],
      const SizedBox(height: 16),
      FilledButton(
        onPressed: _busy ? null : _fetch,
        style: FilledButton.styleFrom(
          minimumSize: desktop ? const Size.fromHeight(44) : null,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(desktop ? 22 : 28),
          ),
          padding: EdgeInsets.symmetric(vertical: desktop ? 12 : 16),
        ),
        child: _busy
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Text(tr('Найти')),
      ),
      SizedBox(height: desktop ? 12 : 16),
      Text(
        tr('Плейлист должен быть открыт (публичный). Лайки SoundCloud: ссылка вида soundcloud.com/имя/likes'),
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: desktop ? 1.35 : null,
            ),
      ),
    ];

    if (desktop) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 4, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      children: children,
    );
  }

  Widget _chip(IconData icon, String label, bool desktop) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(20),
        border: desktop
            ? Border.all(color: Colors.white.withValues(alpha: 0.06))
            : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 18, color: cs.onSurfaceVariant),
          const SizedBox(width: 6),
          Text(label, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }

  Widget _preview(bool desktop) {
    final list = _list!;
    final cs = Theme.of(context).colorScheme;
    final total = list.items.length;
    final first = list.items.take(5).toList();
    final rest = total - first.length;

    final children = <Widget>[
      Container(
        padding: EdgeInsets.all(desktop ? 16 : 20),
        decoration: BoxDecoration(
          color: cs.surfaceContainer,
          borderRadius: BorderRadius.circular(desktop ? 20 : 28),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _serviceName(list.service),
              style: Theme.of(context).textTheme.labelLarge?.copyWith(color: cs.primary),
            ),
            const SizedBox(height: 8),
            Text(list.name, style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 4),
            Text(
              tr('{n} треков').replaceAll('{n}', '$total'),
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
      SizedBox(height: desktop ? 14 : 16),
      TextField(
        controller: _nameCtrl,
        onSubmitted: (_) => _transfer(),
        decoration: InputDecoration(
          labelText: tr('Название плейлиста'),
          filled: desktop,
          fillColor: desktop ? cs.surfaceContainerLowest : null,
          contentPadding: desktop
              ? const EdgeInsets.symmetric(horizontal: 16, vertical: 14)
              : null,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(desktop ? 18 : 28),
          ),
          enabledBorder: desktop
              ? OutlineInputBorder(
                  borderRadius: BorderRadius.circular(18),
                  borderSide: BorderSide(
                    color: cs.outlineVariant.withValues(alpha: 0.40),
                  ),
                )
              : null,
        ),
      ),
      const SizedBox(height: 8),
      SwitchListTile(
        tileColor: Colors.transparent,
        contentPadding: desktop ? const EdgeInsets.symmetric(horizontal: 4) : null,
        value: _fav,
        onChanged: (v) => setState(() => _fav = v),
        title: Text(tr('Ещё и в Любимое')),
      ),
      const SizedBox(height: 8),
      Container(
        padding: EdgeInsets.all(desktop ? 14 : 16),
        decoration: BoxDecoration(
          color: cs.surfaceContainer,
          borderRadius: BorderRadius.circular(desktop ? 20 : 28),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final it in first)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(
                  '${it.artist} — ${it.title}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
            if (rest > 0)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(
                  tr('и ещё {n}').replaceAll('{n}', '$rest'),
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
          ],
        ),
      ),
      if (_error != null) ...[
        const SizedBox(height: 10),
        Text(
          _error!,
          style: TextStyle(color: cs.error, fontSize: desktop ? 13 : null),
        ),
      ],
      SizedBox(height: desktop ? 16 : 20),
      if (desktop)
        Row(
          children: [
            TextButton(
              onPressed: () => setState(() {
                _step = _Step.input;
                _error = null;
              }),
              child: Text(tr('Другая ссылка')),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton(
                onPressed: _transfer,
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(44),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(22),
                  ),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                ),
                child: Text(tr('Перенести')),
              ),
            ),
          ],
        )
      else ...[
        FilledButton(
          onPressed: _transfer,
          style: FilledButton.styleFrom(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
            padding: const EdgeInsets.symmetric(vertical: 16),
          ),
          child: Text(tr('Перенести')),
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: () => setState(() {
            _step = _Step.input;
            _error = null;
          }),
          child: Text(tr('Другая ссылка')),
        ),
      ],
    ];

    if (desktop) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 4, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      children: children,
    );
  }

  Widget _progress(bool desktop) {
    final j = _job;
    final total = j?.total ?? 0;
    final done = j?.done ?? 0;
    final fraction = total == 0 ? 0.0 : done / total;
    final muted = Theme.of(context).textTheme.bodyMedium?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant);
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        LinearProgressIndicator(
          value: fraction,
          minHeight: 8,
          borderRadius: BorderRadius.circular(4),
        ),
        const SizedBox(height: 24),
        Text(
          tr('Переношу… {done} из {total}').replaceAll('{done}', '$done').replaceAll('{total}', '$total'),
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 8),
        Text(
          tr('Найдено: {x} · Не найдено: {y}').replaceAll('{x}', '${j?.found ?? 0}').replaceAll('{y}', '${j?.notFound.length ?? 0}'),
          textAlign: TextAlign.center,
          style: muted,
        ),
        if (j?.waiting == true) ...[
          const SizedBox(height: 8),
          Text(
            tr('Нет связи — жду и продолжу сам'),
            textAlign: TextAlign.center,
            style: muted,
          ),
        ],
        const SizedBox(height: 16),
        Text(
          tr('Можно свернуть приложение — перенос продолжится'),
          style: muted,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 24),
        TextButton(
          onPressed: () async {
            if (!await showPolyConfirmDialog(
              context,
              title: tr('Остановить перенос?'),
              message: tr('Перенос оставшихся треков будет прерван.'),
            )) {
              return;
            }
            await importCancel();
          },
          child: Text(tr('Отмена')),
        ),
      ],
    );

    if (desktop) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 18, 24, 24),
        child: content,
      );
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: content,
      ),
    );
  }

  Widget _doneView(bool desktop) {
    final cs = Theme.of(context).colorScheme;
    final j = _job;
    final total = j?.total ?? 0;
    final name = j?.name ?? _list?.name ?? '';
    final missing = j?.notFound ?? const <String>[];
    final failed = j?.failed ?? const <String>[];

    final children = <Widget>[
      SizedBox(height: desktop ? 12 : 40),
      Icon(
        Icons.check_circle_rounded,
        size: desktop ? 64 : 96,
        color: cs.primary,
      ),
      SizedBox(height: desktop ? 16 : 24),
      Text(
        tr('Готово! Перенесено {x} из {y} треков в «{name}»')
            .replaceAll('{x}', '${j?.found ?? 0}')
            .replaceAll('{y}', '$total')
            .replaceAll('{name}', name),
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.titleLarge,
      ),
      SizedBox(height: desktop ? 18 : 24),
      if (missing.isNotEmpty)
        ExpansionTile(
          shape: desktop ? const Border() : null,
          collapsedShape: desktop ? const Border() : null,
          title: Text(tr('Не нашлось ({n})').replaceAll('{n}', '${missing.length}')),
          children: [
            for (final it in missing)
              Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Text(it)),
          ],
        ),
      if (failed.isNotEmpty)
        ExpansionTile(
          shape: desktop ? const Border() : null,
          collapsedShape: desktop ? const Border() : null,
          title: Text(tr('Не удалось проверить — не было связи ({n})').replaceAll('{n}', '${failed.length}')),
          children: [
            for (final it in failed)
              Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Text(it)),
          ],
        ),
      SizedBox(height: desktop ? 18 : 24),
      FilledButton(
        onPressed: () {
          _markOnboardingOffered();
          final nav = widget.nav ?? DesktopNavScope.peek(context);
          if (widget.desktopModal || nav != null) {
            Navigator.of(context).pop();
            nav?.selectTab(DesktopNavTab.library);
          } else {
            Navigator.of(context).popUntil((r) => r.isFirst);
          }
        },
        style: FilledButton.styleFrom(
          minimumSize: desktop ? const Size.fromHeight(44) : null,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(desktop ? 22 : 28),
          ),
          padding: EdgeInsets.symmetric(vertical: desktop ? 12 : 16),
        ),
        child: Text(tr('Открыть медиатеку')),
      ),
      const SizedBox(height: 8),
      TextButton(
        onPressed: () {
          _markOnboardingOffered();
          importClear();
          setState(() {
            _step = _Step.input;
            _error = null;
            _job = null;
          });
        },
        child: Text(tr('Перенести ещё')),
      ),
    ];

    if (desktop) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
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
      default:
        return service;
    }
  }

  Widget _desktopHeader(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 20, 16, 12),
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
              Icons.library_music_rounded,
              size: 20,
              color: cs.onPrimaryContainer,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              tr('Перенос музыки'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                height: 1.2,
              ),
            ),
          ),
          if (widget.onboarding) ...[
            TextButton(
              onPressed: _exit,
              child: Text(tr('Пропустить')),
            ),
            const SizedBox(width: 4),
          ],
          IconButton(
            tooltip: tr('Закрыть'),
            onPressed: _exit,
            icon: const Icon(Icons.close_rounded, size: 20),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final body = switch (_step) {
      _Step.input => _input(widget.desktopModal),
      _Step.preview => _preview(widget.desktopModal),
      _Step.progress => _progress(widget.desktopModal),
      _Step.done => _doneView(widget.desktopModal),
    };

    if (widget.desktopModal) {
      return PopScope(
        canPop: true,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) _markOnboardingOffered();
        },
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.escape): _exit,
          },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _desktopHeader(context),
              Flexible(child: body),
            ],
          ),
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(tr('Перенос музыки')),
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
      body: body,
    );
  }
}

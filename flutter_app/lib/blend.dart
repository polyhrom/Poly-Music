// «Общая волна»: a wave from my likes and a friend's — what SoundCloud / YouTube play
// after three of mine and three of theirs, interleaved, without anything either of us
// already liked. Started from the home shelf or a friend's profile; plays endlessly.
import 'dart:math';

import 'package:flutter/material.dart';

import 'api.dart';
import 'art.dart';
import 'i18n.dart';
import 'main.dart' show audio;
import 'profile_model.dart' show ProfileUser;
import 'social.dart' show loadFriends;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart' show favorites;

String _key(Track t) => '${t.source}:${t.id}';

/// Up to 30 random likes of a friend (the server shows them to friends only).
Future<List<Track>> friendSeeds(String username) async {
  final r = await Api.instance.taste(username);
  return [
    for (final t in await Future.wait([
      for (final s in (r['seeds'] as List? ?? const []))
        if (s is Map<String, dynamic>)
          trackFromLink(
            source: s['source'] as String? ?? '',
            id: s['id'] as String? ?? '',
            title: s['title'] as String? ?? '',
            artist: s['artist'] as String? ?? '',
          ).then<Track?>((x) => x, onError: (_) => null),
    ]))
      ?t,
  ];
}

/// One batch of the shared wave with [username]. Throws [StateError] when neither
/// of us has liked anything yet.
Future<List<Track>> blendWave(String username) async {
  final rnd = Random();
  final (mine, theirs) = (await favorites(), await friendSeeds(username));
  final a = (List.of(mine)..shuffle(rnd)).take(3).toList();
  final b = (List.of(theirs)..shuffle(rnd)).take(3).toList();
  final seeds = [for (var i = 0; i < 3; i++) ...[if (i < a.length) a[i], if (i < b.length) b[i]]];
  if (seeds.isEmpty) throw StateError('no likes');
  final lists = await Future.wait([
    for (final s in seeds) related(source: s.source, id: s.id).then((l) => l, onError: (_) => <Track>[]),
  ]);
  final seen = {for (final t in [...mine, ...theirs]) _key(t)};
  final longest = lists.fold<int>(0, (m, l) => max(m, l.length));
  return [
    for (var i = 0; i < longest; i++)
      for (final l in lists)
        if (i < l.length && seen.add(_key(l[i]))) l[i],
  ];
}

/// Starts the shared wave with a friend (snackbars while it gathers / if it can't).
Future<void> startBlend(BuildContext context, String username, String name) async {
  final m = ScaffoldMessenger.of(context);
  m.showSnackBar(SnackBar(content: Text(tr('Собираю общую волну с {name}…').replaceAll('{name}', name))));
  try {
    final list = await blendWave(username);
    if (list.isEmpty) throw StateError('empty');
    m.hideCurrentSnackBar();
    await audio.playList(list, 0, more: () => blendWave(username));
  } catch (e) {
    m.hideCurrentSnackBar();
    m.showSnackBar(SnackBar(
      content: Text(e is StateError
          ? tr('Пока не из чего собрать: лайкните друг другу пару треков')
          : tr('Не получилось — проверь интернет')),
    ));
  }
}

/// Home: «Общая волна» — my friends in a row, a tap starts the wave with that one.
class BlendShelf extends StatefulWidget {
  const BlendShelf({super.key});
  @override
  State<BlendShelf> createState() => _BlendShelfState();
}

class _BlendShelfState extends State<BlendShelf> {
  late final Future<List<ProfileUser>> _friends =
      Api.instance.signedIn ? loadFriends().then((f) => f.friends, onError: (_) => <ProfileUser>[]) : Future.value(const []);

  @override
  Widget build(BuildContext context) => FutureBuilder<List<ProfileUser>>(
        future: _friends,
        builder: (context, snap) {
          final list = [for (final u in snap.data ?? const <ProfileUser>[]) if (u.handle.isNotEmpty) u];
          if (list.isEmpty) return const SizedBox.shrink();
          final t = Theme.of(context);
          final isDark = t.brightness == Brightness.dark;
          final solidAvatarBg = isDark ? const Color(0xFF161619) : const Color(0xFFE7E6E0);
          final avatarFg = isDark ? Colors.white : const Color(0xFF101012);
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const SizedBox(height: 24),
            Text(tr('Общая волна'), style: t.textTheme.headlineSmall),
            Text(tr('Музыка из ваших с другом вкусов'), style: TextStyle(color: t.colorScheme.onSurfaceVariant)),
            const SizedBox(height: 12),
            SizedBox(
              height: 96,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: list.length,
                separatorBuilder: (_, _) => const SizedBox(width: 16),
                itemBuilder: (context, i) {
                  final u = list[i];
                  return InkWell(
                    borderRadius: BorderRadius.circular(40),
                    onTap: () => startBlend(context, u.handle, u.name),
                    child: SizedBox(
                      width: 72,
                      child: Column(children: [
                        Stack(alignment: Alignment.bottomRight, children: [
                          CircleAvatar(
                            radius: 32,
                            backgroundColor: solidAvatarBg,
                            foregroundImage: u.avatarUrl == null ? null : artProvider(u.avatarUrl!, size: 64),
                            child: Text(u.name.isEmpty ? '?' : u.name.characters.first.toUpperCase(),
                                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: avatarFg)),
                          ),
                          CircleAvatar(
                            radius: 12,
                            backgroundColor: avatarFg,
                            child: Icon(Icons.waves_rounded, size: 14, color: isDark ? Colors.black : Colors.white),
                          ),
                        ]),
                        const SizedBox(height: 6),
                        Text(u.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
                      ]),
                    ),
                  );
                },
              ),
            ),
          ]);
        },
      );
}

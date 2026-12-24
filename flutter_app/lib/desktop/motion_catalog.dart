import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

String _key(String s) =>
    s.toLowerCase().replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '');
String cleanTitle(String s) => s
    .replaceAll(
      RegExp(
        r'\s*[\[(](?:official (?:music )?(?:video|audio)|lyrics?|visualizer|hd|4k|feat\.? .+?|ft\.? .+?)[\])]',
        caseSensitive: false,
      ),
      '',
    )
    .trim();

class MotionCatalog {
  MotionCatalog({http.Client? client}) : _client = client ?? http.Client();
  static final _titles = <String, String>{};
  final http.Client _client;
  bool _closed = false;
  void close() {
    _closed = true;
    _client.close();
  }

  Future<String> _read(Uri uri) async {
    if (_closed) throw StateError('closed');
    final response = await _client.send(
      http.Request('GET', uri)..followRedirects = false,
    );
    if (response.statusCode != 200) {
      throw HttpException('HTTP ${response.statusCode}');
    }
    final data = BytesBuilder(copy: false);
    await for (final bytes in response.stream) {
      if (data.length + bytes.length > 2048 * 1024) {
        throw const FormatException();
      }
      data.add(bytes);
    }
    return utf8.decode(data.takeBytes());
  }

  Future<String?> _title(String id) async {
    if (_titles.containsKey(id)) return _titles[id];
    try {
      final result = jsonDecode(
        await _read(
          Uri.https('open.spotify.com', '/oembed', {
            'url': 'https://open.spotify.com/track/$id',
          }),
        ),
      );
      final title = result['title'] as String;
      if (_titles.length >= 512) _titles.remove(_titles.keys.first);
      return _titles[id] = _key(cleanTitle(title));
    } catch (_) {
      return null;
    }
  }

  Future<Uri?> canvas(String artist, String title, String id) async {
    const host = 'www.canvasdownloader.com';
    final wanted = _key(cleanTitle(title));
    if (wanted.isEmpty || _key(artist).isEmpty) return null;
    final result = jsonDecode(
      await _read(Uri.https(host, '/api/search', {'q': artist})),
    );
    final match = (result['artists'] as List)
        .where((e) => _key(e['name']) == _key(artist))
        .firstOrNull;
    final slug = match?['slug'] as String?;
    if (slug == null ||
        !RegExp(r'^[\p{L}\p{N}_-]+$', unicode: true).hasMatch(slug)) {
      return null;
    }
    var page = Uri.https(host, '/artists/$slug');
    for (int n = 0; n < 6 && !_closed; n++) {
      final html = await _read(page);
      final candidates = <String, Uri>{};
      for (final block in html.split('artist-page__canvas-container').skip(1)) {
        final track = RegExp(r'href="spotify:track:([a-zA-Z0-9]{22})"')
            .firstMatch(block)?[1];
        final src = RegExp(r'<source\s+src="([^"]+)"').firstMatch(block)?[1];
        if (track == null || src == null) continue;
        final uri = Uri.tryParse(src)?.removeFragment();
        if (uri == null ||
            uri.scheme != 'https' ||
            uri.authority != 'canvaz.scdn.co' ||
            !uri.path.endsWith('.mp4')) {
          continue;
        }
        if (track == id) return uri;
        candidates[track] = uri;
      }
      for (int i = 0; i < candidates.length && !_closed; i += 4) {
        final ids = candidates.keys.skip(i).take(4).toList();
        final index = (await Future.wait(ids.map(_title))).indexOf(wanted);
        if (index >= 0) return candidates[ids[index]];
      }
      final next = RegExp(r'href="([^"]+)"\s+aria-label="Next"')
          .firstMatch(html)?[1];
      if (next == null) break;
      page = page.resolve(next);
      if (page.origin != 'https://$host' ||
          !page.path.startsWith('/artists/')) {
        break;
      }
    }
    return null;
  }
}

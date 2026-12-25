// Client for the account server (music.polyhrome.online): session, auth, account, sync.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'http_proxy.dart';
import 'i18n.dart';
import 'maintenance.dart' show MaintenanceController;

const apiBase = 'https://music.polyhrome.online';

/// A failed call: [code] is the server's machine code (e.g. "wrong_credentials"),
/// "network" when the server could not be reached.
class ApiException implements Exception {
  ApiException(this.code, [this.body, this.statusCode]);
  final String code;
  final Map<String, dynamic>? body;
  final int? statusCode;

  /// A line for people.
  String get message => switch (code) {
        'wrong_credentials' => tr('Неверный логин или пароль'),
        'username_taken' => tr('Это имя уже занято'),
        'email_taken' => tr('Эта почта уже привязана к другому аккаунту'),
        'telegram_taken' => tr('Этот Telegram уже привязан к другому аккаунту'),
        'too_many_accounts' => tr('С этого интернета уже создано много аккаунтов. Войди в свой или попробуй позже'),
        'google_taken' => tr('Этот Google-аккаунт уже привязан к другому аккаунту'),
        'google_cancelled' => tr('Вход через Google отменён'),
        'bad_token' => tr('Google не подтвердил вход, попробуй ещё раз'),
        'bad_image' => tr('Это не похоже на картинку'),
        'too_large' => tr('Слишком большой файл'),
        'bad_username' => tr('Имя: 3–32 символа (буквы RU/EN/JP/CN, цифры, флаги стран, _ и .)'),
        'bad_password' => tr('Пароль: от 8 символов'),
        'bad_email' => tr('Проверь адрес почты'),
        'bad_code' => tr('Неверный или устаревший код'),
        'wrong_confirm' => tr('Код не совпадает с экраном устройства — проверь цифры'),
        'denied' => tr('Вход отклонён'),
        'expired' => tr('Код истёк — создай новый на том устройстве'),
        'last_method' => tr('Это последний способ входа — сначала добавь другой'),
        'need_username' => tr('Сначала задай имя пользователя или почту'),
        'too_many_requests' => tr('Слишком много попыток, подожди немного'),
        'mail_unavailable' => tr('Вход по почте пока недоступен'),
        'telegram_unavailable' => tr('Вход через Telegram пока недоступен'),
        'invite_disabled' => tr('Пользователь ограничил приглашения в лобби'),
        'empty_message' => tr('Сообщение не может быть пустым'),
        'text_too_short' => tr('Слишком короткое сообщение (минимум 4 символа)'),
        'text_too_long' => tr('Слишком длинное сообщение (до 2000 символов)'),
        'too_long' => tr('Слишком длинное сообщение'),
        'network' => body?['detail'] == 'tls_clock'
            ? tr('Нет связи с сервером — проверь дату и время на устройстве')
            : tr('Нет связи с сервером'),
        _ => tr('Что-то пошло не так — попробуй ещё раз'),
      };

  @override
  String toString() => 'ApiException($code)';
}

class Account {
  Account(this.json);
  final Map<String, dynamic> json;
  int get id => (json['id'] as num?)?.toInt() ?? 0;
  String? get username => json['username'] is String ? json['username'] as String : null;
  String? get displayName => json['display_name'] is String ? json['display_name'] as String : null;
  String? get email => json['email'] is String ? json['email'] as String : null;
  Map<String, dynamic>? get telegram =>
      json['telegram'] is Map ? Map<String, dynamic>.from(json['telegram'] as Map) : null;
  bool get hasPassword => json['has_password'] == true;
  bool get google => json['google'] == true;
  /// Beta tester (gets beta builds; shown with a «β» badge).
  bool get tester => json['tester'] == true;
  /// When the account was registered (server `created_at`, epoch ms).
  DateTime? get createdAt =>
      json['created_at'] is num ? DateTime.fromMillisecondsSinceEpoch((json['created_at'] as num).toInt()) : null;
  /// Full URL of the profile picture, null = none.
  String? get avatarUrl {
    final local = json['avatar_local'];
    if (local is String && local.isNotEmpty) return local;
    final remote = json['avatar'];
    return remote is String && remote.isNotEmpty ? '$apiBase$remote' : null;
  }
  /// Full URL of the profile banner, null = none.
  String? get bannerUrl => json['banner'] is String ? '$apiBase${json['banner']}' : null;
  /// Session ID whose theme is shown on the public profile (null = auto).
  int? get themeSessionId => (json['theme_session_id'] as num?)?.toInt();
  String get title =>
      displayName ?? username ?? email ?? (telegram?['name'] is String ? telegram!['name'] as String : null) ?? 'Poly Music';
}

class Api {
  Api._();
  static final instance = Api._();
  static const _store = FlutterSecureStorage();
  static const _tokenKey = 'poly_session_v1';

  /// Unique per-launch client tag sent as `X-Poly-Client` so WS echoes from
  /// this client's own mutations can be ignored cleanly.
  static final String clientId = _makeClientId();

  static String _makeClientId() {
    final ts = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
    final rnd = math.Random().nextInt(1 << 30).toRadixString(36);
    return 'fl-$ts-$rnd';
  }

  String? _token;
  String? _streamTicket;
  int _streamTicketExpMs = 0;
  Future<String>? _ticketInflight;
  int _ticketInflightEpoch = -1;
  Future<Map<String, dynamic>>? _waveStateInflight;
  int _waveStateInflightEpoch = -1;
  int _sessionEpoch = 0;
  Future<void> _sessionLock = Future<void>.value();

  Future<T> _serializedSession<T>(Future<T> Function() fn) {
    final next = _sessionLock.then((_) => fn());
    _sessionLock = next.then((_) {}, onError: (_) {});
    return next;
  }

  static final RegExp _urlQueryRe = RegExp(r'(https?://[^\s?#]+)\?[^\s,)}\]"]+');
  static final RegExp _secretParamRe = RegExp(
    r'([?&](?:poll|t|token|code|secret|password|key)=)[^&\s,)}\]"]+',
    caseSensitive: false,
  );
  static final RegExp _bearerRe = RegExp(
    r'Bearer\s+[A-Za-z0-9._~+/=-]+',
    caseSensitive: false,
  );

  /// Strips query parameters from an API path before logging or diagnostic storage.
  static String redactPathForLog(String path) {
    final q = path.indexOf('?');
    return q == -1 ? path : path.substring(0, q);
  }

  /// Redacts query strings (`?poll=...`, `?t=...`, `?token=...`) and Bearer tokens
  /// from transport errors before storing in [lastNetworkError] or printing logs.
  static String sanitizeDiagnosticText(String raw) {
    var out = raw.replaceAllMapped(_urlQueryRe, (m) => '${m.group(1)}?<redacted>');
    out = out.replaceAllMapped(_secretParamRe, (m) => '${m.group(1)}<redacted>');
    out = out.replaceAll(_bearerRe, 'Bearer <redacted>');
    return out;
  }

  /// Monotonic counter incremented on fresh sign-in and sign-out (never on `refreshMe`).
  /// Used to invalidate in-flight requests/caches and remount top-level shells on switch.
  int get sessionGeneration => _sessionEpoch;

  /// Hook invoked (and awaited) inside [clearSession] to wipe account-scoped local state.
  Future<void> Function()? onSessionCleared;

  /// Hook invoked (and awaited) inside [_setSession] BEFORE activating a newly signed-in
  /// account so leftover local data from any previous account is wiped first.
  Future<void> Function(int accountId)? onBeforeSessionStart;
  /// One client for every call: it keeps the connection open, so a request costs one
  /// round trip (~0.2 s) instead of a new TLS handshake each time (~0.75 s) — what made
  /// «Слушать вместе» feel laggy. Replaced via [resetHttpClient] after transport errors
  /// so toggling a VPN / system proxy never leaves dead keep-alive sockets pinned.
  static http.Client _http = http.Client();

  /// Last transport error string (for diagnostics / support logs).
  static String? lastNetworkError;

  /// Closes the current keep-alive pool and opens a fresh [http.Client].
  static void resetHttpClient() {
    final prev = _http;
    _http = http.Client();
    try {
      prev.close();
    } catch (_) {}
  }

  /// Replaces the shared HTTP client for deterministic unit/widget tests.
  @visibleForTesting
  static void setHttpClientForTest(http.Client client) {
    final prev = _http;
    _http = client;
    try {
      prev.close();
    } catch (_) {}
  }

  /// Classifies a transport exception for diagnostics and actionable user hints.
  static String classifyNetworkError(Object? error) {
    if (error == null) return 'network';
    if (error is TimeoutException) return 'timeout';
    final msg = error.toString().toLowerCase();
    if (error is HandshakeException ||
        error is TlsException ||
        msg.contains('handshake') ||
        msg.contains('certificate_verify_failed')) {
      if (msg.contains('not yet valid') ||
          msg.contains('expired') ||
          msg.contains('validity')) {
        return 'tls_clock';
      }
      return 'tls';
    }
    if (msg.contains('failed host lookup') ||
        msg.contains('no address associated') ||
        msg.contains('name or service not known')) {
      return 'dns';
    }
    if (msg.contains('connection reset') ||
        msg.contains('broken pipe') ||
        msg.contains('connection closed before full header')) {
      return 'reset';
    }
    if (msg.contains('connection refused')) {
      return 'refused';
    }
    return 'socket';
  }

  /// The signed-in account (null = show the sign-in screen). Survives offline starts:
  /// a cached session is trusted until the server answers 401.
  final ValueNotifier<Account?> account = ValueNotifier(null);
  bool get signedIn => _token != null;
  String? get token => _token;
  /// Short-lived signed stream ticket for browser `<audio>` (`?t=`), never the session token.
  String? get streamTicket => _streamTicket;
  /// Authorization header for downloads made outside [_call] (in-app updates).
  Map<String, String> get authHeaders => _token == null ? const {} : {'Authorization': 'Bearer $_token'};

  /// Fetches or reuses a valid `/api/music/ticket` (`?t=`) for web audio streaming.
  Future<String> ensureStreamTicket() {
    if (_token == null) return Future.value('');
    final callEpoch = _sessionEpoch;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_streamTicket != null &&
        _streamTicket!.isNotEmpty &&
        nowMs + 30 * 60 * 1000 < _streamTicketExpMs) {
      return Future.value(_streamTicket!);
    }
    final existing = _ticketInflight;
    if (existing != null && _ticketInflightEpoch == callEpoch) {
      return existing;
    }
    _ticketInflightEpoch = callEpoch;
    late final Future<String> op;
    op = () async {
      try {
        final r = await _call('GET', '/api/music/ticket', null, true);
        if (_sessionEpoch != callEpoch || _token == null) return '';
        final t = r['ticket'] as String? ?? '';
        final exp = (r['expires_at'] as num?)?.toInt() ??
            (DateTime.now().millisecondsSinceEpoch + 6 * 3600 * 1000);
        if (t.isNotEmpty) {
          _streamTicket = t;
          _streamTicketExpMs = exp;
        }
        return _streamTicket ?? '';
      } catch (_) {
        return (_sessionEpoch == callEpoch && _token != null)
            ? (_streamTicket ?? '')
            : '';
      } finally {
        if (identical(_ticketInflight, op)) {
          _ticketInflight = null;
          _ticketInflightEpoch = -1;
        }
      }
    }();
    _ticketInflight = op;
    return op;
  }

  /// Short-lived signed ticket (`?t=`) for browser WebSocket connections (`/api/ws`).
  Future<String?> wsTicket() async {
    if (_token == null) return null;
    final r = await _call('GET', '/api/ws/ticket', null, true, const Duration(seconds: 8), false);
    final t = r['ticket'];
    return t is String && t.isNotEmpty ? t : null;
  }

  /// Optional hooks for testing secure-storage failures (e.g. Linux AppImage without `gnome-keyring`).
  @visibleForTesting
  Future<String?> Function(String key)? debugSecureRead;
  @visibleForTesting
  Future<void> Function(String key, String value)? debugSecureWrite;
  @visibleForTesting
  Future<void> Function(String key)? debugSecureDelete;
  @visibleForTesting
  Future<Directory> Function()? debugFallbackDirProvider;

  Future<void> _fallbackQueue = Future<void>.value();
  Future<void> _secretQueue = Future<void>.value();

  Future<T> _serializedFallback<T>(Future<T> Function() fn) {
    final next = _fallbackQueue.then((_) => fn());
    _fallbackQueue = next.then((_) {}, onError: (_) {});
    return next;
  }

  Future<T> _serializedSecret<T>(Future<T> Function() fn) {
    final next = _secretQueue.then((_) => fn());
    _secretQueue = next.then((_) {}, onError: (_) {});
    return next;
  }

  /// Plaintext fallback file is strictly limited to headless Linux (where
  /// `libsecret` may be unavailable). Android/Windows/macOS rely exclusively
  /// on Keystore/DPAPI/Keychain; tests may opt in via [debugFallbackDirProvider].
  bool get _allowPlaintextFallback =>
      !kIsWeb && (Platform.isLinux || debugFallbackDirProvider != null);

  static String? _resolvePosixBin(List<String> candidates) {
    for (final p in candidates) {
      try {
        if (FileSystemEntity.typeSync(p, followLinks: true) == FileSystemEntityType.file) {
          return p;
        }
      } catch (_) {}
    }
    return null;
  }

  Future<File?> _fallbackSessionFile({bool forCleanupOnly = false}) async {
    if (kIsWeb) return null;
    if (!forCleanupOnly && !_allowPlaintextFallback) return null;
    try {
      final dir = await (debugFallbackDirProvider ?? getApplicationSupportDirectory)();
      if (!forCleanupOnly && !await dir.exists()) {
        await dir.create(recursive: true);
      }
      return File('${dir.path}${Platform.pathSeparator}poly_session_fallback.json');
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, String>> _readFallbackMap() async {
    if (!_allowPlaintextFallback) return <String, String>{};
    try {
      final file = await _fallbackSessionFile();
      if (file == null || !await file.exists()) return <String, String>{};
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return <String, String>{};
      return <String, String>{
        for (final e in decoded.entries)
          if (e.key is String && e.value is String) e.key as String: e.value as String,
      };
    } catch (_) {
      return <String, String>{};
    }
  }

  Future<void> _writeFallbackMap(Map<String, String> data) async {
    if (!_allowPlaintextFallback) return;
    File? tmp;
    try {
      final file = await _fallbackSessionFile();
      if (file == null) return;
      if (data.isEmpty) {
        if (await file.exists()) await file.delete();
        return;
      }
      tmp = File('${file.path}.tmp.${DateTime.now().microsecondsSinceEpoch}');
      if (Platform.isLinux) {
        final chmodBin = _resolvePosixBin(const ['/usr/bin/chmod', '/bin/chmod']);
        final shBin = _resolvePosixBin(const ['/bin/sh', '/usr/bin/sh']);
        if (chmodBin == null || shBin == null) return;
        await Process.run(chmodBin, ['0700', '--', file.parent.path]);
        // Atomically create the temp file with 0600 permissions (umask 077 + noclobber O_CREAT|O_EXCL)
        // so there is zero window where another local user can open it readable.
        final created = await Process.run(
          shBin,
          ['-c', r'umask 077 && set -C && : > "$1"', '_', tmp.path],
        );
        if (created.exitCode != 0) {
          try {
            if (await tmp.exists()) await tmp.delete();
          } catch (_) {}
          return;
        }
        final raf = await tmp.open(mode: FileMode.writeOnly);
        try {
          await raf.writeString(jsonEncode(data));
          await raf.flush();
        } finally {
          await raf.close();
        }
      } else {
        await tmp.create(recursive: true);
        await tmp.writeAsString(jsonEncode(data), flush: true);
        if (Platform.isWindows && await file.exists()) await file.delete();
      }
      await tmp.rename(file.path);
    } catch (_) {
      if (tmp != null) {
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (_) {}
      }
    }
  }

  Future<String?> _readSecret(String key) async {
    try {
      final v = debugSecureRead != null
          ? await debugSecureRead!(key)
          : await _store.read(key: key);
      if (v != null && v.isNotEmpty) return v;
    } catch (_) {}
    if (!_allowPlaintextFallback) return null;
    return _serializedFallback(() async {
      final fb = await _readFallbackMap();
      final v = fb[key];
      return (v != null && v.isNotEmpty) ? v : null;
    });
  }

  Future<void> _writeSecretUnlocked(String key, String value) async {
    try {
      if (debugSecureWrite != null) {
        await debugSecureWrite!(key, value);
      } else {
        await _store.write(key: key, value: value);
      }
      // Clean up any stale file-backed fallback entry once secure storage works again.
      if (_allowPlaintextFallback) {
        await _serializedFallback(() async {
          final fb = await _readFallbackMap();
          if (fb.containsKey(key)) {
            fb.remove(key);
            await _writeFallbackMap(fb);
          }
        });
      }
      return;
    } catch (_) {
      // Strictly Linux headless fallback: never persist plaintext tokens on Android/Windows/macOS.
      if (!_allowPlaintextFallback) return;
      await _serializedFallback(() async {
        final fb = await _readFallbackMap();
        fb[key] = value;
        await _writeFallbackMap(fb);
      });
    }
  }

  Future<void> _writeSecret(String key, String value) =>
      _serializedSecret(() => _writeSecretUnlocked(key, value));

  Future<void> _deleteSecretUnlocked(String key) async {
    try {
      if (debugSecureDelete != null) {
        await debugSecureDelete!(key);
      } else {
        await _store.delete(key: key);
      }
    } catch (_) {}
    if (_allowPlaintextFallback) {
      await _serializedFallback(() async {
        final fb = await _readFallbackMap();
        if (fb.containsKey(key)) {
          fb.remove(key);
          await _writeFallbackMap(fb);
        }
      });
    } else if (!kIsWeb) {
      // Best-effort cleanup of any legacy fallback file from older versions.
      try {
        final legacy = await _fallbackSessionFile(forCleanupOnly: true);
        if (legacy != null && await legacy.exists()) {
          await legacy.delete();
        }
      } catch (_) {}
    }
  }

  Future<void> _deleteSecret(String key) =>
      _serializedSecret(() => _deleteSecretUnlocked(key));

  /// Commits a freshly authenticated session (e.g. desktop QR sign-in) through the
  /// exact same isolation & secret-storage pipeline as password/OAuth sign-in.
  Future<void> acceptSession(String token, Map<String, dynamic> user) =>
      _setSession(token, user);

  @visibleForTesting
  Future<void> debugSaveSession(String token, Map<String, dynamic> user) =>
      _setSession(token, user);

  /// Loads the saved session. Returns true when there is one.
  Future<bool> restore() async {
    try {
      _token = await _readSecret(_tokenKey);
    } catch (_) {
      _token = null;
    }
    if (_token != null) {
      try {
        final cached = await _readSecret('$_tokenKey.user');
        if (cached != null && cached.isNotEmpty) {
          final decoded = jsonDecode(cached);
          if (decoded is Map<String, dynamic>) {
            account.value = Account(decoded);
          }
        }
      } catch (_) {
        // Corrupt user cache must never wipe a valid session token; refreshMe() will repopulate.
      }
      account.value ??= Account(const {'id': 0});
      if (kIsWeb) ensureStreamTicket().then((_) {}, onError: (_) {});
      refreshMe().then((_) {}, onError: (_) {}); // fresh profile in the background
    }
    return _token != null;
  }

  Future<void> _setSession(
    String token,
    Map<String, dynamic> user, {
    int? expectedEpoch,
  }) =>
      _serializedSession(() async {
        if (expectedEpoch != null && expectedEpoch != _sessionEpoch) return;
        _sessionEpoch++;
        final myEpoch = _sessionEpoch;
        // Immediately clear previous credentials and inflight caches BEFORE any await
        // so concurrent calls cannot reuse an old Bearer token under the new epoch.
        _token = null;
        _streamTicket = null;
        _streamTicketExpMs = 0;
        _ticketInflight = null;
        _ticketInflightEpoch = -1;
        _waveStateInflight = null;
        _waveStateInflightEpoch = -1;

        final nextId = (user['id'] as num?)?.toInt() ?? 0;
        await JsonCache.instance.clear();
        if (onBeforeSessionStart != null) {
          try {
            await onBeforeSessionStart!(nextId);
          } catch (_) {}
        }
        if (_sessionEpoch != myEpoch) return;
        _token = token;
        await _writeSecret(_tokenKey, token);
        if (_sessionEpoch != myEpoch) return;
        _setUser(user);
        if (kIsWeb) ensureStreamTicket().then((_) {}, onError: (_) {});
      });

  void _setUser(Map<String, dynamic> user, {bool clearAvatarLocal = false}) {
    if (_token == null) return;
    // A just-picked avatar stays on screen from its local file until the upload
    // finishes (no flash while uploading); once the server returns the new URL
    // (`clearAvatarLocal: true`), drop `avatar_local` immediately before the temp
    // crop file is deleted. Never carry `avatar_local` across different accounts.
    final nextId = (user['id'] as num?)?.toInt() ?? 0;
    final prev = account.value;
    final sameUser = prev != null && prev.id > 0 && prev.id == nextId;
    final local = (!clearAvatarLocal && sameUser) ? prev.json['avatar_local'] : null;
    final nextJson = (local is String && local.isNotEmpty && user['avatar'] is String)
        ? <String, dynamic>{...user, 'avatar_local': local}
        : (clearAvatarLocal
            ? <String, dynamic>{...user, 'avatar_local': ''}
            : Map<String, dynamic>.from(user));
    account.value = Account(nextJson);
    final writeEpoch = _sessionEpoch;
    final encoded = jsonEncode(user);
    unawaited(
      _serializedSecret(() async {
        if (_sessionEpoch != writeEpoch || _token == null) return;
        await _writeSecretUnlocked('$_tokenKey.user', encoded);
      }).catchError((_) {}),
    );
  }

  /// Shows a new avatar ([fileUri]) or none (null) at once, before the server
  /// confirms. Returns a function that puts the previous one back.
  VoidCallback showAvatarNow(String? fileUri) {
    final prev = account.value;
    if (prev == null) return () {};
    account.value = Account({...prev.json, 'avatar_local': fileUri, if (fileUri == null) 'avatar': null});
    return () => account.value = prev;
  }

  /// Forgets the session locally (after logout, 401 or account deletion).
  /// The saved copy of a GET answer (any age), to show while the fresh one loads.
  Future<Map<String, dynamic>?> cached(String path) => JsonCache.instance.read(path);

  Future<void> clearSession() => _serializedSession(() async {
        _sessionEpoch++;
        _token = null;
        _streamTicket = null;
        _streamTicketExpMs = 0;
        _ticketInflight = null;
        _ticketInflightEpoch = -1;
        _waveStateInflight = null;
        _waveStateInflightEpoch = -1;
        await JsonCache.instance.clear();
        try {
          await _deleteSecret(_tokenKey);
          await _deleteSecret('$_tokenKey.user');
        } catch (_) {}
        if (onSessionCleared != null) {
          try {
            await onSessionCleared!();
          } catch (_) {}
        }
        account.value = null;
      });

  Future<Map<String, dynamic>> _call(
    String method,
    String path, [
    Object? body,
    bool noCache = false,
    Duration timeout = const Duration(seconds: 20),
    bool fallbackToCache = true,
  ]) async {
    final callEpoch = _sessionEpoch;
    final uri = Uri.parse('$apiBase$path');
    final headers = {
      'Content-Type': 'application/json',
      'X-Poly-Client': clientId,
      if (_token != null) 'Authorization': 'Bearer $_token',
      if (noCache) 'Cache-Control': 'no-cache',
    };

    // GET: offer the saved copy's ETag — a 304 means it is still current.
    Map<String, dynamic>? cached;
    if (method == 'GET' && !noCache) {
      cached = await JsonCache.instance.read(path);
      final etag = cached == null ? null : await JsonCache.instance.readEtag(path);
      if (etag != null && etag.isNotEmpty) headers['If-None-Match'] = etag;
    }

    http.Response? r;
    Object? lastErr;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final req = http.Request(method, uri)
          ..followRedirects = false
          ..headers.addAll(headers);
        if (body != null) req.body = jsonEncode(body);
        r = await (() async {
          final streamed = await _http.send(req);
          return http.Response.fromStream(streamed);
        })().timeout(timeout);
        lastErr = null;
        break;
      } catch (e) {
        lastErr = e;
        if (attempt == 0) {
          final beforeProxy = describeActiveSystemProxy();
          await refreshSystemHttpProxy(force: true);
          final afterProxy = describeActiveSystemProxy();
          resetHttpClient();
          // On a full-timeout non-GET call where the system proxy did not change,
          // don't double the wait time; on fast socket/TLS/reset errors or proxy changes,
          // immediately retry once with the fresh client & proxy config.
          if (e is TimeoutException &&
              method != 'GET' &&
              method != 'HEAD' &&
              beforeProxy == afterProxy) {
            break;
          }
          continue;
        }
      }
    }
    if (r == null) {
      final kind = classifyNetworkError(lastErr);
      final safePath = redactPathForLog(path);
      final safeErr = sanitizeDiagnosticText('$lastErr');
      lastNetworkError = '$kind (${describeActiveSystemProxy()}): $safeErr';
      if (!kReleaseMode) {
        debugPrint('[Api] $method $safePath failed: $lastNetworkError');
      }
      MaintenanceController.instance.recordServerNetworkError();
      // No network: the last known answer beats an empty screen.
      if (fallbackToCache && cached != null) return cached;
      throw ApiException('network', {'detail': kind});
    }

    // 304 Not Modified: the saved copy is current. (Without one — e.g. it was just
    // cleared — ask once more with noCache so a persistent 304 cannot recurse infinitely.)
    if (r.statusCode == 304) {
      MaintenanceController.instance.recordServerSuccess();
      if (cached != null) return cached;
      if (!noCache) {
        return _call(method, path, body, true, timeout, fallbackToCache);
      }
      throw ApiException('network');
    }

    Map<String, dynamic> json;
    var validJson = true;
    if (r.body.isEmpty) {
      json = <String, dynamic>{};
    } else {
      try {
        final decoded = jsonDecode(r.body);
        if (decoded is Map) {
          json = Map<String, dynamic>.from(decoded);
        } else {
          json = <String, dynamic>{};
          validJson = false;
        }
      } catch (_) {
        json = <String, dynamic>{};
        validJson = false;
      }
    }
    if (r.statusCode >= 500 && path != '/api/app/status') {
      MaintenanceController.instance.recordServerHttpError(r.statusCode);
    }
    if (r.statusCode == 401 && _token != null && callEpoch == _sessionEpoch) {
      await clearSession(); // session revoked or expired → back to sign-in
    }
    if (r.statusCode >= 400) {
      throw ApiException(
        (json['error'] as String?) ?? 'http_${r.statusCode}',
        json,
        r.statusCode,
      );
    }
    if (!validJson) {
      // Captive portal / carrier HTML page posing as 200 OK: never poison JsonCache.
      if (fallbackToCache && cached != null) return cached;
      throw ApiException('network');
    }
    MaintenanceController.instance.recordServerSuccess(payload: json);

    // Store fresh JSON + ETag for GET responses only if session hasn't changed mid-flight.
    if (method == 'GET' && !noCache && callEpoch == _sessionEpoch) {
      await JsonCache.instance.write(path, json, r.headers['etag']);
    }

    return json;
  }

  Future<void> _sessionFrom(Map<String, dynamic> r, {int? expectedEpoch}) =>
      _setSession(
        r['token'] as String,
        r['user'] as Map<String, dynamic>,
        expectedEpoch: expectedEpoch,
      );

  // ── sign-in
  static String _cleanHandle(String raw) =>
      raw.trim().replaceFirst(RegExp(r'^@+'), '').replaceAll(RegExp('[\uFE0E\uFE0F]'), '');

  Future<void> register(String username, String password, String device, {String? displayName}) async {
    final cleanUser = _cleanHandle(username);
    final cleanName = displayName?.trim();
    await _sessionFrom(await _call('POST', '/api/auth/register', {
      'username': cleanUser,
      'password': password,
      if (cleanName != null && cleanName.isNotEmpty) 'display_name': cleanName,
      'device': device,
    }));
  }

  Future<void> login(String login, String password, String device) async {
    final trimmed = login.trim();
    final cleanLogin = trimmed.startsWith('@') || !trimmed.contains('@')
        ? trimmed.replaceFirst(RegExp(r'^@+'), '').replaceAll(RegExp('[\uFE0E\uFE0F]'), '')
        : trimmed;
    await _sessionFrom(await _call('POST', '/api/auth/login', {'login': cleanLogin, 'password': password, 'device': device}));
  }

  /// purpose: "login" (also signs up) or "reset".
  Future<void> emailStart(String email, String purpose) => _call('POST', '/api/auth/email/start', {'email': email, 'purpose': purpose});

  Future<void> emailVerify(String email, String code, String device) async =>
      _sessionFrom(await _call('POST', '/api/auth/email/verify', {'email': email, 'code': code, 'device': device}));

  Future<void> resetPassword(String email, String code, String newPassword, String device) async => _sessionFrom(
      await _call('POST', '/api/auth/password/reset', {'email': email, 'code': code, 'new_password': newPassword, 'device': device}));

  /// Validates Telegram OAuth / link URLs before opening them externally.
  static bool isValidTelegramAuthUrl(String raw) {
    final u = Uri.tryParse(raw.trim());
    if (u == null || u.scheme != 'https') return false;
    final host = u.host.toLowerCase();
    if (host != 't.me' && host != 'telegram.me') return false;
    if (u.hasPort && u.port != 443) return false;
    if (u.userInfo.isNotEmpty) return false;
    return true;
  }

  /// Telegram: returns the deep link, the on-screen confirm code and the poll secret.
  Future<TgAttempt> telegramStart(String device, {bool link = false}) async {
    final r = link ? await _call('POST', '/api/me/telegram/start') : await _call('POST', '/api/auth/tg/start', {'device': device});
    final rawLink = (r['link'] as String?)?.trim() ?? '';
    if (!isValidTelegramAuthUrl(rawLink)) {
      throw ApiException('bad_link');
    }
    return TgAttempt(rawLink, r['confirm'] as String, r['poll'] as String);
  }

  /// One poll: "pending", "denied", "expired", "telegram_taken", "cancelled" or "ok" (signed in / linked).
  Future<String> telegramPoll(
    TgAttempt a, {
    bool Function()? isCancelled,
  }) async {
    if (a.cancelled || (isCancelled?.call() ?? false)) return 'cancelled';
    final callEpoch = _sessionEpoch;
    final hadToken = _token != null;
    final r = await _call(
      'POST',
      '/api/auth/tg/poll',
      {'poll': a.poll},
      true,
      const Duration(seconds: 20),
      false,
    );
    if (a.cancelled || (isCancelled?.call() ?? false)) return 'cancelled';
    final status = r['status'] as String? ?? 'expired';
    if (status == 'ok') {
      if (callEpoch != _sessionEpoch) return 'cancelled';
      if (r['token'] != null) {
        if (hadToken || _token != null) return 'cancelled';
        await _sessionFrom(r, expectedEpoch: callEpoch);
      } else if (r['user'] != null) {
        if (_token == null) return 'cancelled';
        _setUser(r['user'] as Map<String, dynamic>);
      }
    }
    return status;
  }

  /// Desktop QR sign-in poll over POST JSON body so the poll secret never appears in URLs/logs.
  Future<Map<String, dynamic>> qrPoll(String poll) => _call(
        'POST',
        '/api/auth/qr/poll',
        {'poll': poll},
        true,
        const Duration(seconds: 10),
        false,
      );
  // ── QR sign-in: this phone is signed in and confirms another device
  /// The scanned QR only carries a one-time code; the answer is the device
  /// name (`{"device": ...}`), never the 4-digit confirmation code.
  Future<Map<String, dynamic>> qrPeek(String code) =>
      _call('POST', '/api/auth/qr/peek', {'code': code}, true);

  /// The digits must match the other device's screen; 5 wrong tries deny the
  /// code ("wrong_confirm", then "denied"; "expired" when the TTL ran out).
  Future<void> qrConfirm(String code, String confirm) =>
      _call('POST', '/api/auth/qr/confirm', {'code': code, 'confirm': confirm}, true);

  /// The owner doesn't recognize the device.
  Future<void> qrDeny(String code) => _call('POST', '/api/auth/qr/deny', {'code': code}, true);

  /// One GET (by default without ETag cache for live queries like lyric-hit / wave/state).
  Future<Map<String, dynamic>> get(String path, {bool noCache = true, Duration timeout = const Duration(seconds: 20)}) {
    if (path == '/api/music/wave/state') {
      final epoch = _sessionEpoch;
      final existing = _waveStateInflight;
      if (existing != null && _waveStateInflightEpoch == epoch) {
        return existing;
      }
      _waveStateInflightEpoch = epoch;
      late final Future<Map<String, dynamic>> op;
      op = _call('GET', path, null, noCache, timeout).whenComplete(() {
        if (identical(_waveStateInflight, op)) {
          _waveStateInflight = null;
        }
      });
      _waveStateInflight = op;
      return op;
    }
    return _call('GET', path, null, noCache, timeout);
  }

  /// One POST without the ETag dance (the smart wave): the server's JSON answer.
  Future<Map<String, dynamic>> post(String path, Map<String, dynamic> body) =>
      _call('POST', path, body, true);

  // ── account
  /// Profile + sessions: {"user", "sessions": [...], "theme_session_id", "mail_available", "telegram_bot"}.
  Future<Map<String, dynamic>> refreshMe({bool refresh = false}) async {
    final callEpoch = _sessionEpoch;
    // Never cache /api/me PII (email, active sessions, IPs) in JsonCache.
    final r = await _call('GET', '/api/me', null, true, const Duration(seconds: 5), false);
    if (callEpoch == _sessionEpoch && _token != null && r['user'] is Map) {
      _setUser(Map<String, dynamic>.from(r['user'] as Map));
    }
    return r;
  }

  /// Fresh `/api/me` snapshot (user, active sessions, `theme_session_id`).
  Future<Map<String, dynamic>> me({bool refresh = true}) => refreshMe(refresh: refresh);

  Future<void> updateProfile({String? displayName, String? username}) async {
    final callEpoch = _sessionEpoch;
    final cleanUser = username == null ? null : _cleanHandle(username);
    final nextUser = (cleanUser != null && cleanUser.isNotEmpty) ? cleanUser : null;
    final r = await _call('PATCH', '/api/me', {
      'display_name': ?displayName,
      'username': ?nextUser,
    });
    if (callEpoch == _sessionEpoch && _token != null && r['user'] is Map) {
      _setUser(Map<String, dynamic>.from(r['user'] as Map));
    }
  }

  Future<void> setPassword(String? oldPassword, String newPassword) =>
      _call('POST', '/api/me/password', {'old_password': oldPassword, 'new_password': newPassword});

  Future<void> linkEmailStart(String email) => _call('POST', '/api/me/email/start', {'email': email});

  Future<void> linkEmailVerify(String email, String code) async {
    final callEpoch = _sessionEpoch;
    final r = await _call('POST', '/api/me/email/verify', {'email': email, 'code': code});
    if (callEpoch == _sessionEpoch && _token != null && r['user'] is Map) {
      _setUser(Map<String, dynamic>.from(r['user'] as Map));
    }
  }

  /// method: "email" or "telegram".
  Future<void> unlink(String method) async {
    final callEpoch = _sessionEpoch;
    final r = await _call('DELETE', '/api/me/link/$method');
    if (callEpoch == _sessionEpoch && _token != null && r['user'] is Map) {
      _setUser(Map<String, dynamic>.from(r['user'] as Map));
    }
  }

  Future<void> revokeSession(int id) => _call('DELETE', '/api/me/sessions/$id');

  Future<Map<String, dynamic>> renameSession(int id, String device) =>
      _call('PATCH', '/api/me/sessions/$id', {'device': device}, true);

  Future<Map<String, dynamic>> putSessionTheme(Map<String, dynamic>? theme) =>
      _call('PUT', '/api/me/theme', {'theme': theme}, true);

  Future<Map<String, dynamic>> setProfileThemeSource(int? sessionId) =>
      _call('PUT', '/api/me/profile-theme-source', {'session_id': sessionId}, true);

  Future<void> logout() async {
    try {
      await _call('POST', '/api/auth/logout');
    } catch (_) {}
    await clearSession();
  }

  Future<void> deleteStart() => _call('POST', '/api/me/delete/start');

  Future<void> deleteAccount({String? password, String? code}) async {
    await _call('POST', '/api/me/delete', {'password': password, 'code': code});
    await clearSession();
  }

  // ── sync
  Future<Map<String, dynamic>> syncGet() => _call('GET', '/api/sync', null, true, const Duration(seconds: 5), false);

  /// Returns the new revision; throws ApiException("conflict") with the current
  /// document in [ApiException.body] when [baseRev] is stale.
  Future<int> syncPut(String key, String value, int baseRev) async =>
      (await _call('PUT', '/api/sync/$key', {'value': value, 'base_rev': baseRev}, false, const Duration(seconds: 8)))['rev'] as int;

  /// {"password", "email", "telegram"}: which sign-in methods the server offers.
  Future<Map<String, dynamic>> authMethods() => _call('GET', '/api/auth/methods', null, false, const Duration(seconds: 5));

  /// A Google ID token for the server's web client id (from /api/auth/methods).
  Future<String> _googleIdToken(String serverClientId) async {
    final g = GoogleSignIn.instance;
    if (!_googleReady) {
      await g.initialize(serverClientId: serverClientId);
      _googleReady = true;
    }
    try {
      final acc = await g.authenticate();
      final token = acc.authentication.idToken;
      if (token == null) throw ApiException('bad_token');
      return token;
    } on GoogleSignInException catch (e) {
      throw ApiException(e.code == GoogleSignInExceptionCode.canceled ? 'google_cancelled' : 'bad_token');
    }
  }

  bool _googleReady = false;

  Future<void> googleSignIn(String serverClientId, String device) async {
    final token = await _googleIdToken(serverClientId);
    await _sessionFrom(await _call('POST', '/api/auth/google', {'id_token': token, 'device': device}));
  }

  Future<void> googleLink(String serverClientId) async {
    final callEpoch = _sessionEpoch;
    final token = await _googleIdToken(serverClientId);
    final r = await _call('POST', '/api/me/google', {'id_token': token});
    if (callEpoch == _sessionEpoch && _token != null && r['user'] is Map) {
      _setUser(Map<String, dynamic>.from(r['user'] as Map));
    }
  }

  static (Map<String, dynamic>, bool) _safeDecodeJsonObject(String body) {
    if (body.isEmpty) return (<String, dynamic>{}, true);
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) return (Map<String, dynamic>.from(decoded), true);
    } catch (_) {}
    return (<String, dynamic>{}, false);
  }

  /// Uploads a PNG/JPEG/WebP (≤ 512 KB) as the profile picture.
  Future<void> uploadAvatar(List<int> bytes) async {
    final tok = _token;
    if (tok == null) throw ApiException('unauthorized');
    final callEpoch = _sessionEpoch;
    final req = http.Request('PUT', Uri.parse('$apiBase/api/me/avatar'))
      ..followRedirects = false
      ..headers['Authorization'] = 'Bearer $tok'
      ..headers['X-Poly-Client'] = clientId
      ..bodyBytes = bytes;
    http.Response r;
    try {
      r = await http.Response.fromStream(await _http.send(req).timeout(const Duration(seconds: 30)));
    } catch (_) {
      throw ApiException('network');
    }
    final (json, validJson) = _safeDecodeJsonObject(r.body);
    if (r.statusCode == 401 && callEpoch == _sessionEpoch) await clearSession();
    if (r.statusCode >= 400) throw ApiException((json['error'] as String?) ?? 'http_${r.statusCode}', json);
    if (!validJson) throw ApiException('network');
    if (callEpoch == _sessionEpoch && _token != null && json['user'] is Map) {
      _setUser(json['user'] as Map<String, dynamic>, clearAvatarLocal: true);
    }
  }

  Future<void> removeAvatar() async {
    final callEpoch = _sessionEpoch;
    final r = await _call('DELETE', '/api/me/avatar');
    if (callEpoch == _sessionEpoch && _token != null && r['user'] is Map) {
      _setUser(Map<String, dynamic>.from(r['user'] as Map), clearAvatarLocal: true);
    }
  }

  /// Uploads a wide image (≤ 2 MB) as the profile banner.
  Future<void> uploadBanner(List<int> bytes) async {
    final tok = _token;
    if (tok == null) throw ApiException('unauthorized');
    final callEpoch = _sessionEpoch;
    final req = http.Request('PUT', Uri.parse('$apiBase/api/me/banner'))
      ..followRedirects = false
      ..headers['Authorization'] = 'Bearer $tok'
      ..headers['X-Poly-Client'] = clientId
      ..bodyBytes = bytes;
    http.Response r;
    try {
      r = await http.Response.fromStream(await _http.send(req).timeout(const Duration(seconds: 60)));
    } catch (_) {
      throw ApiException('network');
    }
    final (json, validJson) = _safeDecodeJsonObject(r.body);
    if (r.statusCode == 401 && callEpoch == _sessionEpoch) await clearSession();
    if (r.statusCode >= 400) throw ApiException((json['error'] as String?) ?? 'http_${r.statusCode}', json);
    if (!validJson) throw ApiException('network');
    if (callEpoch == _sessionEpoch && _token != null && json['user'] is Map) {
      _setUser(json['user'] as Map<String, dynamic>);
    }
  }

  Future<void> removeBanner() async {
    final callEpoch = _sessionEpoch;
    final r = await _call('DELETE', '/api/me/banner');
    if (callEpoch == _sessionEpoch && _token != null && r['user'] is Map) {
      _setUser(Map<String, dynamic>.from(r['user'] as Map));
    }
  }

  /// Uploads a square image (≤ 2 MB, server re-encodes ≤ 512×512) for custom tile/playlist covers.
  Future<String> uploadCover(List<int> bytes) async {
    final tok = _token;
    if (tok == null) throw ApiException('unauthorized');
    final callEpoch = _sessionEpoch;
    final req = http.Request('PUT', Uri.parse('$apiBase/api/me/cover'))
      ..followRedirects = false
      ..headers['Authorization'] = 'Bearer $tok'
      ..headers['X-Poly-Client'] = clientId
      ..bodyBytes = bytes;
    http.Response r;
    try {
      r = await http.Response.fromStream(await _http.send(req).timeout(const Duration(seconds: 45)));
    } catch (_) {
      throw ApiException('network');
    }
    final (json, validJson) = _safeDecodeJsonObject(r.body);
    if (r.statusCode == 401 && callEpoch == _sessionEpoch) await clearSession();
    if (r.statusCode >= 400) throw ApiException((json['error'] as String?) ?? 'http_${r.statusCode}', json);
    if (!validJson) throw ApiException('network');
    final url = json['url'] as String?;
    if (url == null || url.isEmpty || url.startsWith('//') || url.contains('\\')) {
      throw ApiException('bad_image');
    }
    if (url.startsWith('/')) return '$apiBase$url';
    final parsed = Uri.tryParse(url);
    if (parsed == null ||
        parsed.scheme.toLowerCase() != 'https' ||
        parsed.host.toLowerCase() != 'music.polyhrome.online') {
      throw ApiException('bad_image');
    }
    return url;
  }

  /// Short share link (https://music.polyhrome.online/s/<code>) for a track.
  Future<String> shortLink(String source, String id, String title, String artist, String? artwork) async =>
      (await _call('POST', '/api/share', {'source': source, 'id': id, 'title': title, 'artist': artist, 'artwork': artwork}))['url']
          as String;

  /// Share link for one of my playlists (same playlist → same link, refreshed contents).
  Future<String> sharePlaylist(String localId, String name, List<dynamic> tracks) async =>
      (await _call('POST', '/api/share/playlist', {
        'local_id': localId,
        'name': name,
        'tracks': [
          for (final t in tracks)
            if (t.source != 'local')
              {
                'source': t.source,
                'id': t.id,
                'title': t.title,
                'artist': t.artist,
                'artwork': (t.artwork is String && (t.artwork as String).startsWith('https://'))
                    ? t.artwork
                    : null,
              },
        ],
      }))['url'] as String;

  /// A shared playlist: {name, owner, tracks: [{source, id, title, artist, artwork}]}.
  Future<Map<String, dynamic>> playlistLikes(String code) => _call('GET', '/api/share/playlist/${Uri.encodeComponent(code)}/likes', null, true);
  Future<Map<String, dynamic>> togglePlaylistLike(String code) => _call('POST', '/api/share/playlist/${Uri.encodeComponent(code)}/like');
  Future<Map<String, dynamic>> sharedPlaylist(String code) => _call('GET', '/api/share/playlist/${Uri.encodeComponent(code)}');

  // ── people & friends
  Future<void> putProfile(Map<String, dynamic> views) =>
      _call('PUT', '/api/profile', views, false, const Duration(seconds: 5));
  Future<Map<String, dynamic>> user(String username, {bool refresh = false, bool fallbackToCache = true}) =>
      _call('GET', '/api/u/${Uri.encodeComponent(username)}', null, refresh, const Duration(seconds: 5), fallbackToCache);
  Future<Map<String, dynamic>> searchUsers(String q) =>
      _call('GET', '/api/users/search?q=${Uri.encodeQueryComponent(q)}', null, false, const Duration(seconds: 5));
  Future<Map<String, dynamic>> friends({bool fallbackToCache = true}) =>
      _call('GET', '/api/friends', null, false, const Duration(seconds: 5), fallbackToCache);
  /// The saved answers of [friends] / [user], without the network (null = none yet).
  Future<Map<String, dynamic>?> cachedFriends() => JsonCache.instance.read('/api/friends');
  Future<Map<String, dynamic>?> cachedUser(String username) => JsonCache.instance.read('/api/u/${Uri.encodeComponent(username)}');
  /// Random likes of a friend, for «Общая волна» (friends only).
  Future<Map<String, dynamic>> taste(String username) =>
      _call('GET', '/api/u/${Uri.encodeComponent(username)}/taste', null, true, const Duration(seconds: 5));
  Future<Map<String, dynamic>> addFriend(String username) => _call('POST', '/api/friends/${Uri.encodeComponent(username)}');
  Future<Map<String, dynamic>> comments(String username, {int? before, bool refresh = false}) => _call(
        'GET',
        '/api/u/${Uri.encodeComponent(username)}/comments${before == null ? '' : '?before=$before'}',
        null,
        refresh,
        const Duration(seconds: 5),
      );
  Future<Map<String, dynamic>> postComment(String username, String text) =>
      _call('POST', '/api/u/${Uri.encodeComponent(username)}/comments', {'text': text});
  Future<Map<String, dynamic>> deleteComment(int id) => _call('DELETE', '/api/comments/$id');
  Future<Map<String, dynamic>> toggleCommentLike(int id) => _call('POST', '/api/comments/$id/like');
  /// I'm here (and playing [track], if any).
  Future<void> presence(Map<String, dynamic>? track) =>
      _call('POST', '/api/presence', {'track': track}, false, const Duration(seconds: 5));
  Future<Map<String, dynamic>> removeFriend(String username) => _call('DELETE', '/api/friends/${Uri.encodeComponent(username)}');

  // ── artist follows
  Future<Map<String, dynamic>> follows() => _call('GET', '/api/follows', null, false, const Duration(seconds: 5));
  Future<Map<String, dynamic>> followArtist(String source, String name, {String? avatar}) =>
      _call('POST', '/api/follows', {'source': source, 'name': name, 'avatar': avatar});
  Future<Map<String, dynamic>> unfollowArtist(String source, String name) =>
      _call('DELETE', '/api/follows/${Uri.encodeComponent(source)}/${Uri.encodeComponent(name)}');

  /// The track behind a short link code: {source, id, title, artist, artwork}.
  Future<Map<String, dynamic>> resolveShort(String code) => _call('GET', '/api/share/${Uri.encodeComponent(code)}');

  // ── «Слушать вместе»
  Future<Map<String, dynamic>> roomCreate(Map<String, dynamic> start) => _call('POST', '/api/rooms', start);
  Future<Map<String, dynamic>> roomJoin(String code) => _call('POST', '/api/rooms/${Uri.encodeComponent(code)}/join');
  /// Long poll: answers when the room's version passes [version] (the server waits ≤ 25 s).
  Future<Map<String, dynamic>> roomPoll(String code, int version) =>
      _call('GET', '/api/rooms/${Uri.encodeComponent(code)}?v=$version', null, true, const Duration(seconds: 35));
  Future<Map<String, dynamic>> roomAction(String code, Map<String, dynamic> body) => _call('POST', '/api/rooms/${Uri.encodeComponent(code)}/action', body);
  Future<Map<String, dynamic>> roomLeave(String code) => _call('POST', '/api/rooms/${Uri.encodeComponent(code)}/leave');
  Future<Map<String, dynamic>> roomInvite(String code, String username) =>
      _call('POST', '/api/rooms/${Uri.encodeComponent(code)}/invite/${Uri.encodeComponent(username)}');
  Future<Map<String, dynamic>> roomOf(String username) =>
      _call('GET', '/api/rooms/of/${Uri.encodeComponent(username)}', null, true, const Duration(seconds: 5));
  Future<Map<String, dynamic>> roomMy() =>
      _call('GET', '/api/rooms/my', null, true, const Duration(seconds: 5));

  // ── notifications
  Future<Map<String, dynamic>> notifications({int after = 0}) =>
      _call('GET', '/api/notifications?after=$after', null, true, const Duration(seconds: 15));
  Future<Map<String, dynamic>> markNotificationsRead({int? seenId}) =>
      _call('POST', '/api/notifications/read', {'seen_id': ?seenId}, true, const Duration(seconds: 10));
  Future<Map<String, dynamic>> getNotifyPrefs() =>
      _call('GET', '/api/notifications/prefs', null, true, const Duration(seconds: 10));
  Future<Map<String, dynamic>> putNotifyPrefs(Map<String, dynamic> body) =>
      _call('PUT', '/api/notifications/prefs', body, true, const Duration(seconds: 10));

  // ── feedback & support tickets
  Future<int> submitFeedback({
    required String kind,
    required String text,
    String? appVersion,
    String? device,
    String? track,
    String? logs,
  }) async {
    final r = await _call(
      'POST',
      '/api/feedback/submit',
      {
        'kind': kind,
        'text': text,
        if (appVersion != null && appVersion.isNotEmpty) 'app_version': appVersion,
        if (device != null && device.isNotEmpty) 'device': device,
        if (track != null && track.isNotEmpty) 'track': track,
        if (logs != null && logs.isNotEmpty) 'logs': logs,
      },
      true,
      const Duration(seconds: 15),
      false,
    );
    return (r['ticket_id'] as num?)?.toInt() ?? (r['id'] as num?)?.toInt() ?? 0;
  }

  Future<String> createFeedbackContext({
    required String kind,
    String? appVersion,
    String? device,
    String? track,
    String? logs,
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final r = await _call(
      'POST',
      '/api/feedback/context',
      {
        'kind': kind,
        if (appVersion != null && appVersion.isNotEmpty) 'app_version': appVersion,
        if (device != null && device.isNotEmpty) 'device': device,
        if (track != null && track.isNotEmpty) 'track': track,
        if (logs != null && logs.isNotEmpty) 'logs': logs,
      },
      true,
      timeout,
      false,
    );
    final link = (r['link'] as String?)?.trim() ?? '';
    if (link.startsWith('https://t.me/')) return link;
    return 'https://t.me/Poly_Music_UPD_bot';
  }

  Future<List<Map<String, dynamic>>> myFeedbackTickets() async {
    final r = await _call('GET', '/api/feedback/my', null, true, const Duration(seconds: 12), false);
    final raw = r['tickets'];
    if (raw is! List) return const <Map<String, dynamic>>[];
    return [
      for (final item in raw)
        if (item is Map) Map<String, dynamic>.from(item),
    ];
  }

  Future<int> replyFeedbackTicket({
    required int ticketId,
    required String text,
  }) async {
    final r = await _call(
      'POST',
      '/api/feedback/$ticketId/reply',
      {'text': text},
      true,
      const Duration(seconds: 15),
      false,
    );
    return (r['message_id'] as num?)?.toInt() ?? 0;
  }

  // ── music import server fallback (helps when Spotify/etc. geo-blocks client IP)
  Future<Map<String, dynamic>> importFetchServer(String link) => _call(
        'POST',
        '/api/music/import/fetch',
        {'link': link},
        true,
        const Duration(seconds: 25),
        false,
      );

  /// Searches music catalog on the Poly Music server (automatic fallback when
  /// Spotify or another provider is geo-blocked / rate-limited on the device).
  /// Returns raw track maps `{source, id, title, artist, artwork, duration_sec}`.
  Future<List<Map<String, dynamic>>> searchMusicServer({
    required String query,
    required String source,
    Duration timeout = const Duration(seconds: 9),
  }) async {
    if (!signedIn) return const <Map<String, dynamic>>[];
    final q = query.trim();
    if (q.isEmpty) return const <Map<String, dynamic>>[];
    final src = source.trim().isEmpty ? 'all' : source.trim();
    final path = Uri(
      path: '/api/music/search',
      queryParameters: <String, String>{
        'q': q,
        'source': src,
      },
    ).toString();
    final r = await _call('GET', path, null, true, timeout, false);
    final raw = r['tracks'];
    if (raw is! List) return const <Map<String, dynamic>>[];
    return [
      for (final item in raw)
        if (item is Map) Map<String, dynamic>.from(item),
    ];
  }

  /// Rescues tracks that local import could not match via POST /api/import/rescue.
  /// Accepts `[{title, artist, duration_sec}]` (automatically chunked <= 40/req)
  /// and returns `[{index, source, id, title, artist, artwork, duration_sec}]`
  /// where `index` is the global index in the input `items` list!
  Future<List<Map<String, dynamic>>> rescueImportTracks(
    List<Map<String, dynamic>> items,
  ) async {
    if (!signedIn || items.isEmpty) return const <Map<String, dynamic>>[];
    const batchSize = 40;
    final matched = <Map<String, dynamic>>[];
    for (var offset = 0; offset < items.length; offset += batchSize) {
      final end = math.min(offset + batchSize, items.length);
      final batch = items.sublist(offset, end);
      try {
        final r = await _call(
          'POST',
          '/api/import/rescue',
          <String, dynamic>{'items': batch},
          true,
          const Duration(seconds: 30),
          false,
        );
        final raw = r['matched'];
        if (raw is! List) continue;
        for (final entry in raw) {
          if (entry is! Map) continue;
          final map = Map<String, dynamic>.from(entry);
          final localIdx = (map['index'] as num?)?.toInt();
          if (localIdx == null || localIdx < 0 || localIdx >= batch.length) {
            continue;
          }
          map['index'] = offset + localIdx;
          matched.add(map);
        }
      } catch (e) {
        if (!kReleaseMode) {
          debugPrint('[Api] rescueImportTracks batch $offset..$end failed: ${sanitizeDiagnosticText('$e')}');
        }
      }
    }
    return matched;
  }

  /// Fetches an artist profile from the Poly Music server (`GET /api/music/artist`),
  /// used as a fallback when Spotify/YouTube artist lookup is geo-blocked locally.
  Future<Map<String, dynamic>?> fetchArtistServer({
    required String name,
    required String source,
    String? seedId,
    Duration timeout = const Duration(seconds: 9),
  }) async {
    if (!signedIn) return null;
    final clean = name.trim();
    if (clean.isEmpty) return null;
    final src = source.trim().isEmpty ? 'all' : source.trim();
    final seed = seedId?.trim();
    final path = Uri(
      path: '/api/music/artist',
      queryParameters: <String, String>{
        'name': clean,
        'source': src,
        if (seed != null && seed.isNotEmpty) 'seed': seed,
      },
    ).toString();
    try {
      final r = await _call('GET', path, null, true, timeout, false);
      return r.isEmpty ? null : r;
    } catch (_) {
      return null;
    }
  }

  // ── custom curated albums & verified artist discography
  Future<Map<String, dynamic>> resolveCustomAlbum({
    required String artist,
    required String title,
    String? source,
    String? id,
    Duration timeout = const Duration(milliseconds: 2400),
  }) {
    final path = Uri(
      path: '/api/albums/resolve',
      queryParameters: {
        if (artist.trim().isNotEmpty) 'artist': artist.trim(),
        if (title.trim().isNotEmpty) 'title': title.trim(),
        if (source != null && source.trim().isNotEmpty) 'source': source.trim(),
        if (id != null && id.trim().isNotEmpty) 'id': id.trim(),
      },
    ).toString();
    return _call('GET', path, null, true, timeout, false);
  }

  Future<Map<String, dynamic>> artistAlbums(
    String artist, {
    Duration timeout = const Duration(milliseconds: 3500),
  }) {
    final path = Uri(
      path: '/api/albums/artist',
      queryParameters: {'artist': artist.trim()},
    ).toString();
    return _call('GET', path, null, false, timeout, true);
  }

  Future<Map<String, dynamic>> customAlbumById(
    String id, {
    Duration timeout = const Duration(seconds: 4),
  }) =>
      _call(
        'GET',
        '/api/albums/${Uri.encodeComponent(id.trim())}',
        null,
        false,
        timeout,
        true,
      );

  // ── server status & maintenance banner
  Future<Map<String, dynamic>> serverStatus() => _call(
        'GET',
        '/api/app/status',
        null,
        true,
        const Duration(seconds: 6),
        false,
      );

  // ── updates
  /// {"version_code", "version_name", "notes", "url"} of the latest release.
  Future<Map<String, dynamic>> latestRelease() => _call('GET', '/api/app/version', null, true);

  /// {"releases": [{"version", "channel", "published_at", "notes"}, ...]} full changelog history.
  Future<Map<String, dynamic>> appChangelog() => _call('GET', '/api/app/changelog', null, true);
}

class TgAttempt {
  TgAttempt(this.link, this.confirm, this.poll);
  final String link;
  final String confirm;
  final String poll;
  bool cancelled = false;
  void cancel() {
    cancelled = true;
  }
}

/// Last good answers of GET endpoints, per account, on disk.
///
/// Used three ways: as `If-None-Match` (a 304 means «still the same»), as the
/// answer when there's no network, and by screens that show the saved copy
/// instantly while the fresh one loads ([Api.cached]). Cleared on sign-out.
class JsonCache {
  JsonCache._();
  static final instance = JsonCache._();
  static const int _maxMemEntries = 64;
  static const int _maxDiskEntries = 128;

  Future<Directory?>? _dir;
  final Map<String, Map<String, dynamic>> _memBody = {};
  final Map<String, String?> _memEtag = {};
  Future<void> _diskQueue = Future<void>.value();
  int _writeSeq = 0;
  int _writesSinceTrim = 0;

  Future<Directory?> _ensureDir() => _dir ??= () async {
        try {
          final base = await getApplicationSupportDirectory();
          final dir = Directory('${base.path}/poly_json_cache');
          await dir.create(recursive: true);
          if (Platform.isLinux || Platform.isMacOS) {
            final chmodBin = Api._resolvePosixBin(const ['/usr/bin/chmod', '/bin/chmod']);
            if (chmodBin != null) {
              await Process.run(chmodBin, ['0700', '--', dir.path]);
            }
          }
          return dir;
        } catch (_) {
          // Never fall back to shared Directory.systemTemp: disable disk cache cleanly.
          return null;
        }
      }();

  Future<void> _enqueueDisk(Future<void> Function() fn) {
    final next = _diskQueue.then((_) => fn());
    _diskQueue = next.then((_) {}, onError: (_) {});
    return next;
  }

  void _putMemBody(String name, Map<String, dynamic> body) {
    _memBody.remove(name);
    _memBody[name] = body;
    while (_memBody.length > _maxMemEntries) {
      final oldest = _memBody.keys.first;
      _memBody.remove(oldest);
      _memEtag.remove(oldest);
    }
  }

  void _putMemEtag(String name, String? etag) {
    _memEtag.remove(name);
    _memEtag[name] = etag;
    while (_memEtag.length > _maxMemEntries * 2) {
      _memEtag.remove(_memEtag.keys.first);
    }
  }

  Future<void> _atomicWriteString(File target, String content) async {
    final tmp = File('${target.path}.${_writeSeq++}.tmp');
    try {
      await tmp.writeAsString(content, flush: true);
      if (Platform.isWindows && await target.exists()) {
        try {
          await target.delete();
        } catch (_) {}
      }
      await tmp.rename(target.path);
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  Future<void> _trimDisk(Directory dir) async {
    try {
      final entries = <(File, FileStat)>[];
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final path = entity.path;
        if (path.endsWith('.tmp')) {
          try {
            final st = await entity.stat();
            if (DateTime.now().difference(st.modified) > const Duration(minutes: 5)) {
              await entity.delete();
            }
          } catch (_) {}
          continue;
        }
        if (path.endsWith('.etag')) continue;
        try {
          entries.add((entity, await entity.stat()));
        } catch (_) {}
      }
      if (entries.length <= _maxDiskEntries) return;
      entries.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
      final targetCount = (_maxDiskEntries * 0.8).round();
      final toDelete = entries.length - targetCount;
      for (var i = 0; i < toDelete; i++) {
        final f = entries[i].$1;
        try {
          await f.delete();
        } catch (_) {}
        try {
          final etagFile = File('${f.path}.etag');
          if (await etagFile.exists()) await etagFile.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// File name for [path] of the signed-in account (never another account's copy).
  String _key(String path) {
    final scoped = '${Api.instance.account.value?.id ?? 0}|$path';
    var h = 0xcbf29ce484222325;
    for (final b in scoped.codeUnits) {
      h ^= b;
      h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return h.toUnsigned(64).toRadixString(16);
  }

  Future<Map<String, dynamic>?> read(String path) async {
    final name = _key(path);
    final mem = _memBody[name];
    if (mem != null) {
      _putMemBody(name, mem);
      return mem;
    }
    if (kIsWeb) return null;
    try {
      final dir = await _ensureDir();
      if (dir == null) return null;
      final file = File('${dir.path}/$name');
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final map = Map<String, dynamic>.from(decoded);
      _putMemBody(name, map);
      return map;
    } catch (_) {
      return null;
    }
  }

  Future<String?> readEtag(String path) async {
    final name = _key(path);
    if (_memEtag.containsKey(name)) {
      final cached = _memEtag[name];
      _putMemEtag(name, cached);
      return cached;
    }
    if (kIsWeb) return null;
    try {
      final dir = await _ensureDir();
      if (dir == null) return null;
      final f = File('${dir.path}/$name.etag');
      if (await f.exists()) {
        final v = await f.readAsString();
        _putMemEtag(name, v);
        return v;
      }
      _putMemEtag(name, null);
    } catch (_) {}
    return null;
  }

  Future<void> write(String path, Map<String, dynamic> body, String? etag) async {
    final name = _key(path);
    _putMemBody(name, body);
    _putMemEtag(name, etag);
    if (kIsWeb) return;
    final encoded = jsonEncode(body);
    await _enqueueDisk(() async {
      try {
        final dir = await _ensureDir();
        if (dir == null) return;
        await _atomicWriteString(File('${dir.path}/$name'), encoded);
        final e = File('${dir.path}/$name.etag');
        if (etag != null) {
          await _atomicWriteString(e, etag);
        } else if (await e.exists()) {
          await e.delete();
        }
        _writesSinceTrim++;
        if (_writesSinceTrim >= 16) {
          _writesSinceTrim = 0;
          await _trimDisk(dir);
        }
      } catch (_) {}
    });
  }

  /// Sign-out: nothing of this account stays on the phone.
  Future<void> clear() async {
    _memBody.clear();
    _memEtag.clear();
    if (kIsWeb) return;
    await _enqueueDisk(() async {
      try {
        final dir = await _ensureDir();
        if (dir != null && await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
      _dir = null;
      _writesSinceTrim = 0;
    });
  }
}

// Native OS system proxy support for Dart HttpClient (Windows Registry, Android
// ConnectivityManager / Java proxy props, Linux env). Dart's dart:io HttpClient
// ignores Windows & Android system proxies by default, which breaks VPNs running
// in system-proxy mode (v2rayN, Hiddify, Nekoray, Clash, Sing-box, ByeDPI, etc.).
import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

class SystemProxyConfig {
  const SystemProxyConfig({
    this.httpProxy,
    this.httpsProxy,
    this.exclusions = const <String>[],
    this.preferDirect = false,
  });

  static const SystemProxyConfig direct = SystemProxyConfig();

  /// `host:port` for plain HTTP requests.
  final String? httpProxy;

  /// `host:port` for HTTPS requests.
  final String? httpsProxy;

  /// Lowercased exclusion rules (hostnames, `*.suffix`, `.suffix`, `<local>`).
  final List<String> exclusions;

  /// When true (e.g. local PAC `AutoConfigURL` with `ProxyEnable=0`), tries
  /// `DIRECT` first and automatically falls back to `PROXY host:port` if direct
  /// fails. When false (`ProxyEnable=1` or explicit env), tries `PROXY` first
  /// and falls back to `DIRECT` so a crashed VPN never bricks the app.
  final bool preferDirect;

  bool get hasProxy =>
      (httpProxy != null && httpProxy!.isNotEmpty) ||
      (httpsProxy != null && httpsProxy!.isNotEmpty);

  /// Resolves a PAC-style `findProxy` directive (`PROXY host:port; DIRECT`,
  /// `DIRECT; PROXY host:port`, or `DIRECT`).
  String resolveForUri(Uri uri) {
    final host = uri.host.toLowerCase();
    if (host.isEmpty || _isAlwaysDirectHost(host)) return 'DIRECT';
    if (!hasProxy) return 'DIRECT';
    if (_matchesExclusions(host, exclusions)) return 'DIRECT';

    final isHttps = uri.scheme == 'https' || uri.scheme == 'wss';
    final chosen = isHttps
        ? (httpsProxy ?? httpProxy)
        : (httpProxy ?? httpsProxy);
    if (chosen == null || chosen.isEmpty) return 'DIRECT';
    if (preferDirect) {
      return 'DIRECT; PROXY $chosen';
    }
    // Always include `; DIRECT` fallback so a crashed VPN that left stale
    // ProxyEnable=1 in the OS registry never bricks the app.
    return 'PROXY $chosen; DIRECT';
  }
}

bool _isAlwaysDirectHost(String host) {
  if (host == 'localhost' ||
      host == '127.0.0.1' ||
      host == '::1' ||
      host == '[::1]' ||
      host == '0.0.0.0' ||
      host.endsWith('.local') ||
      host.endsWith('.localhost')) {
    return true;
  }
  if (host.startsWith('127.') ||
      host.startsWith('10.') ||
      host.startsWith('192.168.')) {
    return true;
  }
  if (host.startsWith('172.')) {
    final parts = host.split('.');
    if (parts.length == 4) {
      final second = int.tryParse(parts[1]) ?? -1;
      if (second >= 16 && second <= 31) return true;
    }
  }
  return false;
}

bool _matchesExclusions(String host, List<String> rules) {
  for (final raw in rules) {
    final r = raw.trim().toLowerCase();
    if (r.isEmpty) continue;
    if (r == '*') return true;
    if (r == '<local>') {
      if (!host.contains('.')) return true;
      continue;
    }
    if (r.startsWith('*.')) {
      final suffix = r.substring(1); // `.example.com`
      if (host.endsWith(suffix) || host == r.substring(2)) return true;
      continue;
    }
    if (r.startsWith('.')) {
      if (host.endsWith(r) || host == r.substring(1)) return true;
      continue;
    }
    if (host == r) return true;
  }
  return false;
}

/// Normalizes a proxy endpoint like `http://127.0.0.1:10808/` or `127.0.0.1:2080`
/// into `host:port` suitable for Dart's `PROXY host:port` directive. Returns null
/// for pure SOCKS URLs (`socks5://...`) because `dart:io` only speaks HTTP CONNECT.
@visibleForTesting
String? normalizeHttpProxyEndpoint(String? raw) {
  if (raw == null) return null;
  var s = raw.trim();
  if (s.isEmpty) return null;
  final lower = s.toLowerCase();
  if (lower.startsWith('socks://') ||
      lower.startsWith('socks4://') ||
      lower.startsWith('socks5://') ||
      lower.startsWith('socks5h://')) {
    return null;
  }
  if (lower.startsWith('http://')) {
    s = s.substring(7);
  } else if (lower.startsWith('https://')) {
    s = s.substring(8);
  } else if (s.contains('://')) {
    return null;
  }
  // Strip any trailing path/slash and optional userinfo.
  final slash = s.indexOf('/');
  if (slash >= 0) s = s.substring(0, slash);
  final at = s.lastIndexOf('@');
  if (at >= 0) s = s.substring(at + 1);
  s = s.trim();
  if (s.isEmpty || !s.contains(':')) return null;
  final lastColon = s.lastIndexOf(':');
  final port = int.tryParse(s.substring(lastColon + 1));
  if (port == null || port <= 0 || port > 65535) return null;
  final host = s.substring(0, lastColon).trim();
  if (host.isEmpty) return null;
  for (final cu in host.codeUnits) {
    if (cu <= 0x20 || cu == 0x7F) return null;
  }
  final isIpv6 = RegExp(r'^\[[0-9a-fA-F:]+\]$').hasMatch(host);
  final isHostName = !host.startsWith('.') &&
      !host.endsWith('.') &&
      !host.contains('..') &&
      RegExp(r'^[A-Za-z0-9.\-]+$').hasMatch(host);
  if (!isIpv6 && !isHostName) return null;
  return '$host:$port';
}

/// Parses Windows Registry `ProxyServer` & `ProxyOverride` values.
/// Supports both single `127.0.0.1:10808` and per-scheme
/// `http=127.0.0.1:2080;https=127.0.0.1:2080;socks=127.0.0.1:2081`.
@visibleForTesting
SystemProxyConfig parseWindowsProxySettings({
  required bool enabled,
  String? proxyServer,
  String? proxyOverride,
}) {
  if (!enabled || proxyServer == null || proxyServer.trim().isEmpty) {
    return SystemProxyConfig.direct;
  }
  final raw = proxyServer.trim();
  String? httpP;
  String? httpsP;

  if (raw.contains('=')) {
    for (final entry in raw.split(';')) {
      final eq = entry.indexOf('=');
      if (eq <= 0) continue;
      final scheme = entry.substring(0, eq).trim().toLowerCase();
      final val = entry.substring(eq + 1).trim();
      if (scheme == 'http') {
        httpP ??= normalizeHttpProxyEndpoint(val);
      } else if (scheme == 'https') {
        httpsP ??= normalizeHttpProxyEndpoint(val);
      }
      // Intentionally ignore `socks=` / `ftp=` since dart:io only speaks HTTP CONNECT.
    }
  } else {
    final ep = normalizeHttpProxyEndpoint(raw);
    httpP = ep;
    httpsP = ep;
  }

  if (httpP == null && httpsP == null) {
    return SystemProxyConfig.direct;
  }
  final excl = (proxyOverride ?? '')
      .split(RegExp(r'[;,\s]+'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList(growable: false);
  return SystemProxyConfig(
    httpProxy: httpP ?? httpsP,
    httpsProxy: httpsP ?? httpP,
    exclusions: excl,
  );
}

/// Parses standard `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` / `NO_PROXY` env vars.
@visibleForTesting
SystemProxyConfig parseEnvProxySettings(Map<String, String> env) {
  String? pick(List<String> keys) {
    for (final k in keys) {
      final v = env[k];
      if (v != null && v.trim().isNotEmpty) return v.trim();
    }
    return null;
  }

  final httpsP = normalizeHttpProxyEndpoint(
    pick(const ['HTTPS_PROXY', 'https_proxy', 'ALL_PROXY', 'all_proxy']),
  );
  final httpP = normalizeHttpProxyEndpoint(
    pick(const ['HTTP_PROXY', 'http_proxy', 'ALL_PROXY', 'all_proxy']),
  );
  if (httpsP == null && httpP == null) return SystemProxyConfig.direct;
  final noProxy = pick(const ['NO_PROXY', 'no_proxy']) ?? '';
  final excl = noProxy
      .split(RegExp(r'[;,\s]+'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList(growable: false);
  return SystemProxyConfig(
    httpProxy: httpP ?? httpsP,
    httpsProxy: httpsP ?? httpP,
    exclusions: excl,
  );
}

/// Extracts the first valid HTTP `PROXY host:port` endpoint from a PAC script body
/// (used when a local VPN runs in PAC mode via Windows `AutoConfigURL`).
@visibleForTesting
String? parsePacProxyEndpoint(String pacBody) {
  final matches = RegExp(
    r'\b(?:PROXY|HTTPS)\s+([A-Za-z0-9.\-\[\]:]+:\d{1,5})\b',
    caseSensitive: false,
  ).allMatches(pacBody);
  for (final m in matches) {
    final ep = normalizeHttpProxyEndpoint(m.group(1));
    if (ep != null) return ep;
  }
  return null;
}

bool _isLoopbackPacUrl(String? rawUrl) {
  if (rawUrl == null || rawUrl.trim().isEmpty) return false;
  final uri = Uri.tryParse(rawUrl.trim());
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    return false;
  }
  final host = uri.host.toLowerCase();
  return host == '127.0.0.1' || host == 'localhost' || host == '::1';
}

Future<SystemProxyConfig> _readLocalPacProxy(String pacUrl) async {
  if (!_isLoopbackPacUrl(pacUrl)) return SystemProxyConfig.direct;
  final uri = Uri.tryParse(pacUrl.trim());
  if (uri == null) return SystemProxyConfig.direct;
  final client = HttpClient();
  client.findProxy = (_) => 'DIRECT';
  client.connectionTimeout = const Duration(seconds: 1);
  try {
    final req = await client.getUrl(uri).timeout(const Duration(seconds: 1));
    req.followRedirects = false;
    final resp = await req.close().timeout(const Duration(seconds: 1));
    if (resp.statusCode != 200) return SystemProxyConfig.direct;
    final bytes = <int>[];
    await for (final chunk in resp.timeout(const Duration(seconds: 1))) {
      bytes.addAll(chunk);
      if (bytes.length > 262144) break;
    }
    final text = String.fromCharCodes(bytes);
    final ep = parsePacProxyEndpoint(text);
    if (ep == null) return SystemProxyConfig.direct;
    return SystemProxyConfig(
      httpProxy: ep,
      httpsProxy: ep,
      preferDirect: true,
    );
  } catch (_) {
    return SystemProxyConfig.direct;
  } finally {
    client.close(force: true);
  }
}

const MethodChannel _androidProxyChannel = MethodChannel('poly/install');

SystemProxyConfig _activeConfig = SystemProxyConfig.direct;
DateTime _lastRefresh = DateTime.fromMillisecondsSinceEpoch(0);
Future<void>? _refreshInflight;
bool _installed = false;

String describeActiveSystemProxy() {
  if (!_activeConfig.hasProxy) return 'direct';
  final ep = _activeConfig.httpsProxy ?? _activeConfig.httpProxy;
  return _activeConfig.preferDirect ? 'direct+pac:$ep' : 'proxy:$ep';
}

typedef _GetProcessHeapNative = ffi.IntPtr Function();
typedef _GetProcessHeapDart = int Function();
typedef _HeapAllocNative = ffi.Pointer<ffi.Void> Function(
    ffi.IntPtr hHeap, ffi.Uint32 dwFlags, ffi.IntPtr dwBytes);
typedef _HeapAllocDart = ffi.Pointer<ffi.Void> Function(
    int hHeap, int dwFlags, int dwBytes);
typedef _HeapFreeNative = ffi.Int32 Function(
    ffi.IntPtr hHeap, ffi.Uint32 dwFlags, ffi.Pointer<ffi.Void> lpMem);
typedef _HeapFreeDart = int Function(
    int hHeap, int dwFlags, ffi.Pointer<ffi.Void> lpMem);
typedef _RegOpenKeyExWNative = ffi.Int32 Function(
  ffi.IntPtr hKey,
  ffi.Pointer<ffi.Uint16> lpSubKey,
  ffi.Uint32 ulOptions,
  ffi.Uint32 samDesired,
  ffi.Pointer<ffi.IntPtr> phkResult,
);
typedef _RegOpenKeyExWDart = int Function(
  int hKey,
  ffi.Pointer<ffi.Uint16> lpSubKey,
  int ulOptions,
  int samDesired,
  ffi.Pointer<ffi.IntPtr> phkResult,
);
typedef _RegQueryValueExWNative = ffi.Int32 Function(
  ffi.IntPtr hKey,
  ffi.Pointer<ffi.Uint16> lpValueName,
  ffi.Pointer<ffi.Void> lpReserved,
  ffi.Pointer<ffi.Uint32> lpType,
  ffi.Pointer<ffi.Uint8> lpData,
  ffi.Pointer<ffi.Uint32> lpcbData,
);
typedef _RegQueryValueExWDart = int Function(
  int hKey,
  ffi.Pointer<ffi.Uint16> lpValueName,
  ffi.Pointer<ffi.Void> lpReserved,
  ffi.Pointer<ffi.Uint32> lpType,
  ffi.Pointer<ffi.Uint8> lpData,
  ffi.Pointer<ffi.Uint32> lpcbData,
);
typedef _RegCloseKeyNative = ffi.Int32 Function(ffi.IntPtr hKey);
typedef _RegCloseKeyDart = int Function(int hKey);

class _WinRegFfi {
  _WinRegFfi._({
    required this.heap,
    required this.heapAlloc,
    required this.heapFree,
    required this.regOpenKeyExW,
    required this.regQueryValueExW,
    required this.regCloseKey,
  });

  static const int _hkeyCurrentUser = -2147483647; // (HKEY)(LONG)0x80000001
  static const int _keyQueryValue = 0x0001;
  static const int _heapZeroMemory = 0x00000008;
  static const int _errorSuccess = 0;
  static const int _errorMoreData = 234;
  static const int _regSz = 1;
  static const int _regExpandSz = 2;
  static const int _regDword = 4;

  final int heap;
  final _HeapAllocDart heapAlloc;
  final _HeapFreeDart heapFree;
  final _RegOpenKeyExWDart regOpenKeyExW;
  final _RegQueryValueExWDart regQueryValueExW;
  final _RegCloseKeyDart regCloseKey;

  static _WinRegFfi? _instance;
  static bool _failed = false;

  static _WinRegFfi? get instance {
    if (_instance != null) return _instance;
    if (_failed || !Platform.isWindows) return null;
    try {
      final k32 = ffi.DynamicLibrary.open('kernel32.dll');
      final adv = ffi.DynamicLibrary.open('advapi32.dll');
      final getHeap = k32.lookupFunction<_GetProcessHeapNative, _GetProcessHeapDart>(
        'GetProcessHeap',
      );
      final heap = getHeap();
      if (heap == 0) {
        _failed = true;
        return null;
      }
      _instance = _WinRegFfi._(
        heap: heap,
        heapAlloc: k32.lookupFunction<_HeapAllocNative, _HeapAllocDart>('HeapAlloc'),
        heapFree: k32.lookupFunction<_HeapFreeNative, _HeapFreeDart>('HeapFree'),
        regOpenKeyExW: adv.lookupFunction<_RegOpenKeyExWNative, _RegOpenKeyExWDart>(
          'RegOpenKeyExW',
        ),
        regQueryValueExW:
            adv.lookupFunction<_RegQueryValueExWNative, _RegQueryValueExWDart>(
          'RegQueryValueExW',
        ),
        regCloseKey: adv.lookupFunction<_RegCloseKeyNative, _RegCloseKeyDart>(
          'RegCloseKey',
        ),
      );
      return _instance;
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  ffi.Pointer<ffi.Uint16> _allocWide(String s) {
    final units = s.codeUnits;
    final raw = heapAlloc(heap, _heapZeroMemory, (units.length + 1) * 2);
    if (raw == ffi.nullptr) {
      throw StateError('HeapAlloc failed');
    }
    final ptr = raw.cast<ffi.Uint16>();
    final view = ptr.asTypedList(units.length + 1);
    view.setAll(0, units);
    view[units.length] = 0;
    return ptr;
  }

  void _free(ffi.Pointer<ffi.NativeType> ptr) {
    if (ptr != ffi.nullptr) {
      heapFree(heap, 0, ptr.cast<ffi.Void>());
    }
  }

  ({bool enabled, String? server, String? override, String? autoConfigUrl})?
      readInternetSettings() {
    final subKeyPtr = _allocWide(
      r'Software\Microsoft\Windows\CurrentVersion\Internet Settings',
    );
    final hKeyOut =
        heapAlloc(heap, _heapZeroMemory, ffi.sizeOf<ffi.IntPtr>()).cast<ffi.IntPtr>();
    int hKey = 0;
    try {
      if (hKeyOut == ffi.nullptr) return null;
      final rc = regOpenKeyExW(_hkeyCurrentUser, subKeyPtr, 0, _keyQueryValue, hKeyOut);
      if (rc != _errorSuccess) return null;
      hKey = hKeyOut.value;
      if (hKey == 0) return null;

      final enabledDword = _readDword(hKey, 'ProxyEnable');
      final server = _readString(hKey, 'ProxyServer');
      final override = _readString(hKey, 'ProxyOverride');
      final autoConfigUrl = _readString(hKey, 'AutoConfigURL');
      return (
        enabled: enabledDword == 1,
        server: server,
        override: override,
        autoConfigUrl: autoConfigUrl,
      );
    } finally {
      if (hKey != 0) regCloseKey(hKey);
      _free(subKeyPtr);
      _free(hKeyOut);
    }
  }

  int? _readDword(int hKey, String name) {
    final namePtr = _allocWide(name);
    final typePtr = heapAlloc(heap, _heapZeroMemory, 4).cast<ffi.Uint32>();
    final sizePtr = heapAlloc(heap, _heapZeroMemory, 4).cast<ffi.Uint32>();
    final dataPtr = heapAlloc(heap, _heapZeroMemory, 4).cast<ffi.Uint8>();
    try {
      if (typePtr == ffi.nullptr || sizePtr == ffi.nullptr || dataPtr == ffi.nullptr) {
        return null;
      }
      sizePtr.value = 4;
      final rc = regQueryValueExW(
        hKey,
        namePtr,
        ffi.nullptr,
        typePtr,
        dataPtr,
        sizePtr,
      );
      if (rc != _errorSuccess || typePtr.value != _regDword || sizePtr.value < 4) {
        return null;
      }
      return dataPtr.cast<ffi.Uint32>().value;
    } finally {
      _free(namePtr);
      _free(typePtr);
      _free(sizePtr);
      _free(dataPtr);
    }
  }

  String? _readString(int hKey, String name) {
    final namePtr = _allocWide(name);
    final typePtr = heapAlloc(heap, _heapZeroMemory, 4).cast<ffi.Uint32>();
    final sizePtr = heapAlloc(heap, _heapZeroMemory, 4).cast<ffi.Uint32>();
    var bufBytes = 4096;
    var dataPtr = heapAlloc(heap, _heapZeroMemory, bufBytes).cast<ffi.Uint8>();
    try {
      if (typePtr == ffi.nullptr || sizePtr == ffi.nullptr || dataPtr == ffi.nullptr) {
        return null;
      }
      sizePtr.value = bufBytes;
      var rc = regQueryValueExW(
        hKey,
        namePtr,
        ffi.nullptr,
        typePtr,
        dataPtr,
        sizePtr,
      );
      if (rc == _errorMoreData && sizePtr.value > bufBytes && sizePtr.value <= 65536) {
        _free(dataPtr);
        bufBytes = sizePtr.value;
        dataPtr = heapAlloc(heap, _heapZeroMemory, bufBytes).cast<ffi.Uint8>();
        if (dataPtr == ffi.nullptr) return null;
        sizePtr.value = bufBytes;
        rc = regQueryValueExW(
          hKey,
          namePtr,
          ffi.nullptr,
          typePtr,
          dataPtr,
          sizePtr,
        );
      }
      if (rc != _errorSuccess) return null;
      final t = typePtr.value;
      if (t != _regSz && t != _regExpandSz) return null;
      final byteLen = sizePtr.value;
      if (byteLen < 2) return null;
      final u16Count = byteLen ~/ 2;
      final view = dataPtr.cast<ffi.Uint16>().asTypedList(u16Count);
      var end = u16Count;
      while (end > 0 && view[end - 1] == 0) {
        end--;
      }
      if (end <= 0) return null;
      final trimmed = String.fromCharCodes(view.sublist(0, end)).trim();
      return trimmed.isEmpty ? null : trimmed;
    } finally {
      _free(namePtr);
      _free(typePtr);
      _free(sizePtr);
      _free(dataPtr);
    }
  }
}

/// Direct Win32 registry lookup (`advapi32.dll` FFI, <0.5 ms, zero subprocess).
/// Exposed for tests/benchmarks on Windows.
@visibleForTesting
Future<SystemProxyConfig?> readWindowsRegistryProxyNative() async {
  final reg = _WinRegFfi.instance;
  if (reg == null) return null;
  final raw = reg.readInternetSettings();
  if (raw == null) return null;
  final manual = parseWindowsProxySettings(
    enabled: raw.enabled,
    proxyServer: raw.server,
    proxyOverride: raw.override,
  );
  if (manual.hasProxy) return manual;
  if (raw.autoConfigUrl != null && raw.autoConfigUrl!.isNotEmpty) {
    return await _readLocalPacProxy(raw.autoConfigUrl!);
  }
  return SystemProxyConfig.direct;
}

Future<SystemProxyConfig> _readWindowsRegistryProxy() async {
  try {
    final nativeCfg = await readWindowsRegistryProxyNative();
    if (nativeCfg != null) return nativeCfg;
  } catch (_) {}
  try {
    final res = await Process.run(
      'reg',
      const [
        'query',
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
      ],
      runInShell: false,
    ).timeout(const Duration(seconds: 2));
    if (res.exitCode != 0) return SystemProxyConfig.direct;
    final out = res.stdout.toString();
    var enabled = false;
    String? server;
    String? override;
    String? autoConfigUrl;
    for (final line in out.split(RegExp(r'\r?\n'))) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      final m = RegExp(r'^(\S+)\s+REG_\w+\s+(.*)$').firstMatch(trimmed);
      if (m == null) continue;
      final key = m.group(1)!.toLowerCase();
      final val = m.group(2)!.trim();
      if (key == 'proxyenable') {
        enabled = val == '0x1' || val == '1';
      } else if (key == 'proxyserver') {
        server = val;
      } else if (key == 'proxyoverride') {
        override = val;
      } else if (key == 'autoconfigurl') {
        autoConfigUrl = val;
      }
    }
    final manual = parseWindowsProxySettings(
      enabled: enabled,
      proxyServer: server,
      proxyOverride: override,
    );
    if (manual.hasProxy) return manual;
    if (autoConfigUrl != null && autoConfigUrl.isNotEmpty) {
      return await _readLocalPacProxy(autoConfigUrl);
    }
    return SystemProxyConfig.direct;
  } catch (_) {
    return SystemProxyConfig.direct;
  }
}

Future<SystemProxyConfig> _readLinuxGnomeProxy() async {
  Future<String?> gset(String schema, String key) async {
    try {
      final res = await Process.run(
        'gsettings',
        ['get', schema, key],
        runInShell: false,
      ).timeout(const Duration(milliseconds: 800));
      if (res.exitCode != 0) return null;
      return res.stdout.toString().trim().replaceAll("'", '');
    } catch (_) {
      return null;
    }
  }

  try {
    final mode = await gset('org.gnome.system.proxy', 'mode');
    if (mode == 'manual') {
      final httpHost = await gset('org.gnome.system.proxy.http', 'host') ?? '';
      final httpPort = await gset('org.gnome.system.proxy.http', 'port') ?? '0';
      final httpsHost = await gset('org.gnome.system.proxy.https', 'host') ?? '';
      final httpsPort = await gset('org.gnome.system.proxy.https', 'port') ?? '0';
      final httpP = httpHost.isNotEmpty ? normalizeHttpProxyEndpoint('$httpHost:$httpPort') : null;
      final httpsP = httpsHost.isNotEmpty ? normalizeHttpProxyEndpoint('$httpsHost:$httpsPort') : null;
      if (httpP == null && httpsP == null) return SystemProxyConfig.direct;
      return SystemProxyConfig(
        httpProxy: httpP ?? httpsP,
        httpsProxy: httpsP ?? httpP,
      );
    }
    if (mode == 'auto') {
      final pac = await gset('org.gnome.system.proxy', 'autoconfig-url');
      if (pac != null && pac.isNotEmpty) {
        return await _readLocalPacProxy(pac);
      }
    }
    return SystemProxyConfig.direct;
  } catch (_) {
    return SystemProxyConfig.direct;
  }
}

Future<SystemProxyConfig> _readAndroidSystemProxy() async {
  try {
    final raw = await _androidProxyChannel
        .invokeMethod<dynamic>('getSystemProxy')
        .timeout(const Duration(seconds: 2));
    if (raw is! Map) return SystemProxyConfig.direct;
    final host = (raw['host'] as String?)?.trim() ?? '';
    final port = (raw['port'] as num?)?.toInt() ?? 0;
    if (host.isEmpty || port <= 0 || port > 65535) {
      return SystemProxyConfig.direct;
    }
    final ep = normalizeHttpProxyEndpoint('$host:$port');
    if (ep == null) return SystemProxyConfig.direct;
    final rawExcl = raw['exclusions'];
    final excl = rawExcl is List
        ? rawExcl.whereType<String>().toList(growable: false)
        : const <String>[];
    return SystemProxyConfig(httpProxy: ep, httpsProxy: ep, exclusions: excl);
  } catch (_) {
    return SystemProxyConfig.direct;
  }
}

/// Refreshes the cached OS system proxy (Windows Registry / Android ConnectivityManager / env).
Future<void> refreshSystemHttpProxy({bool force = false}) async {
  final now = DateTime.now();
  if (!force && now.difference(_lastRefresh) < const Duration(seconds: 3)) {
    return;
  }
  final existing = _refreshInflight;
  if (existing != null) return existing;
  final fut = () async {
    try {
      // 1. Explicit process env vars win if set.
      final envCfg = parseEnvProxySettings(Platform.environment);
      if (envCfg.hasProxy) {
        _activeConfig = envCfg;
        return;
      }
      // 2. OS system proxy (Windows Registry / Android ConnectivityManager / Linux GNOME).
      if (Platform.isWindows) {
        _activeConfig = await _readWindowsRegistryProxy();
      } else if (Platform.isAndroid) {
        _activeConfig = await _readAndroidSystemProxy();
      } else if (Platform.isLinux) {
        _activeConfig = await _readLinuxGnomeProxy();
      } else {
        _activeConfig = SystemProxyConfig.direct;
      }
    } catch (_) {
      // Keep last known config or fall back safely to direct.
    } finally {
      _lastRefresh = DateTime.now();
      _refreshInflight = null;
    }
  }();
  _refreshInflight = fut;
  return fut;
}

class PolyHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.connectionTimeout = const Duration(seconds: 10);
    client.findProxy = (Uri uri) {
      // Trigger lazy background refresh when cache is stale so toggling a VPN
      // while the app is open is picked up automatically without restart.
      if (DateTime.now().difference(_lastRefresh) >= const Duration(seconds: 4)) {
        unawaited(refreshSystemHttpProxy());
      }
      return _activeConfig.resolveForUri(uri);
    };
    return client;
  }
}

/// Installs [PolyHttpOverrides] globally and performs an initial OS proxy lookup.
Future<void> initSystemHttpProxy() async {
  if (!_installed) {
    _installed = true;
    HttpOverrides.global = PolyHttpOverrides();
  }
  await refreshSystemHttpProxy(force: true);
}

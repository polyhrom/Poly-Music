import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/http_proxy_io.dart';

void main() {
  group('normalizeHttpProxyEndpoint', () {
    test('accepts plain host:port and http/https schemes', () {
      expect(normalizeHttpProxyEndpoint('127.0.0.1:10808'), '127.0.0.1:10808');
      expect(normalizeHttpProxyEndpoint('http://127.0.0.1:2080/'), '127.0.0.1:2080');
      expect(normalizeHttpProxyEndpoint('https://proxy.local:8443/path'), 'proxy.local:8443');
      expect(normalizeHttpProxyEndpoint('http://user:pass@127.0.0.1:7890'), '127.0.0.1:7890');
    });

    test('rejects pure SOCKS schemes and malformed values', () {
      expect(normalizeHttpProxyEndpoint('socks5://127.0.0.1:10808'), isNull);
      expect(normalizeHttpProxyEndpoint('socks://127.0.0.1:1080'), isNull);
      expect(normalizeHttpProxyEndpoint('socks5h://127.0.0.1:1080'), isNull);
      expect(normalizeHttpProxyEndpoint('127.0.0.1'), isNull);
      expect(normalizeHttpProxyEndpoint('127.0.0.1:0'), isNull);
      expect(normalizeHttpProxyEndpoint('127.0.0.1:99999'), isNull);
      expect(normalizeHttpProxyEndpoint(''), isNull);
      expect(normalizeHttpProxyEndpoint(null), isNull);
    });
  });

  group('parseWindowsProxySettings', () {
    test('parses single mixed-port proxy (v2rayN / Hiddify / Clash)', () {
      final cfg = parseWindowsProxySettings(
        enabled: true,
        proxyServer: '127.0.0.1:10808',
        proxyOverride: 'localhost;127.*;*.corp.internal;<local>',
      );
      expect(cfg.hasProxy, isTrue);
      expect(cfg.httpProxy, '127.0.0.1:10808');
      expect(cfg.httpsProxy, '127.0.0.1:10808');
      expect(
        cfg.resolveForUri(Uri.parse('https://music.polyhrome.online/api/auth/register')),
        'PROXY 127.0.0.1:10808; DIRECT',
      );
      expect(
        cfg.resolveForUri(Uri.parse('wss://music.polyhrome.online/api/ws')),
        'PROXY 127.0.0.1:10808; DIRECT',
      );
      expect(cfg.resolveForUri(Uri.parse('http://127.0.0.1:54321/t/yt/abc')), 'DIRECT');
      expect(cfg.resolveForUri(Uri.parse('http://localhost:8090/health')), 'DIRECT');
      expect(cfg.resolveForUri(Uri.parse('https://api.corp.internal/v1')), 'DIRECT');
      expect(cfg.resolveForUri(Uri.parse('http://intranet/page')), 'DIRECT');
    });

    test('parses per-scheme entries and ignores socks-only', () {
      final cfg = parseWindowsProxySettings(
        enabled: true,
        proxyServer: 'http=127.0.0.1:2080;https=127.0.0.1:2081;socks=127.0.0.1:2082',
      );
      expect(cfg.httpProxy, '127.0.0.1:2080');
      expect(cfg.httpsProxy, '127.0.0.1:2081');
      expect(
        cfg.resolveForUri(Uri.parse('https://music.polyhrome.online/')),
        'PROXY 127.0.0.1:2081; DIRECT',
      );
      expect(
        cfg.resolveForUri(Uri.parse('http://example.com/')),
        'PROXY 127.0.0.1:2080; DIRECT',
      );

      final socksOnly = parseWindowsProxySettings(
        enabled: true,
        proxyServer: 'socks=127.0.0.1:1080',
      );
      expect(socksOnly.hasProxy, isFalse);

      final disabled = parseWindowsProxySettings(
        enabled: false,
        proxyServer: '127.0.0.1:10808',
      );
      expect(disabled.hasProxy, isFalse);
    });
  });

  group('parseEnvProxySettings & PAC', () {
    test('parses env proxy vars and NO_PROXY exclusions', () {
      final cfg = parseEnvProxySettings({
        'HTTPS_PROXY': 'http://127.0.0.1:7890',
        'NO_PROXY': 'localhost, .local.lan, bypass.example.com',
      });
      expect(cfg.httpsProxy, '127.0.0.1:7890');
      expect(
        cfg.resolveForUri(Uri.parse('https://music.polyhrome.online/health')),
        'PROXY 127.0.0.1:7890; DIRECT',
      );
      expect(cfg.resolveForUri(Uri.parse('https://bypass.example.com/')), 'DIRECT');
      expect(cfg.resolveForUri(Uri.parse('https://nas.local.lan/')), 'DIRECT');
      expect(cfg.resolveForUri(Uri.parse('http://192.168.1.50:8080/')), 'DIRECT');
      expect(cfg.resolveForUri(Uri.parse('http://10.0.0.5:8080/')), 'DIRECT');
      expect(cfg.resolveForUri(Uri.parse('http://172.16.4.2:8080/')), 'DIRECT');
    });

    test('extracts HTTP proxy from local PAC and resolves DIRECT first', () {
      const pac = '''
        function FindProxyForURL(url, host) {
          if (isPlainHostName(host)) return "DIRECT";
          return "SOCKS5 127.0.0.1:10808; PROXY 127.0.0.1:10809; DIRECT";
        }
      ''';
      final ep = parsePacProxyEndpoint(pac);
      expect(ep, '127.0.0.1:10809');
      final cfg = SystemProxyConfig(httpProxy: ep, httpsProxy: ep, preferDirect: true);
      expect(
        cfg.resolveForUri(Uri.parse('https://music.polyhrome.online/api/auth/register')),
        'DIRECT; PROXY 127.0.0.1:10809',
      );
      expect(cfg.resolveForUri(Uri.parse('http://127.0.0.1:50000/t/yt/x')), 'DIRECT');
    });
  });

  group('Api network diagnostics & client reset', () {
    test('classifies transport errors accurately', () {
      expect(Api.classifyNetworkError(TimeoutException('timed out')), 'timeout');
      expect(
        Api.classifyNetworkError(
          const HandshakeException('CERTIFICATE_VERIFY_FAILED: certificate is not yet valid'),
        ),
        'tls_clock',
      );
      expect(
        Api.classifyNetworkError(
          const HandshakeException('CERTIFICATE_VERIFY_FAILED: self signed certificate'),
        ),
        'tls',
      );
      expect(
        Api.classifyNetworkError(
          const SocketException('Failed host lookup: music.polyhrome.online'),
        ),
        'dns',
      );
      expect(
        Api.classifyNetworkError(const SocketException('Connection reset by peer')),
        'reset',
      );
      expect(
        Api.classifyNetworkError(const SocketException('Connection refused')),
        'refused',
      );
    });

    test('formats actionable message for tls_clock vs generic network error', () {
      expect(
        ApiException('network', {'detail': 'tls_clock'}).message,
        contains('дату и время'),
      );
      expect(ApiException('network').message, 'Нет связи с сервером');
    });

    test('resetHttpClient replaces keep-alive pool safely', () {
      expect(() => Api.resetHttpClient(), returnsNormally);
    });
  });

  group('Windows native registry FFI proxy lookup', () {
    test('reads HKCU Internet Settings without spawning reg.exe', () async {
      if (!Platform.isWindows) return;
      final sw = Stopwatch()..start();
      final cfg = await readWindowsRegistryProxyNative();
      sw.stop();
      expect(cfg, isNotNull);
      expect(sw.elapsedMilliseconds, lessThan(25));
    });
  });
}

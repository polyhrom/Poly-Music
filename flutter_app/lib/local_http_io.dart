import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// Creates an [http.Client] whose underlying `dart:io` [HttpClient] always uses
/// `DIRECT` (bypassing OS/VPN system proxies and `HTTP_PROXY` env vars).
/// Used for loopback (`127.0.0.1`) requests to the embedded Rust audio proxy
/// (`/m/`, `/l/`, `/e/`, `/t/` prewarm).
http.Client createLocalDirectHttpClient() {
  final inner = HttpClient();
  inner.findProxy = (_) => 'DIRECT';
  inner.connectionTimeout = const Duration(seconds: 4);
  return IOClient(inner);
}

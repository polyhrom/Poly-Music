import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import '../poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../api.dart';
import '../http_proxy.dart';
import '../i18n.dart';

// ── Pure-Dart ISO/IEC 18004 QR Code encoder (byte mode, versions 1–10) ────────

class _RsBlockSpec {
  const _RsBlockSpec(this.totalCount, this.dataCount);
  final int totalCount;
  final int dataCount;
}

const int _qrEcLevelM = 0; // ISO 18004 format bits: M = 00
const int _qrEcLevelL = 1; // ISO 18004 format bits: L = 01

const List<List<int>> _rsTableM = [
  [1, 26, 16], // V1
  [1, 44, 28], // V2
  [1, 70, 44], // V3
  [2, 50, 32], // V4
  [2, 67, 43], // V5
  [4, 43, 27], // V6
  [4, 49, 31], // V7
  [2, 60, 38, 2, 61, 39], // V8
  [3, 58, 36, 2, 59, 37], // V9
  [4, 69, 43, 1, 70, 44], // V10
];

const List<List<int>> _rsTableL = [
  [1, 26, 19], // V1
  [1, 44, 34], // V2
  [1, 70, 55], // V3
  [1, 100, 80], // V4
  [1, 134, 108], // V5
  [2, 86, 68], // V6
  [2, 98, 78], // V7
  [2, 121, 97], // V8
  [2, 146, 116], // V9
  [2, 86, 68, 2, 87, 69], // V10
];

const List<List<int>> _alignmentPatternCoords = [
  [], // V1
  [6, 18], // V2
  [6, 22], // V3
  [6, 26], // V4
  [6, 30], // V5
  [6, 34], // V6
  [6, 22, 38], // V7
  [6, 24, 42], // V8
  [6, 26, 46], // V9
  [6, 28, 50], // V10
];

final List<int> _gfExp = () {
  final exp = List<int>.filled(512, 0);
  var x = 1;
  for (var i = 0; i < 255; i++) {
    exp[i] = x;
    x <<= 1;
    if ((x & 0x100) != 0) x ^= 0x11d;
  }
  for (var i = 255; i < 512; i++) {
    exp[i] = exp[i - 255];
  }
  return exp;
}();

final List<int> _gfLog = () {
  final log = List<int>.filled(256, 0);
  for (var i = 0; i < 255; i++) {
    log[_gfExp[i]] = i;
  }
  return log;
}();

int _gfMul(int a, int b) =>
    (a == 0 || b == 0) ? 0 : _gfExp[_gfLog[a] + _gfLog[b]];

List<_RsBlockSpec> _expandRsBlocks(List<int> raw) {
  final blocks = <_RsBlockSpec>[];
  for (var i = 0; i + 2 < raw.length; i += 3) {
    final count = raw[i];
    final total = raw[i + 1];
    final data = raw[i + 2];
    for (var j = 0; j < count; j++) {
      blocks.add(_RsBlockSpec(total, data));
    }
  }
  return blocks;
}

List<int> _rsGeneratorPoly(int ecCount) {
  var poly = <int>[1];
  for (var i = 0; i < ecCount; i++) {
    final next = List<int>.filled(poly.length + 1, 0);
    final root = _gfExp[i];
    for (var j = 0; j < poly.length; j++) {
      next[j] ^= poly[j];
      next[j + 1] ^= _gfMul(poly[j], root);
    }
    poly = next;
  }
  return poly;
}

List<int> _rsComputeEc(List<int> data, int ecCount) {
  final gen = _rsGeneratorPoly(ecCount);
  final rem = List<int>.filled(data.length + ecCount, 0);
  rem.setRange(0, data.length, data);
  for (var i = 0; i < data.length; i++) {
    final coef = rem[i];
    if (coef == 0) continue;
    for (var j = 0; j < gen.length; j++) {
      rem[i + j] ^= _gfMul(gen[j], coef);
    }
  }
  return rem.sublist(data.length);
}

class _QrBitBuffer {
  final List<int> bytes = <int>[];
  int bitLength = 0;

  void put(int value, int length) {
    for (var i = length - 1; i >= 0; i--) {
      putBit(((value >> i) & 1) == 1);
    }
  }

  void putBit(bool bit) {
    final idx = bitLength >> 3;
    if (bytes.length <= idx) bytes.add(0);
    if (bit) bytes[idx] |= 0x80 >> (bitLength & 7);
    bitLength++;
  }
}

int _bchFormatInfo(int ecLevelBits, int maskPattern) {
  final data = (ecLevelBits << 3) | maskPattern;
  var d = data << 10;
  const g15 = 0x537;
  while (d >= (1 << 10)) {
    d ^= g15 << (d.bitLength - 11);
  }
  return ((data << 10) | d) ^ 0x5412;
}

int _bchVersionInfo(int version) {
  var d = version << 12;
  const g18 = 0x1f25;
  while (d >= (1 << 12)) {
    d ^= g18 << (d.bitLength - 13);
  }
  return (version << 12) | d;
}

bool _maskCondition(int pattern, int r, int c) {
  return switch (pattern) {
    0 => (r + c) % 2 == 0,
    1 => r % 2 == 0,
    2 => c % 3 == 0,
    3 => (r + c) % 3 == 0,
    4 => ((r ~/ 2) + (c ~/ 3)) % 2 == 0,
    5 => ((r * c) % 2) + ((r * c) % 3) == 0,
    6 => (((r * c) % 2) + ((r * c) % 3)) % 2 == 0,
    7 => (((r * c) % 3) + ((r + c) % 2)) % 2 == 0,
    _ => false,
  };
}

List<int> _buildCodewords(
  List<int> payload,
  int version,
  List<_RsBlockSpec> rsBlocks,
) {
  final totalDataBytes = rsBlocks.fold<int>(0, (sum, b) => sum + b.dataCount);
  final buf = _QrBitBuffer();
  buf.put(0x4, 4); // 8-bit byte mode
  buf.put(payload.length, version < 10 ? 8 : 16);
  for (final b in payload) {
    buf.put(b, 8);
  }
  final maxBits = totalDataBytes * 8;
  final terminator = math.min(4, maxBits - buf.bitLength);
  if (terminator > 0) buf.put(0, terminator);
  while (buf.bitLength % 8 != 0) {
    buf.putBit(false);
  }
  const pad0 = 0xec;
  const pad1 = 0x11;
  var padToggle = false;
  while (buf.bytes.length < totalDataBytes) {
    buf.put(padToggle ? pad1 : pad0, 8);
    padToggle = !padToggle;
  }

  final dcBlocks = <List<int>>[];
  final ecBlocks = <List<int>>[];
  var offset = 0;
  var maxDc = 0;
  var maxEc = 0;
  for (final block in rsBlocks) {
    final dc = buf.bytes.sublist(offset, offset + block.dataCount);
    offset += block.dataCount;
    final ecCount = block.totalCount - block.dataCount;
    final ec = _rsComputeEc(dc, ecCount);
    dcBlocks.add(dc);
    ecBlocks.add(ec);
    if (dc.length > maxDc) maxDc = dc.length;
    if (ec.length > maxEc) maxEc = ec.length;
  }

  final interleaved = <int>[];
  for (var i = 0; i < maxDc; i++) {
    for (final dc in dcBlocks) {
      if (i < dc.length) interleaved.add(dc[i]);
    }
  }
  for (var i = 0; i < maxEc; i++) {
    for (final ec in ecBlocks) {
      if (i < ec.length) interleaved.add(ec[i]);
    }
  }
  return interleaved;
}

void _placeFinder(List<List<bool?>> m, int top, int left) {
  final n = m.length;
  for (var dr = -1; dr <= 7; dr++) {
    final r = top + dr;
    if (r < 0 || r >= n) continue;
    for (var dc = -1; dc <= 7; dc++) {
      final c = left + dc;
      if (c < 0 || c >= n) continue;
      final inOuter = (dr == 0 || dr == 6) && dc >= 0 && dc <= 6 ||
          (dc == 0 || dc == 6) && dr >= 0 && dr <= 6;
      final inCenter = dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4;
      m[r][c] = inOuter || inCenter;
    }
  }
}

void _placeAlignments(List<List<bool?>> m, int version) {
  final coords = _alignmentPatternCoords[version - 1];
  for (final r0 in coords) {
    for (final c0 in coords) {
      if (m[r0][c0] != null) continue;
      for (var dr = -2; dr <= 2; dr++) {
        for (var dc = -2; dc <= 2; dc++) {
          m[r0 + dr][c0 + dc] =
              dr.abs() == 2 || dc.abs() == 2 || (dr == 0 && dc == 0);
        }
      }
    }
  }
}

void _placeTiming(List<List<bool?>> m) {
  final n = m.length;
  for (var i = 8; i < n - 8; i++) {
    m[i][6] ??= i.isEven;
    m[6][i] ??= i.isEven;
  }
}

void _placeFormatInfo(List<List<bool?>> m, int ecLevelBits, int maskPattern) {
  final n = m.length;
  final bits = _bchFormatInfo(ecLevelBits, maskPattern);
  for (var i = 0; i < 15; i++) {
    final mod = ((bits >> i) & 1) == 1;
    if (i < 6) {
      m[i][8] = mod;
    } else if (i < 8) {
      m[i + 1][8] = mod;
    } else {
      m[n - 15 + i][8] = mod;
    }
    if (i < 8) {
      m[8][n - i - 1] = mod;
    } else if (i < 9) {
      m[8][15 - i] = mod;
    } else {
      m[8][14 - i] = mod;
    }
  }
  m[n - 8][8] = true; // Dark module
}

void _placeVersionInfo(List<List<bool?>> m, int version) {
  if (version < 7) return;
  final n = m.length;
  final bits = _bchVersionInfo(version);
  for (var i = 0; i < 18; i++) {
    final mod = ((bits >> i) & 1) == 1;
    final a = i ~/ 3;
    final b = i % 3 + n - 11;
    m[a][b] = mod;
    m[b][a] = mod;
  }
}

List<List<bool>> _buildCandidateMatrix(
  int version,
  int ecLevelBits,
  int maskPattern,
  List<int> codewords,
) {
  final size = version * 4 + 17;
  final m = List<List<bool?>>.generate(
    size,
    (_) => List<bool?>.filled(size, null),
  );

  _placeFinder(m, 0, 0);
  _placeFinder(m, size - 7, 0);
  _placeFinder(m, 0, size - 7);
  _placeAlignments(m, version);
  _placeTiming(m);
  _placeFormatInfo(m, ecLevelBits, maskPattern);
  _placeVersionInfo(m, version);

  var byteIdx = 0;
  var bitIdx = 7;
  var dir = -1;
  var row = size - 1;
  for (var col = size - 1; col > 0; col -= 2) {
    if (col == 6) col--;
    while (true) {
      for (var c = 0; c < 2; c++) {
        final cc = col - c;
        if (m[row][cc] == null) {
          var dark = false;
          if (byteIdx < codewords.length) {
            dark = ((codewords[byteIdx] >> bitIdx) & 1) == 1;
          }
          if (_maskCondition(maskPattern, row, cc)) {
            dark = !dark;
          }
          m[row][cc] = dark;
          bitIdx--;
          if (bitIdx < 0) {
            bitIdx = 7;
            byteIdx++;
          }
        }
      }
      row += dir;
      if (row < 0 || row >= size) {
        row -= dir;
        dir = -dir;
        break;
      }
    }
  }

  return [
    for (final r in m) [for (final cell in r) cell ?? false],
  ];
}

int _maskPenalty(List<List<bool>> m) {
  final n = m.length;
  var penalty = 0;

  // Rule 1: 5+ consecutive same-colored modules in rows & columns.
  for (var r = 0; r < n; r++) {
    var runColor = m[r][0];
    var runLen = 1;
    for (var c = 1; c < n; c++) {
      if (m[r][c] == runColor) {
        runLen++;
      } else {
        if (runLen >= 5) penalty += 3 + (runLen - 5);
        runColor = m[r][c];
        runLen = 1;
      }
    }
    if (runLen >= 5) penalty += 3 + (runLen - 5);
  }
  for (var c = 0; c < n; c++) {
    var runColor = m[0][c];
    var runLen = 1;
    for (var r = 1; r < n; r++) {
      if (m[r][c] == runColor) {
        runLen++;
      } else {
        if (runLen >= 5) penalty += 3 + (runLen - 5);
        runColor = m[r][c];
        runLen = 1;
      }
    }
    if (runLen >= 5) penalty += 3 + (runLen - 5);
  }

  // Rule 2: 2x2 uniform blocks.
  for (var r = 0; r < n - 1; r++) {
    for (var c = 0; c < n - 1; c++) {
      final v = m[r][c];
      if (m[r][c + 1] == v && m[r + 1][c] == v && m[r + 1][c + 1] == v) {
        penalty += 3;
      }
    }
  }

  // Rule 3: finder-like 1:1:3:1:1 patterns flanked by 4 light modules.
  bool matchesRowFinder(int r, int c) =>
      m[r][c] &&
      !m[r][c + 1] &&
      m[r][c + 2] &&
      m[r][c + 3] &&
      m[r][c + 4] &&
      !m[r][c + 5] &&
      m[r][c + 6];
  bool matchesColFinder(int r, int c) =>
      m[r][c] &&
      !m[r + 1][c] &&
      m[r + 2][c] &&
      m[r + 3][c] &&
      m[r + 4][c] &&
      !m[r + 5][c] &&
      m[r + 6][c];

  for (var r = 0; r < n; r++) {
    for (var c = 0; c <= n - 11; c++) {
      if ((!m[r][c] &&
              !m[r][c + 1] &&
              !m[r][c + 2] &&
              !m[r][c + 3] &&
              matchesRowFinder(r, c + 4)) ||
          (matchesRowFinder(r, c) &&
              !m[r][c + 7] &&
              !m[r][c + 8] &&
              !m[r][c + 9] &&
              !m[r][c + 10])) {
        penalty += 40;
      }
    }
  }
  for (var c = 0; c < n; c++) {
    for (var r = 0; r <= n - 11; r++) {
      if ((!m[r][c] &&
              !m[r + 1][c] &&
              !m[r + 2][c] &&
              !m[r + 3][c] &&
              matchesColFinder(r + 4, c)) ||
          (matchesColFinder(r, c) &&
              !m[r + 7][c] &&
              !m[r + 8][c] &&
              !m[r + 9][c] &&
              !m[r + 10][c])) {
        penalty += 40;
      }
    }
  }

  // Rule 4: dark module balance vs 50%.
  var darkCount = 0;
  for (final row in m) {
    for (final cell in row) {
      if (cell) darkCount++;
    }
  }
  final pct = (darkCount * 100) / (n * n);
  final prev5 = (pct ~/ 5) * 5;
  final next5 = prev5 + 5;
  final deviation = math.min((prev5 - 50).abs(), (next5 - 50).abs()) ~/ 5;
  penalty += deviation * 10;
  return penalty;
}

/// Encodes [data] as an ISO/IEC 18004 QR Code matrix (`true` = dark module).
/// Synchronous and deterministic; supports UTF-8 byte payloads up to 271 bytes
/// across QR Versions 1–10 (Error Correction Level M, falling back to L > 213 B).
List<List<bool>> encodeQrMatrix(String data) {
  final payload = utf8.encode(data);
  int? chosenVersion;
  int chosenLevel = _qrEcLevelM;
  List<_RsBlockSpec>? chosenBlocks;

  for (final entry in const [
    (_qrEcLevelM, _rsTableM),
    (_qrEcLevelL, _rsTableL),
  ]) {
    final levelBits = entry.$1;
    final table = entry.$2;
    for (var v = 1; v <= table.length; v++) {
      final blocks = _expandRsBlocks(table[v - 1]);
      final dataBytes = blocks.fold<int>(0, (sum, b) => sum + b.dataCount);
      final countBits = v < 10 ? 8 : 16;
      final neededBits = 4 + countBits + payload.length * 8;
      if (neededBits <= dataBytes * 8) {
        chosenVersion = v;
        chosenLevel = levelBits;
        chosenBlocks = blocks;
        break;
      }
    }
    if (chosenVersion != null) break;
  }

  if (chosenVersion == null || chosenBlocks == null) {
    throw ArgumentError.value(
      payload.length,
      'data',
      'Payload exceeds supported QR Versions 1–10 (max 271 bytes)',
    );
  }

  final codewords = _buildCodewords(payload, chosenVersion, chosenBlocks);
  var bestPenalty = 1 << 30;
  late List<List<bool>> bestMatrix;
  for (var mask = 0; mask < 8; mask++) {
    final candidate = _buildCandidateMatrix(
      chosenVersion,
      chosenLevel,
      mask,
      codewords,
    );
    final penalty = _maskPenalty(candidate);
    if (penalty < bestPenalty) {
      bestPenalty = penalty;
      bestMatrix = candidate;
    }
  }
  return bestMatrix;
}

// ── QR Display Widget ────────────────────────────────────────────────────────

/// Renders a crisp, high-contrast QR code with a quiet zone for camera scanning.
class DesktopQrCodeWidget extends StatelessWidget {
  const DesktopQrCodeWidget({
    super.key,
    required this.data,
    this.size = 200,
    this.quietZone = 4,
    this.darkColor = Colors.black,
    this.lightColor = Colors.white,
  });

  final String data;
  final double size;
  final int quietZone;
  final Color darkColor;
  final Color lightColor;

  @override
  Widget build(BuildContext context) {
    final matrix = encodeQrMatrix(data);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: lightColor,
        borderRadius: BorderRadius.circular(20),
      ),
      clipBehavior: Clip.antiAlias,
      child: CustomPaint(
        size: Size.square(size),
        painter: _QrMatrixPainter(
          matrix: matrix,
          quietZone: quietZone,
          darkColor: darkColor,
          lightColor: lightColor,
        ),
      ),
    );
  }
}

class _QrMatrixPainter extends CustomPainter {
  const _QrMatrixPainter({
    required this.matrix,
    required this.quietZone,
    required this.darkColor,
    required this.lightColor,
  });

  final List<List<bool>> matrix;
  final int quietZone;
  final Color darkColor;
  final Color lightColor;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = lightColor,
    );
    final count = matrix.length;
    if (count == 0) return;
    final totalModules = count + quietZone * 2;
    final side = math.min(size.width, size.height);
    final cell = side / totalModules;
    final ox = (size.width - side) / 2 + quietZone * cell;
    final oy = (size.height - side) / 2 + quietZone * cell;
    final darkPaint = Paint()
      ..color = darkColor
      ..isAntiAlias = false;

    for (var r = 0; r < count; r++) {
      final row = matrix[r];
      for (var c = 0; c < row.length; c++) {
        if (!row[c]) continue;
        canvas.drawRect(
          Rect.fromLTRB(
            ox + c * cell,
            oy + r * cell,
            ox + (c + 1) * cell,
            oy + (r + 1) * cell,
          ),
          darkPaint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _QrMatrixPainter old) =>
      old.matrix != matrix ||
      old.quietZone != quietZone ||
      old.darkColor != darkColor ||
      old.lightColor != lightColor;
}

// ── Desktop QR Login Dialog ──────────────────────────────────────────────────

/// Opens the desktop QR login dialog: creates a one-time QR attempt on the server,
/// displays the scannable QR (`POLYQR:<code>`) + 4-digit confirm digits + countdown
/// + copy fallback, and polls every 2 seconds until confirmed or closed.
Future<void> showDesktopQrLoginDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (_) => const _DesktopQrLoginDialog(),
  );
}

class _DesktopQrLoginDialog extends StatefulWidget {
  const _DesktopQrLoginDialog();

  @override
  State<_DesktopQrLoginDialog> createState() => _DesktopQrLoginDialogState();
}

class _DesktopQrLoginDialogState extends State<_DesktopQrLoginDialog> {
  http.Client _http = http.Client();
  Timer? _pollTimer;
  Timer? _countdownTimer;
  Timer? _copiedTimer;

  bool _loading = true;
  bool _polling = false;
  bool _copied = false;
  bool _done = false;
  bool _disposed = false;
  String? _code;
  String? _poll;
  String? _confirm;
  String? _error;
  int _remainingSec = 0;
  int _attemptGen = 0;

  @override
  void initState() {
    super.initState();
    _startQr();
  }

  @override
  void dispose() {
    _disposed = true;
    _stopTimers();
    _copiedTimer?.cancel();
    _http.close();
    super.dispose();
  }

  void _stopTimers() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _countdownTimer?.cancel();
    _countdownTimer = null;
  }

  void _resetHttpClient() {
    if (_disposed) return;
    final prev = _http;
    _http = http.Client();
    try {
      prev.close();
    } catch (_) {}
  }

  Future<void> _startQr() async {
    _stopTimers();
    final gen = ++_attemptGen;
    setState(() {
      _loading = true;
      _polling = false;
      _done = false;
      _error = null;
      _code = null;
      _poll = null;
      _confirm = null;
      _remainingSec = 0;
    });

    try {
      final qrDevice = kIsWeb
          ? 'Poly Music (Web)'
          : switch (defaultTargetPlatform) {
              TargetPlatform.linux => 'Poly Music (Linux)',
              TargetPlatform.macOS => 'Poly Music (macOS)',
              _ => 'Poly Music (Windows)',
            };
      http.Response? resp;
      Object? lastErr;
      for (var attempt = 0; attempt < 2; attempt++) {
        if (_disposed || !mounted || gen != _attemptGen) return;
        try {
          resp = await _http
              .post(
                Uri.parse('$apiBase/api/auth/qr/start'),
                headers: {
                  'Content-Type': 'application/json',
                  'X-Poly-Client': Api.clientId,
                },
                body: jsonEncode({'device': qrDevice}),
              )
              .timeout(const Duration(seconds: 15));
          lastErr = null;
          break;
        } catch (e) {
          lastErr = e;
          if (_disposed || !mounted || gen != _attemptGen) return;
          if (attempt == 0) {
            await refreshSystemHttpProxy(force: true);
            if (_disposed || !mounted || gen != _attemptGen) return;
            _resetHttpClient();
          }
        }
      }
      if (resp == null) {
        throw ApiException('network', {'detail': Api.classifyNetworkError(lastErr)});
      }

      if (!mounted || gen != _attemptGen) return;

      final body = resp.body.isEmpty
          ? <String, dynamic>{}
          : Map<String, dynamic>.from(jsonDecode(resp.body) as Map);
      if (resp.statusCode >= 400) {
        final code = body['error'] as String? ?? 'http_${resp.statusCode}';
        throw ApiException(code, body);
      }

      final qrCode = body['code'] as String?;
      final pollSecret = body['poll'] as String?;
      final confirm = body['confirm'] as String?;
      final expiresIn = (body['expires_in'] as num?)?.toInt() ?? 120;
      if (qrCode == null || qrCode.isEmpty || pollSecret == null || confirm == null) {
        throw ApiException('network');
      }

      setState(() {
        _loading = false;
        _code = qrCode;
        _poll = pollSecret;
        _confirm = confirm;
        _remainingSec = math.max(1, expiresIn);
      });

      _countdownTimer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (!mounted || gen != _attemptGen) {
          t.cancel();
          return;
        }
        if (_remainingSec <= 1) {
          _stopTimers();
          setState(() {
            _remainingSec = 0;
            _error = tr('Время вышло, попробуй ещё раз');
          });
        } else {
          setState(() => _remainingSec--);
        }
      });

      _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        _pollOnce(gen);
      });
    } on ApiException catch (e) {
      if (!mounted || gen != _attemptGen) return;
      setState(() {
        _loading = false;
        _error = e.message;
      });
    } catch (_) {
      if (!mounted || gen != _attemptGen) return;
      setState(() {
        _loading = false;
        _error = tr('Нет связи с сервером');
      });
    }
  }

  Future<void> _pollOnce(int gen) async {
    final pollSecret = _poll;
    if (!mounted || gen != _attemptGen || _polling || _done || pollSecret == null) {
      return;
    }
    _polling = true;
    try {
      final uri = Uri.parse(
        '$apiBase/api/auth/qr/poll?poll=${Uri.encodeQueryComponent(pollSecret)}',
      );
      final resp = await _http.get(
        uri,
        headers: {'X-Poly-Client': Api.clientId},
      ).timeout(const Duration(seconds: 10));
      if (!mounted || gen != _attemptGen) return;
      if (resp.statusCode >= 400 || resp.body.isEmpty) return;

      final body = Map<String, dynamic>.from(jsonDecode(resp.body) as Map);
      final status = body['status'] as String? ?? 'expired';
      if (status == 'pending') return;

      if (status == 'ok' && body['token'] is String && body['user'] is Map) {
        _stopTimers();
        _done = true;
        final token = body['token'] as String;
        final user = Map<String, dynamic>.from(body['user'] as Map);
        try {
          await Api.instance.acceptSession(token, user);
          if (mounted) Navigator.of(context).pop();
        } catch (e) {
          _done = false;
          if (mounted) {
            setState(() {
              _error = e is ApiException
                  ? e.message
                  : tr('Что-то пошло не так — попробуй ещё раз');
            });
          }
        }
        return;
      }

      _stopTimers();
      if (!mounted) return;
      setState(() {
        _error = switch (status) {
          'denied' => tr('Вход отклонён'),
          'expired' => tr('Время вышло, попробуй ещё раз'),
          _ => tr('Что-то пошло не так — попробуй ещё раз'),
        };
      });
    } catch (_) {
      // Transient network hiccup — next 2s poll retries cleanly.
    } finally {
      _polling = false;
    }
  }

  Future<void> _copyManualCode() async {
    final code = _code;
    if (code == null || code.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: code));
    if (!mounted) return;
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  String _formatCountdown(int sec) {
    final m = (sec ~/ 60).toString().padLeft(2, '0');
    final s = (sec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ts = Theme.of(context).textTheme;
    final bg = Color.alphaBlend(
      cs.surfaceContainerHigh.withValues(alpha: 0.96),
      cs.surface,
    );
    final spacedConfirm = _confirm?.split('').join('  ') ?? '—';

    return AlertDialog(
      scrollable: true,
      backgroundColor: bg,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(28),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.35)),
      ),
      title: Text(
        tr('Вход по QR с телефона'),
        style: ts.titleLarge?.copyWith(fontWeight: FontWeight.w800),
        textAlign: TextAlign.center,
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Text(
              tr('Отсканируй QR в приложении Poly Music на телефоне и сверь цифры:'),
              style: ts.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            if (_loading)
              const SizedBox(
                width: 204,
                height: 204,
                child: Center(child: PolyLiquidLoader()),
              )
            else if (_code != null && _error == null) ...[
              DesktopQrCodeWidget(
                data: 'POLYQR:${_code!}',
                size: 204,
              ),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.72),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: cs.primary.withValues(alpha: 0.32),
                  ),
                ),
                child: Column(
                  children: [
                    Text(
                      tr('Код подтверждения'),
                      style: ts.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      spacedConfirm,
                      style: ts.headlineMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                        letterSpacing: 4,
                        color: cs.onSurface,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.schedule_rounded, size: 15, color: cs.onSurfaceVariant),
                  const SizedBox(width: 5),
                  Text(
                    _formatCountdown(_remainingSec),
                    style: ts.labelMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: SelectableText(
                        _code!,
                        style: ts.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    IconButton(
                      tooltip: _copied ? tr('Скопировано') : tr('Скопировать код'),
                      visualDensity: VisualDensity.compact,
                      onPressed: _copyManualCode,
                      icon: Icon(
                        _copied ? Icons.check_rounded : Icons.copy_rounded,
                        size: 18,
                        color: _copied ? cs.primary : cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ] else ...[
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: cs.errorContainer.withValues(alpha: 0.28),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Column(
                  children: [
                    Icon(Icons.qr_code_2_rounded, size: 40, color: cs.error),
                    const SizedBox(height: 10),
                    Text(
                      _error ?? tr('Что-то пошло не так — попробуй ещё раз'),
                      style: ts.bodyMedium?.copyWith(color: cs.onSurface),
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              FilledButton.tonalIcon(
                onPressed: _startQr,
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: Text(tr('Новый код')),
                style: FilledButton.styleFrom(shape: const StadiumBorder()),
              ),
            ],
          ],
        ),
      ),
      actions: [
        if (_code != null && _error == null && !_loading)
          TextButton.icon(
            onPressed: _startQr,
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: Text(tr('Обновить')),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(tr('Закрыть')),
        ),
      ],
    );
  }
}

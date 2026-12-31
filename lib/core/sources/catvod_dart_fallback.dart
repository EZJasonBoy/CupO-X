import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:html/dom.dart' as html_dom;
import 'package:html/parser.dart' as html_parser;

import '../utils/sha256.dart';

/// Pure-Dart cryptographic primitives matching CatVodOpen `CryptoJS`
/// (`AES` CBC/ECB PKCS7/Zero/NoPadding, `MD5`, `SHA1`, `SHA256`, `HmacSHA256`,
/// `base64Encode` / `base64Decode` / `md5X` / `aesX`). Zero external deps.
class CatVodCrypto {
  static String base64EncodeUtf8(String text) =>
      base64Encode(utf8.encode(text));

  static String base64DecodeUtf8(String encoded) {
    final normalized = _normalizeBase64(encoded);
    return utf8.decode(base64Decode(normalized), allowMalformed: true);
  }

  static Uint8List base64ToBytes(String encoded) {
    return Uint8List.fromList(base64Decode(_normalizeBase64(encoded)));
  }

  static String bytesToHex(List<int> bytes) {
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write((b & 0xff).toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  static Uint8List hexToBytes(String hex) {
    final clean = hex.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
    final out = Uint8List(clean.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  static String _normalizeBase64(String raw) {
    var clean = raw
        .replaceAll(RegExp(r'[\r\n\s]'), '')
        .replaceAll('-', '+')
        .replaceAll('_', '/');
    final rem = clean.length % 4;
    if (rem > 0) {
      clean = clean.padRight(clean.length + (4 - rem), '=');
    }
    return clean;
  }

  // ---------------------------------------------------------------------------
  // MD5
  // ---------------------------------------------------------------------------
  static const List<int> _md5S = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
  ];
  static final List<int> _md5K = List<int>.generate(
    64,
    (i) => (math.sin(i + 1).abs() * 0x100000000).floor() & 0xffffffff,
  );

  static Uint8List md5Bytes(List<int> data) {
    final len = data.length;
    final bitLen = len * 8;
    final padLen = ((56 - ((len + 1) % 64)) + 64) % 64;
    final buf = Uint8List(len + 1 + padLen + 8);
    buf.setRange(0, len, data);
    buf[len] = 0x80;
    final bd = ByteData.sublistView(buf);
    bd.setUint32(buf.length - 8, bitLen & 0xffffffff, Endian.little);
    bd.setUint32(buf.length - 4, (bitLen ~/ 0x100000000) & 0xffffffff, Endian.little);

    var a0 = 0x67452301;
    var b0 = 0xefcdab89;
    var c0 = 0x98badcfe;
    var d0 = 0x10325476;
    final m = List<int>.filled(16, 0);

    for (var o = 0; o < buf.length; o += 64) {
      for (var j = 0; j < 16; j++) {
        m[j] = bd.getUint32(o + j * 4, Endian.little);
      }
      var a = a0, b = b0, c = c0, d = d0;
      for (var i = 0; i < 64; i++) {
        int f, g;
        if (i < 16) {
          f = (b & c) | ((~b) & d);
          g = i;
        } else if (i < 32) {
          f = (d & b) | ((~d) & c);
          g = (5 * i + 1) % 16;
        } else if (i < 48) {
          f = b ^ c ^ d;
          g = (3 * i + 5) % 16;
        } else {
          f = c ^ (b | (~d));
          g = (7 * i) % 16;
        }
        final sum = (a + (f & 0xffffffff) + _md5K[i] + m[g]) & 0xffffffff;
        a = d;
        d = c;
        c = b;
        b = (b + _rotl32(sum, _md5S[i])) & 0xffffffff;
      }
      a0 = (a0 + a) & 0xffffffff;
      b0 = (b0 + b) & 0xffffffff;
      c0 = (c0 + c) & 0xffffffff;
      d0 = (d0 + d) & 0xffffffff;
    }

    final out = Uint8List(16);
    final obd = ByteData.sublistView(out);
    obd.setUint32(0, a0, Endian.little);
    obd.setUint32(4, b0, Endian.little);
    obd.setUint32(8, c0, Endian.little);
    obd.setUint32(12, d0, Endian.little);
    return out;
  }

  static String md5Hex(String text) => bytesToHex(md5Bytes(utf8.encode(text)));

  // ---------------------------------------------------------------------------
  // SHA-1
  // ---------------------------------------------------------------------------
  static Uint8List sha1Bytes(List<int> data) {
    final len = data.length;
    final bitLen = len * 8;
    final padLen = ((56 - ((len + 1) % 64)) + 64) % 64;
    final buf = Uint8List(len + 1 + padLen + 8);
    buf.setRange(0, len, data);
    buf[len] = 0x80;
    final bd = ByteData.sublistView(buf);
    bd.setUint32(buf.length - 8, (bitLen ~/ 0x100000000) & 0xffffffff, Endian.big);
    bd.setUint32(buf.length - 4, bitLen & 0xffffffff, Endian.big);

    var h0 = 0x67452301;
    var h1 = 0xefcdab89;
    var h2 = 0x98badcfe;
    var h3 = 0x10325476;
    var h4 = 0xc3d2e1f0;
    final w = List<int>.filled(80, 0);

    for (var o = 0; o < buf.length; o += 64) {
      for (var i = 0; i < 16; i++) {
        w[i] = bd.getUint32(o + i * 4, Endian.big);
      }
      for (var i = 16; i < 80; i++) {
        w[i] = _rotl32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
      }
      var a = h0, b = h1, c = h2, d = h3, e = h4;
      for (var i = 0; i < 80; i++) {
        int f, k;
        if (i < 20) {
          f = (b & c) | ((~b) & d);
          k = 0x5a827999;
        } else if (i < 40) {
          f = b ^ c ^ d;
          k = 0x6ed9eba1;
        } else if (i < 60) {
          f = (b & c) | (b & d) | (c & d);
          k = 0x8f1bbcdc;
        } else {
          f = b ^ c ^ d;
          k = 0xca62c1d6;
        }
        final tmp = (_rotl32(a, 5) + (f & 0xffffffff) + e + k + w[i]) & 0xffffffff;
        e = d;
        d = c;
        c = _rotl32(b, 30);
        b = a;
        a = tmp;
      }
      h0 = (h0 + a) & 0xffffffff;
      h1 = (h1 + b) & 0xffffffff;
      h2 = (h2 + c) & 0xffffffff;
      h3 = (h3 + d) & 0xffffffff;
      h4 = (h4 + e) & 0xffffffff;
    }

    final out = Uint8List(20);
    final obd = ByteData.sublistView(out);
    obd.setUint32(0, h0, Endian.big);
    obd.setUint32(4, h1, Endian.big);
    obd.setUint32(8, h2, Endian.big);
    obd.setUint32(12, h3, Endian.big);
    obd.setUint32(16, h4, Endian.big);
    return out;
  }

  static String sha1Hex(String text) => bytesToHex(sha1Bytes(utf8.encode(text)));

  // ---------------------------------------------------------------------------
  // SHA-256 & HMAC-SHA256
  // ---------------------------------------------------------------------------
  static Uint8List sha256Bytes(List<int> data) => CupoSha256.digestBytes(data);

  static String sha256Hex(String text) =>
      bytesToHex(sha256Bytes(utf8.encode(text)));

  static Uint8List hmacSha256Bytes(List<int> msg, List<int> key) {
    final k = key.length > 64 ? sha256Bytes(key) : key;
    final ipad = Uint8List(64 + msg.length);
    final opad = Uint8List(64 + 32);
    for (var i = 0; i < 64; i++) {
      final kb = i < k.length ? (k[i] & 0xff) : 0;
      ipad[i] = kb ^ 0x36;
      opad[i] = kb ^ 0x5c;
    }
    ipad.setRange(64, ipad.length, msg);
    opad.setRange(64, opad.length, sha256Bytes(ipad));
    return sha256Bytes(opad);
  }

  static int _rotl32(int v, int n) =>
      (((v & 0xffffffff) << n) | ((v & 0xffffffff) >>> (32 - n))) & 0xffffffff;

  // ---------------------------------------------------------------------------
  // AES-128 / AES-192 / AES-256 (CBC & ECB, PKCS7 / Zero / NoPadding)
  // ---------------------------------------------------------------------------
  static const List<int> _sbox = [
    0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
    0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
    0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
    0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
    0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
    0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
    0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
    0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
    0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
    0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
    0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
    0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
    0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
    0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
    0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
    0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16,
  ];
  static final List<int> _invSbox = () {
    final inv = List<int>.filled(256, 0);
    for (var i = 0; i < 256; i++) {
      inv[_sbox[i]] = i;
    }
    return inv;
  }();
  static const List<int> _rcon = [
    0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36,
  ];

  static int _xtime(int a) => ((a << 1) ^ ((a & 0x80) != 0 ? 0x1b : 0)) & 0xff;
  static int _gmul(int a, int b) {
    var p = 0;
    for (var i = 0; i < 8; i++) {
      if ((b & 1) != 0) p ^= a;
      a = _xtime(a);
      b >>>= 1;
    }
    return p;
  }

  static ({Uint8List w, int nr}) _expandKey(List<int> rawKey) {
    final targetLen = rawKey.length <= 16 ? 16 : (rawKey.length <= 24 ? 24 : 32);
    final key = Uint8List(targetLen);
    for (var i = 0; i < math.min(rawKey.length, targetLen); i++) {
      key[i] = rawKey[i] & 0xff;
    }
    final nk = targetLen ~/ 4;
    final nr = nk + 6;
    final w = Uint8List(16 * (nr + 1));
    w.setRange(0, targetLen, key);
    for (var i = nk; i < 4 * (nr + 1); i++) {
      var t0 = w[(i - 1) * 4];
      var t1 = w[(i - 1) * 4 + 1];
      var t2 = w[(i - 1) * 4 + 2];
      var t3 = w[(i - 1) * 4 + 3];
      if (i % nk == 0) {
        final tmp = t0;
        t0 = _sbox[t1] ^ _rcon[i ~/ nk];
        t1 = _sbox[t2];
        t2 = _sbox[t3];
        t3 = _sbox[tmp];
      } else if (nk > 6 && i % nk == 4) {
        t0 = _sbox[t0];
        t1 = _sbox[t1];
        t2 = _sbox[t2];
        t3 = _sbox[t3];
      }
      w[i * 4] = w[(i - nk) * 4] ^ t0;
      w[i * 4 + 1] = w[(i - nk) * 4 + 1] ^ t1;
      w[i * 4 + 2] = w[(i - nk) * 4 + 2] ^ t2;
      w[i * 4 + 3] = w[(i - nk) * 4 + 3] ^ t3;
    }
    return (w: w, nr: nr);
  }

  static Uint8List _aesEncryptBlock(Uint8List block, Uint8List w, int nr) {
    final s = Uint8List.fromList(block);
    for (var i = 0; i < 16; i++) {
      s[i] ^= w[i];
    }
    for (var round = 1; round <= nr; round++) {
      for (var i = 0; i < 16; i++) {
        s[i] = _sbox[s[i]];
      }
      var t = s[1]; s[1] = s[5]; s[5] = s[9]; s[9] = s[13]; s[13] = t;
      t = s[2]; s[2] = s[10]; s[10] = t; t = s[6]; s[6] = s[14]; s[14] = t;
      t = s[15]; s[15] = s[11]; s[11] = s[7]; s[7] = s[3]; s[3] = t;
      if (round < nr) {
        for (var c = 0; c < 4; c++) {
          final i = c * 4;
          final a0 = s[i], a1 = s[i + 1], a2 = s[i + 2], a3 = s[i + 3];
          final x = a0 ^ a1 ^ a2 ^ a3;
          s[i] ^= x ^ _xtime(a0 ^ a1);
          s[i + 1] ^= x ^ _xtime(a1 ^ a2);
          s[i + 2] ^= x ^ _xtime(a2 ^ a3);
          s[i + 3] ^= x ^ _xtime(a3 ^ a0);
        }
      }
      final rk = round * 16;
      for (var i = 0; i < 16; i++) {
        s[i] ^= w[rk + i];
      }
    }
    return s;
  }

  static Uint8List _aesDecryptBlock(Uint8List block, Uint8List w, int nr) {
    final s = Uint8List.fromList(block);
    final rkLast = nr * 16;
    for (var i = 0; i < 16; i++) {
      s[i] ^= w[rkLast + i];
    }
    for (var round = nr - 1; round >= 0; round--) {
      var t = s[13]; s[13] = s[9]; s[9] = s[5]; s[5] = s[1]; s[1] = t;
      t = s[2]; s[2] = s[10]; s[10] = t; t = s[6]; s[6] = s[14]; s[14] = t;
      t = s[3]; s[3] = s[7]; s[7] = s[11]; s[11] = s[15]; s[15] = t;
      for (var i = 0; i < 16; i++) {
        s[i] = _invSbox[s[i]];
      }
      final rk = round * 16;
      for (var i = 0; i < 16; i++) {
        s[i] ^= w[rk + i];
      }
      if (round > 0) {
        for (var c = 0; c < 4; c++) {
          final i = c * 4;
          final a0 = s[i], a1 = s[i + 1], a2 = s[i + 2], a3 = s[i + 3];
          s[i] = _gmul(a0, 14) ^ _gmul(a1, 11) ^ _gmul(a2, 13) ^ _gmul(a3, 9);
          s[i + 1] = _gmul(a0, 9) ^ _gmul(a1, 14) ^ _gmul(a2, 11) ^ _gmul(a3, 13);
          s[i + 2] = _gmul(a0, 13) ^ _gmul(a1, 9) ^ _gmul(a2, 14) ^ _gmul(a3, 11);
          s[i + 3] = _gmul(a0, 11) ^ _gmul(a1, 13) ^ _gmul(a2, 9) ^ _gmul(a3, 14);
        }
      }
    }
    return s;
  }

  static Uint8List aesEncrypt(
    List<int> plaintext,
    List<int> key, {
    List<int>? iv,
    String mode = 'CBC',
    String padding = 'Pkcs7',
  }) {
    final exp = _expandKey(key);
    final ivBlock = Uint8List(16);
    if (iv != null) {
      for (var i = 0; i < math.min(16, iv.length); i++) {
        ivBlock[i] = iv[i] & 0xff;
      }
    }
    final Uint8List padded;
    if (padding == 'NoPadding') {
      final rem = plaintext.length % 16;
      final pad = rem == 0 ? 0 : 16 - rem;
      padded = Uint8List(plaintext.length + pad)..setRange(0, plaintext.length, plaintext);
    } else if (padding == 'ZeroPadding') {
      final rem = plaintext.length % 16;
      final pad = rem == 0 ? 0 : 16 - rem;
      padded = Uint8List(plaintext.length + pad)..setRange(0, plaintext.length, plaintext);
    } else {
      final pad = 16 - (plaintext.length % 16);
      padded = Uint8List(plaintext.length + pad)..setRange(0, plaintext.length, plaintext);
      padded.fillRange(plaintext.length, padded.length, pad);
    }

    final out = Uint8List(padded.length);
    var prev = ivBlock;
    final isCbc = mode.toUpperCase() == 'CBC';
    for (var off = 0; off < padded.length; off += 16) {
      final block = Uint8List.fromList(padded.sublist(off, off + 16));
      if (isCbc) {
        for (var i = 0; i < 16; i++) {
          block[i] ^= prev[i];
        }
      }
      final enc = _aesEncryptBlock(block, exp.w, exp.nr);
      out.setRange(off, off + 16, enc);
      prev = enc;
    }
    return out;
  }

  static Uint8List aesDecrypt(
    List<int> ciphertext,
    List<int> key, {
    List<int>? iv,
    String mode = 'CBC',
    String padding = 'Pkcs7',
  }) {
    final exp = _expandKey(key);
    final ivBlock = Uint8List(16);
    if (iv != null) {
      for (var i = 0; i < math.min(16, iv.length); i++) {
        ivBlock[i] = iv[i] & 0xff;
      }
    }
    final usableLen = ciphertext.length - (ciphertext.length % 16);
    final out = Uint8List(usableLen);
    var prev = ivBlock;
    final isCbc = mode.toUpperCase() == 'CBC';
    for (var off = 0; off < usableLen; off += 16) {
      final block = Uint8List.fromList(ciphertext.sublist(off, off + 16));
      final dec = _aesDecryptBlock(block, exp.w, exp.nr);
      if (isCbc) {
        for (var i = 0; i < 16; i++) {
          dec[i] ^= prev[i];
        }
        prev = block;
      }
      out.setRange(off, off + 16, dec);
    }
    if (out.isEmpty || padding == 'NoPadding') return out;
    if (padding == 'ZeroPadding') {
      var end = out.length;
      while (end > 0 && out[end - 1] == 0) {
        end--;
      }
      return out.sublist(0, end);
    }
    final pad = out.last;
    if (pad >= 1 && pad <= 16 && pad <= out.length) {
      var valid = true;
      for (var i = out.length - pad; i < out.length; i++) {
        if (out[i] != pad) {
          valid = false;
          break;
        }
      }
      if (valid) return out.sublist(0, out.length - pad);
    }
    return out;
  }
}

/// Real HTML5 DOM selector implementing TVBox / drpy / CatVod `pdfa`, `pdfh`,
/// and `pd` rules using `package:html`.
class CatVodHtmlSelector {
  static String joinUrl(String baseUrl, String relative) {
    final rel = relative.trim();
    if (rel.isEmpty) return '';
    if (RegExp(r'^(https?:|magnet:|ed2k:|push:|ftp:|data:|javascript:)', caseSensitive: false)
        .hasMatch(rel)) {
      return rel;
    }
    final base = baseUrl.trim();
    if (base.isEmpty) return rel;
    try {
      return Uri.parse(base).resolve(rel).toString();
    } catch (_) {
      return rel;
    }
  }

  static List<String> pdfa(String html, String rule) {
    if (html.trim().isEmpty || rule.trim().isEmpty) return const [];
    final doc = html_parser.parse(html);
    final rootEl = doc.documentElement ?? doc.body;
    if (rootEl == null) return const [];

    for (final branch in rule.split('||')) {
      final steps = branch
          .split('&&')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      if (steps.isEmpty) continue;
      final res = _applyChain([rootEl], steps);
      if (res.nodes.isNotEmpty) {
        return res.nodes.map((e) => e.outerHtml).toList();
      }
    }
    return const [];
  }

  static String pdfh(String html, String rule) {
    if (html.trim().isEmpty || rule.trim().isEmpty) return '';
    final doc = html_parser.parse(html);
    final bodyChildren = doc.body?.children ?? const <html_dom.Element>[];
    final rootEl = bodyChildren.length == 1
        ? bodyChildren.first
        : (doc.body ?? doc.documentElement);
    if (rootEl == null) return '';

    final topBranches = rule.trim().split('||');
    final expanded = <String>[];
    if (topBranches.length > 1 && topBranches.first.contains('&&')) {
      final firstParts = topBranches.first.split('&&');
      final prefix = firstParts.sublist(0, firstParts.length - 1).join('&&');
      expanded.add(topBranches.first);
      for (var i = 1; i < topBranches.length; i++) {
        final b = topBranches[i].trim();
        if (!b.contains('&&') && !RegExp(r'[\s.#\[\]>:]').hasMatch(b)) {
          expanded.add('$prefix&&$b');
        } else {
          expanded.add(b);
        }
      }
    } else {
      expanded.addAll(topBranches);
    }

    for (final branch in expanded) {
      final parts = branch
          .split('&&')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      if (parts.isEmpty) continue;

      final last = parts.last;
      final lastLower = last.toLowerCase();
      var selectorSteps = parts;
      var mode = 'text';
      var attrName = '';

      if (parts.length >= 2) {
        if (lastLower == 'text') {
          selectorSteps = parts.sublist(0, parts.length - 1);
          mode = 'text';
        } else if (lastLower == 'html') {
          selectorSteps = parts.sublist(0, parts.length - 1);
          mode = 'html';
        } else if (lastLower == 'outerhtml') {
          selectorSteps = parts.sublist(0, parts.length - 1);
          mode = 'outerhtml';
        } else if (!RegExp(r'[\s.#\[\]>:]').hasMatch(last) &&
            !RegExp(r'^-?\d+$').hasMatch(last) &&
            !RegExp(r'^eq\(', caseSensitive: false).hasMatch(last)) {
          selectorSteps = parts.sublist(0, parts.length - 1);
          mode = 'attr';
          attrName = lastLower;
        }
      } else {
        if (lastLower == 'text') {
          selectorSteps = const [];
          mode = 'text';
        } else if (lastLower == 'html') {
          selectorSteps = const [];
          mode = 'html';
        } else if (lastLower == 'outerhtml') {
          selectorSteps = const [];
          mode = 'outerhtml';
        }
      }

      final res = selectorSteps.isEmpty
          ? (nodes: [rootEl], exclude: <html_dom.Element>{})
          : _applyChain([rootEl], selectorSteps);
      if (res.nodes.isEmpty) continue;

      final target = res.nodes.first;
      String val = '';
      if (mode == 'text') {
        val = _extractText(target, res.exclude)
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
      } else if (mode == 'html') {
        val = target.innerHtml.trim();
      } else if (mode == 'outerhtml') {
        val = target.outerHtml.trim();
      } else if (mode == 'attr') {
        val = (target.attributes[attrName] ?? '').trim();
      }
      if (val.isNotEmpty) return val;
    }
    return '';
  }

  static String pd(String html, String rule, String baseUrl) {
    final val = pdfh(html, rule);
    if (val.isEmpty) return '';
    return joinUrl(baseUrl, val);
  }

  static ({List<html_dom.Element> nodes, Set<html_dom.Element> exclude})
      _applyChain(List<html_dom.Element> roots, List<String> steps) {
    var nodes = roots;
    final exclude = <html_dom.Element>{};
    for (final rawStep in steps) {
      final step = rawStep.trim();
      if (step.isEmpty) continue;
      final numIdx = int.tryParse(step);
      if (numIdx != null) {
        final realIdx = numIdx < 0 ? nodes.length + numIdx : numIdx;
        nodes = (realIdx >= 0 && realIdx < nodes.length) ? [nodes[realIdx]] : [];
        continue;
      }
      final eqMatch = RegExp(r'^eq\(\s*(-?\d+)\s*\)$', caseSensitive: false)
          .firstMatch(step);
      if (eqMatch != null) {
        final idx = int.parse(eqMatch.group(1)!);
        final realIdx = idx < 0 ? nodes.length + idx : idx;
        nodes = (realIdx >= 0 && realIdx < nodes.length) ? [nodes[realIdx]] : [];
        continue;
      }

      final exclParts = step.split('--');
      final mainSel = exclParts.first.trim();
      if (mainSel.isNotEmpty) {
        nodes = _queryAll(nodes, mainSel);
      }
      if (exclParts.length > 1 && nodes.isNotEmpty) {
        for (var i = 1; i < exclParts.length; i++) {
          final exSel = exclParts[i].trim();
          if (exSel.isNotEmpty) {
            exclude.addAll(_queryAll(nodes, exSel));
          }
        }
      }
    }
    return (nodes: nodes, exclude: exclude);
  }

  static List<html_dom.Element> _queryAll(
    List<html_dom.Element> roots,
    String rawSelector,
  ) {
    int? eqIndex;
    var firstOnly = false;
    var lastOnly = false;
    var css = rawSelector.trim();

    final eqMatch = RegExp(r':eq\(\s*(-?\d+)\s*\)', caseSensitive: false)
        .firstMatch(css);
    if (eqMatch != null) {
      eqIndex = int.parse(eqMatch.group(1)!);
      css = css.replaceFirst(eqMatch.group(0)!, '').trim();
    }
    if (RegExp(r':first\b', caseSensitive: false).hasMatch(css)) {
      firstOnly = true;
      css = css.replaceAll(RegExp(r':first\b', caseSensitive: false), '').trim();
    }
    if (RegExp(r':last\b', caseSensitive: false).hasMatch(css)) {
      lastOnly = true;
      css = css.replaceAll(RegExp(r':last\b', caseSensitive: false), '').trim();
    }

    final found = <html_dom.Element>[];
    final seen = <html_dom.Element>{};
    for (final root in roots) {
      if (css.isEmpty) {
        if (seen.add(root)) found.add(root);
        continue;
      }
      try {
        // Check self match when evaluating card HTML fragment.
        if (_elementMatchesSimple(root, css) && seen.add(root)) {
          found.add(root);
        }
        for (final el in root.querySelectorAll(css)) {
          if (seen.add(el)) found.add(el);
        }
      } catch (_) {
        // Ignore malformed CSS selector gracefully.
      }
    }

    if (eqIndex != null) {
      final idx = eqIndex < 0 ? found.length + eqIndex : eqIndex;
      return (idx >= 0 && idx < found.length) ? [found[idx]] : [];
    }
    if (firstOnly) return found.isNotEmpty ? [found.first] : [];
    if (lastOnly) return found.isNotEmpty ? [found.last] : [];
    return found;
  }

  static bool _elementMatchesSimple(html_dom.Element el, String css) {
    if (css.contains(' ') || css.contains('>') || css.contains(',')) {
      return false;
    }
    var s = css.trim();
    final idMatch = RegExp(r'#([A-Za-z0-9_-]+)').firstMatch(s);
    if (idMatch != null) {
      if (el.id != idMatch.group(1)) return false;
      s = s.replaceFirst(idMatch.group(0)!, '');
    }
    for (final m in RegExp(r'\.([A-Za-z0-9_-]+)').allMatches(s)) {
      if (!el.classes.contains(m.group(1))) return false;
    }
    s = s.replaceAll(RegExp(r'\.[A-Za-z0-9_-]+'), '');
    if (s.contains('[')) return false;
    final tag = s.trim().toLowerCase();
    if (tag.isNotEmpty && tag != '*' && el.localName?.toLowerCase() != tag) {
      return false;
    }
    return true;
  }

  static String _extractText(
    html_dom.Node node,
    Set<html_dom.Element> exclude,
  ) {
    if (node is html_dom.Element && exclude.contains(node)) return '';
    if (node is html_dom.Text) return node.text;
    final sb = StringBuffer();
    for (final child in node.nodes) {
      sb.write(_extractText(child, exclude));
    }
    return sb.toString();
  }
}

/// Host HTTP callback type for the pure-Dart JS interpreter fallback.
typedef CatVodHostReqFn = Future<Map<String, dynamic>> Function(
  String url,
  Map<String, dynamic> options,
);

/// Pure-Dart lightweight JavaScript interpreter fallback for CatVodOpen spiders.
///
/// Used automatically when neither native `com.cupo.x/js_runtime` MethodChannel
/// (iOS/macOS `JavaScriptCore`, Android `WebView`) nor a desktop host JS binary
/// (`node` / `osascript` / `cscript`) is available. Supports ES6 spider subsets:
/// `const`/`let`/`var`, `function`/`async function`, arrow functions, `if`/`else`,
/// `for`/`for..of`/`while`, `try`/`catch`, `return`, `await`, template literals,
/// objects/arrays/destructuring, regex, `String`/`Array`/`JSON`/`Object`, and
/// full CatVod globals (`req`, `pdfa`, `pdfh`, `pd`, `CryptoJS`, `base64Encode`,
/// `base64Decode`, `md5X`, `aesX`, `joinUrl`, `local`).
class CatVodDartJsFallback {
  CatVodDartJsFallback({
    required this.onHostReq,
    required this.localStore,
  });

  final CatVodHostReqFn onHostReq;
  final Map<String, String> localStore;

  final Map<String, dynamic> _globals = {};
  bool _bootstrapped = false;

  void _ensureBootstrapped() {
    if (_bootstrapped) return;
    _bootstrapped = true;

    _globals['globalThis'] = _globals;
    _globals['window'] = _globals;
    _globals['undefined'] = null;
    _globals['JSON'] = _JsBuiltinObject({
      'parse': (List<dynamic> args) {
        final s = args.isNotEmpty ? (args[0]?.toString() ?? '') : '';
        return jsonDecode(s);
      },
      'stringify': (List<dynamic> args) {
        final v = args.isNotEmpty ? args[0] : null;
        return jsonEncode(_toJsonSafe(v));
      },
    });
    _globals['console'] = _JsBuiltinObject({
      'log': (List<dynamic> _) => null,
      'warn': (List<dynamic> _) => null,
      'error': (List<dynamic> _) => null,
    });
    _globals['Object'] = _JsBuiltinObject({
      'keys': (List<dynamic> args) {
        final v = args.isNotEmpty ? args[0] : null;
        if (v is Map) return v.keys.map((k) => k.toString()).toList();
        return <dynamic>[];
      },
      'values': (List<dynamic> args) {
        final v = args.isNotEmpty ? args[0] : null;
        if (v is Map) return v.values.toList();
        return <dynamic>[];
      },
      'assign': (List<dynamic> args) {
        if (args.isEmpty || args[0] is! Map) return <String, dynamic>{};
        final target = args[0] as Map;
        for (var i = 1; i < args.length; i++) {
          if (args[i] is Map) {
            target.addAll(args[i] as Map);
          }
        }
        return target;
      },
    });
    _globals['Array'] = _JsBuiltinObject({
      'isArray': (List<dynamic> args) => args.isNotEmpty && args[0] is List,
    });
    _globals['Math'] = _JsBuiltinObject({
      'floor': (List<dynamic> args) =>
          args.isNotEmpty && args[0] is num ? (args[0] as num).floor() : 0,
      'ceil': (List<dynamic> args) =>
          args.isNotEmpty && args[0] is num ? (args[0] as num).ceil() : 0,
      'round': (List<dynamic> args) =>
          args.isNotEmpty && args[0] is num ? (args[0] as num).round() : 0,
      'max': (List<dynamic> args) => args.whereType<num>().fold<num>(
            double.negativeInfinity,
            (a, b) => a > b ? a : b,
          ),
      'min': (List<dynamic> args) => args.whereType<num>().fold<num>(
            double.infinity,
            (a, b) => a < b ? a : b,
          ),
    });
    _globals['parseInt'] = (List<dynamic> args) {
      final s = args.isNotEmpty ? (args[0]?.toString() ?? '').trim() : '';
      final radix = args.length > 1 && args[1] is num
          ? (args[1] as num).toInt()
          : 10;
      return int.tryParse(s, radix: radix) ?? 0;
    };
    _globals['encodeURIComponent'] = (List<dynamic> args) =>
        Uri.encodeComponent(args.isNotEmpty ? (args[0]?.toString() ?? '') : '');
    _globals['decodeURIComponent'] = (List<dynamic> args) =>
        Uri.decodeComponent(args.isNotEmpty ? (args[0]?.toString() ?? '') : '');
    _globals['String'] = (List<dynamic> args) =>
        args.isEmpty ? '' : (args[0]?.toString() ?? '');
    _globals['Number'] = (List<dynamic> args) =>
        args.isEmpty ? 0 : (num.tryParse(args[0]?.toString() ?? '') ?? 0);
    _globals['Boolean'] = (List<dynamic> args) =>
        args.isNotEmpty && _isTruthy(args[0]);

    _globals['base64Encode'] = (List<dynamic> args) =>
        CatVodCrypto.base64EncodeUtf8(
          args.isNotEmpty ? (args[0]?.toString() ?? '') : '',
        );
    _globals['base64Decode'] = (List<dynamic> args) =>
        CatVodCrypto.base64DecodeUtf8(
          args.isNotEmpty ? (args[0]?.toString() ?? '') : '',
        );
    _globals['md5X'] = (List<dynamic> args) =>
        CatVodCrypto.md5Hex(args.isNotEmpty ? (args[0]?.toString() ?? '') : '');
    _globals['joinUrl'] = (List<dynamic> args) => CatVodHtmlSelector.joinUrl(
          args.isNotEmpty ? (args[0]?.toString() ?? '') : '',
          args.length > 1 ? (args[1]?.toString() ?? '') : '',
        );

    _globals['pdfa'] = (List<dynamic> args) => CatVodHtmlSelector.pdfa(
          args.isNotEmpty ? (args[0]?.toString() ?? '') : '',
          args.length > 1 ? (args[1]?.toString() ?? '') : '',
        );
    _globals['pdfh'] = (List<dynamic> args) => CatVodHtmlSelector.pdfh(
          args.isNotEmpty ? (args[0]?.toString() ?? '') : '',
          args.length > 1 ? (args[1]?.toString() ?? '') : '',
        );
    _globals['pd'] = (List<dynamic> args) => CatVodHtmlSelector.pd(
          args.isNotEmpty ? (args[0]?.toString() ?? '') : '',
          args.length > 1 ? (args[1]?.toString() ?? '') : '',
          args.length > 2 ? (args[2]?.toString() ?? '') : '',
        );

    _globals['local'] = _JsBuiltinObject({
      'get': (List<dynamic> args) {
        final k = _localKey(args);
        return localStore[k] ?? '';
      },
      'set': (List<dynamic> args) {
        if (args.length >= 3) {
          localStore[_localKey(args.sublist(0, 2))] =
              args[2]?.toString() ?? '';
        } else if (args.length == 2) {
          localStore[args[0]?.toString() ?? ''] = args[1]?.toString() ?? '';
        }
        return null;
      },
      'delete': (List<dynamic> args) {
        localStore.remove(_localKey(args));
        return null;
      },
    });

    Future<dynamic> reqImpl(List<dynamic> args) async {
      final url = args.isNotEmpty ? (args[0]?.toString() ?? '') : '';
      final opts = args.length > 1 && args[1] is Map
          ? Map<String, dynamic>.from(args[1] as Map)
          : <String, dynamic>{};
      return onHostReq(url, opts);
    }

    _globals['req'] = reqImpl;
    _globals['http'] = reqImpl;
    _globals['_http'] = reqImpl;

    final cryptoObj = _buildCryptoJsObject();
    _globals['CryptoJS'] = cryptoObj;
    _globals['__cupoModules'] = <String, dynamic>{};
    _globals['__cupoBuiltins'] = <String, dynamic>{
      'crypto-js': cryptoObj,
    };
    _globals['__cupoRequire'] = (List<dynamic> args) {
      final id = args.isNotEmpty ? (args[0]?.toString() ?? '') : '';
      final mods = _globals['__cupoModules'] as Map<String, dynamic>;
      if (mods.containsKey(id)) return mods[id];
      final builtins = _globals['__cupoBuiltins'] as Map<String, dynamic>;
      return builtins[id] ?? <String, dynamic>{};
    };
  }

  String _localKey(List<dynamic> args) {
    if (args.isEmpty) return '';
    if (args.length == 1) return args[0]?.toString() ?? '';
    final ns = args[0]?.toString() ?? '';
    final key = args[1]?.toString() ?? '';
    return ns.isEmpty ? key : '$ns:$key';
  }

  _JsBuiltinObject _buildCryptoJsObject() {
    final encUtf8 = _JsBuiltinObject({
      'name': 'Utf8',
      'parse': (List<dynamic> a) => _DartWordArray(
            Uint8List.fromList(utf8.encode(a.isNotEmpty ? '${a[0] ?? ''}' : '')),
          ),
      'stringify': (List<dynamic> a) => a.isNotEmpty && a[0] is _DartWordArray
          ? utf8.decode((a[0] as _DartWordArray).bytes, allowMalformed: true)
          : '',
    });
    final encBase64 = _JsBuiltinObject({
      'name': 'Base64',
      'parse': (List<dynamic> a) => _DartWordArray(
            CatVodCrypto.base64ToBytes(a.isNotEmpty ? '${a[0] ?? ''}' : ''),
          ),
      'stringify': (List<dynamic> a) => a.isNotEmpty && a[0] is _DartWordArray
          ? base64Encode((a[0] as _DartWordArray).bytes)
          : '',
    });
    final encHex = _JsBuiltinObject({
      'name': 'Hex',
      'parse': (List<dynamic> a) => _DartWordArray(
            CatVodCrypto.hexToBytes(a.isNotEmpty ? '${a[0] ?? ''}' : ''),
          ),
      'stringify': (List<dynamic> a) => a.isNotEmpty && a[0] is _DartWordArray
          ? CatVodCrypto.bytesToHex((a[0] as _DartWordArray).bytes)
          : '',
    });

    Uint8List asBytes(dynamic v) {
      if (v is _DartWordArray) return v.bytes;
      return Uint8List.fromList(utf8.encode(v?.toString() ?? ''));
    }

    String modeFromCfg(dynamic cfg) {
      if (cfg is Map && cfg['mode'] != null) {
        final m = cfg['mode'];
        if (m is _JsBuiltinObject) return (m.props['name'] ?? 'CBC').toString();
        if (m is Map) return (m['name'] ?? 'CBC').toString();
        return m.toString();
      }
      return 'CBC';
    }

    String padFromCfg(dynamic cfg) {
      if (cfg is Map && cfg['padding'] != null) {
        final p = cfg['padding'];
        if (p is _JsBuiltinObject) {
          return (p.props['name'] ?? 'Pkcs7').toString();
        }
        if (p is Map) return (p['name'] ?? 'Pkcs7').toString();
        return p.toString();
      }
      return 'Pkcs7';
    }

    Uint8List? ivFromCfg(dynamic cfg) {
      if (cfg is Map && cfg['iv'] != null) {
        return asBytes(cfg['iv']);
      }
      return null;
    }

    return _JsBuiltinObject({
      'enc': _JsBuiltinObject({
        'Utf8': encUtf8,
        'Base64': encBase64,
        'Hex': encHex,
      }),
      'mode': _JsBuiltinObject({
        'CBC': _JsBuiltinObject({'name': 'CBC'}),
        'ECB': _JsBuiltinObject({'name': 'ECB'}),
      }),
      'pad': _JsBuiltinObject({
        'Pkcs7': _JsBuiltinObject({'name': 'Pkcs7'}),
        'NoPadding': _JsBuiltinObject({'name': 'NoPadding'}),
        'ZeroPadding': _JsBuiltinObject({'name': 'ZeroPadding'}),
      }),
      'MD5': (List<dynamic> a) => _DartWordArray(
            CatVodCrypto.md5Bytes(asBytes(a.isNotEmpty ? a[0] : '')),
          ),
      'SHA1': (List<dynamic> a) => _DartWordArray(
            CatVodCrypto.sha1Bytes(asBytes(a.isNotEmpty ? a[0] : '')),
          ),
      'SHA256': (List<dynamic> a) => _DartWordArray(
            CatVodCrypto.sha256Bytes(asBytes(a.isNotEmpty ? a[0] : '')),
          ),
      'HmacSHA256': (List<dynamic> a) => _DartWordArray(
            CatVodCrypto.hmacSha256Bytes(
              asBytes(a.isNotEmpty ? a[0] : ''),
              asBytes(a.length > 1 ? a[1] : ''),
            ),
          ),
      'AES': _JsBuiltinObject({
        'encrypt': (List<dynamic> a) {
          final plain = asBytes(a.isNotEmpty ? a[0] : '');
          final key = asBytes(a.length > 1 ? a[1] : '');
          final cfg = a.length > 2 ? a[2] : null;
          final enc = CatVodCrypto.aesEncrypt(
            plain,
            key,
            iv: ivFromCfg(cfg),
            mode: modeFromCfg(cfg),
            padding: padFromCfg(cfg),
          );
          return _DartCipherParams(_DartWordArray(enc));
        },
        'decrypt': (List<dynamic> a) {
          final rawCt = a.isNotEmpty ? a[0] : '';
          final Uint8List ctBytes;
          if (rawCt is _DartCipherParams) {
            ctBytes = rawCt.ciphertext.bytes;
          } else if (rawCt is _DartWordArray) {
            ctBytes = rawCt.bytes;
          } else if (rawCt is Map && rawCt['ciphertext'] is _DartWordArray) {
            ctBytes = (rawCt['ciphertext'] as _DartWordArray).bytes;
          } else {
            ctBytes = CatVodCrypto.base64ToBytes(rawCt?.toString() ?? '');
          }
          final key = asBytes(a.length > 1 ? a[1] : '');
          final cfg = a.length > 2 ? a[2] : null;
          final dec = CatVodCrypto.aesDecrypt(
            ctBytes,
            key,
            iv: ivFromCfg(cfg),
            mode: modeFromCfg(cfg),
            padding: padFromCfg(cfg),
          );
          return _DartWordArray(dec);
        },
      }),
    });
  }

  /// Evaluates a bundled CatVod JS script in the persistent global scope.
  Future<dynamic> evalScript(String code) async {
    _ensureBootstrapped();
    final tokens = _JsLexer(code).tokenize();
    final stmts = _JsParser(tokens).parseProgram();
    final env = _JsEnv(_globals, null);
    final res = await _evalBlock(stmts, env);
    return res is _ReturnSignal ? res.value : res;
  }

  /// Invokes a method on the loaded spider object (`globalThis.__JS_SPIDER__`).
  Future<dynamic> callSpiderMethod(String method, List<dynamic> args) async {
    _ensureBootstrapped();
    final spider = _globals['__JS_SPIDER__'];
    if (spider is! Map) {
      throw StateError('CatVod JS spider 未导出有效对象 (__JS_SPIDER__)');
    }
    final fn = spider[method];
    if (fn == null) return null;
    return _invokeCallable(fn, args, thisArg: spider);
  }

  Future<dynamic> _evalBlock(List<_Stmt> stmts, _JsEnv env) async {
    // Hoist function declarations so forward references work cleanly.
    for (final s in stmts) {
      if (s is _FnDeclStmt) {
        env.define(s.name, _JsClosure(s.params, s.body, env));
      }
    }
    dynamic last;
    for (final s in stmts) {
      if (s is _FnDeclStmt) continue;
      last = await _evalStmt(s, env);
      if (last is _ReturnSignal || last is _BreakSignal || last is _ContinueSignal) {
        return last;
      }
    }
    return last;
  }

  Future<dynamic> _evalStmt(_Stmt stmt, _JsEnv env) async {
    if (stmt is _BlockStmt) {
      return _evalBlock(stmt.body, _JsEnv({}, env));
    }
    if (stmt is _VarDeclStmt) {
      for (final d in stmt.decls) {
        final val = d.init != null ? await _evalExpr(d.init!, env) : null;
        if (d.destructureKeys != null && val is Map) {
          for (final pair in d.destructureKeys!) {
            env.define(pair.$2, val[pair.$1]);
          }
        } else {
          env.define(d.name, val);
        }
      }
      return null;
    }
    if (stmt is _ExprStmt) {
      return _evalExpr(stmt.expr, env);
    }
    if (stmt is _ReturnStmt) {
      final val = stmt.expr != null ? await _evalExpr(stmt.expr!, env) : null;
      return _ReturnSignal(val);
    }
    if (stmt is _BreakStmt) return const _BreakSignal();
    if (stmt is _ContinueStmt) return const _ContinueSignal();
    if (stmt is _IfStmt) {
      final cond = await _evalExpr(stmt.cond, env);
      if (_isTruthy(cond)) {
        return _evalStmt(stmt.thenBranch, env);
      } else if (stmt.elseBranch != null) {
        return _evalStmt(stmt.elseBranch!, env);
      }
      return null;
    }
    if (stmt is _WhileStmt) {
      var guard = 0;
      while (_isTruthy(await _evalExpr(stmt.cond, env))) {
        if (++guard > 50000) break;
        final r = await _evalStmt(stmt.body, env);
        if (r is _ReturnSignal) return r;
        if (r is _BreakSignal) break;
      }
      return null;
    }
    if (stmt is _ForStmt) {
      final loopEnv = _JsEnv({}, env);
      if (stmt.init != null) await _evalStmt(stmt.init!, loopEnv);
      var guard = 0;
      while (stmt.cond == null || _isTruthy(await _evalExpr(stmt.cond!, loopEnv))) {
        if (++guard > 50000) break;
        final r = await _evalStmt(stmt.body, _JsEnv({}, loopEnv));
        if (r is _ReturnSignal) return r;
        if (r is _BreakSignal) break;
        if (stmt.update != null) await _evalExpr(stmt.update!, loopEnv);
      }
      return null;
    }
    if (stmt is _ForOfStmt) {
      final iterable = await _evalExpr(stmt.iterable, env);
      final List<dynamic> items;
      if (iterable is List) {
        items = iterable;
      } else if (stmt.isForIn && iterable is Map) {
        items = iterable.keys.toList();
      } else {
        items = const [];
      }
      for (final item in items) {
        final iterEnv = _JsEnv({stmt.varName: item}, env);
        final r = await _evalStmt(stmt.body, iterEnv);
        if (r is _ReturnSignal) return r;
        if (r is _BreakSignal) break;
      }
      return null;
    }
    if (stmt is _TryStmt) {
      try {
        return await _evalBlock(stmt.tryBody, _JsEnv({}, env));
      } catch (e) {
        if (stmt.catchBody != null) {
          final catchEnv = _JsEnv(
            stmt.catchVar != null ? {stmt.catchVar!: e.toString()} : {},
            env,
          );
          return await _evalBlock(stmt.catchBody!, catchEnv);
        }
        return null;
      } finally {
        if (stmt.finallyBody != null) {
          await _evalBlock(stmt.finallyBody!, _JsEnv({}, env));
        }
      }
    }
    return null;
  }

  Future<dynamic> _evalExpr(_Expr expr, _JsEnv env) async {
    if (expr is _LitExpr) return expr.value;
    if (expr is _IdentExpr) return env.get(expr.name);
    if (expr is _TemplateExpr) {
      final sb = StringBuffer();
      for (final part in expr.parts) {
        final v = await _evalExpr(part, env);
        sb.write(v ?? '');
      }
      return sb.toString();
    }
    if (expr is _ArrayExpr) {
      final out = <dynamic>[];
      for (final item in expr.items) {
        if (item is _SpreadExpr) {
          final v = await _evalExpr(item.expr, env);
          if (v is List) out.addAll(v);
        } else {
          out.add(await _evalExpr(item, env));
        }
      }
      return out;
    }
    if (expr is _ObjectExpr) {
      final map = <String, dynamic>{};
      for (final entry in expr.entries) {
        if (entry.isSpread) {
          final v = await _evalExpr(entry.value, env);
          if (v is Map) {
            v.forEach((k, val) => map[k.toString()] = val);
          }
        } else {
          final k = entry.computed
              ? (await _evalExpr(entry.keyExpr!, env))?.toString() ?? ''
              : entry.key!;
          map[k] = await _evalExpr(entry.value, env);
        }
      }
      return map;
    }
    if (expr is _FnExpr) {
      return _JsClosure(expr.params, expr.body, env);
    }
    if (expr is _AwaitExpr) {
      final v = await _evalExpr(expr.expr, env);
      return v is Future ? await v : v;
    }
    if (expr is _UnaryExpr) {
      if (expr.op == 'typeof') {
        final v = expr.expr is _IdentExpr
            ? env.getOrNull((expr.expr as _IdentExpr).name)
            : await _evalExpr(expr.expr, env);
        if (v == null) return 'undefined';
        if (v is bool) return 'boolean';
        if (v is num) return 'number';
        if (v is String) return 'string';
        if (v is Function || v is _JsClosure) return 'function';
        return 'object';
      }
      if (expr.op == 'delete') {
        if (expr.expr is _MemberExpr) {
          final mem = expr.expr as _MemberExpr;
          final obj = await _evalExpr(mem.target, env);
          final key = mem.computed
              ? (await _evalExpr(mem.propExpr!, env))?.toString()
              : mem.propName;
          if (obj is Map && key != null) obj.remove(key);
        }
        return true;
      }
      final v = await _evalExpr(expr.expr, env);
      return switch (expr.op) {
        '!' => !_isTruthy(v),
        '-' => -(v is num ? v : (num.tryParse('$v') ?? 0)),
        '+' => v is num ? v : (num.tryParse('$v') ?? 0),
        '~' => ~(v is num ? v.toInt() : 0),
        _ => v,
      };
    }
    if (expr is _UpdateExpr) {
      final delta = expr.op == '++' ? 1 : -1;
      if (expr.target is _IdentExpr) {
        final name = (expr.target as _IdentExpr).name;
        final cur = env.get(name);
        final n = cur is num ? cur : (num.tryParse('$cur') ?? 0);
        final next = n + delta;
        env.set(name, next);
        return expr.prefix ? next : n;
      }
      return 0;
    }
    if (expr is _AssignExpr) {
      final rhs = await _evalExpr(expr.value, env);
      dynamic applyOp(dynamic cur) {
        if (expr.op == '=') return rhs;
        if (expr.op == '+=') {
          if (cur is num && rhs is num) return cur + rhs;
          return '${cur ?? ''}${rhs ?? ''}';
        }
        final a = cur is num ? cur : (num.tryParse('$cur') ?? 0);
        final b = rhs is num ? rhs : (num.tryParse('$rhs') ?? 0);
        return switch (expr.op) {
          '-=' => a - b,
          '*=' => a * b,
          '/=' => b == 0 ? 0 : a / b,
          _ => rhs,
        };
      }

      if (expr.target is _IdentExpr) {
        final name = (expr.target as _IdentExpr).name;
        final next = applyOp(env.get(name));
        env.set(name, next);
        return next;
      }
      if (expr.target is _MemberExpr) {
        final mem = expr.target as _MemberExpr;
        final obj = await _evalExpr(mem.target, env);
        final key = mem.computed
            ? await _evalExpr(mem.propExpr!, env)
            : mem.propName;
        if (obj is Map) {
          final next = applyOp(obj[key?.toString()]);
          obj[key.toString()] = next;
          return next;
        }
        if (obj is List && key is num) {
          final idx = key.toInt();
          final next = applyOp(idx < obj.length ? obj[idx] : null);
          if (idx >= 0 && idx < obj.length) obj[idx] = next;
          return next;
        }
      }
      return rhs;
    }
    if (expr is _TernaryExpr) {
      return _isTruthy(await _evalExpr(expr.cond, env))
          ? _evalExpr(expr.thenExpr, env)
          : _evalExpr(expr.elseExpr, env);
    }
    if (expr is _BinaryExpr) {
      if (expr.op == '&&') {
        final l = await _evalExpr(expr.left, env);
        return _isTruthy(l) ? _evalExpr(expr.right, env) : l;
      }
      if (expr.op == '||') {
        final l = await _evalExpr(expr.left, env);
        return _isTruthy(l) ? l : _evalExpr(expr.right, env);
      }
      if (expr.op == '??') {
        final l = await _evalExpr(expr.left, env);
        return l ?? await _evalExpr(expr.right, env);
      }
      final l = await _evalExpr(expr.left, env);
      final r = await _evalExpr(expr.right, env);
      return _evalBinary(expr.op, l, r);
    }
    if (expr is _MemberExpr) {
      final obj = await _evalExpr(expr.target, env);
      if (obj == null && expr.optional) return null;
      final key = expr.computed
          ? await _evalExpr(expr.propExpr!, env)
          : expr.propName;
      return _getProperty(obj, key);
    }
    if (expr is _NewExpr) {
      final calleeName =
          expr.callee is _IdentExpr ? (expr.callee as _IdentExpr).name : '';
      final args = <dynamic>[];
      for (final a in expr.args) {
        args.add(await _evalExpr(a, env));
      }
      if (calleeName == 'RegExp') {
        final pattern = args.isNotEmpty ? '${args[0] ?? ''}' : '';
        final flags = args.length > 1 ? '${args[1] ?? ''}' : '';
        return _JsRegExp(pattern, flags);
      }
      if (calleeName == 'URL') {
        final raw = args.isNotEmpty ? '${args[0] ?? ''}' : '';
        final base = args.length > 1 ? '${args[1] ?? ''}' : '';
        final resolved = base.isNotEmpty
            ? CatVodHtmlSelector.joinUrl(base, raw)
            : raw;
        final uri = Uri.tryParse(resolved);
        return <String, dynamic>{
          'href': resolved,
          'origin': uri != null ? '${uri.scheme}://${uri.authority}' : '',
          'host': uri?.authority ?? '',
          'hostname': uri?.host ?? '',
          'pathname': uri?.path ?? '',
          'search': uri != null && uri.hasQuery ? '?${uri.query}' : '',
        };
      }
      if (calleeName == 'Date') {
        return _JsBuiltinObject({
          'getTime': (List<dynamic> _) => DateTime.now().millisecondsSinceEpoch,
        });
      }
      return <String, dynamic>{};
    }
    if (expr is _CallExpr) {
      final args = <dynamic>[];
      for (final a in expr.args) {
        if (a is _SpreadExpr) {
          final v = await _evalExpr(a.expr, env);
          if (v is List) args.addAll(v);
        } else {
          args.add(await _evalExpr(a, env));
        }
      }
      if (expr.callee is _MemberExpr) {
        final mem = expr.callee as _MemberExpr;
        final target = await _evalExpr(mem.target, env);
        if (target == null && mem.optional) return null;
        final prop = mem.computed
            ? await _evalExpr(mem.propExpr!, env)
            : mem.propName;
        return _invokeMethod(target, prop?.toString() ?? '', args);
      }
      final fn = await _evalExpr(expr.callee, env);
      return _invokeCallable(fn, args);
    }
    return null;
  }

  Future<dynamic> _invokeCallable(
    dynamic fn,
    List<dynamic> args, {
    dynamic thisArg,
  }) async {
    if (fn is _JsClosure) {
      final callEnv = _JsEnv({'this': thisArg}, fn.env);
      for (var i = 0; i < fn.params.length; i++) {
        callEnv.define(fn.params[i], i < args.length ? args[i] : null);
      }
      final res = await _evalBlock(fn.body, callEnv);
      return res is _ReturnSignal ? res.value : null;
    }
    if (fn is Future<dynamic> Function(List<dynamic>)) {
      return await fn(args);
    }
    if (fn is dynamic Function(List<dynamic>)) {
      final res = fn(args);
      return res is Future ? await res : res;
    }
    return null;
  }

  dynamic _getProperty(dynamic obj, dynamic key) {
    if (obj == null) return null;
    if (obj is _JsBuiltinObject) return obj.props[key?.toString()];
    if (obj is _DartCipherParams) {
      if (key == 'ciphertext') return obj.ciphertext;
      return null;
    }
    if (obj is Map) return obj[key?.toString()];
    if (obj is List) {
      if (key == 'length') return obj.length;
      final idx = key is num ? key.toInt() : int.tryParse('$key');
      if (idx != null && idx >= 0 && idx < obj.length) return obj[idx];
      return null;
    }
    if (obj is String) {
      if (key == 'length') return obj.length;
      final idx = key is num ? key.toInt() : int.tryParse('$key');
      if (idx != null && idx >= 0 && idx < obj.length) return obj[idx];
      return null;
    }
    return null;
  }

  Future<dynamic> _invokeMethod(
    dynamic target,
    String name,
    List<dynamic> args,
  ) async {
    if (target == null) return null;
    if (target is _JsBuiltinObject) {
      return _invokeCallable(target.props[name], args, thisArg: target);
    }
    if (target is _DartWordArray) {
      if (name == 'toString') {
        final enc = args.isNotEmpty ? args[0] : null;
        if (enc is _JsBuiltinObject && enc.props['stringify'] is Function) {
          return _invokeCallable(enc.props['stringify'], [target]);
        }
        return CatVodCrypto.bytesToHex(target.bytes);
      }
      return null;
    }
    if (target is _DartCipherParams) {
      if (name == 'toString') {
        final enc = args.isNotEmpty ? args[0] : null;
        if (enc is _JsBuiltinObject && enc.props['stringify'] is Function) {
          return _invokeCallable(enc.props['stringify'], [target.ciphertext]);
        }
        return base64Encode(target.ciphertext.bytes);
      }
      return null;
    }
    if (target is _JsRegExp) {
      final s = args.isNotEmpty ? '${args[0] ?? ''}' : '';
      if (name == 'test') return target.regex.hasMatch(s);
      if (name == 'exec') {
        final m = target.regex.firstMatch(s);
        if (m == null) return null;
        return List<dynamic>.generate(m.groupCount + 1, (i) => m.group(i));
      }
      return null;
    }
    if (target is Map) {
      final fn = target[name];
      if (fn != null) return _invokeCallable(fn, args, thisArg: target);
      if (name == 'hasOwnProperty') {
        return target.containsKey(args.isNotEmpty ? '${args[0]}' : '');
      }
      return null;
    }
    if (target is String) {
      return _invokeStringMethod(target, name, args);
    }
    if (target is List) {
      return _invokeListMethod(target, name, args);
    }
    if (name == 'toString') return target.toString();
    return null;
  }

  dynamic _invokeStringMethod(String s, String name, List<dynamic> args) {
    switch (name) {
      case 'trim':
        return s.trim();
      case 'toLowerCase':
        return s.toLowerCase();
      case 'toUpperCase':
        return s.toUpperCase();
      case 'includes':
        return s.contains(args.isNotEmpty ? '${args[0] ?? ''}' : '');
      case 'startsWith':
        return s.startsWith(args.isNotEmpty ? '${args[0] ?? ''}' : '');
      case 'endsWith':
        return s.endsWith(args.isNotEmpty ? '${args[0] ?? ''}' : '');
      case 'indexOf':
        return s.indexOf(args.isNotEmpty ? '${args[0] ?? ''}' : '');
      case 'lastIndexOf':
        return s.lastIndexOf(args.isNotEmpty ? '${args[0] ?? ''}' : '');
      case 'split':
        final sep = args.isNotEmpty ? args[0] : '';
        if (sep is _JsRegExp) return s.split(sep.regex);
        return s.split('${sep ?? ''}');
      case 'substring':
        final start =
            (args.isNotEmpty && args[0] is num ? (args[0] as num).toInt() : 0)
                .clamp(0, s.length);
        final end = (args.length > 1 && args[1] is num
                ? (args[1] as num).toInt()
                : s.length)
            .clamp(0, s.length);
        return start <= end ? s.substring(start, end) : s.substring(end, start);
      case 'slice':
        var start =
            args.isNotEmpty && args[0] is num ? (args[0] as num).toInt() : 0;
        var end = args.length > 1 && args[1] is num
            ? (args[1] as num).toInt()
            : s.length;
        if (start < 0) start = (s.length + start).clamp(0, s.length);
        if (end < 0) end = (s.length + end).clamp(0, s.length);
        start = start.clamp(0, s.length);
        end = end.clamp(0, s.length);
        return start <= end ? s.substring(start, end) : '';
      case 'replace':
      case 'replaceAll':
        if (args.length < 2) return s;
        final pat = args[0];
        final rep = '${args[1] ?? ''}';
        if (pat is _JsRegExp) {
          return pat.global || name == 'replaceAll'
              ? s.replaceAll(pat.regex, rep)
              : s.replaceFirst(pat.regex, rep);
        }
        return name == 'replaceAll'
            ? s.replaceAll('${pat ?? ''}', rep)
            : s.replaceFirst('${pat ?? ''}', rep);
      case 'match':
        if (args.isEmpty) return null;
        final pat = args[0];
        final re = pat is _JsRegExp ? pat.regex : RegExp('${pat ?? ''}');
        if (pat is _JsRegExp && pat.global) {
          final matches = re.allMatches(s).map((m) => m.group(0)).toList();
          return matches.isEmpty ? null : matches;
        }
        final m = re.firstMatch(s);
        if (m == null) return null;
        return List<dynamic>.generate(m.groupCount + 1, (i) => m.group(i));
      case 'toString':
        return s;
      default:
        return null;
    }
  }

  Future<dynamic> _invokeListMethod(
    List<dynamic> list,
    String name,
    List<dynamic> args,
  ) async {
    switch (name) {
      case 'push':
        list.addAll(args);
        return list.length;
      case 'pop':
        return list.isNotEmpty ? list.removeLast() : null;
      case 'shift':
        return list.isNotEmpty ? list.removeAt(0) : null;
      case 'join':
        final sep = args.isNotEmpty ? '${args[0] ?? ','}' : ',';
        return list.map((e) => e ?? '').join(sep);
      case 'includes':
        return args.isNotEmpty && list.contains(args[0]);
      case 'indexOf':
        return args.isNotEmpty ? list.indexOf(args[0]) : -1;
      case 'slice':
        var start =
            args.isNotEmpty && args[0] is num ? (args[0] as num).toInt() : 0;
        var end = args.length > 1 && args[1] is num
            ? (args[1] as num).toInt()
            : list.length;
        if (start < 0) start = (list.length + start).clamp(0, list.length);
        if (end < 0) end = (list.length + end).clamp(0, list.length);
        start = start.clamp(0, list.length);
        end = end.clamp(0, list.length);
        return start <= end ? list.sublist(start, end) : <dynamic>[];
      case 'concat':
        final out = List<dynamic>.from(list);
        for (final a in args) {
          if (a is List) {
            out.addAll(a);
          } else {
            out.add(a);
          }
        }
        return out;
      case 'map':
        final fn = args.isNotEmpty ? args[0] : null;
        final out = <dynamic>[];
        for (var i = 0; i < list.length; i++) {
          out.add(await _invokeCallable(fn, [list[i], i, list]));
        }
        return out;
      case 'filter':
        final fn = args.isNotEmpty ? args[0] : null;
        final out = <dynamic>[];
        for (var i = 0; i < list.length; i++) {
          if (_isTruthy(await _invokeCallable(fn, [list[i], i, list]))) {
            out.add(list[i]);
          }
        }
        return out;
      case 'forEach':
        final fn = args.isNotEmpty ? args[0] : null;
        for (var i = 0; i < list.length; i++) {
          await _invokeCallable(fn, [list[i], i, list]);
        }
        return null;
      case 'find':
        final fn = args.isNotEmpty ? args[0] : null;
        for (var i = 0; i < list.length; i++) {
          if (_isTruthy(await _invokeCallable(fn, [list[i], i, list]))) {
            return list[i];
          }
        }
        return null;
      default:
        return null;
    }
  }

  dynamic _evalBinary(String op, dynamic l, dynamic r) {
    switch (op) {
      case '+':
        if (l is num && r is num) return l + r;
        return '${l ?? ''}${r ?? ''}';
      case '-':
        return _toNum(l) - _toNum(r);
      case '*':
        return _toNum(l) * _toNum(r);
      case '/':
        final rv = _toNum(r);
        return rv == 0 ? 0 : _toNum(l) / rv;
      case '%':
        final rv = _toNum(r);
        return rv == 0 ? 0 : _toNum(l) % rv;
      case '===':
        return l == r;
      case '!==':
        return l != r;
      case '==':
        if (l == r) return true;
        if (l == null || r == null) return false;
        return '$l' == '$r';
      case '!=':
        if (l == r) return false;
        if (l == null || r == null) return true;
        return '$l' != '$r';
      case '<':
        return _toNum(l) < _toNum(r);
      case '<=':
        return _toNum(l) <= _toNum(r);
      case '>':
        return _toNum(l) > _toNum(r);
      case '>=':
        return _toNum(l) >= _toNum(r);
      case 'in':
        return r is Map && r.containsKey('$l');
      default:
        return null;
    }
  }

  static num _toNum(dynamic v) {
    if (v is num) return v;
    if (v is bool) return v ? 1 : 0;
    return num.tryParse('${v ?? ''}') ?? 0;
  }

  static bool _isTruthy(dynamic v) {
    if (v == null || v == false) return false;
    if (v is num) return v != 0 && !v.isNaN;
    if (v is String) return v.isNotEmpty;
    return true;
  }

  static dynamic _toJsonSafe(dynamic v) {
    if (v == null || v is bool || v is num || v is String) return v;
    if (v is List) return v.map(_toJsonSafe).toList();
    if (v is Map) {
      return v.map((k, val) => MapEntry(k.toString(), _toJsonSafe(val)));
    }
    return v.toString();
  }
}

class _DartWordArray {
  _DartWordArray(this.bytes);
  final Uint8List bytes;
}

class _DartCipherParams {
  _DartCipherParams(this.ciphertext);
  final _DartWordArray ciphertext;
}

class _JsBuiltinObject {
  _JsBuiltinObject(this.props);
  final Map<String, dynamic> props;
}

class _JsRegExp {
  _JsRegExp(String pattern, String flags)
      : global = flags.contains('g'),
        regex = RegExp(
          pattern,
          caseSensitive: !flags.contains('i'),
          multiLine: flags.contains('m'),
          dotAll: flags.contains('s'),
        );
  final bool global;
  final RegExp regex;
}

class _JsClosure {
  _JsClosure(this.params, this.body, this.env);
  final List<String> params;
  final List<_Stmt> body;
  final _JsEnv env;
}

class _JsEnv {
  _JsEnv(this.vars, this.parent);
  final Map<String, dynamic> vars;
  final _JsEnv? parent;

  void define(String name, dynamic val) => vars[name] = val;

  dynamic get(String name) {
    if (vars.containsKey(name)) return vars[name];
    return parent?.get(name);
  }

  dynamic getOrNull(String name) => get(name);

  void set(String name, dynamic val) {
    if (vars.containsKey(name)) {
      vars[name] = val;
      return;
    }
    if (parent != null && parent!._has(name)) {
      parent!.set(name, val);
      return;
    }
    vars[name] = val;
  }

  bool _has(String name) => vars.containsKey(name) || (parent?._has(name) ?? false);
}

class _ReturnSignal {
  const _ReturnSignal(this.value);
  final dynamic value;
}

class _BreakSignal {
  const _BreakSignal();
}

class _ContinueSignal {
  const _ContinueSignal();
}

// -----------------------------------------------------------------------------
// Lightweight JS Lexer & Recursive-Descent Parser for the Pure-Dart Fallback
// -----------------------------------------------------------------------------

enum _TokKind { ident, number, string, template, regex, punct, eof }

class _Tok {
  const _Tok(this.kind, this.value);
  final _TokKind kind;
  final String value;
}

class _JsLexer {
  _JsLexer(this.src);
  final String src;
  int _pos = 0;

  static const Set<String> _regexPrecedingPunct = {
    '(', '[', '{', ',', ';', ':', '=', '!', '?', '&', '|', '+', '-', '*', '/', '%',
    '==', '!=', '===', '!==', '&&', '||', '=>',
  };
  static const Set<String> _regexPrecedingKw = {
    'return', 'case', 'throw', 'in', 'typeof', 'await',
  };

  List<_Tok> tokenize() {
    final out = <_Tok>[];
    final len = src.length;
    while (_pos < len) {
      final c = src[_pos];
      if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
        _pos++;
        continue;
      }
      if (c == '/' && _pos + 1 < len && src[_pos + 1] == '/') {
        _pos += 2;
        while (_pos < len && src[_pos] != '\n') {
          _pos++;
        }
        continue;
      }
      if (c == '/' && _pos + 1 < len && src[_pos + 1] == '*') {
        _pos += 2;
        while (_pos + 1 < len && !(src[_pos] == '*' && src[_pos + 1] == '/')) {
          _pos++;
        }
        _pos = (_pos + 2).clamp(0, len);
        continue;
      }
      if (c == '"' || c == "'") {
        out.add(_Tok(_TokKind.string, _readQuoted(c)));
        continue;
      }
      if (c == '`') {
        out.add(_Tok(_TokKind.template, _readTemplate()));
        continue;
      }
      if (c == '/' && _canStartRegex(out)) {
        out.add(_Tok(_TokKind.regex, _readRegex()));
        continue;
      }
      if (_isDigit(c)) {
        final start = _pos;
        while (_pos < len && (_isDigit(src[_pos]) || src[_pos] == '.')) {
          _pos++;
        }
        out.add(_Tok(_TokKind.number, src.substring(start, _pos)));
        continue;
      }
      if (_isIdentStart(c)) {
        final start = _pos;
        while (_pos < len && _isIdentPart(src[_pos])) {
          _pos++;
        }
        out.add(_Tok(_TokKind.ident, src.substring(start, _pos)));
        continue;
      }
      // 3-char & 2-char punctuators
      if (_pos + 2 < len) {
        final s3 = src.substring(_pos, _pos + 3);
        if (s3 == '===' || s3 == '!==' || s3 == '...') {
          out.add(_Tok(_TokKind.punct, s3));
          _pos += 3;
          continue;
        }
      }
      if (_pos + 1 < len) {
        final s2 = src.substring(_pos, _pos + 2);
        if (const {
          '==', '!=', '<=', '>=', '&&', '||', '??', '?.', '=>',
          '++', '--', '+=', '-=', '*=', '/=',
        }.contains(s2)) {
          out.add(_Tok(_TokKind.punct, s2));
          _pos += 2;
          continue;
        }
      }
      out.add(_Tok(_TokKind.punct, c));
      _pos++;
    }
    out.add(const _Tok(_TokKind.eof, ''));
    return out;
  }

  bool _canStartRegex(List<_Tok> prev) {
    if (prev.isEmpty) return true;
    final last = prev.last;
    if (last.kind == _TokKind.punct) {
      return _regexPrecedingPunct.contains(last.value);
    }
    if (last.kind == _TokKind.ident) {
      return _regexPrecedingKw.contains(last.value);
    }
    return false;
  }

  String _readQuoted(String quote) {
    _pos++;
    final sb = StringBuffer();
    while (_pos < src.length && src[_pos] != quote) {
      if (src[_pos] == '\\' && _pos + 1 < src.length) {
        _pos++;
        final esc = src[_pos++];
        sb.write(switch (esc) {
          'n' => '\n',
          'r' => '\r',
          't' => '\t',
          '\\' => '\\',
          "'" => "'",
          '"' => '"',
          'u' when _pos + 4 <= src.length => String.fromCharCode(
              int.tryParse(src.substring(_pos, _pos += 4), radix: 16) ?? 0,
            ),
          _ => esc,
        });
      } else {
        sb.write(src[_pos++]);
      }
    }
    if (_pos < src.length) _pos++;
    return sb.toString();
  }

  String _readTemplate() {
    _pos++;
    final sb = StringBuffer();
    while (_pos < src.length && src[_pos] != '`') {
      if (src[_pos] == '\\' && _pos + 1 < src.length) {
        _pos++;
        final esc = src[_pos++];
        sb.write(switch (esc) {
          'n' => '\n',
          'r' => '\r',
          't' => '\t',
          '`' => '`',
          '\$' => r'\$',
          _ => esc,
        });
      } else {
        sb.write(src[_pos++]);
      }
    }
    if (_pos < src.length) _pos++;
    return sb.toString();
  }

  String _readRegex() {
    _pos++; // skip opening '/'
    final pat = StringBuffer();
    var inClass = false;
    while (_pos < src.length) {
      final ch = src[_pos++];
      if (ch == '\\' && _pos < src.length) {
        pat.write(ch);
        pat.write(src[_pos++]);
      } else if (ch == '[') {
        inClass = true;
        pat.write(ch);
      } else if (ch == ']') {
        inClass = false;
        pat.write(ch);
      } else if (ch == '/' && !inClass) {
        break;
      } else {
        pat.write(ch);
      }
    }
    final flags = StringBuffer();
    while (_pos < src.length && RegExp(r'[gimsuy]').hasMatch(src[_pos])) {
      flags.write(src[_pos++]);
    }
    return '${pat.toString()}\u0000${flags.toString()}';
  }

  static bool _isDigit(String c) {
    final u = c.codeUnitAt(0);
    return u >= 48 && u <= 57;
  }

  static bool _isIdentStart(String c) {
    final u = c.codeUnitAt(0);
    return (u >= 65 && u <= 90) ||
        (u >= 97 && u <= 122) ||
        u == 95 ||
        u == 36;
  }

  static bool _isIdentPart(String c) => _isIdentStart(c) || _isDigit(c);
}

abstract class _Stmt {}
class _BlockStmt extends _Stmt { _BlockStmt(this.body); final List<_Stmt> body; }
class _VarDecl {
  _VarDecl(this.name, this.init, {this.destructureKeys});
  final String name;
  final _Expr? init;
  final List<(String, String)>? destructureKeys;
}
class _VarDeclStmt extends _Stmt { _VarDeclStmt(this.decls); final List<_VarDecl> decls; }
class _FnDeclStmt extends _Stmt {
  _FnDeclStmt(this.name, this.params, this.body);
  final String name;
  final List<String> params;
  final List<_Stmt> body;
}
class _ExprStmt extends _Stmt { _ExprStmt(this.expr); final _Expr expr; }
class _ReturnStmt extends _Stmt { _ReturnStmt(this.expr); final _Expr? expr; }
class _BreakStmt extends _Stmt {}
class _ContinueStmt extends _Stmt {}
class _IfStmt extends _Stmt {
  _IfStmt(this.cond, this.thenBranch, this.elseBranch);
  final _Expr cond;
  final _Stmt thenBranch;
  final _Stmt? elseBranch;
}
class _WhileStmt extends _Stmt { _WhileStmt(this.cond, this.body); final _Expr cond; final _Stmt body; }
class _ForStmt extends _Stmt {
  _ForStmt(this.init, this.cond, this.update, this.body);
  final _Stmt? init;
  final _Expr? cond;
  final _Expr? update;
  final _Stmt body;
}
class _ForOfStmt extends _Stmt {
  _ForOfStmt(this.varName, this.iterable, this.body, {required this.isForIn});
  final String varName;
  final _Expr iterable;
  final _Stmt body;
  final bool isForIn;
}
class _TryStmt extends _Stmt {
  _TryStmt(this.tryBody, this.catchVar, this.catchBody, this.finallyBody);
  final List<_Stmt> tryBody;
  final String? catchVar;
  final List<_Stmt>? catchBody;
  final List<_Stmt>? finallyBody;
}

abstract class _Expr {}
class _LitExpr extends _Expr { _LitExpr(this.value); final dynamic value; }
class _IdentExpr extends _Expr { _IdentExpr(this.name); final String name; }
class _TemplateExpr extends _Expr { _TemplateExpr(this.parts); final List<_Expr> parts; }
class _SpreadExpr extends _Expr { _SpreadExpr(this.expr); final _Expr expr; }
class _ArrayExpr extends _Expr { _ArrayExpr(this.items); final List<_Expr> items; }
class _ObjEntry {
  _ObjEntry({this.key, this.keyExpr, required this.value, this.computed = false, this.isSpread = false});
  final String? key;
  final _Expr? keyExpr;
  final _Expr value;
  final bool computed;
  final bool isSpread;
}
class _ObjectExpr extends _Expr { _ObjectExpr(this.entries); final List<_ObjEntry> entries; }
class _FnExpr extends _Expr { _FnExpr(this.params, this.body); final List<String> params; final List<_Stmt> body; }
class _AwaitExpr extends _Expr { _AwaitExpr(this.expr); final _Expr expr; }
class _UnaryExpr extends _Expr { _UnaryExpr(this.op, this.expr); final String op; final _Expr expr; }
class _UpdateExpr extends _Expr { _UpdateExpr(this.op, this.target, {required this.prefix}); final String op; final _Expr target; final bool prefix; }
class _BinaryExpr extends _Expr { _BinaryExpr(this.op, this.left, this.right); final String op; final _Expr left; final _Expr right; }
class _AssignExpr extends _Expr { _AssignExpr(this.op, this.target, this.value); final String op; final _Expr target; final _Expr value; }
class _TernaryExpr extends _Expr { _TernaryExpr(this.cond, this.thenExpr, this.elseExpr); final _Expr cond; final _Expr thenExpr; final _Expr elseExpr; }
class _MemberExpr extends _Expr {
  _MemberExpr(this.target, {this.propName, this.propExpr, this.computed = false, this.optional = false});
  final _Expr target;
  final String? propName;
  final _Expr? propExpr;
  final bool computed;
  final bool optional;
}
class _CallExpr extends _Expr { _CallExpr(this.callee, this.args); final _Expr callee; final List<_Expr> args; }
class _NewExpr extends _Expr { _NewExpr(this.callee, this.args); final _Expr callee; final List<_Expr> args; }

class _JsParser {
  _JsParser(this.tokens);
  final List<_Tok> tokens;
  int _pos = 0;

  _Tok get _cur => tokens[_pos];
  _Tok _peek([int offset = 1]) =>
      (_pos + offset < tokens.length) ? tokens[_pos + offset] : tokens.last;
  _Tok _next() => tokens[_pos++];
  bool _matchPunct(String p) {
    if (_cur.kind == _TokKind.punct && _cur.value == p) {
      _pos++;
      return true;
    }
    return false;
  }

  bool _matchKw(String kw) {
    if (_cur.kind == _TokKind.ident && _cur.value == kw) {
      _pos++;
      return true;
    }
    return false;
  }

  List<_Stmt> parseProgram() {
    final out = <_Stmt>[];
    while (_cur.kind != _TokKind.eof) {
      if (_matchPunct(';')) continue;
      out.add(_parseStmt());
    }
    return out;
  }

  _Stmt _parseStmt() {
    if (_cur.kind == _TokKind.punct && _cur.value == '{') {
      return _BlockStmt(_parseBlock());
    }
    if (_cur.kind == _TokKind.ident) {
      switch (_cur.value) {
        case 'const':
        case 'let':
        case 'var':
          return _parseVarDecl();
        case 'async':
          if (_peek().kind == _TokKind.ident && _peek().value == 'function') {
            _next();
            return _parseFnDecl();
          }
          break;
        case 'function':
          return _parseFnDecl();
        case 'return':
          _next();
          if (_cur.kind == _TokKind.eof ||
              (_cur.kind == _TokKind.punct &&
                  (_cur.value == ';' || _cur.value == '}'))) {
            _matchPunct(';');
            return _ReturnStmt(null);
          }
          final e = _parseExpr();
          _matchPunct(';');
          return _ReturnStmt(e);
        case 'break':
          _next();
          _matchPunct(';');
          return _BreakStmt();
        case 'continue':
          _next();
          _matchPunct(';');
          return _ContinueStmt();
        case 'if':
          return _parseIf();
        case 'while':
          return _parseWhile();
        case 'for':
          return _parseFor();
        case 'try':
          return _parseTry();
      }
    }
    final e = _parseExpr();
    _matchPunct(';');
    return _ExprStmt(e);
  }

  List<_Stmt> _parseBlock() {
    _matchPunct('{');
    final body = <_Stmt>[];
    while (_cur.kind != _TokKind.eof &&
        !(_cur.kind == _TokKind.punct && _cur.value == '}')) {
      if (_matchPunct(';')) continue;
      body.add(_parseStmt());
    }
    _matchPunct('}');
    return body;
  }

  _VarDeclStmt _parseVarDecl({bool consumeSemi = true}) {
    _next(); // const / let / var
    final decls = <_VarDecl>[];
    do {
      if (_matchPunct('{')) {
        final pairs = <(String, String)>[];
        while (_cur.kind != _TokKind.eof &&
            !(_cur.kind == _TokKind.punct && _cur.value == '}')) {
          final k = _next().value;
          var alias = k;
          if (_matchPunct(':')) {
            alias = _next().value;
          }
          pairs.add((k, alias));
          _matchPunct(',');
        }
        _matchPunct('}');
        final init = _matchPunct('=') ? _parseAssign() : null;
        decls.add(_VarDecl('', init, destructureKeys: pairs));
      } else {
        final name = _next().value;
        final init = _matchPunct('=') ? _parseAssign() : null;
        decls.add(_VarDecl(name, init));
      }
    } while (_matchPunct(','));
    if (consumeSemi) _matchPunct(';');
    return _VarDeclStmt(decls);
  }

  _FnDeclStmt _parseFnDecl() {
    _next(); // function
    final name = _next().value;
    final params = _parseParamList();
    final body = _parseBlock();
    return _FnDeclStmt(name, params, body);
  }

  List<String> _parseParamList() {
    _matchPunct('(');
    final params = <String>[];
    while (_cur.kind != _TokKind.eof &&
        !(_cur.kind == _TokKind.punct && _cur.value == ')')) {
      _matchPunct('...');
      params.add(_next().value);
      if (_matchPunct('=')) {
        _parseAssign(); // skip default expr in param signature
      }
      _matchPunct(',');
    }
    _matchPunct(')');
    return params;
  }

  _IfStmt _parseIf() {
    _next();
    _matchPunct('(');
    final cond = _parseExpr();
    _matchPunct(')');
    final thenBranch = _parseStmt();
    final elseBranch = _matchKw('else') ? _parseStmt() : null;
    return _IfStmt(cond, thenBranch, elseBranch);
  }

  _WhileStmt _parseWhile() {
    _next();
    _matchPunct('(');
    final cond = _parseExpr();
    _matchPunct(')');
    return _WhileStmt(cond, _parseStmt());
  }

  _Stmt _parseFor() {
    _next();
    _matchPunct('(');
    // Detect `for (const x of iter)` / `for (const k in obj)`
    if ((_cur.value == 'const' || _cur.value == 'let' || _cur.value == 'var') &&
        _peek(1).kind == _TokKind.ident &&
        (_peek(2).value == 'of' || _peek(2).value == 'in')) {
      _next();
      final vName = _next().value;
      final isForIn = _next().value == 'in';
      final iter = _parseExpr();
      _matchPunct(')');
      return _ForOfStmt(vName, iter, _parseStmt(), isForIn: isForIn);
    }
    _Stmt? init;
    if (!_matchPunct(';')) {
      if (_cur.value == 'const' || _cur.value == 'let' || _cur.value == 'var') {
        init = _parseVarDecl(consumeSemi: true);
      } else {
        init = _ExprStmt(_parseExpr());
        _matchPunct(';');
      }
    }
    final cond = _matchPunct(';') ? null : _parseExpr();
    if (cond != null) _matchPunct(';');
    final update = _matchPunct(')') ? null : _parseExpr();
    if (update != null) _matchPunct(')');
    return _ForStmt(init, cond, update, _parseStmt());
  }

  _TryStmt _parseTry() {
    _next();
    final tryBody = _parseBlock();
    String? catchVar;
    List<_Stmt>? catchBody;
    List<_Stmt>? finallyBody;
    if (_matchKw('catch')) {
      if (_matchPunct('(')) {
        catchVar = _next().value;
        _matchPunct(')');
      }
      catchBody = _parseBlock();
    }
    if (_matchKw('finally')) {
      finallyBody = _parseBlock();
    }
    return _TryStmt(tryBody, catchVar, catchBody, finallyBody);
  }

  _Expr _parseExpr() => _parseAssign();

  _Expr _parseAssign() {
    final left = _parseTernary();
    if (_cur.kind == _TokKind.punct &&
        const {'=', '+=', '-=', '*=', '/='}.contains(_cur.value)) {
      final op = _next().value;
      return _AssignExpr(op, left, _parseAssign());
    }
    return left;
  }

  _Expr _parseTernary() {
    final cond = _parseNullish();
    if (_matchPunct('?')) {
      final thenExpr = _parseAssign();
      _matchPunct(':');
      final elseExpr = _parseAssign();
      return _TernaryExpr(cond, thenExpr, elseExpr);
    }
    return cond;
  }

  _Expr _parseNullish() {
    var left = _parseOr();
    while (_matchPunct('??')) {
      left = _BinaryExpr('??', left, _parseOr());
    }
    return left;
  }

  _Expr _parseOr() {
    var left = _parseAnd();
    while (_matchPunct('||')) {
      left = _BinaryExpr('||', left, _parseAnd());
    }
    return left;
  }

  _Expr _parseAnd() {
    var left = _parseEq();
    while (_matchPunct('&&')) {
      left = _BinaryExpr('&&', left, _parseEq());
    }
    return left;
  }

  _Expr _parseEq() {
    var left = _parseRel();
    while (_cur.kind == _TokKind.punct &&
        const {'==', '!=', '===', '!=='}.contains(_cur.value)) {
      final op = _next().value;
      left = _BinaryExpr(op, left, _parseRel());
    }
    return left;
  }

  _Expr _parseRel() {
    var left = _parseAdd();
    while ((_cur.kind == _TokKind.punct &&
            const {'<', '<=', '>', '>='}.contains(_cur.value)) ||
        (_cur.kind == _TokKind.ident && _cur.value == 'in')) {
      final op = _next().value;
      left = _BinaryExpr(op, left, _parseAdd());
    }
    return left;
  }

  _Expr _parseAdd() {
    var left = _parseMul();
    while (_cur.kind == _TokKind.punct &&
        (_cur.value == '+' || _cur.value == '-')) {
      final op = _next().value;
      left = _BinaryExpr(op, left, _parseMul());
    }
    return left;
  }

  _Expr _parseMul() {
    var left = _parseUnary();
    while (_cur.kind == _TokKind.punct &&
        (_cur.value == '*' || _cur.value == '/' || _cur.value == '%')) {
      final op = _next().value;
      left = _BinaryExpr(op, left, _parseUnary());
    }
    return left;
  }

  _Expr _parseUnary() {
    if (_matchKw('await')) return _AwaitExpr(_parseUnary());
    if (_matchKw('typeof')) return _UnaryExpr('typeof', _parseUnary());
    if (_matchKw('delete')) return _UnaryExpr('delete', _parseUnary());
    if (_matchKw('new')) {
      final callee = _parsePrimary();
      final args = _cur.kind == _TokKind.punct && _cur.value == '('
          ? _parseArgList()
          : const <_Expr>[];
      return _NewExpr(callee, args);
    }
    if (_cur.kind == _TokKind.punct &&
        const {'!', '-', '+', '~'}.contains(_cur.value)) {
      final op = _next().value;
      return _UnaryExpr(op, _parseUnary());
    }
    if (_cur.kind == _TokKind.punct &&
        (_cur.value == '++' || _cur.value == '--')) {
      final op = _next().value;
      return _UpdateExpr(op, _parsePostfix(), prefix: true);
    }
    return _parsePostfix();
  }

  _Expr _parsePostfix() {
    var expr = _parsePrimary();
    while (true) {
      if (_matchPunct('.')) {
        expr = _MemberExpr(expr, propName: _next().value);
      } else if (_matchPunct('?.')) {
        if (_matchPunct('[')) {
          final p = _parseExpr();
          _matchPunct(']');
          expr = _MemberExpr(expr, propExpr: p, computed: true, optional: true);
        } else {
          expr = _MemberExpr(expr, propName: _next().value, optional: true);
        }
      } else if (_matchPunct('[')) {
        final p = _parseExpr();
        _matchPunct(']');
        expr = _MemberExpr(expr, propExpr: p, computed: true);
      } else if (_cur.kind == _TokKind.punct && _cur.value == '(') {
        expr = _CallExpr(expr, _parseArgList());
      } else if (_cur.kind == _TokKind.punct &&
          (_cur.value == '++' || _cur.value == '--')) {
        expr = _UpdateExpr(_next().value, expr, prefix: false);
      } else {
        break;
      }
    }
    return expr;
  }

  List<_Expr> _parseArgList() {
    _matchPunct('(');
    final args = <_Expr>[];
    while (_cur.kind != _TokKind.eof &&
        !(_cur.kind == _TokKind.punct && _cur.value == ')')) {
      if (_matchPunct('...')) {
        args.add(_SpreadExpr(_parseAssign()));
      } else {
        args.add(_parseAssign());
      }
      _matchPunct(',');
    }
    _matchPunct(')');
    return args;
  }

  _Expr _parsePrimary() {
    final t = _cur;
    if (t.kind == _TokKind.number) {
      _next();
      return _LitExpr(t.value.contains('.') ? double.parse(t.value) : int.parse(t.value));
    }
    if (t.kind == _TokKind.string) {
      _next();
      return _LitExpr(t.value);
    }
    if (t.kind == _TokKind.regex) {
      _next();
      final idx = t.value.indexOf('\u0000');
      final pat = idx >= 0 ? t.value.substring(0, idx) : t.value;
      final flags = idx >= 0 ? t.value.substring(idx + 1) : '';
      return _LitExpr(_JsRegExp(pat, flags));
    }
    if (t.kind == _TokKind.template) {
      _next();
      return _parseTemplateLiteral(t.value);
    }
    if (t.kind == _TokKind.ident) {
      if (t.value == 'true') { _next(); return _LitExpr(true); }
      if (t.value == 'false') { _next(); return _LitExpr(false); }
      if (t.value == 'null' || t.value == 'undefined') { _next(); return _LitExpr(null); }
      if (t.value == 'async' && _peek().value == 'function') {
        _next();
        return _parseFnExpr();
      }
      if (t.value == 'async' && _peek().value == '(') {
        _next();
        return _parseParenOrArrow(forceArrow: true);
      }
      if (t.value == 'async' && _peek().kind == _TokKind.ident && _peek(2).value == '=>') {
        _next();
        final p = _next().value;
        _next(); // =>
        return _parseArrowBody([p]);
      }
      if (t.value == 'function') return _parseFnExpr();
      // Single-arg arrow `x => ...`
      if (_peek().kind == _TokKind.punct && _peek().value == '=>') {
        final p = _next().value;
        _next();
        return _parseArrowBody([p]);
      }
      _next();
      return _IdentExpr(t.value);
    }
    if (t.kind == _TokKind.punct && t.value == '(') {
      return _parseParenOrArrow();
    }
    if (t.kind == _TokKind.punct && t.value == '[') {
      _next();
      final items = <_Expr>[];
      while (_cur.kind != _TokKind.eof &&
          !(_cur.kind == _TokKind.punct && _cur.value == ']')) {
        if (_matchPunct('...')) {
          items.add(_SpreadExpr(_parseAssign()));
        } else {
          items.add(_parseAssign());
        }
        _matchPunct(',');
      }
      _matchPunct(']');
      return _ArrayExpr(items);
    }
    if (t.kind == _TokKind.punct && t.value == '{') {
      return _parseObjectLiteral();
    }
    _next();
    return _LitExpr(null);
  }

  _Expr _parseFnExpr() {
    _next(); // function
    if (_cur.kind == _TokKind.ident) _next(); // optional name
    final params = _parseParamList();
    final body = _parseBlock();
    return _FnExpr(params, body);
  }

  _Expr _parseParenOrArrow({bool forceArrow = false}) {
    final saved = _pos;
    if (forceArrow || _looksLikeArrowParams()) {
      final params = _parseParamList();
      if (_matchPunct('=>')) {
        return _parseArrowBody(params);
      }
      _pos = saved;
    }
    _matchPunct('(');
    final e = _parseExpr();
    _matchPunct(')');
    return e;
  }

  bool _looksLikeArrowParams() {
    var i = _pos + 1;
    var depth = 1;
    while (i < tokens.length && depth > 0) {
      if (tokens[i].kind == _TokKind.punct) {
        if (tokens[i].value == '(') depth++;
        if (tokens[i].value == ')') depth--;
      }
      i++;
    }
    return i < tokens.length &&
        tokens[i].kind == _TokKind.punct &&
        tokens[i].value == '=>';
  }

  _Expr _parseArrowBody(List<String> params) {
    if (_cur.kind == _TokKind.punct && _cur.value == '{') {
      return _FnExpr(params, _parseBlock());
    }
    final expr = _parseAssign();
    return _FnExpr(params, [_ReturnStmt(expr)]);
  }

  _ObjectExpr _parseObjectLiteral() {
    _next(); // {
    final entries = <_ObjEntry>[];
    while (_cur.kind != _TokKind.eof &&
        !(_cur.kind == _TokKind.punct && _cur.value == '}')) {
      if (_matchPunct('...')) {
        entries.add(_ObjEntry(value: _parseAssign(), isSpread: true));
        _matchPunct(',');
        continue;
      }
      if (_matchPunct('[')) {
        final keyExpr = _parseExpr();
        _matchPunct(']');
        _matchPunct(':');
        entries.add(_ObjEntry(keyExpr: keyExpr, value: _parseAssign(), computed: true));
        _matchPunct(',');
        continue;
      }
      final isAsyncMethod =
          _cur.kind == _TokKind.ident && _cur.value == 'async' && _peek().kind == _TokKind.ident && _peek(2).value == '(';
      if (isAsyncMethod) _next();
      final keyTok = _next();
      final key = keyTok.value;
      if (_cur.kind == _TokKind.punct && _cur.value == '(') {
        // Method shorthand `{ init(ext) { ... } }`
        final params = _parseParamList();
        final body = _parseBlock();
        entries.add(_ObjEntry(key: key, value: _FnExpr(params, body)));
      } else if (_matchPunct(':')) {
        entries.add(_ObjEntry(key: key, value: _parseAssign()));
      } else {
        // Shorthand property `{ init, home }`
        entries.add(_ObjEntry(key: key, value: _IdentExpr(key)));
      }
      _matchPunct(',');
    }
    _matchPunct('}');
    return _ObjectExpr(entries);
  }

  _Expr _parseTemplateLiteral(String raw) {
    final parts = <_Expr>[];
    var i = 0;
    while (i < raw.length) {
      final start = raw.indexOf(r'${', i);
      if (start < 0) {
        parts.add(_LitExpr(raw.substring(i)));
        break;
      }
      if (start > i) {
        parts.add(_LitExpr(raw.substring(i, start)));
      }
      var depth = 1;
      var j = start + 2;
      while (j < raw.length && depth > 0) {
        if (raw[j] == '{') depth++;
        if (raw[j] == '}') depth--;
        j++;
      }
      final exprSrc = raw.substring(start + 2, j - 1);
      final subTokens = _JsLexer(exprSrc).tokenize();
      parts.add(_JsParser(subTokens)._parseExpr());
      i = j;
    }
    if (parts.isEmpty) return _LitExpr('');
    if (parts.length == 1 && parts.first is _LitExpr) return parts.first;
    return _TemplateExpr(parts);
  }
}

import 'dart:convert';
import 'dart:io' show zlib;
import 'dart:typed_data';

import 'gbk_table_data.dart';

/// Pure-Dart smart text decoder supporting UTF-16 (LE/BE BOM), UTF-8 (with
/// optional BOM), and automatic fallback to full GBK / GB2312 / GB18030 2-byte
/// decoding for domestic Chinese M3U / TXT live playlists, TVBox files, and
/// external subtitle files.
abstract final class CupoTextDecoder {
  static const int _entryCount = (0xFE - 0x81 + 1) * 190; // 126 * 190 = 23,940
  static Uint16List? _cachedTable;

  static Uint16List _loadGbkTable() {
    final existing = _cachedTable;
    if (existing != null) return existing;

    final raw = zlib.decode(base64Decode(kGbkPlanarZlibBase64));
    final table = Uint16List(_entryCount);
    if (raw.length >= _entryCount * 2) {
      for (var i = 0; i < _entryCount; i++) {
        table[i] = (raw[i] << 8) | raw[_entryCount + i];
      }
    }
    _cachedTable = table;
    return table;
  }

  /// Decodes [bytes] cleanly:
  /// 1. Detects UTF-16 LE BOM (`FF FE`) and UTF-16 BE BOM (`FE FF`).
  /// 2. Strips UTF-8 BOM (`EF BB BF`) if present.
  /// 3. Attempts strict UTF-8 decoding first (`allowMalformed: false`).
  /// 4. On `FormatException`, decodes using the full GBK / GB2312 / GB18030
  ///    lookup table so Chinese channel & subtitle text never turns into ``.
  static String decodeBytes(List<int> bytes) {
    if (bytes.isEmpty) return '';

    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      return _decodeUtf16(bytes, offset: 2, littleEndian: true);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      return _decodeUtf16(bytes, offset: 2, littleEndian: false);
    }

    var slice = bytes;
    if (slice.length >= 3 &&
        slice[0] == 0xEF &&
        slice[1] == 0xBB &&
        slice[2] == 0xBF) {
      slice = slice.sublist(3);
    }

    try {
      return utf8.decode(slice, allowMalformed: false);
    } on FormatException {
      return decodeGbk(slice);
    }
  }

  static String _decodeUtf16(
    List<int> bytes, {
    required int offset,
    required bool littleEndian,
  }) {
    final available = bytes.length - offset;
    if (available < 2) return '';
    final unitCount = available ~/ 2;
    final units = Uint16List(unitCount);
    for (var i = 0; i < unitCount; i++) {
      final b0 = bytes[offset + i * 2] & 0xFF;
      final b1 = bytes[offset + i * 2 + 1] & 0xFF;
      units[i] = littleEndian ? (b0 | (b1 << 8)) : ((b0 << 8) | b1);
    }

    // Sanitize unpaired surrogates while preserving valid UTF-16 surrogate pairs.
    final sb = StringBuffer();
    for (var i = 0; i < units.length; i++) {
      final u = units[i];
      if (u >= 0xD800 && u <= 0xDBFF) {
        if (i + 1 < units.length) {
          final low = units[i + 1];
          if (low >= 0xDC00 && low <= 0xDFFF) {
            final codePoint =
                0x10000 + ((u - 0xD800) << 10) + (low - 0xDC00);
            sb.writeCharCode(codePoint);
            i++;
            continue;
          }
        }
        sb.writeCharCode(0xFFFD);
      } else if (u >= 0xDC00 && u <= 0xDFFF) {
        sb.writeCharCode(0xFFFD);
      } else {
        sb.writeCharCode(u);
      }
    }
    return sb.toString();
  }

  /// Explicitly decodes GBK / GB2312 / GB18030 byte streams into UTF-16 Dart
  /// [String] without throwing on malformed trailing bytes.
  static String decodeGbk(List<int> bytes) {
    if (bytes.isEmpty) return '';
    final table = _loadGbkTable();
    final sb = StringBuffer();
    final len = bytes.length;
    var i = 0;

    while (i < len) {
      final b1 = bytes[i] & 0xFF;
      if (b1 < 0x80) {
        sb.writeCharCode(b1);
        i++;
        continue;
      }

      if (b1 == 0x80) {
        sb.writeCharCode(0x20AC); // Euro sign in CP936/GBK
        i++;
        continue;
      }

      if (b1 >= 0x81 && b1 <= 0xFE && i + 1 < len) {
        final b2 = bytes[i + 1] & 0xFF;
        // Standard GBK / GB2312 2-byte sequence: 0x40..0x7E or 0x80..0xFE
        if ((b2 >= 0x40 && b2 <= 0x7E) || (b2 >= 0x80 && b2 <= 0xFE)) {
          final trailOffset = b2 < 0x7F ? (b2 - 0x40) : (b2 - 0x41);
          final idx = (b1 - 0x81) * 190 + trailOffset;
          if (idx >= 0 && idx < table.length) {
            final cp = table[idx];
            sb.writeCharCode(cp != 0 ? cp : 0xFFFD);
          } else {
            sb.writeCharCode(0xFFFD);
          }
          i += 2;
          continue;
        }
        // GB18030 4-byte sequence (0x81..0xFE, 0x30..0x39, 0x81..0xFE, 0x30..0x39)
        if (b2 >= 0x30 && b2 <= 0x39 && i + 3 < len) {
          final b3 = bytes[i + 2] & 0xFF;
          final b4 = bytes[i + 3] & 0xFF;
          if (b3 >= 0x81 && b3 <= 0xFE && b4 >= 0x30 && b4 <= 0x39) {
            sb.writeCharCode(0xFFFD);
            i += 4;
            continue;
          }
        }
      }

      sb.writeCharCode(0xFFFD);
      i++;
    }

    return sb.toString();
  }
}

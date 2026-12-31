import 'dart:math';
import 'dart:typed_data';

/// Detected container format and optional camouflage prefix offset.
class DetectedMediaContainer {
  const DetectedMediaContainer({
    required this.headerOffset,
    required this.contentType,
  });

  /// Byte offset where the real video container begins (0 for normal files,
  /// e.g. 8 for 8-byte PNG-camouflaged Matroska/MP4 cloud-drive files).
  final int headerOffset;

  /// Canonical MIME type for the detected container (`video/x-matroska`, etc.).
  final String? contentType;
}

abstract final class StreamMediaProbe {
  static const Set<String> knownMp4Brands = {
    'isom',
    'iso2',
    'iso3',
    'iso4',
    'iso5',
    'iso6',
    'mp41',
    'mp42',
    'avc1',
    'hev1',
    'hvc1',
    'M4V ',
    'M4A ',
    'qt  ',
    'MSNV',
    'dash',
    '3gp4',
    '3gp5',
    'f4v ',
    'dby1',
  };

  // The detector searches up to 4096 bytes for the first TS sync byte.
  static const tsProbeBytes = 4096 + 188 * 5;

  static ({Uint8List bytes, int strippedBytes}) stripCamouflageTsSegment(
    Uint8List bytes,
  ) {
    final detected = detectCamouflageHeader(
      bytes.length > tsProbeBytes
          ? Uint8List.sublistView(bytes, 0, tsProbeBytes)
          : bytes,
    );
    final offset = detected.headerOffset;
    final fifthSync = offset + 188 * 4;
    if (offset <= 0 ||
        detected.contentType != 'video/mp2t' ||
        bytes.length < fifthSync ||
        (bytes.length > fifthSync && bytes[fifthSync] != 0x47)) {
      return (bytes: bytes, strippedBytes: 0);
    }
    return (bytes: Uint8List.sublistView(bytes, offset), strippedBytes: offset);
  }

  /// Detects whether [bytes] already starts with a valid video container or has
  /// a cloud-drive anti-censorship camouflage prefix (such as an 8-byte PNG
  /// header `\x89PNG\r\n\x1a\n` or small fake image) before the real MKV/MP4/
  /// FLV/AVI/TS stream.
  static DetectedMediaContainer detectCamouflageHeader(Uint8List bytes) {
    if (bytes.length < 12) {
      return const DetectedMediaContainer(headerOffset: 0, contentType: null);
    }

    // 1. If byte 0 already matches a valid video container, never strip anything.
    final directType = _matchDirectVideoMagicAtZero(bytes);
    if (directType != null) {
      return DetectedMediaContainer(headerOffset: 0, contentType: directType);
    }

    // 2. Scan for a strict double-verified container header inside the prefix.
    final limit = bytes.length - 12;
    for (var i = 1; i <= limit; i++) {
      // Matroska / WebM EBML header (`1A 45 DF A3`) + DocType (`matroska` / `webm`)
      if (bytes[i] == 0x1A &&
          bytes[i + 1] == 0x45 &&
          bytes[i + 2] == 0xDF &&
          bytes[i + 3] == 0xA3) {
        final docType = _matchEbmlDocType(bytes, i);
        if (docType != null) {
          return DetectedMediaContainer(headerOffset: i, contentType: docType);
        }
      }

      // MP4 / MOV ISO BMFF `ftyp` box: `[4B size][ftyp][4B major_brand]`
      if (i + 12 <= bytes.length &&
          bytes[i + 4] == 0x66 && // f
          bytes[i + 5] == 0x74 && // t
          bytes[i + 6] == 0x79 && // y
          bytes[i + 7] == 0x70) {
        // p
        final boxSize =
            (bytes[i] << 24) |
            (bytes[i + 1] << 16) |
            (bytes[i + 2] << 8) |
            bytes[i + 3];
        if (boxSize >= 16 && boxSize <= 256 && boxSize % 4 == 0) {
          final brand = String.fromCharCodes(bytes.sublist(i + 8, i + 12));
          if (knownMp4Brands.contains(brand)) {
            return DetectedMediaContainer(
              headerOffset: i,
              contentType: 'video/mp4',
            );
          }
        }
      }

      // FLV (`FLV\x01`, valid type flags, 9-byte header length)
      if (i + 9 <= bytes.length &&
          bytes[i] == 0x46 &&
          bytes[i + 1] == 0x4C &&
          bytes[i + 2] == 0x56 &&
          bytes[i + 3] == 0x01 &&
          (bytes[i + 4] & 0xFA) == 0 &&
          bytes[i + 5] == 0 &&
          bytes[i + 6] == 0 &&
          bytes[i + 7] == 0 &&
          bytes[i + 8] == 9) {
        return DetectedMediaContainer(
          headerOffset: i,
          contentType: 'video/x-flv',
        );
      }

      // AVI (`RIFF....AVI `)
      if (i + 12 <= bytes.length &&
          bytes[i] == 0x52 &&
          bytes[i + 1] == 0x49 &&
          bytes[i + 2] == 0x46 &&
          bytes[i + 3] == 0x46 &&
          bytes[i + 8] == 0x41 &&
          bytes[i + 9] == 0x56 &&
          bytes[i + 10] == 0x49 &&
          bytes[i + 11] == 0x20) {
        return DetectedMediaContainer(
          headerOffset: i,
          contentType: 'video/x-msvideo',
        );
      }
    }

    // MPEG-TS: 4 consecutive 188-byte sync packets (`0x47`)
    if (bytes.length >= 188 * 4) {
      final tsLimit = min(bytes.length - 188 * 4, 4096);
      for (var i = 1; i <= tsLimit; i++) {
        if (bytes[i] == 0x47 &&
            bytes[i + 188] == 0x47 &&
            bytes[i + 376] == 0x47 &&
            bytes[i + 564] == 0x47) {
          return DetectedMediaContainer(
            headerOffset: i,
            contentType: 'video/mp2t',
          );
        }
      }
    }

    return const DetectedMediaContainer(headerOffset: 0, contentType: null);
  }

  static String? _matchDirectVideoMagicAtZero(Uint8List b) {
    // Matroska / WebM
    if (b[0] == 0x1A && b[1] == 0x45 && b[2] == 0xDF && b[3] == 0xA3) {
      return _matchEbmlDocType(b, 0) ?? 'video/x-matroska';
    }
    // MP4 / MOV (`ftyp`)
    if (b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70) {
      final size = (b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3];
      if ((size >= 8 && size <= 4096) || size == 1) {
        return 'video/mp4';
      }
    }
    // FLV
    if (b[0] == 0x46 && b[1] == 0x4C && b[2] == 0x56 && b[3] == 0x01) {
      return 'video/x-flv';
    }
    // AVI (`RIFF....AVI `)
    if (b[0] == 0x52 &&
        b[1] == 0x49 &&
        b[2] == 0x46 &&
        b[3] == 0x46 &&
        b[8] == 0x41 &&
        b[9] == 0x56 &&
        b[10] == 0x49 &&
        b[11] == 0x20) {
      return 'video/x-msvideo';
    }
    // MPEG-PS (`00 00 01 BA`)
    if (b[0] == 0x00 && b[1] == 0x00 && b[2] == 0x01 && b[3] == 0xBA) {
      return 'video/mpeg';
    }
    // Ogg (`OggS`)
    if (b[0] == 0x4F && b[1] == 0x67 && b[2] == 0x67 && b[3] == 0x53) {
      return 'video/ogg';
    }
    // ASF / WMV
    if (b[0] == 0x30 &&
        b[1] == 0x26 &&
        b[2] == 0xB2 &&
        b[3] == 0x75 &&
        b[4] == 0x8E &&
        b[5] == 0x66 &&
        b[6] == 0xCF &&
        b[7] == 0x11) {
      return 'video/x-ms-asf';
    }
    // MPEG-TS (188-byte) or M2TS (192-byte)
    if (b.length >= 377 && b[0] == 0x47 && b[188] == 0x47 && b[376] == 0x47) {
      return 'video/mp2t';
    }
    if (b.length >= 389 && b[4] == 0x47 && b[196] == 0x47 && b[388] == 0x47) {
      return 'video/mp2t';
    }
    return null;
  }

  /// Scans an MP4 / MOV (`dvcC` / `dvvC` / `dvh1` / `dvhe`) or Matroska
  /// (`BlockAddIDExtraData` `0x41 0xED`) header chunk for Dolby Vision
  /// configuration records (`dv_version_major == 1 && dv_version_minor == 0`)
  /// and returns the detected Dolby Vision profile (e.g. `5`, `7`, `8`).
  static int? detectDoviProfileFromBytes(Uint8List bytes) {
    final result = scanDovi(bytes);
    return result.profile ?? result.hint;
  }

  // A dvh1/dvhe sample entry is only a hint. A later dvcC/dvvC can identify P8.
  static ({int? profile, int? hint}) scanDovi(Uint8List bytes) {
    int? codecEntryFallback;

    // 1. Scan ISO BMFF `dvcC` / `dvvC` boxes and `dvh1` / `dvhe` sample entries.
    final boxLimit = bytes.length - 8;
    for (var i = 0; i <= boxLimit; i++) {
      final b4 = bytes[i + 4];
      final b5 = bytes[i + 5];
      final b6 = bytes[i + 6];
      final b7 = bytes[i + 7];

      // `dvcC` (0x64 76 63 43) or `dvvC` (0x64 76 76 43)
      if (b4 == 0x64 &&
          b5 == 0x76 &&
          (b6 == 0x63 || b6 == 0x76) &&
          b7 == 0x43) {
        final boxSize =
            (bytes[i] << 24) |
            (bytes[i + 1] << 16) |
            (bytes[i + 2] << 8) |
            bytes[i + 3];
        final payload = i + 8;
        if (boxSize >= 12 &&
            boxSize <= 64 &&
            payload + 4 <= bytes.length &&
            bytes[payload] == 1 &&
            bytes[payload + 1] == 0) {
          final profile = (bytes[payload + 2] >> 1) & 0x7F;
          if (profile >= 4 && profile <= 20) {
            return (profile: profile, hint: null);
          }
        }
      }

      // `dvh1` (0x64 76 68 31) or `dvhe` (0x64 76 68 65) sample entry fallback
      if (codecEntryFallback == null &&
          b4 == 0x64 &&
          b5 == 0x76 &&
          b6 == 0x68 &&
          (b7 == 0x31 || b7 == 0x65)) {
        final boxSize =
            (bytes[i] << 24) |
            (bytes[i + 1] << 16) |
            (bytes[i + 2] << 8) |
            bytes[i + 3];
        if (boxSize >= 86 && boxSize <= 2048) {
          codecEntryFallback = 5;
        }
      }

      // 2. Matroska BlockAddIDExtraData (`0x41 0xED`) holding DOVIDecoderConfigurationRecord
      if (bytes[i] == 0x41 && bytes[i + 1] == 0xED) {
        final vint = bytes[i + 2];
        if (vint >= 0x85 &&
            vint <= 0xa4 &&
            bytes[i + 3] == 1 &&
            bytes[i + 4] == 0) {
          final profile = bytes[i + 5] >> 1;
          if (profile >= 4 && profile <= 20) {
            return (profile: profile, hint: null);
          }
        }
      }
    }

    return (profile: null, hint: codecEntryFallback);
  }

  /// Identifies normalized container family (`'mp4'` or `'mkv'`) from the
  /// first 16 net stream bytes (after stripping any camouflage prefix).
  static String? detectContainerFromNetBytes(Uint8List netBytes) {
    if (netBytes.length >= 8 &&
        netBytes[4] == 0x66 && // f
        netBytes[5] == 0x74 && // t
        netBytes[6] == 0x79 && // y
        netBytes[7] == 0x70) {
      // p
      return 'mp4';
    }
    if (netBytes.length >= 4 &&
        netBytes[0] == 0x1A &&
        netBytes[1] == 0x45 &&
        netBytes[2] == 0xDF &&
        netBytes[3] == 0xA3) {
      return 'mkv';
    }
    return null;
  }

  static String? _matchEbmlDocType(Uint8List bytes, int start) {
    final scanEnd = min(bytes.length, start + 80);
    if (scanEnd - start < 12) return null;
    final snippet = String.fromCharCodes(
      bytes
          .sublist(start + 4, scanEnd)
          .map((c) => (c >= 32 && c < 127) ? c : 0),
    ).toLowerCase();
    if (snippet.contains('matroska')) return 'video/x-matroska';
    if (snippet.contains('webm')) return 'video/webm';
    return null;
  }
}

// Inspect metadata windows, not every video frame. Adjacent ranges may
// arrive in either order, so retain just the unmatched record edges.
class DoviStreamProbe {
  int? _confirmed, _hint;
  int? get profile => _confirmed ?? _hint;
  int scanned = 0;
  int _head = 0;
  int? _payloadStart, _payloadEnd;
  int _nextBox = 0;
  int? _moovStart, _moovEnd;
  final _left = <int, Uint8List>{}, _right = <int, Uint8List>{};

  void _scan(Uint8List data) {
    scanned += data.length;
    final result = StreamMediaProbe.scanDovi(data);
    _confirmed = result.profile;
    _hint ??= result.hint;
  }

  void inspect(int start, Uint8List data, int total, String? container) {
    if (_confirmed != null || data.isEmpty) return;
    final end = start + data.length;
    if (end <= _head) return;
    if (start < _head) {
      data = Uint8List.sublistView(data, _head - start);
      start = _head;
    }
    if (start == 0) _head = end;
    // ISO BMFF top-level sizes identify the end of mdat, even for a
    // trailing moov far larger than the normal tail window.
    if (container == 'mp4' && _nextBox >= start && _nextBox < end) {
      final view = ByteData.sublistView(data);
      while (_nextBox + 8 <= end) {
        final i = _nextBox - start;
        var size = view.getUint32(i);
        final type = view.getUint32(i + 4);
        if (size == 1 && i + 16 <= data.length) size = view.getUint64(i + 8);
        if (size == 0) size = total - _nextBox;
        if (size < 8 || size > total - _nextBox) break;
        if (type == 0x6d646174) {
          // mdat
          _payloadStart = _nextBox;
          _payloadEnd = _nextBox + size;
        } else if (type == 0x6d6f6f76) {
          // moov
          _moovStart = _nextBox;
          _moovEnd = _nextBox + size;
        }
        _nextBox += size;
      }
    }
    if (container == 'mkv' &&
        _payloadStart == null &&
        start < 2 * 1024 * 1024) {
      // Tracks precede the first Matroska Cluster (1F 43 B6 75).
      final limit = min(data.length, 2 * 1024 * 1024 - start);
      for (var i = 0; i + 4 <= limit; i++) {
        if (data[i] == 0x1f &&
            data[i + 1] == 0x43 &&
            data[i + 2] == 0xb6 &&
            data[i + 3] == 0x75) {
          // SeekHead lists the Cluster ID as a four-byte SeekID (53 AB 84).
          if (i >= 3 &&
              data[i - 3] == 0x53 &&
              data[i - 2] == 0xab &&
              data[i - 1] == 0x84) {
            continue;
          }
          _payloadStart = start + i;
          _payloadEnd = total;
          break;
        }
      }
    }
    final headLimit = container == 'mkv' ? 2 * 1024 * 1024 : 512 * 1024;
    final tail = container == 'mkv' ? total : max(0, total - 512 * 1024);
    var payloadStart = min(_payloadStart ?? headLimit, headLimit);
    var payloadEnd = _payloadEnd ?? tail;
    if (_moovStart != null) {
      if (_moovStart! < (_payloadStart ?? total)) {
        payloadStart = _moovEnd!;
      } else {
        payloadEnd = _moovStart!;
      }
    }
    if (start >= payloadStart && end <= payloadEnd) return;
    if (start < payloadStart) {
      _window(
        start,
        Uint8List.sublistView(data, 0, min(data.length, payloadStart - start)),
      );
    }
    final from = max(start, max(payloadStart, payloadEnd));
    if (from < end && _confirmed == null) {
      _window(from, Uint8List.sublistView(data, from - start));
    }
  }

  void _window(int start, Uint8List bytes) {
    final end = start + bytes.length;
    _scan(bytes);
    if (_confirmed != null) return;
    final prefix = _right.remove(start);
    final suffix = _left.remove(end);
    final count = min(15, bytes.length);
    if (prefix != null) {
      _scan(Uint8List.fromList([...prefix, ...bytes.take(count)]));
    } else if (start != 0) {
      _left[start] = bytes.sublist(0, count);
    }
    if (_confirmed != null) return;
    if (suffix != null) {
      _scan(
        Uint8List.fromList([...bytes.skip(bytes.length - count), ...suffix]),
      );
    } else {
      _right[end] = bytes.sublist(bytes.length - count);
    }
    // Bound sparse seeks independently of file length.
    if (_left.length > 64) _left.remove(_left.keys.first);
    if (_right.length > 64) _right.remove(_right.keys.first);
  }
}

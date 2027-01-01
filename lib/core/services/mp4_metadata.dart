import 'dart:io';
import 'dart:typed_data';

Future<Duration> movieDuration(File file) async =>
    (await movieHeader(file)).duration;

/// Read only the movie header, even if it follows gigabytes of media data.
/// Some QuickTime clips have no ftyp box. Unknown durations can still be
/// transcoded and the upload queue always checks the actual output size.
Future<({Duration duration, int? created})> movieHeader(File file) async {
  const unknown = (duration: Duration.zero, created: null);
  try {
    final raf = await file.open();
    try {
      final top = await _boxes(raf, 0, await raf.length());
      final moov = top.firstWhere((b) => b.type == 'moov');
      final children = await _boxes(raf, moov.body, moov.end);
      final mvhd = children.firstWhere((b) => b.type == 'mvhd');
      if (mvhd.end - mvhd.body < 20) return unknown;
      await raf.setPosition(mvhd.body);
      final data = ByteData.sublistView(await raf.read(32));
      if (data.lengthInBytes < 20) return unknown;
      final version = data.getUint8(0);
      if (version > 1 ||
          (version == 1 &&
              (mvhd.end - mvhd.body < 32 || data.lengthInBytes < 32))) {
        return unknown;
      }
      // ISO BMFF creation time counts seconds since 1904-01-01 UTC.
      // Ignore unset, all-ones and out-of-range values for local sorting.
      final raw = version == 1 ? data.getUint64(4) : data.getUint32(4);
      const unixEpoch = 2082844800;
      const year10000 = unixEpoch + 253402300800;
      final created =
          raw > unixEpoch &&
                  raw < year10000 &&
                  !(version == 0 && raw == 0xffffffff)
              ? raw - unixEpoch
              : null;
      final scale = data.getUint32(version == 1 ? 20 : 12);
      final ticks = version == 1 ? data.getUint64(24) : data.getUint32(16);
      if (scale == 0 || ticks <= 0 || (version == 0 && ticks == 0xffffffff)) {
        return (duration: Duration.zero, created: created);
      }
      return (
        duration: Duration(milliseconds: (ticks / scale * 1000).round()),
        created: created,
      );
    } finally {
      await raf.close();
    }
  } on Exception {
    return unknown;
  } on StateError {
    return unknown; // Missing moov or mvhd.
  }
}

/// Erase location and camera metadata in moov/udta and moov/meta. Keeping
/// the box sizes preserves chunk offsets. Renaming alone would leave the
/// original GPS coordinates readable in the public file.
Future<int> stripMp4Metadata(File file) async {
  // append: read and write without truncating; every op sets its position.
  final raf = await file.open(mode: FileMode.append);
  try {
    final top = await _boxes(raf, 0, await raf.length());
    if (top.isEmpty || top.first.type != 'ftyp') {
      throw const FormatException('not an MP4: no ftyp box');
    }
    final moov = top.where((b) => b.type == 'moov').toList();
    if (moov.length != 1) {
      throw FormatException('${moov.length} moov boxes');
    }
    var renamed = 0;
    for (final box in await _boxes(raf, moov.single.body, moov.single.end)) {
      if (box.type != 'udta' && box.type != 'meta') continue;
      await raf.setPosition(box.start + 4);
      await raf.writeFrom('free'.codeUnits);
      await raf.setPosition(box.body);
      var remaining = box.end - box.body;
      final zeros = Uint8List(remaining.clamp(0, 65536));
      while (remaining > 0) {
        final count = remaining.clamp(0, zeros.length);
        await raf.writeFrom(zeros, 0, count);
        remaining -= count;
      }
      renamed++;
    }
    return renamed;
  } finally {
    await raf.close();
  }
}

class _Box {
  final String type;
  final int start;

  /// Where the contents begin: 8 bytes in, or 16 after a 64-bit size.
  final int body;
  final int end;
  const _Box(this.type, this.start, this.body, this.end);
}

/// The boxes laid end to end in `[start, end)`: a 32-bit size and a
/// four-character type each, with a 64-bit size following when the 32-bit one
/// is 1, and "to the end" when it is 0.
Future<List<_Box>> _boxes(RandomAccessFile raf, int start, int end) async {
  final boxes = <_Box>[];
  var at = start;
  while (at < end) {
    await raf.setPosition(at);
    final header = await raf.read(16);
    if (header.length < 8) throw const FormatException('truncated box');
    final data = ByteData.sublistView(header);
    var size = data.getUint32(0);
    var body = at + 8;
    if (size == 1) {
      if (header.length < 16) throw const FormatException('truncated box');
      size = data.getUint64(8);
      body = at + 16;
    } else if (size == 0) {
      size = end - at;
    }
    // Subtractions only: `at + size` can wrap for a 64-bit size near 2^63.
    if (size < body - at || size > end - at) {
      throw const FormatException('box size out of range');
    }
    boxes.add(_Box(String.fromCharCodes(header, 4, 8), at, body, at + size));
    at += size;
  }
  return boxes;
}

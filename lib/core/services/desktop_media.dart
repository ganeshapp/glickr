import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/widgets.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:photo_manager/photo_manager.dart';
import 'package:photo_manager_image_provider/photo_manager_image_provider.dart';

import '../platform.dart';
import 'desktop_video.dart';
import 'mp4_metadata.dart';

// Both entry points use the same extension list. HEIC needs macOS's sips.
const _videoExtensions = {'.mp4', '.mov', '.m4v'};
bool _isMovie(String path) {
  final ext = p.extension(path).toLowerCase();
  return _videoExtensions.contains(ext) ||
      (!isDesktop && const {'.webm', '.mkv', '.3gp', '.3g2'}.contains(ext));
}

Set<String> get mediaExtensions => {
  '.jpg',
  '.jpeg',
  '.png',
  '.webp',
  if (isMacOS) ...['.heic', '.heif'],
  ..._videoExtensions,
};

String get mediaFormats =>
    'JPEG, PNG, WebP${isMacOS ? ', HEIC' : ''}, MP4, MOV or M4V';

bool _isHeic(String path) {
  final ext = p.extension(path).toLowerCase();
  return ext == '.heic' || ext == '.heif';
}

/// Desktop queue entries persist only the path, so infer the type again
/// when staging a resumed upload. Never pass a file id to photo_manager.
AssetEntity fileAsset(String path, {int duration = 0, int? createDateSecond}) =>
    AssetEntity(
      id: path,
      typeInt: _isMovie(path) ? AssetType.video.index : AssetType.image.index,
      width: 0,
      height: 0,
      duration: duration,
      createDateSecond: createDateSecond,
    );

Future<AssetEntity> readFileAsset(String path) async {
  final file = File(path);
  int? date;
  var duration = 0;
  if (_isMovie(path)) {
    final header = await movieHeader(file);
    duration = (header.duration.inMilliseconds / 1000).ceil();
    date = header.created;
  } else if (const {
    '.jpg',
    '.jpeg',
  }.contains(p.extension(path).toLowerCase())) {
    date = await _jpegCaptureTime(file);
  }
  // An Android share is a fresh copy: its modification date would just
  // record when the user shared it. Only use this fallback on desktop.
  if (date == null && isDesktop) {
    final stat = await file.stat();
    if (stat.type == FileSystemEntityType.file) {
      final seconds = stat.modified.millisecondsSinceEpoch ~/ 1000;
      if (seconds > 0) date = seconds;
    }
  }
  return fileAsset(path, duration: duration, createDateSecond: date);
}

Future<int?> _jpegCaptureTime(File file) async {
  try {
    final source = await file.open();
    try {
      // APP1 fits in 64 KiB. Allow room for preceding segments, without
      // reading a whole camera original or decoding its pixels.
      final exif = img.decodeJpgExif(await source.read(128 * 1024));
      if (exif == null) return null;
      final tags = exif.exifIfd;
      for (final kind in ['Original', 'Digitized']) {
        final timestamp = tags['DateTime$kind']?.toString();
        if (timestamp == null) continue;
        final seconds = _exifSeconds(
          timestamp,
          tags['OffsetTime$kind']?.toString(),
        );
        if (seconds != null) return seconds;
      }
    } finally {
      await source.close();
    }
  } catch (_) {
    // Broken or missing EXIF must not prevent selecting the photo.
  }
  return null;
}

int? _exifSeconds(String value, String? offset) {
  final parts = RegExp(
    r'^(\d{4}):(\d\d):(\d\d) (\d\d):(\d\d):(\d\d)$',
  ).firstMatch(value.trim());
  if (parts == null) return null;
  final [year, month, day, hour, minute, second] = [
    for (var i = 1; i <= 6; i++) int.parse(parts[i]!),
  ];
  final utc = DateTime.utc(year, month, day, hour, minute, second);
  // DateTime normalizes invalid dates such as 31 February.
  if (month != utc.month ||
      day != utc.day ||
      hour != utc.hour ||
      minute != utc.minute ||
      second != utc.second) {
    return null;
  }
  final zone = RegExp(
    r'^([+-])(0\d|1[0-4]):([0-5]\d)$',
  ).firstMatch(offset?.trim() ?? '');
  final DateTime time;
  if (zone == null) {
    time = DateTime(year, month, day, hour, minute, second);
  } else {
    final minutes = 60 * int.parse(zone[2]!) + int.parse(zone[3]!);
    time = utc.subtract(Duration(minutes: zone[1] == '-' ? -minutes : minutes));
  }
  final seconds = time.millisecondsSinceEpoch ~/ 1000;
  return seconds > 0 ? seconds : null;
}

ImageProvider assetThumbnail(AssetEntity asset, int size) {
  if (isDesktop || p.isAbsolute(asset.id)) {
    if (asset.type == AssetType.video) return DesktopVideoPoster(asset.id);
    return ResizeImage(FileImage(File(asset.id)), width: size);
  }
  return AssetEntityImageProvider(
    asset,
    isOriginal: false,
    thumbnailSize: ThumbnailSize.square(size),
  );
}

Future<File?> assetSourceFile(AssetEntity asset) async =>
    isDesktop || p.isAbsolute(asset.id)
        ? File(asset.id)
        : await asset.originFile;

/// Desktop originals and Android shares are files. Android gallery IDs are
/// MediaStore references. Decode only the header to size a shared photograph.
Future<AssetEntity?> resolveMediaAsset(String id) async {
  if (!isDesktop && !p.isAbsolute(id)) return AssetEntity.fromId(id);
  final file = File(id);
  if (!await file.exists()) return null;
  final asset = await readFileAsset(id);
  if (isDesktop || asset.type == AssetType.video) return asset;
  final buffer = await ui.ImmutableBuffer.fromFilePath(id);
  try {
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    try {
      return asset.copyWith(width: descriptor.width, height: descriptor.height);
    } finally {
      descriptor.dispose();
    }
  } finally {
    buffer.dispose();
  }
}

/// Accept regular media files in drop order, once each.
Future<List<AssetEntity>> droppedMediaAssets(Iterable<String> paths) async {
  final accepted = <AssetEntity>[];
  final seen = <String>{};
  for (final path in paths) {
    final normalized = p.normalize(p.absolute(path));
    if (!seen.add(normalized) ||
        !mediaExtensions.contains(p.extension(normalized).toLowerCase())) {
      continue;
    }
    if (await FileSystemEntity.type(normalized) == FileSystemEntityType.file) {
      accepted.add(await readFileAsset(normalized));
    }
  }
  return accepted;
}

/// The desktop "gallery": the media in a folder the user picks, by file name.
/// Null when the dialog is cancelled.
Future<List<AssetEntity>?> pickMediaFolder() async {
  final dir = await FileSelectorPlatform.instance.getDirectoryPathWithOptions(
    const FileDialogOptions(confirmButtonText: 'Use folder'),
  );
  if (dir == null) return null;
  final paths = [
    for (final f in Directory(dir).listSync().whereType<File>())
      if (mediaExtensions.contains(p.extension(f.path).toLowerCase())) f.path,
  ]..sort();
  return [for (final path in paths) await readFileAsset(path)];
}

/// JPEG at [target], long edge capped at [maxEdge] (never upscaled), EXIF
/// rotation applied and every other EXIF field (GPS) dropped. Pure Dart on a
/// background isolate: ~1 s per 12 MP photo on an M2; three run in parallel.
Future<File> encodeJpeg(
  String source,
  String target, {
  required int maxEdge,
  required int quality,
}) async {
  if (!_isHeic(source)) return _encodeJpeg(source, target, maxEdge, quality);
  if (!isMacOS) {
    throw const FormatException(
      'HEIC photos cannot be converted here - export them as JPEG first',
    );
  }
  // sips keeps the EXIF orientation tag and leaves the pixels unrotated, so
  // the decoder below applies it exactly once. The intermediate sits next
  // to the target, in the staging directory, not in /tmp.
  final jpeg = '$target.heic.jpg';
  final sips = await Process.run('sips', [
    '-s', 'format', 'jpeg', source, '--out', jpeg, //
  ]);
  if (sips.exitCode != 0) {
    // Several lines of stderr; the first is the reason.
    final reason = '${sips.stderr}'.trim().split('\n').first;
    throw FormatException("Couldn't convert this HEIC photo - $reason");
  }
  try {
    return await _encodeJpeg(jpeg, target, maxEdge, quality);
  } finally {
    await File(jpeg).delete().catchError((_) => File(jpeg));
  }
}

Future<File> _encodeJpeg(
  String source,
  String target,
  int maxEdge,
  int quality,
) {
  return Isolate.run(() {
    // package:image's JPEG decoder applies the EXIF orientation itself.
    var image = img.decodeImage(File(source).readAsBytesSync());
    if (image == null) {
      throw const FormatException('Unsupported image - use JPEG, PNG or WebP');
    }
    final scale = maxEdge / math.max(image.width, image.height);
    if (scale < 1) {
      image = img.copyResize(
        image,
        width: (image.width * scale).round(),
        height: (image.height * scale).round(),
        interpolation: img.Interpolation.average,
      );
    }
    // The decoder keeps GPS & co, and encodeJpg would write them back.
    image.exif = img.ExifData();
    return File(target)
      ..writeAsBytesSync(img.encodeJpg(image, quality: quality));
  });
}

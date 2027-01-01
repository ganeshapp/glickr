import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'package:glickr/core/services/desktop_media.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late File source;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('glickr_capture_date');
    source = File(p.join(dir.path, 'photo.JPEG'));
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    dir.deleteSync(recursive: true);
  });

  void photo(String date, {String? offset}) {
    final exif = img.ExifData();
    exif.imageIfd['Make'] = 'Test camera';
    exif.exifIfd['DateTimeOriginal'] = date;
    if (offset != null) exif.exifIfd['OffsetTimeOriginal'] = offset;
    final jpeg = img.encodeJpg(img.Image(width: 16, height: 12));
    source.writeAsBytesSync(img.injectJpgExif(jpeg, exif)!);
  }

  test('shared JPEG keeps its camera time when adding dimensions', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    photo('2025:01:03 00:15:45', offset: '+05:30');
    final shared = (await resolveMediaAsset(source.path))!;
    final utc = DateTime.utc(2025, 1, 2, 18, 45, 45);
    expect(shared.createDateSecond, utc.millisecondsSinceEpoch ~/ 1000);
    expect(shared.width, 16);
    expect(shared.height, 12);
  });

  test(
    'local camera date wins over file time and stays off the web copy',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      photo('2020:02:29 12:45:31');
      final local = DateTime(2020, 2, 29, 12, 45, 31);
      final asset = await readFileAsset(source.path);
      expect(asset.createDateSecond, local.millisecondsSinceEpoch ~/ 1000);
      final copy = await encodeJpeg(
        source.path,
        p.join(dir.path, 'output.jpg'),
        maxEdge: 16,
        quality: 80,
      );
      expect(
        img.decodeJpgExif(copy.readAsBytesSync())?.exifIfd['DateTimeOriginal'],
        isNull,
      );
    },
  );

  test('only desktop uses file time for a missing or invalid date', () async {
    photo('2023:02:29 12:00:00');
    final modified = DateTime.utc(2024, 3, 19);
    source.setLastModifiedSync(modified);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect((await readFileAsset(source.path)).createDateSecond, isNull);
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final desktop = await readFileAsset(source.path);
    expect(desktop.createDateSecond, modified.millisecondsSinceEpoch ~/ 1000);
    source.deleteSync();
    expect((await readFileAsset(source.path)).createDateSecond, isNull);
  });
}

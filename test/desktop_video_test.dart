import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glickr/core/models/app_config.dart';
import 'package:glickr/core/services/desktop_media.dart';
import 'package:glickr/core/services/media_pipeline_service.dart';
import 'package:photo_manager/photo_manager.dart';

bool _available(String tool) {
  try {
    return Process.runSync(tool, ['-version']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final canGenerate = _available('ffmpeg') && _available('ffprobe');
  late Directory temp;
  late MediaPipelineService media;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('glickr_video_');
    media = MediaPipelineService();
  });
  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    await temp.delete(recursive: true);
  });

  test('cancel before the encoder starts leaves the source intact', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final source = File('${temp.path}/a.mp4')..writeAsStringSync('original');
    final target = File('${temp.path}/out.mp4');
    final work = media.processVideo(
      asset: fileAsset(source.path),
      preset: QualityPreset.medium,
      targetPath: target.path,
    );
    await media.cancelVideo();
    await expectLater(
      work,
      throwsA(
        isA<MediaProcessingException>().having(
          (e) => e.message,
          'reason',
          'Cancelled',
        ),
      ),
    );
    expect(target.existsSync(), isFalse);
    expect(source.readAsStringSync(), 'original');
  });

  for (final platform in [
    TargetPlatform.linux,
    if (Platform.isMacOS) TargetPlatform.macOS,
  ]) {
    test(
      '$platform rejects a damaged clip without leaving a staged file',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        final source = File('${temp.path}/broken.mov')
          ..writeAsStringSync('bad movie');
        final target = File('${temp.path}/out.mp4');
        await expectLater(
          media.processVideo(
            asset: await readFileAsset(source.path),
            preset: QualityPreset.low,
            targetPath: target.path,
          ),
          throwsA(isA<MediaProcessingException>()),
        );
        expect(target.existsSync(), isFalse);
        expect(source.readAsStringSync(), 'bad movie');
        expect(media.isCompressingVideo, isFalse);
      },
    );

    test(
      '$platform transcodes a portrait MOV with audio and removes GPS',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        final input = File('${temp.path}/holiday (1).MOV');
        final make = await Process.run('ffmpeg', [
          '-v',
          'error',
          '-f',
          'lavfi',
          '-i',
          'testsrc2=size=432x768:rate=24',
          '-f',
          'lavfi',
          '-i',
          'sine=frequency=440',
          '-t',
          '2',
          '-c:v',
          'libx264',
          '-c:a',
          'aac',
          '-metadata',
          'location=+37.1234+126.5678/',
          input.path,
        ]);
        expect(make.exitCode, 0, reason: make.stderr.toString());
        final original = await input.readAsBytes();
        final asset = (await droppedMediaAssets([input.path])).single;
        expect(asset.type, AssetType.video);
        expect(asset.duration, inInclusiveRange(2, 3));
        expect(targetExtensionFor(asset), '.mp4');
        if (platform == TargetPlatform.linux) {
          final stream = assetThumbnail(
            asset,
            240,
          ).resolve(ImageConfiguration.empty);
          final preview = Completer<ImageInfo>();
          final listener = ImageStreamListener(
            (image, _) => preview.complete(image),
            onError: (error, stack) => preview.completeError(error, stack),
          );
          stream.addListener(listener);
          final image = await preview.future;
          expect(image.image.height, 240);
          stream.removeListener(listener);
          image.dispose();
        }

        final progress = <double>[];
        final output = await media.processVideo(
          asset: asset,
          preset: QualityPreset.low,
          targetPath: '${temp.path}/0001.mp4',
          onProgress: progress.add,
        );
        expect(progress.last, 1);
        expect(output.isVideo, isTrue);
        expect(output.bytes, greaterThan(0));
        final probe = await Process.run('ffprobe', [
          '-v',
          'error',
          '-of',
          'json',
          '-show_entries',
          'stream=codec_name,width,height:format_tags',
          output.file.path,
        ]);
        expect(probe.exitCode, 0);
        final streams = jsonDecode(probe.stdout as String)['streams'] as List;
        expect(
          streams.map((s) => s['codec_name']),
          containsAll(['h264', 'aac']),
        );
        final video = streams.singleWhere((s) => s['codec_name'] == 'h264');
        expect(video['height'], 640);
        expect(video['width'], 360);
        expect(
          latin1.decode(await output.file.readAsBytes()),
          isNot(contains('37.1234')),
        );
        expect(await input.readAsBytes(), original);
      },
      skip: !canGenerate,
    );
  }
}

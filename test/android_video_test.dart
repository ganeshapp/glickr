import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glickr/core/models/app_config.dart';
import 'package:glickr/core/services/desktop_media.dart';
import 'package:glickr/core/services/media_pipeline_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.glickr.glickr/video');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory folder;
  late File source;
  late File target;
  late List<String> cancelled;
  late List<Map> attempts;
  late Future<void> Function(Map args) encode;
  late MediaPipelineService media;

  List<int> box(String kind, List<int> data) => [
    0,
    0,
    0,
    data.length + 8,
    ...kind.codeUnits,
    ...data,
  ];
  final fixture = [
    ...box('ftyp', 'isom'.codeUnits),
    ...box('moov', box('udta', '+37.1234+126.5678/'.codeUnits)),
    ...box('mdat', [1, 2, 3]),
  ];

  Future<void> progress(Map args, int value) async {
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(
        MethodCall('progress', {'id': args['id'], 'percent': value}),
      ),
      null,
    );
  }

  Future<ProcessedMedia> run({void Function(double)? onProgress}) =>
      media.processVideo(
        asset: fileAsset(source.path),
        preset: QualityPreset.medium,
        targetPath: target.path,
        onProgress: onProgress,
      );

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('glickr_media3_test');
    source = File('${folder.path}/shared video.mp4')..writeAsBytesSync(fixture);
    target = File('${folder.path}/staged.mp4');
    cancelled = [];
    attempts = [];
    media = MediaPipelineService(stallLimit: const Duration(milliseconds: 120));
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      if (call.method == 'cancel') {
        cancelled.add(args['id'] as String);
      } else if (call.method == 'encode') {
        attempts.add(args);
        await encode(args);
      } else {
        throw MissingPluginException();
      }
      return null;
    });
  });

  tearDown(() async {
    channel.setMethodCallHandler(null);
    messenger.setMockMethodCallHandler(channel, null);
    expect(media.isCompressingVideo, isFalse);
    expect(source.readAsBytesSync(), fixture);
    await folder.delete(recursive: true);
  });

  test(
    'a stalled 2% export retries in software and ignores late callbacks',
    () async {
      final first = Completer<void>();
      final progressLog = <double>[];
      encode = (args) async {
        if (args['software'] != true) {
          await progress(args, 2);
          await progress(args, 2);
          return first.future;
        }
        await progress(attempts.first, 91);
        await progress(args, 43);
        await progress(args, 100);
        File(args['output']).writeAsBytesSync(fixture);
      };

      final result = await run(onProgress: progressLog.add);
      expect(attempts.map((a) => a['software']), [false, true]);
      expect(cancelled, [attempts.first['id']]);
      expect(attempts.first['output'], isNot(attempts.last['output']));
      expect(progressLog, [.02, 0, .43, .99, 1]);
      expect(result.file.path, target.path);
      expect(
        String.fromCharCodes(target.readAsBytesSync()),
        isNot(contains('37.1234')),
      );
      final valid = target.readAsBytesSync();

      // A late callback from the timed-out native job must leave the new file alone.
      final lateOutput = File(attempts.first['output'])
        ..writeAsStringSync('late');
      first.complete();
      for (var i = 0; i < 50 && await lateOutput.exists(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(lateOutput.existsSync(), isFalse);
      expect(target.readAsBytesSync(), valid);
    },
  );

  test(
    'two silent attempts fail with no partial file and a retry can start',
    () async {
      final blocked = Completer<void>();
      encode = (args) {
        File(args['output']).writeAsStringSync('incomplete');
        return blocked.future;
      };
      await expectLater(run(), throwsA(isA<MediaProcessingException>()));
      expect(attempts, hasLength(2));
      expect(cancelled, attempts.map((a) => a['id']));
      expect(folder.listSync().map((f) => f.path), [source.path]);

      encode = (args) async {
        File(args['output']).writeAsBytesSync(fixture);
      };
      await run();
      expect(target.existsSync(), isTrue);
      blocked.complete();
    },
  );

  test('cancel detaches a silent encoder without starting fallback', () async {
    final started = Completer<void>();
    final blocked = Completer<void>();
    encode = (args) {
      started.complete();
      return blocked.future;
    };
    final check = expectLater(
      run(),
      throwsA(
        isA<MediaProcessingException>().having(
          (e) => e.message,
          'reason',
          'Cancelled',
        ),
      ),
    );
    await started.future;
    await media.cancelVideo();
    await check.timeout(const Duration(seconds: 1));
    expect(attempts, hasLength(1));
    expect(cancelled, [attempts.single['id']]);
    expect(target.existsSync(), isFalse);
    blocked.complete();
  });

  test(
    'the overall deadline applies even with progress and no native result',
    () async {
      media = MediaPipelineService(
        exportLimit: const Duration(milliseconds: 100),
      );
      final blocked = Completer<void>();
      encode = (args) async {
        await progress(args, 90);
        return blocked.future;
      };
      await expectLater(run(), throwsA(isA<MediaProcessingException>()));
      expect(cancelled, [attempts.single['id']]);
      blocked.complete();
    },
  );

  test(
    'a native error triggers one fallback and metadata still must validate',
    () async {
      target.writeAsStringSync('previous');
      encode = (args) async {
        if (args['software'] != true) throw PlatformException(code: 'encode');
        File(args['output']).writeAsStringSync('invalid MP4');
      };
      await expectLater(run(), throwsA(isA<MediaProcessingException>()));
      expect(attempts.map((a) => a['software']), [false, true]);
      expect(target.readAsStringSync(), 'previous');
      expect(folder.listSync(), hasLength(2));
    },
  );

  test('a staging path cannot replace either original', () async {
    await expectLater(
      media.processVideo(
        asset: fileAsset(source.path),
        preset: QualityPreset.medium,
        targetPath: source.path,
      ),
      throwsA(isA<MediaProcessingException>()),
    );
    final photo = File('${folder.path}/shot.jpg')
      ..writeAsStringSync('original');
    await expectLater(
      media.processPhoto(
        asset: fileAsset(photo.path),
        preset: QualityPreset.medium,
        targetPath: photo.path,
      ),
      throwsA(isA<MediaProcessingException>()),
    );
    expect(photo.readAsStringSync(), 'original');
    expect(attempts, isEmpty);
  });

  test('a late photo encoder cannot overwrite a retry', () async {
    final previous = FlutterImageCompressPlatform.instance;
    final encoder = _StalledPhotoEncoder();
    FlutterImageCompressPlatform.instance = encoder;
    addTearDown(() => FlutterImageCompressPlatform.instance = previous);
    media = MediaPipelineService(readLimit: const Duration(milliseconds: 100));
    final input = File('${folder.path}/input.jpg')
      ..writeAsStringSync('original');
    final photo = File('${folder.path}/out.jpg')..writeAsStringSync('previous');

    await expectLater(
      media.processPhoto(
        asset: fileAsset(input.path),
        preset: QualityPreset.low,
        targetPath: photo.path,
      ),
      throwsA(
        isA<MediaProcessingException>().having(
          (e) => e.message,
          'reason',
          contains('took too long'),
        ),
      ),
    );
    expect(photo.readAsStringSync(), 'previous');
    final stale = File(encoder.tempPath)..writeAsStringSync('late');
    encoder.result.complete(XFile(stale.path));
    for (var i = 0; i < 50 && await stale.exists(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(stale.existsSync(), isFalse);
    expect(input.readAsStringSync(), 'original');
    expect(photo.readAsStringSync(), 'previous');
  });
}

class _StalledPhotoEncoder extends UnsupportedFlutterImageCompress {
  final result = Completer<XFile?>();
  late String tempPath;

  @override
  Future<XFile?> compressAndGetFile(
    String path,
    String targetPath, {
    int minWidth = 1920,
    int minHeight = 1080,
    int inSampleSize = 1,
    int quality = 95,
    int rotate = 0,
    bool autoCorrectionAngle = true,
    CompressFormat format = CompressFormat.jpeg,
    bool keepExif = false,
    int numberOfRetries = 5,
  }) {
    tempPath = targetPath;
    return result.future;
  }
}

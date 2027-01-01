import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:photo_manager/photo_manager.dart';
import 'package:photo_view/photo_view.dart';
// Test seam supplied by the video_player package.
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'package:glickr/core/services/desktop_media.dart';
import 'package:glickr/core/theme/app_theme.dart';
import 'package:glickr/features/drafts/curation_view.dart';

void main() {
  late Directory folder;
  late List<AssetEntity> photos;
  setUpAll(() {
    folder = Directory.systemTemp.createTempSync('glickr-selection');
    final png = img.encodePng(img.Image(width: 120, height: 180));
    photos = List.generate(4, (i) {
      final file = File('${folder.path}/$i.png')..writeAsBytesSync(png);
      return fileAsset(file.path);
    });
  });
  tearDownAll(() => folder.deleteSync(recursive: true));

  Set<String>? result;
  Future<void> open(
    WidgetTester tester, {
    bool compare = false,
    int start = 0,
    List<AssetEntity>? assets,
    Set<String> selected = const {},
    Size size = const Size(360, 780),
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    result = null;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.darkTheme,
        home: Builder(
          builder:
              (context) => TextButton(
                onPressed: () async {
                  result = await curateMedia(
                    context,
                    assets: assets ?? photos,
                    selected: selected,
                    initialIndex: start,
                    compare: compare,
                  );
                },
                child: const Text('Preview'),
              ),
        ),
      ),
    );
    await tester.tap(find.text('Preview'));
    await settle(tester);
  }

  testWidgets('swipe, keep and undo picks without changing the original set', (
    tester,
  ) async {
    final original = {'another album', photos[0].id};
    await open(tester, selected: original);
    expect(find.text('2 kept'), findsOneWidget);
    await tester.tap(find.text('Kept'));
    await tester.pump();
    await tester.drag(find.byType(PageView), const Offset(-280, 0));
    await settle(tester);
    expect(find.text('2 / 4'), findsOneWidget);
    await tester.tap(find.text('Keep'));
    await tester.pump();
    await tester.tap(find.text('Done'));
    await settle(tester);
    expect(result!.toList(), ['another album', photos[1].id]);
    expect(original, {'another album', photos[0].id});
  });

  testWidgets(
    'reference stays visible, can be replaced, and both photos can be kept',
    (tester) async {
      await open(tester, start: 1, compare: true);
      expect(find.byType(PhotoView), findsNWidgets(2));
      expect(find.text('Reference · 2 / 4'), findsOneWidget);
      expect(find.text('3 / 4'), findsOneWidget);
      await tester.tap(find.byTooltip('Previous'));
      await settle(tester);
      expect(find.text('1 / 4'), findsOneWidget);
      expect(find.text('Reference · 2 / 4'), findsOneWidget);
      await tester.tap(find.byTooltip('Use as reference'));
      await settle(tester);
      expect(find.text('Reference · 1 / 4'), findsOneWidget);
      expect(find.text('2 / 4'), findsOneWidget);
      await tester.tap(find.text('Keep').last);
      await tester.pump();
      await tester.tap(find.text('Keep'));
      await tester.pump();
      await tester.tap(find.byTooltip('Single view'));
      await settle(tester);
      expect(find.text('2 / 4'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await settle(tester);
      expect(result!.toList(), [photos[1].id, photos[0].id]);
    },
  );

  testWidgets(
    'desktop compare at the end and cancel with Escape',
    (tester) async {
      await open(tester, start: 3, size: const Size(1024, 640));
      await tester.tap(find.byTooltip('Compare'));
      await settle(tester);
      expect(find.byType(VerticalDivider), findsOneWidget);
      expect(find.text('Reference · 4 / 4'), findsOneWidget);
      expect(find.text('3 / 4'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await settle(tester);
      expect(find.text('2 / 4'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.pump();
      expect(find.text('1 kept'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.text('Preview'), findsOneWidget);
      expect(result, isNull);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.linux,
    }),
  );

  testWidgets(
    'a video only opens on Play and closes when browsing away',
    (tester) async {
      final previous = VideoPlayerPlatform.instance;
      final player = _TestVideoPlayer();
      VideoPlayerPlatform.instance = player;
      addTearDown(() => VideoPlayerPlatform.instance = previous);
      final clip = fileAsset('${folder.path}/clip.mp4');
      await open(tester, assets: [clip, photos.first]);
      expect(player.opened, isNull);
      await tester.tap(find.byTooltip('Play'));
      await settle(tester);
      expect(player.opened, Uri.file(clip.id).toString());
      expect(player.playing, isTrue);
      await tester.tap(find.byTooltip('Pause'));
      await tester.pump();
      expect(player.playing, isFalse);
      await tester.tap(find.byTooltip('Next'));
      await settle(tester);
      expect(player.closed, isTrue);
      await tester.tap(find.byTooltip('Cancel'));
      await settle(tester);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.android,
    }),
  );

  testWidgets('duplicate IDs cannot be compared against themselves', (
    tester,
  ) async {
    await open(tester, assets: [photos[0], photos[0]], compare: true);
    expect(find.text('1 / 1'), findsOneWidget);
    expect(find.byTooltip('Compare'), findsNothing);
    await tester.tap(find.text('Done'));
    await settle(tester);
    expect(result, isEmpty);
  });
}

// Decoding a real file in photo_view needs real asynchronous work between
// frames. Don't wait forever on a progress indicator in the fake clock.
Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 550));
  for (var i = 0; i < 60; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 50));
    if (i >= 2 && find.byType(CircularProgressIndicator).evaluate().isEmpty) {
      break;
    }
  }
  await tester.pump(const Duration(milliseconds: 500));
}

class _TestVideoPlayer extends VideoPlayerPlatform {
  String? opened;
  bool playing = false;
  bool closed = false;
  @override
  Future<void> init() async {}
  @override
  Future<int> createWithOptions(VideoCreationOptions options) async {
    opened = options.dataSource.uri;
    return 1;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => Stream.value(
    VideoEvent(
      eventType: VideoEventType.initialized,
      size: const Size(400, 300),
      duration: const Duration(seconds: 30),
    ),
  );
  @override
  Widget buildViewWithOptions(VideoViewOptions options) => const SizedBox();
  @override
  Future<void> setVolume(int playerId, double volume) async {}
  @override
  Future<void> setLooping(int playerId, bool looping) async {}
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}
  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;
  @override
  Future<void> play(int playerId) async => playing = true;
  @override
  Future<void> pause(int playerId) async => playing = false;
  @override
  Future<void> dispose(int playerId) async => closed = true;
}

import 'dart:async';
import 'dart:io';
import 'package:photo_manager/photo_manager.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glickr/core/services/desktop_media.dart';
import 'package:glickr/core/providers/config_provider.dart';
import 'package:glickr/core/providers/upload_provider.dart';
import 'package:glickr/core/models/album.dart';
import 'package:glickr/core/models/app_config.dart';
import 'package:glickr/core/models/upload_job.dart';
import 'package:glickr/core/services/draft_store.dart';
import 'package:hive/hive.dart';
import 'package:glickr/core/widgets/desktop_media_drop_target.dart';
import 'package:glickr/features/picker/presentation/media_picker_screen.dart';
import 'package:image/image.dart' as img;

class _Config extends ConfigNotifier {
  _Config([this.config]);
  final AppConfig? config;
  @override
  AppConfig? build() => config;
}

class _Uploading extends UploadQueueNotifier {
  _Uploading(this.draft);
  final AlbumDraft draft;
  @override
  UploadQueueState build() => UploadQueueState(
    jobs: [
      UploadJob(
        batch: UploadBatch(
          id: 'batch',
          draftId: draft.id,
          albumFolder: draft.folder!,
          createdAt: DateTime.utc(2027),
          state: UploadBatchState.running,
        ),
        items: const [],
      ),
    ],
    activeBatchId: 'batch',
  );
}

void main() {
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('drop_test');
  });
  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    await dir.delete(recursive: true);
  });
  test(
    'file drops filter unsupported files and directories, deduplicate and retain order',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      for (final name in ['b.JPG', 'a.png', 'movie.mp4', 'mac.heic']) {
        await File('${dir.path}/$name').writeAsBytes([1]);
      }
      await Directory('${dir.path}/folder.jpg').create();
      final assets = await droppedMediaAssets([
        for (final name in [
          'b.JPG',
          'movie.mp4',
          'a.png',
          'b.JPG',
          'folder.jpg',
          'missing.png',
          'mac.heic',
        ])
          '${dir.path}/$name',
      ]);
      expect(assets.map((a) => a.id), [
        '${dir.path}/b.JPG',
        '${dir.path}/movie.mp4',
        '${dir.path}/a.png',
      ]);
    },
  );
  testWidgets(
    'a drop sends mixed files to review in order, including videos',
    (tester) async {
      late Completer<List<AssetEntity>> result;
      await tester.pumpWidget(
        MaterialApp(
          home: DesktopMediaDropTarget(
            onMedia: (assets) async => result.complete(assets),
            child: const Scaffold(body: Text('Albums')),
          ),
        ),
      );
      final target = tester.widget<DropTarget>(find.byType(DropTarget));
      final files = [
        for (final name in ['my clip.MOV', 'photo.jpg', 'next.Mp4'])
          DropItemFile((File('${dir.path}/$name')..createSync()).path),
      ];
      final assets = await tester.runAsync(() async {
        result = Completer<List<AssetEntity>>();
        target.onDragDone!(
          DropDoneDetails(
            files: files,
            localPosition: Offset.zero,
            globalPosition: Offset.zero,
          ),
        );
        return result.future.timeout(const Duration(seconds: 4));
      });
      expect(assets!.map((a) => a.id), files.map((f) => f.path));
      expect(assets.map((a) => a.type), [
        AssetType.video,
        AssetType.image,
        AssetType.video,
      ]);
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant({
      TargetPlatform.linux,
      TargetPlatform.macOS,
    }),
  );

  testWidgets(
    'dropped photos and videos open preselected without a folder dialog',
    (tester) async {
      final file = File('${dir.path}/test.png');
      file.writeAsBytesSync(img.encodePng(img.Image(width: 8, height: 8)));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [configNotifierProvider.overrideWith(_Config.new)],
          child: MaterialApp(
            home: MediaPickerScreen(
              droppedAssets: [
                fileAsset(file.path),
                fileAsset('${dir.path}/film.mov', duration: 62),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('Next - 2 selected'), findsOneWidget);
      expect(find.text('1:02'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant({TargetPlatform.macOS}),
  );
  testWidgets(
    'adding to an uploading album returns to the previous screen',
    (tester) async {
      await Hive.openBox<Map>(draftBoxName, bytes: Uint8List(0));
      addTearDown(Hive.close);
      final config = AppConfig(repoOwner: 'test', repoName: 'site');
      final album = Album(folder: 'hockey');
      final draft = destination(config, album: album);
      await draft.save();
      final file = File('${dir.path}/more.png')
        ..writeAsBytesSync(img.encodePng(img.Image(width: 8, height: 8)));
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            configNotifierProvider.overrideWith(() => _Config(config)),
            uploadQueueNotifierProvider.overrideWith(() => _Uploading(draft)),
          ],
          child: MaterialApp(
            navigatorKey: nav,
            home: const Scaffold(body: Text('Album list')),
          ),
        ),
      );
      unawaited(
        nav.currentState!.push(
          MaterialPageRoute<void>(
            builder:
                (_) => MediaPickerScreen(
                  targetAlbum: album,
                  droppedAssets: [fileAsset(file.path)],
                ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Next - 1 selected'));
      await tester.pumpAndSettle();
      expect(find.text('Album list'), findsOneWidget);
      expect(readDraft(draft.id)!.items.single.afterBatch, 'batch');
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.linux,
    }),
  );
  testWidgets(
    'drop targets are disabled behind another route',
    (tester) async {
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigator,
          home: DesktopMediaDropTarget(
            onMedia: (_) async {},
            child: const Scaffold(body: Text('Albums')),
          ),
        ),
      );
      expect(tester.widget<DropTarget>(find.byType(DropTarget)).enable, isTrue);
      navigator.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Review')),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<DropTarget>(find.byType(DropTarget, skipOffstage: false))
            .enable,
        isFalse,
      );
    },
    variant: TargetPlatformVariant({TargetPlatform.linux}),
  );
}

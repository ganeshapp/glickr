import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glickr/core/models/app_config.dart';
import 'package:glickr/core/models/upload_job.dart';
import 'package:glickr/core/platform.dart';
import 'package:glickr/core/services/commit_service.dart';
import 'package:glickr/core/services/desktop_media.dart';
import 'package:glickr/core/services/draft_store.dart';
import 'package:glickr/core/services/git_data_service.dart';
import 'package:glickr/core/services/media_cache_service.dart';
import 'package:glickr/core/services/media_pipeline_service.dart';
import 'package:glickr/core/services/upload_queue_service.dart';
import 'package:glickr/core/services/upload_service.dart';
import 'package:hive/hive.dart';
import 'package:image/image.dart' as img;
import 'package:photo_manager/photo_manager.dart';

/// GitHub, reduced to the four facts [UploadService.run] needs from it: the
/// head, the tree, the text of a blob, and whether anything was written.
class _FakeGit implements GitDataService {
  List<TreeNode> nodes = const [];
  String blobText = '{}';

  int createTreeCalls = 0;
  int createCommitCalls = 0;
  int updateRefCalls = 0;
  int createBlobCalls = 0;
  Future<void> Function(CancelToken?)? onCreateBlob;
  List<TreeEntry> committedEntries = const [];
  final blobs = <String, Uint8List>{};

  /// Decoded text of every blob written, so a test can assert on what the
  /// captions sidecar actually says rather than only that one was written.
  List<String> writtenBlobs = [];

  @override
  Future<RefInfo> getHead(
    String owner,
    String repo,
    String branch, {
    String? etag,
  }) async => const RefInfo(commitSha: 'head-commit', treeSha: 'head-tree');

  @override
  Future<TreeSnapshot> getTree(
    String owner,
    String repo, {
    required String commitSha,
    required String treeSha,
    bool recursive = true,
  }) async =>
      TreeSnapshot(commitSha: commitSha, treeSha: treeSha, nodes: nodes);

  @override
  Future<String> fetchBlobText(String owner, String repo, String sha) async =>
      blobText;

  @override
  Future<String> createBlob(
    String owner,
    String repo,
    Uint8List bytes, {
    CancelToken? cancelToken,
    void Function(int sent, int total)? onProgress,
  }) async {
    createBlobCalls++;
    await onCreateBlob?.call(cancelToken);
    onProgress?.call(1, 2);
    writtenBlobs.add(utf8.decode(bytes, allowMalformed: true));
    final sha = gitBlobSha(bytes);
    blobs[sha] = bytes;
    return sha;
  }

  @override
  Future<String> createTree(
    String owner,
    String repo, {
    required String baseTreeSha,
    required List<TreeEntry> entries,
  }) async {
    createTreeCalls++;
    committedEntries = entries;
    return 'new-tree';
  }

  @override
  Future<String> createCommit(
    String owner,
    String repo, {
    required String message,
    required String treeSha,
    required String parentSha,
  }) async {
    createCommitCalls++;
    return 'new-commit';
  }

  @override
  Future<void> updateRef(
    String owner,
    String repo,
    String branch,
    String commitSha,
  ) async {
    updateRefCalls++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubCache implements MediaCacheService {
  @override
  Future<void> seed({
    required String blobSha,
    required Uint8List bytes,
    required String fileExtension,
  }) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Box<Map> batches;
  late Box<Map> items;
  late UploadQueueService queue;
  late _FakeGit git;
  late UploadService service;

  final config = AppConfig(repoOwner: 'gapp', repoName: 'albums');

  setUp(() async {
    root = await Directory.systemTemp.createTemp('glickr_upload_test');
    // UploadQueueService.stagingDir goes through path_provider.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => root.path,
        );

    Hive.init(root.path);
    batches = await Hive.openBox<Map>(UploadQueueService.batchBoxName);
    items = await Hive.openBox<Map>(UploadQueueService.itemBoxName);
    queue = UploadQueueService(batches: batches, items: items);

    git = _FakeGit();
    service = UploadService(
      git: git,
      commits: CommitService(git: git),
      queue: queue,
      media: MediaPipelineService(),
      cache: _StubCache(),
    );
  });

  tearDown(() async {
    await Hive.deleteFromDisk();
    await Hive.close();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    if (await root.exists()) await root.delete(recursive: true);
  });

  UploadBatch batchFor(String folder) => UploadBatch(
    id: 'batch-1',
    albumFolder: folder,
    createdAt: DateTime(2026, 1, 1),
  );

  List<UploadItem> uploadedItems(int count) => [
    for (var i = 1; i <= count; i++)
      UploadItem(
        id: 'item-$i',
        batchId: 'batch-1',
        targetName: '${i.toString().padLeft(4, '0')}.jpg',
        state: UploadItemState.blobCreated,
        blobSha: 'photo-sha-$i',
        stagedBytes: 1000,
        caption: 'caption $i',
      ),
  ];

  TreeNode blob(String path, String sha) =>
      TreeNode(path: path, sha: sha, type: 'blob', size: 1000);

  for (final platform in [
    TargetPlatform.linux,
    if (Platform.isMacOS) TargetPlatform.macOS,
  ]) {
    test('$platform publishes a mixed drop in one commit', () async {
      debugDefaultTargetPlatformOverride = platform;
      debugEnvironmentOverride = {'XDG_DATA_HOME': root.path};
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        debugEnvironmentOverride = null;
      });
      await Hive.openBox<Map>(draftBoxName);
      final clip = File('${root.path}/First clip.MOV');
      final photo = File('${root.path}/Still.png');
      try {
        final make = await Process.run('ffmpeg', [
          '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=432x768:rate=24',
          '-t', '1', '-c:v', 'libx264', clip.path, //
        ]);
        expect(make.exitCode, 0, reason: make.stderr.toString());
      } on ProcessException {
        markTestSkipped('FFmpeg is required to create a sample MOV');
        return;
      }
      await photo.writeAsBytes(img.encodePng(img.Image(width: 80, height: 60)));
      final original = await clip.readAsBytes();
      final still = await photo.readAsBytes();
      final drop = await droppedMediaAssets([clip.path, photo.path, clip.path]);
      final draft = destination(config)..add(drop.map(DraftItem.local));
      await draft.save();
      await service.enqueue(
        config: config,
        draftId: draft.id,
        assets: draft.local.toList(),
        albumFolder: 'pool',
        isNewAlbum: true,
        coverAssetId: photo.path,
        preset: QualityPreset.low,
      );
      final result = await service.run(
        queue.loadBatches().single,
        config: config,
      );
      expect(
        result,
        isA<UploadCommitted>(),
        reason: result is UploadFailed ? result.message : null,
      );
      expect(git.updateRefCalls, 1);
      final files = {
        for (final e in git.committedEntries) e.path: git.blobs[e.sha]!,
      };
      expect(files, hasLength(3));
      final mp4 = files.keys.singleWhere((p) => p.endsWith('.mp4'));
      final jpg = files.keys.singleWhere((p) => p.endsWith('.jpg'));
      expect(ascii.decode(files[mp4]!.sublist(4, 8)), 'ftyp');
      expect(files[mp4], isNot(equals(original)));
      expect(img.decodeJpg(files[jpg]!)?.width, 80);
      final layout = jsonDecode(utf8.decode(files['pool/album.json']!));
      expect(layout['order'], [mp4.split('/').last, jpg.split('/').last]);
      expect(layout['cover'], jpg.split('/').last);
      expect(queue.loadJobs(), isEmpty);
      expect(readDraft(draft.id), isNull);
      expect(await clip.readAsBytes(), original);
      expect(await photo.readAsBytes(), still);
    });
  }

  test('a reloaded desktop queue stages MOV as MP4 in drop order', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    debugEnvironmentOverride = {'XDG_DATA_HOME': root.path};
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      debugEnvironmentOverride = null;
    });
    final media = _RecordingMedia();
    final uploader = UploadService(
      git: git,
      commits: CommitService(git: git),
      queue: queue,
      media: media,
      cache: _StubCache(),
    );
    await File('${root.path}/film.MOV').writeAsBytes([1]);
    await File('${root.path}/pic.jpeg').writeAsBytes([2]);
    final job = await uploader.enqueue(
      config: config,
      assets: [
        fileAsset('${root.path}/film.MOV'),
        fileAsset('${root.path}/pic.jpeg'),
      ],
      albumFolder: 'trip',
      preset: QualityPreset.medium,
    );
    final restored = queue.loadItems(job.batch.id);
    expect(restored.map((i) => i.isVideo), [true, false]);
    final outcome = await uploader.run(
      queue.loadBatches().single,
      config: config,
    );
    expect(outcome, isA<UploadCommitted>());
    expect(media.videoIds, ['${root.path}/film.MOV']);
    expect(
      git.committedEntries.map((e) => e.path),
      containsAllInOrder([
        'trip/video-${gitBlobSha(Uint8List.fromList([1])).substring(0, 16)}.mp4',
        'trip/photo-${gitBlobSha(Uint8List.fromList([2])).substring(0, 16)}.jpg',
      ]),
    );
  });

  test(
    'an interrupted draft resumes at its unfinished video, retaining prepared files and uploaded blobs',
    () async {
      final media = _RecordingMedia();
      final finished = <String>[];
      final uploader = UploadService(
        git: git,
        commits: CommitService(git: git),
        queue: queue,
        media: media,
        cache: _StubCache(),
        onDraftPublished: (id) async => finished.add(id),
      );
      final movie = File('${root.path}/film.MOV')..writeAsBytesSync([1]);
      final staged = File('${root.path}/first.jpg')
        ..writeAsBytesSync([101, 102]);
      final job = await uploader.enqueue(
        config: config,
        draftId: 'draft',
        assets: [
          fileAsset('${root.path}/first-original-gone.jpg'),
          fileAsset(movie.path),
          fileAsset('${root.path}/already-uploaded.jpg'),
        ],
        albumFolder: 'trip',
        preset: QualityPreset.medium,
      );
      await queue.putBatch(job.batch.copyWith(state: UploadBatchState.running));
      await queue.putItem(
        job.items.first.copyWith(
          state: UploadItemState.staged,
          stagedBytes: 2,
          stagedPath: staged.path,
        ),
      );
      await queue.putItem(
        job.items.last.copyWith(
          state: UploadItemState.blobCreated,
          stagedBytes: 1,
          blobSha: 'existing',
        ),
      );
      final events = <UploadProgress>[];
      final outcome = await uploader.run(
        queue.loadBatches().single,
        config: config,
        onProgress: events.add,
      );
      expect(outcome, isA<UploadCommitted>());
      expect(finished, ['draft']);
      expect(media.videoIds, [movie.path]);
      expect(events.first.currentLabel, 'Preparing video 2 of 3');
      expect(events.first.itemId, job.items[1].id);
      expect(events.first.prepared, 2);
      expect(events.first.uploaded, 1);
      expect(events.first.done, 2);
      expect(events.first.progress, greaterThan(0));
      final upload = events.firstWhere(
        (e) => e.currentLabel == 'Uploading photo 1 of 3',
      );
      expect(upload.prepared, 3);
      expect(upload.done, 1);
      expect(
        events.any(
          (e) =>
              e.currentLabel == 'Uploading video 2 of 3' &&
              e.itemProgress == .5,
        ),
        isTrue,
      );
      expect(events.last.committing, isTrue);
      expect(events.last.uploaded, 3);
      expect(events.last.progress, lessThan(1));
      expect(git.createBlobCalls, 3); // Two new files and the sidecar.
      expect(git.updateRefCalls, 1);
      expect(queue.loadJobs(), isEmpty);
    },
  );

  test(
    'a partial staged file is replaced, and a stalled encoder has a numbered retryable error',
    () async {
      final media = _RecordingMedia()..failVideo = true;
      final uploader = UploadService(
        git: git,
        commits: CommitService(git: git),
        queue: queue,
        media: media,
        cache: _StubCache(),
      );
      final movie = File('${root.path}/film.mp4')..writeAsBytesSync([1]);
      final partial = File('${root.path}/short.mp4')..writeAsBytesSync([2]);
      final job = await uploader.enqueue(
        config: config,
        draftId: 'draft',
        assets: [fileAsset(movie.path)],
        albumFolder: 'trip',
        preset: QualityPreset.medium,
      );
      await queue.putItem(
        job.items.single.copyWith(
          state: UploadItemState.staged,
          stagedPath: partial.path,
          stagedBytes: 1000,
        ),
      );
      expect(
        await uploader.run(job.batch, config: config),
        isA<UploadFailed>(),
      );
      final retry = queue.loadJobs().single;
      expect(retry.batch.state, UploadBatchState.failed);
      expect(retry.batch.error, contains('Preparing video 1 of 1'));
      expect(retry.items.single.error, contains('timed out'));
      expect(git.createBlobCalls, 0);
      media.failVideo = false;
      expect(
        await uploader.run(retry.batch, config: config),
        isA<UploadCommitted>(),
      );
      expect(media.videoIds.length, 2);
      expect(movie.readAsBytesSync(), [1]);
    },
  );

  test(
    'a cancelled HTTP transfer cannot write a late queue item, commit or consume the draft',
    () async {
      final started = Completer<CancelToken?>();
      final release = Completer<void>();
      final finished = <String>[];
      final uploader = UploadService(
        git: git,
        commits: CommitService(git: git),
        queue: queue,
        media: _RecordingMedia(),
        cache: _StubCache(),
        onDraftPublished: (id) async => finished.add(id),
      );
      final file = File('${root.path}/ready.jpg')..writeAsBytesSync([1, 2]);
      final job = await uploader.enqueue(
        config: config,
        draftId: 'draft',
        assets: [fileAsset('/unused.jpg')],
        albumFolder: 'trip',
        preset: QualityPreset.medium,
      );
      await queue.putItem(
        job.items.single.copyWith(
          state: UploadItemState.staged,
          stagedPath: file.path,
          stagedBytes: 2,
        ),
      );
      git.onCreateBlob = (token) {
        started.complete(token);
        return release.future;
      };
      var cancelled = false;
      final run = uploader.run(
        job.batch,
        config: config,
        isCancelled: () => cancelled,
      );
      final token = await started.future;
      cancelled = true;
      uploader.cancelTransfer(job.batch.id);
      expect(token?.isCancelled, isTrue);
      await queue.removeBatch(job.batch.id);
      release.complete();
      expect(await run, isA<UploadDeferred>());
      expect(queue.loadJobs(), isEmpty);
      expect(queue.loadItems(job.batch.id), isEmpty);
      expect(git.createCommitCalls, 0);
      expect(finished, isEmpty);
    },
  );

  test('a batch whose blobs are already in the tree commits nothing', () async {
    // The ref update landed but its response was lost, so all three items are
    // still recorded as blob_created and the batch is run again.
    final batch = batchFor('cycling_trip');
    await queue.putJob(batch, uploadedItems(3));
    git
      ..nodes = [
        blob('cycling_trip/0001.jpg', 'photo-sha-1'),
        blob('cycling_trip/0002.jpg', 'photo-sha-2'),
        blob('cycling_trip/0003.jpg', 'photo-sha-3'),
        blob('cycling_trip/album.json', 'captions-sha'),
      ]
      ..blobText = jsonEncode({
        'version': 1,
        'album': 'cycling_trip',
        'pad': 4,
        'next': 4,
        'items': {'0001.jpg': 'caption 1'},
      });

    final outcome = await service.run(batch, config: config);

    expect(outcome, isA<UploadCommitted>());
    expect((outcome as UploadCommitted).commitSha, 'head-commit');
    // Nothing was written: no second copy of the photos, no new sidecar.
    expect(git.createTreeCalls, 0);
    expect(git.createCommitCalls, 0);
    expect(git.updateRefCalls, 0);
    expect(git.createBlobCalls, 0);
    // And the batch is gone, so the queue stops re-running it.
    expect(queue.loadBatches(), isEmpty);
    expect(queue.loadItems(batch.id), isEmpty);
  });

  test('a batch whose blobs are new is still committed', () async {
    final batch = batchFor('cycling_trip');
    await queue.putJob(batch, uploadedItems(2));
    git.nodes = [blob('cycling_trip/0001.jpg', 'someone-elses-photo')];

    final outcome = await service.run(batch, config: config);

    expect(outcome, isA<UploadCommitted>());
    expect((outcome as UploadCommitted).commitSha, 'new-commit');
    expect(git.updateRefCalls, 1);
    final paths = git.committedEntries.map((e) => e.path).toList();
    // 0001.jpg is taken by a file this batch did not upload, so both items
    // move past it, and the captions sidecar rides along in the same commit.
    expect(paths, [
      'cycling_trip/0002.jpg',
      'cycling_trip/0003.jpg',
      'cycling_trip/album.json',
    ]);
  });

  test('publishes exactly one file per selected item', () async {
    // Regression: a dedicated cover file meant the first photo was written
    // BOTH as 0.jpg and under a number, so a 23-photo album published 24 files
    // with the cover appearing in its own album twice - and, because the
    // caption was keyed on one of the two names, captioned on only one.
    final batch = batchFor('korea_social_life');
    await queue.putJob(batch, uploadedItems(3));

    final outcome = await service.run(batch, config: config);

    expect(outcome, isA<UploadCommitted>());
    final media =
        git.committedEntries
            .map((e) => e.path)
            .where((path) => !path.endsWith('.json'))
            .toList();
    expect(media, [
      'korea_social_life/0001.jpg',
      'korea_social_life/0002.jpg',
      'korea_social_life/0003.jpg',
    ]);
    // Every blob committed exactly once - no file is published twice.
    final shas = git.committedEntries.map((e) => e.sha).toList();
    expect(shas.toSet().length, shas.length);
  });

  test('captions key on the name the item actually received', () async {
    final batch = batchFor('korea_social_life');
    await queue.putJob(batch, uploadedItems(2));

    await service.run(batch, config: config);

    final sidecar = git.writtenBlobs.last;
    expect(sidecar, contains('"0001.jpg": "caption 1"'));
    expect(sidecar, contains('"0002.jpg": "caption 2"'));
  });

  test('numbering leaves no gaps when appending to an album', () async {
    final batch = batchFor('korea_social_life');
    await queue.putJob(batch, uploadedItems(2));
    git.nodes = [
      blob('korea_social_life/0001.jpg', 'already-there-1'),
      blob('korea_social_life/0002.mp4', 'already-there-2'),
    ];

    await service.run(batch, config: config);

    final media =
        git.committedEntries
            .map((e) => e.path)
            .where((path) => !path.endsWith('.json'))
            .toList();
    // Continues past BOTH existing numbers, even though one is a .mp4 - the
    // number space is shared across extensions, so checking filenames rather
    // than numbers would have handed out 0002.jpg beside the existing 0002.mp4.
    expect(media, ['korea_social_life/0003.jpg', 'korea_social_life/0004.jpg']);
  });

  group('summary and note', () {
    UploadBatch described(String folder) => UploadBatch(
      id: 'batch-1',
      albumFolder: folder,
      createdAt: DateTime(2026, 1, 1),
      isNewAlbum: true,
      summary: 'Coast ride',
      note: 'Who came: everyone',
    );

    test('a new album gets both, in the same commit as its photos', () async {
      final batch = described('cycling_trip');
      await queue.putJob(batch, uploadedItems(1));

      await service.run(batch, config: config);

      expect(git.createCommitCalls, 1);
      expect(git.committedEntries.map((e) => e.path), [
        'cycling_trip/0001.jpg',
        'cycling_trip/album.md',
        'cycling_trip/album.json',
      ]);
      expect(git.writtenBlobs, contains('Who came: everyone\n'));
      final sidecar = jsonDecode(git.writtenBlobs.last) as Map;
      expect(sidecar['summary'], 'Coast ride');
      expect(sidecar['items'], {'0001.jpg': 'caption 1'});
    });

    test('an album that already has them keeps its own', () async {
      final batch = described('cycling_trip');
      await queue.putJob(batch, uploadedItems(1));
      git
        ..nodes = [
          blob('cycling_trip/0001.jpg', 'already-there'),
          blob('cycling_trip/album.json', 'captions-sha'),
          blob('cycling_trip/album.md', 'note-sha'),
        ]
        ..blobText = jsonEncode({'next': 2, 'summary': 'Old', 'items': {}});

      await service.run(batch, config: config);

      final paths = git.committedEntries.map((e) => e.path);
      expect(paths, isNot(contains('cycling_trip/album.md')));
      expect((jsonDecode(git.writtenBlobs.last) as Map)['summary'], 'Old');
    });
  });

  group('album drafts', () {
    late List<String> finished;
    late bool failCleanup;

    setUp(() {
      finished = [];
      failCleanup = false;
      service = UploadService(
        git: git,
        commits: CommitService(git: git),
        queue: queue,
        media: _RecordingMedia(),
        cache: _StubCache(),
        onDraftPublished: (id) async {
          expect(queue.loadBatches().single.landedSha, isNotNull);
          if (failCleanup) throw StateError('storage unavailable');
          finished.add(id);
        },
      );
      git.nodes = [
        blob('trip/0001.jpg', 'old-photo'),
        blob('trip/0002.mp4', 'old-video'),
        blob('trip/album.json', 'old-metadata'),
        blob('trip/album.md', 'old-note'),
      ];
      git.blobText = jsonEncode({
        'next': 11,
        'summary': 'Old title',
        'credits': 'Kay',
        'items': {
          '0001.jpg': {'caption': 'Original', 'credit': 'P'},
          '0002.mp4': 'Clip',
        },
      });
    });

    test(
      'one queued commit updates layout, captions and text after a filename collision',
      () async {
        const shared = '/private/images/hike notes.jpg';
        const local = '197997';
        final job = await service.enqueue(
          config: config,
          albumFolder: 'trip',
          draftId: 'draft-one',
          assets: [fileAsset(shared), fileAsset(local)],
          preset: QualityPreset.medium,
          order: [local, '0002.mp4', shared, '0001.jpg', local, 'missing.jpg'],
          coverAssetId: local,
          existingCaptions: const {'0001.jpg': 'New caption', '0002.mp4': ''},
          captions: const {shared: 'Day 1', local: 'Day 2'},
          summary: 'New summary',
          note: 'New note',
        );
        expect(job.items.first.sourceAssetId, shared);
        for (final item in job.items) {
          await queue.putItem(
            item.copyWith(
              state: UploadItemState.blobCreated,
              blobSha:
                  item.sourceAssetId == shared
                      ? '1234567890abcdefabcdef001122334455667788'
                      : 'fedcba0987654321abcdef001122334455667788',
            ),
          );
        }
        // Later uploads may already have landed when the drain begins.
        git.nodes.add(blob('trip/0012.mp4', 'another-clip'));
        git.nodes.add(blob('trip/photo-1234567890abcdef.jpg', 'collision'));
        final restored = queue.loadBatches().single;
        expect(restored.copyWith(attempts: 1).order, job.batch.order);
        final result = await service.run(restored, config: config);
        expect(result, isA<UploadCommitted>());
        expect(git.createCommitCalls, 1);
        expect(git.committedEntries.map((e) => e.path), [
          'trip/photo-1234567890abcdefabcdef00.jpg',
          'trip/photo-fedcba0987654321.jpg',
          'trip/album.md',
          'trip/album.json',
        ]);
        expect(git.writtenBlobs.first, 'New note\n');
        final sidecar = jsonDecode(git.writtenBlobs.last) as Map;
        expect(sidecar['order'], [
          'photo-fedcba0987654321.jpg',
          '0002.mp4',
          'photo-1234567890abcdefabcdef00.jpg',
          '0001.jpg',
          '0012.mp4',
          'photo-1234567890abcdef.jpg',
        ]);
        expect(sidecar['cover'], 'photo-fedcba0987654321.jpg');
        expect(sidecar['items'], {
          '0001.jpg': {'caption': 'New caption', 'credit': 'P'},
          'photo-1234567890abcdefabcdef00.jpg': 'Day 1',
          'photo-fedcba0987654321.jpg': 'Day 2',
        });
        expect(sidecar['credits'], 'Kay');
        expect(sidecar['summary'], 'New summary');
        expect(sidecar['next'], 11);
        expect(git.writtenBlobs.last, isNot(contains('/private/')));
        expect(finished, ['draft-one']);
        expect(queue.loadBatches(), isEmpty);
      },
    );

    test(
      'an identical photo reuses its old URL and caption, videos are named once',
      () async {
        const movieSha = 'ee50b48f94dbe918c96d0b5580281fa68ea0109b';
        const movie = 'video-ee50b48f94dbe918.mp4';
        final job = await service.enqueue(
          config: config,
          albumFolder: 'trip',
          draftId: 'repeat',
          assets: [
            fileAsset('/film.mov'),
            fileAsset('/film-copy.mp4'),
            fileAsset('/pic.jpg'),
          ],
          preset: QualityPreset.medium,
          order: [
            '/film.mov',
            '/pic.jpg',
            '0002.mp4',
            '/film-copy.mp4',
            '0001.jpg',
          ],
          coverAssetId: '/pic.jpg',
          captions: const {'/film.mov': 'Shared clip', '/pic.jpg': '   '},
        );
        for (final item in job.items) {
          await queue.putItem(
            item.copyWith(
              state: UploadItemState.blobCreated,
              blobSha: item.isVideo ? movieSha : 'old-photo',
            ),
          );
        }
        final result = await service.run(job.batch, config: config);
        expect((result as UploadCommitted).itemCount, 1);
        expect(git.committedEntries.map((e) => e.path), [
          'trip/$movie',
          'trip/album.json',
        ]);
        final sidecar = jsonDecode(git.writtenBlobs.single) as Map;
        expect(sidecar['order'], [movie, '0001.jpg', '0002.mp4']);
        expect(sidecar['cover'], '0001.jpg');
        expect(sidecar['items'][movie], 'Shared clip');
        expect(sidecar['items']['0001.jpg'], {
          'caption': 'Original',
          'credit': 'P',
        });
        expect(finished, ['repeat']);
      },
    );

    test(
      'two new photos with a shared prefix get separate content names and positions',
      () async {
        final job = await service.enqueue(
          config: config,
          albumFolder: 'empty',
          isNewAlbum: true,
          draftId: 'new',
          assets: [fileAsset('/a.jpg'), fileAsset('/b.jpg')],
          preset: QualityPreset.medium,
          order: ['/b.jpg', '/a.jpg'],
          coverAssetId: '/a.jpg',
        );
        const start = '0123456789012345';
        await queue.putItem(
          job.items.first.copyWith(
            state: UploadItemState.blobCreated,
            blobSha: '${start}111111111111111111111111',
          ),
        );
        await queue.putItem(
          job.items.last.copyWith(
            state: UploadItemState.blobCreated,
            blobSha: '${start}222222222222222222222222',
          ),
        );
        expect(
          await service.run(job.batch, config: config),
          isA<UploadCommitted>(),
        );
        final sidecar = jsonDecode(git.writtenBlobs.single) as Map;
        expect(sidecar['order'], [
          'photo-${start}22222222.jpg',
          'photo-$start.jpg',
        ]);
        expect(sidecar['cover'], 'photo-$start.jpg');
        expect(git.committedEntries.map((e) => e.path), [
          'empty/photo-$start.jpg',
          'empty/photo-${start}22222222.jpg',
          'empty/album.json',
        ]);
      },
    );

    Future<UploadBatch> editOnly() async {
      await service.enqueue(
        config: config,
        albumFolder: 'trip',
        draftId: 'draft-two',
        assets: [],
        preset: QualityPreset.medium,
        order: ['0002.mp4', '0001.jpg'],
        coverFileName: '0001.jpg',
        existingCaptions: const {'0002.mp4': 'Updated'},
        summary: '',
        note: '',
      );
      return queue.loadBatches().single;
    }

    test(
      'metadata-only edit can clear summary and note, keeping high water mark',
      () async {
        final batch = await editOnly();
        expect(batch.metadataOnly, isTrue);
        final result =
            await service.run(batch, config: config) as UploadCommitted;
        expect(result.itemCount, 0);
        expect(git.committedEntries.map((e) => e.path), [
          'trip/album.md',
          'trip/album.json',
        ]);
        expect(git.committedEntries.first.sha, isNull);
        final data = jsonDecode(git.writtenBlobs.single) as Map;
        expect(data['next'], 11);
        expect(data['order'], ['0002.mp4', '0001.jpg']);
        expect(data['cover'], '0001.jpg');
        expect(data['items']['0002.mp4'], 'Updated');
        expect(data, isNot(contains('summary')));
        expect(finished, ['draft-two']);
      },
    );

    test(
      'a landed draft replays cleanup only, never the metadata write',
      () async {
        final batch = await editOnly();
        failCleanup = true;
        expect(await service.run(batch, config: config), isA<UploadFailed>());
        expect(git.createCommitCalls, 1);
        expect(finished, isEmpty);
        final retry = queue.loadBatches().single;
        expect(retry.landedSha, 'new-commit');
        expect(retry.landedCount, 0);
        failCleanup = false;
        expect(
          await service.run(retry, config: config),
          isA<UploadCommitted>(),
        );
        expect(git.createCommitCalls, 1);
        expect(finished, ['draft-two']);
        expect(queue.loadJobs(), isEmpty);
      },
    );

    test(
      'lost push response resolves asset references to published names, no second commit',
      () async {
        const local = '/camera/photo.jpg';
        final job = await service.enqueue(
          config: config,
          albumFolder: 'trip',
          draftId: 'draft-three',
          assets: [fileAsset(local)],
          preset: QualityPreset.medium,
          order: ['0002.mp4', local, '0001.jpg'],
          coverAssetId: local,
          captions: const {local: 'Second'},
        );
        await queue.putItem(
          job.items.single.copyWith(
            state: UploadItemState.blobCreated,
            blobSha: 'new-photo',
          ),
        );
        git.nodes.add(blob('trip/0011.jpg', 'new-photo'));
        git.blobText = jsonEncode({
          'next': 12,
          'cover': '0011.jpg',
          'order': ['0002.mp4', '0011.jpg', '0001.jpg'],
          'items': {'0011.jpg': 'Second'},
          'updated': 'yesterday',
        });
        expect(
          await service.run(job.batch, config: config),
          isA<UploadCommitted>(),
        );
        expect(git.createCommitCalls, 0);
        expect(git.createBlobCalls, 0);
        expect(finished, ['draft-three']);
      },
    );

    test(
      'missing media blocks the entire draft, even with a prepared photo',
      () async {
        final job = await service.enqueue(
          config: config,
          albumFolder: 'trip',
          draftId: 'incomplete',
          assets: [
            fileAsset('/taken.jpg'),
            fileAsset('${root.path}/missing.jpg'),
          ],
          preset: QualityPreset.medium,
          order: ['0002.mp4', '/taken.jpg', '0001.jpg'],
        );
        await queue.putItem(
          job.items.first.copyWith(
            state: UploadItemState.blobCreated,
            blobSha: 'new-photo',
          ),
        );
        expect(
          await service.run(job.batch, config: config),
          isA<UploadFailed>(),
        );
        expect(queue.loadBatches().single.state, UploadBatchState.failed);
        expect(
          queue.loadItems(job.batch.id).last.state,
          UploadItemState.pending,
        );
        expect(git.createCommitCalls, 0);
        expect(finished, isEmpty);
        await items.delete(job.items.last.id);
        expect(
          await service.run(job.batch, config: config),
          isA<UploadFailed>(),
        );
        expect(git.createCommitCalls, 0);
        expect(finished, isEmpty);
      },
    );

    test(
      'an unreadable sidecar or cancellation never consumes the draft',
      () async {
        final batch = await editOnly();
        git.blobText = '{broken';
        expect(await service.run(batch, config: config), isA<UploadFailed>());
        expect(queue.loadBatches(), isNotEmpty);
        expect(finished, isEmpty);
        expect(
          await service.run(batch, config: config, isCancelled: () => true),
          isA<UploadDeferred>(),
        );
        expect(git.createCommitCalls, 0);
        expect(finished, isEmpty);
      },
    );
  });

  test('a batch with nothing preparable burns an attempt', () async {
    final batch = batchFor('cycling_trip');
    await queue.putJob(batch, [
      UploadItem(
        id: 'item-1',
        batchId: 'batch-1',
        targetName: '0001.jpg',
        state: UploadItemState.failed,
        error: 'This item is no longer in your gallery',
      ),
    ]);

    final outcome = await service.run(batch, config: config);

    expect(outcome, isA<UploadFailed>());
    // Without the increment the batch is eligible forever and a manual retry
    // re-enters this same dead end on every pass.
    final stored = queue.loadBatches().single;
    expect(stored.state, UploadBatchState.failed);
    expect(stored.attempts, 1);
  });
}

class _RecordingMedia extends MediaPipelineService {
  final videoIds = <String>[];
  bool failVideo = false;

  @override
  Future<ProcessedMedia> processVideo({
    required AssetEntity asset,
    required QualityPreset preset,
    required String targetPath,
    void Function(double)? onProgress,
  }) async {
    videoIds.add(asset.id);
    if (failVideo) throw const MediaProcessingException('Video timed out');
    return _stage(targetPath, true);
  }

  @override
  Future<ProcessedMedia> processPhoto({
    required AssetEntity asset,
    required QualityPreset preset,
    required String targetPath,
  }) async => _stage(targetPath, false);

  ProcessedMedia _stage(String path, bool video) => ProcessedMedia(
    file: File(path)..writeAsBytesSync([video ? 1 : 2]),
    bytes: 1,
    sourceBytes: 1,
    isVideo: video,
  );
}

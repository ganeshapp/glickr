import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:glickr/core/models/album.dart';
import 'package:glickr/core/models/app_config.dart';
import 'package:glickr/core/models/media_item.dart';
import 'package:glickr/core/services/draft_store.dart';
import 'package:glickr/core/services/desktop_media.dart';

void main() {
  late Directory dir;
  final config = AppConfig(
    repoOwner: 'owner',
    repoName: 'photos',
    albumRoot: 'assets/albums',
  );
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('glickr-draft-');
    Hive.init(dir.path);
    await Hive.openBox<Map>(draftBoxName);
  });
  tearDown(() async {
    await Hive.close();
    await dir.delete(recursive: true);
  });

  DraftItem local(String name, [int? date]) =>
      DraftItem.local(fileAsset('/gallery/$name', createDateSecond: date));

  test(
    'Inbox restores an unfinished selection after restart. Splitting it never moves the originals.',
    () async {
      final inbox = destination(config, inbox: true);
      inbox.add([local('a.jpg'), local('b.mov'), local('c.jpg')..keep = false]);
      await inbox.save();
      await Hive.close();
      await Hive.openBox<Map>(draftBoxName);
      final after = destination(config, inbox: true);
      expect(after.id, inbox.id);
      expect(after.kept.length, 2);
      expect(after.items[1].video, isTrue);
      final target = destination(config);
      await moveFromInbox(after, target, {'/gallery/b.mov'});
      expect(readDraft(target.id)!.items.single.video, isTrue);
      expect(readDraft(after.id)!.items.map((e) => e.key), [
        '/gallery/a.jpg',
        '/gallery/c.jpg',
      ]);
      expect(draftsFor(config.copyWith(branch: 'other')), isEmpty);
      expect(draftsFor(config.copyWith(albumRoot: 'elsewhere')), isEmpty);
      await moveFromInbox(after, target, after.items.map((i) => i.key).toSet());
      expect(readDraft(after.id), isNull);
      expect(readDraft(target.id)!.kept.length, 3);
    },
  );

  test(
    'Draft edit persists names and captions, independent cover, flags and order',
    () async {
      final d = destination(config);
      d.title = 'Weekend';
      d.preset = QualityPreset.low;
      d.note = 'Water';
      d.summary = 'Short';
      d.add([
        local('1.jpg', 50)..caption = 'First',
        local('2.mov', 10),
        local('3.jpg', 20),
        local('4.jpg')..keep = false,
      ]);
      d.cover = '/gallery/3.jpg';
      expect(d.add([local('1.jpg')]), 0);
      d.move({'/gallery/2.mov', '/gallery/3.jpg'}, '/gallery/1.jpg');
      await d.save();
      final restored = readDraft(d.id)!;
      expect(restored.title, 'Weekend');
      expect(restored.preset, QualityPreset.low);
      expect(restored.summary, 'Short');
      expect(restored.note, 'Water');
      expect(restored.kept.map((e) => e.key), [
        '/gallery/2.mov',
        '/gallery/3.jpg',
        '/gallery/1.jpg',
      ]);
      expect(restored.kept.last.caption, 'First');
      expect(restored.effectiveCover(null), '/gallery/3.jpg');
      restored.items[1].keep = false;
      expect(restored.effectiveCover(null), '/gallery/1.jpg');
      restored.move({'/gallery/2.mov'}, null);
      expect(restored.items.last.video, isTrue);
      restored.chronological();
      expect(restored.items[2].key, '/gallery/4.jpg');
      expect(restored.items.first.video, isTrue);
    },
  );
  test(
    'Editing an existing album more than once reuses the draft and keeps live updates',
    () async {
      MediaItem photo(String name) => MediaItem(name: name, blobSha: name);
      final album = Album(
        folder: 'hills',
        items: [photo('a.jpg'), photo('b.jpg')],
      );
      final d = destination(config, album: album);
      d.add([local('extra.jpg')]);
      d.move({'/gallery/extra.jpg'}, 'a.jpg');
      await d.save();
      final newer = album.copyWith(items: [photo('b.jpg'), photo('c.jpg')]);
      final again = destination(config, album: newer);
      expect(again.id, d.id);
      expect(again.items.map((i) => i.key), [
        '/gallery/extra.jpg',
        'b.jpg',
        'c.jpg',
      ]);
      expect(again.effectiveCover(newer), 'b.jpg');
    },
  );
  test(
    'Discard and post-publication cleanup never delete an original',
    () async {
      final original = File('${dir.path}/original.png')
        ..writeAsStringSync('kept');
      final d = destination(config)
        ..add([DraftItem.local(fileAsset(original.path))]);
      await d.save();
      await finishDraft(d.id);
      await finishDraft(d.id);
      expect(readDraft(d.id), isNull);
      expect(original.readAsStringSync(), 'kept');
    },
  );

  DraftItem shared(int id, String batch) {
    final digest = id.toRadixString(16).padLeft(64, '0');
    final path =
        '/app/draft_media/$batch-00000001-$digest.${id.isEven ? "jpg" : "mp4"}';
    return DraftItem.local(fileAsset(path));
  }

  test(
    'Repeated shares deduplicate by content and preserve Leave out',
    () async {
      for (final n in [23, 5]) {
        final d = destination(config);
        d.add(List.generate(n, (i) => shared(i, 'original')));
        d.items.first.keep = false;
        await d.save();
        final saved = readDraft(d.id)!;
        final added = saved.add(
          List.generate(n == 5 ? 4 : n, (i) => shared(i, 'retry')),
        );
        expect(added, 0);
        expect(saved.items.length, n);
        expect(saved.kept.length, n - 1);
        expect(saved.add([shared(n, 'retry'), shared(n, 'alias')]), 1);
      }
    },
  );

  test(
    'Adding directly and from Inbox during upload keeps the next edit separate',
    () async {
      final d = destination(config)..title = 'Underwater Hockey';
      d.add(List.generate(23, (i) => shared(i, 'first')));
      await d.save();
      final inbox = destination(config, inbox: true)..add([
        shared(1, 'later'),
        shared(23, 'later')..caption = 'New clip',
        shared(24, 'later'),
      ]);
      await inbox.save();
      await moveFromInbox(
        inbox,
        d,
        inbox.items.map((i) => i.key).toSet(),
        afterBatch: 'job',
      );
      expect(readDraft(inbox.id), isNull);
      final queued = readDraft(d.id)!;
      queued.add([shared(25, 'third'), shared(26, 'third')], afterBatch: 'job');
      await queued.save();
      // Stopping the job and editing instead would have access to all 27.
      expect(readDraft(d.id)!.kept.length, 27);
      await Hive.close();
      await Hive.openBox<Map>(draftBoxName);
      for (var i = 0; i < 2; i++) {
        await finishDraft(d.id, batchId: 'job', folder: 'underwater_hockey');
      }
      final next = readDraft(d.id)!;
      expect(next.folder, 'underwater_hockey');
      expect(next.kept.length, 4);
      expect(next.items.first.caption, 'New clip');
      expect(next.items.every((e) => e.afterBatch == null), isTrue);
      final album = Album(
        folder: next.folder!,
        items: [MediaItem(name: 'original.jpg', blobSha: 'abc')],
      );
      final edit = destination(config, album: album);
      expect(edit.id, d.id);
      expect(edit.items.first.key, 'original.jpg');
      expect(edit.items.length, 5);
      await finishDraft(d.id, batchId: 'later', folder: next.folder);
      expect(readDraft(d.id), isNull);
    },
  );
}

import 'dart:io';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:path/path.dart' as p;
import 'package:photo_manager/photo_manager.dart';
import 'package:uuid/uuid.dart';

import '../models/album.dart';
import '../models/app_config.dart';
import '../platform.dart';
import 'desktop_media.dart';

const draftBoxName = 'album_drafts';
Box<Map> get draftBox => Hive.box<Map>(draftBoxName);
String draftScope(AppConfig config) =>
    '${config.repoSlug}@${config.branch}:${config.albumRoot}';

/// A local asset carries enough data to display it immediately on relaunch.
/// A published item only needs its stable basename. Neither is an array index.
class DraftItem {
  DraftItem(
    this.key, {
    this.asset,
    this.caption,
    this.keep = true,
    this.afterBatch,
  });
  DraftItem.local(AssetEntity media) : this(media.id, asset: media);
  final String key;
  final AssetEntity? asset;
  String? caption;
  bool keep;
  // A running job owns a fixed snapshot. New arrivals remain local for
  // the next edit, even when this job completes while the app is closed.
  String? afterBatch;
  String get identity => sharedFileFingerprint(key) ?? key;
  bool get local => asset != null;
  bool get video => asset?.type == AssetType.video;
  Map<String, dynamic> toMap() => {
    'key': key,
    'caption': caption,
    'keep': keep,
    if (afterBatch != null) 'afterBatch': afterBatch,
    if (asset != null) ...{
      'type': asset!.typeInt,
      'w': asset!.width,
      'h': asset!.height,
      'duration': asset!.duration,
      'date': asset!.createDateSecond,
      'orientation': asset!.orientation,
      'mime': asset!.mimeType,
    },
  };
  factory DraftItem.fromMap(Map m) => DraftItem(
    m['key'],
    caption: m['caption'],
    keep: m['keep'] ?? true,
    afterBatch: m['afterBatch'],
    asset:
        m['type'] == null
            ? null
            : AssetEntity(
              id: m['key'],
              typeInt: m['type'],
              width: m['w'],
              height: m['h'],
              duration: m['duration'],
              createDateSecond: m['date'],
              orientation: m['orientation'] ?? 0,
              mimeType: m['mime'],
            ),
  );
}

class AlbumDraft {
  AlbumDraft({
    required this.scope,
    required this.preset,
    this.folder,
    this.inbox = false,
    this.title = '',
    this.note,
    this.summary,
    this.cover,
    this.publishedBatchId,
    this.incomingBatchIds = const [],
    List<DraftItem>? items,
    String? id,
    this.modified = 0,
  }) : id = id ?? const Uuid().v4(),
       items = items ?? [];
  final String id;
  final String scope;
  final String? publishedBatchId;
  List<String> incomingBatchIds;
  final String? folder;
  final bool inbox;
  int modified;
  QualityPreset preset;
  String title;
  String? note, summary, cover;
  final List<DraftItem> items;
  String get label =>
      inbox
          ? 'Inbox'
          : title.trim().isEmpty
          ? 'Untitled album'
          : title.trim();
  Iterable<DraftItem> get kept => items.where((i) => i.keep);
  Iterable<AssetEntity> get local =>
      items.map((i) => i.asset).whereType<AssetEntity>();

  /// Never let a stale draft publish a reference to a removed photo. Include
  /// items added on the site since the draft was made.
  void reconcile(Album album) {
    assert(folder == album.folder);
    title = album.title;
    final names = album.allInDisplayOrder.map((i) => i.name).toSet();
    items.removeWhere((i) => !i.local && !names.contains(i.key));
    names.removeAll(items.map((i) => i.key));
    // On the first edit after a running upload, start with the published order.
    if (publishedBatchId != null && items.every((i) => i.local)) {
      items.insertAll(0, names.map(DraftItem.new));
    } else {
      items.addAll(names.map(DraftItem.new));
    }
    if (cover != null && !items.any((i) => i.key == cover)) cover = null;
  }

  String? effectiveCover(Album? album) {
    final wanted = cover ?? album?.cover?.name;
    String? first;
    for (final entry in kept) {
      if (entry.local
          ? entry.video
          : album?.itemNamed(entry.key)?.isImage != true) {
        continue;
      }
      first ??= entry.key;
      if (entry.key == wanted) return wanted;
    }
    return first;
  }

  int add(Iterable<DraftItem> entries, {String? afterBatch}) {
    final known = {for (final e in items) e.identity: e};
    var count = 0;
    for (final e in entries) {
      final existing = known[e.identity];
      if (existing != null) {
        // Replaying a share must not undo the user's Leave out choices.
        if (!isSharedCopy(existing.key) && afterBatch == null) {
          existing.keep = true;
        }
        continue;
      }
      known[e.identity] = e;
      e.afterBatch = afterBatch;
      items.add(e);
      count++;
    }
    return count;
  }

  void move(Set<String> keys, String? before) {
    if (keys.contains(before)) return;
    final moved = items.where((i) => keys.contains(i.key)).toList();
    items.removeWhere((i) => keys.contains(i.key));
    final index = items.indexWhere((i) => i.key == before);
    items.insertAll(index < 0 ? items.length : index, moved);
  }

  /// Undated and already published items stay in place.
  int chronological() {
    final indices = [
      for (var j = 0; j < items.length; j++)
        if ((items[j].asset?.createDateSecond ?? 0) > 0) j,
    ];
    final sorted =
        indices.toList()..sort((a, b) {
          final c = items[a].asset!.createDateSecond!.compareTo(
            items[b].asset!.createDateSecond!,
          );
          return c == 0 ? a.compareTo(b) : c;
        });
    final temp = sorted.map((i) => items[i]).toList();
    for (var i = 0; i < indices.length; i++) {
      items[indices[i]] = temp[i];
    }
    return indices.length;
  }

  Map<String, dynamic> toMap() => {
    'id': id,
    'scope': scope,
    if (publishedBatchId != null) 'publishedBatchId': publishedBatchId,
    if (incomingBatchIds.isNotEmpty) 'incomingBatchIds': incomingBatchIds,
    'folder': folder,
    'inbox': inbox,
    'modified': modified,
    'preset': preset.name,
    'title': title,
    'summary': summary,
    'note': note,
    'cover': cover,
    'items': items.map((e) => e.toMap()).toList(),
  };
  factory AlbumDraft.fromMap(Map m) => AlbumDraft(
    id: m['id'],
    scope: m['scope'],
    publishedBatchId: m['publishedBatchId'],
    incomingBatchIds: List<String>.from(m['incomingBatchIds'] ?? const []),
    folder: m['folder'],
    inbox: m['inbox'],
    modified: m['modified'],
    preset: QualityPreset.fromName(m['preset']),
    title: m['title'],
    summary: m['summary'],
    note: m['note'],
    cover: m['cover'],
    items: (m['items'] as List).cast<Map>().map(DraftItem.fromMap).toList(),
  );
  Future<void> save() {
    modified = DateTime.now().microsecondsSinceEpoch;
    return draftBox.put(id, toMap());
  }
}

AlbumDraft? readDraft(String id) {
  final raw = draftBox.get(id);
  return raw == null ? null : AlbumDraft.fromMap(raw);
}

List<AlbumDraft> draftsFor(AppConfig config) =>
    draftBox.values
        .where((m) => m['scope'] == draftScope(config))
        .map(AlbumDraft.fromMap)
        .toList()
      ..sort((a, b) => b.modified.compareTo(a.modified));

AlbumDraft destination(AppConfig config, {Album? album, bool inbox = false}) {
  if (inbox || album != null) {
    for (final draft in draftsFor(config)) {
      if (inbox ? draft.inbox : draft.folder == album!.folder) {
        if (album != null) draft.reconcile(album);
        return draft;
      }
    }
  }
  final d = AlbumDraft(
    scope: draftScope(config),
    preset: config.quality,
    inbox: inbox,
    folder: album?.folder,
    title: album?.title ?? '',
  );
  if (album != null) d.reconcile(album);
  return d;
}

/// Persist the destination before removing anything from the Inbox. A crash in
/// between leaves a recoverable duplicate rather than a lost selection.
Future<void> moveFromInbox(
  AlbumDraft inbox,
  AlbumDraft target,
  Set<String> ids, {
  String? afterBatch,
}) async {
  if (!inbox.inbox || target.inbox || inbox.scope != target.scope) {
    throw ArgumentError('Invalid destination');
  }
  target.add(
    inbox.items
        .where((i) => ids.contains(i.key))
        .map((i) => DraftItem.fromMap(i.toMap())..keep = true),
    afterBatch: afterBatch,
  );
  await target.save();
  inbox.items.removeWhere((i) => ids.contains(i.key));
  if (inbox.items.isEmpty) {
    await draftBox.delete(inbox.id);
  } else {
    await inbox.save();
  }
  await releaseUnreferenced(ids);
}

/// Only Android shares are copied. Never unlink a desktop original or a
/// MediaStore ID, including when the user discards an entire draft.
Future<void> releaseUnreferenced(Iterable<String> ids) async {
  if (!Platform.isAndroid) return;
  final dir = p.join((await appDataDir()).path, 'draft_media');
  final used = {
    for (final m in draftBox.values)
      for (final item in m['items']) item['key'],
  };
  for (final key in ids) {
    if (p.dirname(key) != dir || used.contains(key)) continue;
    try {
      await File(key).delete();
    } on FileSystemException {
      /* Already gone. */
    }
  }
}

Future<void> finishDraft(String id, {String? batchId, String? folder}) async {
  if (!Hive.isBoxOpen(draftBoxName)) return;
  final draft = readDraft(id);
  if (draft == null) return;
  if (batchId != null && draft.publishedBatchId == batchId) return;
  final additions =
      batchId == null
          ? <DraftItem>[]
          : draft.items
              .where((item) => item.local && item.afterBatch == batchId)
              .toList();
  if (additions.isEmpty) {
    await draftBox.delete(id);
  } else {
    // Replace in a single Hive write. If cleanup is interrupted, the
    // publishedBatchId prevents a restart from deleting the new draft.
    for (final item in additions) {
      item.afterBatch = null;
    }
    await AlbumDraft(
      id: id,
      scope: draft.scope,
      preset: draft.preset,
      folder: folder!,
      title: draft.title,
      items: additions,
      publishedBatchId: batchId,
      incomingBatchIds: draft.incomingBatchIds,
    ).save();
  }
  await releaseUnreferenced(draft.local.map((a) => a.id));
}

bool isSharedCopy(String key) =>
    p.isAbsolute(key) && p.basename(p.dirname(key)) == 'draft_media';

final _digestSuffix = RegExp(r'-([0-9a-f]{64})$');
String? sharedFileFingerprint(String path) =>
    isSharedCopy(path)
        ? _digestSuffix.firstMatch(p.basenameWithoutExtension(path))?.group(1)
        : null;

String mediaIdentity(AssetEntity asset) =>
    sharedFileFingerprint(asset.id) ?? asset.id;

Future<void> cleanIncomingCopies(List<AssetEntity> files) =>
    releaseUnreferenced(files.map((a) => a.id));

/// Stable per-batch paths make a replay safe across process death. Copy before
/// acknowledgement because the provider's URI grant may be short lived.
Future<List<AssetEntity>> copyIncoming(String batch, List<String> paths) async {
  final dir = await Directory(
    p.join((await appDataDir()).path, 'draft_media'),
  ).create(recursive: true);
  final assets = <AssetEntity>[];
  for (final path in paths) {
    final target = File(
      p.join(dir.path, '${p.basename(batch)}-${p.basename(path)}'),
    );
    if (!await target.exists()) {
      final tmp = File('${target.path}.part');
      try {
        await File(path).copy(tmp.path);
        await tmp.rename(target.path);
      } finally {
        if (await tmp.exists()) await tmp.delete();
      }
    }
    assets.add(await readFileAsset(target.path));
  }
  return assets;
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;
import 'package:photo_manager/photo_manager.dart';
import 'package:uuid/uuid.dart';

import '../models/album.dart';
import '../models/app_config.dart';
import '../models/upload_job.dart';
import '../utils/album_captions.dart';
import '../utils/album_conventions.dart';
import 'commit_service.dart';
import 'desktop_media.dart';
import 'draft_store.dart';
import 'git_data_service.dart';
import 'github_rate_gate.dart';
import 'media_cache_service.dart';
import 'media_pipeline_service.dart';
import 'upload_queue_service.dart';

/// What the engine is doing right now, for the upload tray.
class UploadProgress {
  final String batchId;
  final String albumFolder;

  /// 0..1 across the whole batch, including preparation and the final save.
  final double progress;

  /// Completed work in the current phase.
  final int done;
  final int total;
  final String? currentLabel;
  final String? itemId;
  final int prepared;
  final int uploaded;
  final bool committing;

  /// Sub-progress from the encoder or the HTTP client.
  final double? itemProgress;

  const UploadProgress({
    required this.batchId,
    required this.albumFolder,
    required this.progress,
    required this.done,
    required this.total,
    this.currentLabel,
    this.itemProgress,
    this.itemId,
    this.prepared = 0,
    this.uploaded = 0,
    this.committing = false,
  });
}

/// Result of running one batch.
sealed class UploadOutcome {
  const UploadOutcome();
}

class UploadCommitted extends UploadOutcome {
  final String commitSha;
  final int itemCount;
  final int skippedCount;
  const UploadCommitted({
    required this.commitSha,
    required this.itemCount,
    this.skippedCount = 0,
  });
}

/// Stopped for a reason that will clear on its own - offline, waiting for
/// Wi-Fi, rate-limited. The batch stays queued and no attempt is burned.
class UploadDeferred extends UploadOutcome {
  final String reason;
  final DateTime? retryAfter;
  const UploadDeferred(this.reason, {this.retryAfter});
}

class UploadFailed extends UploadOutcome {
  final String message;
  const UploadFailed(this.message);
}

/// Stages, compresses, uploads and commits a batch of media.
///
/// The shape of this class is dictated by one requirement: an upload of thirty
/// photos over a flaky mobile connection must be able to die at any point and
/// pick up where it left off. That is why every blob sha is persisted the
/// instant it comes back, and why filenames are assigned late.
class UploadService {
  static const _uuid = Uuid();

  final GitDataService _git;
  final CommitService _commits;
  final UploadQueueService _queue;
  final MediaPipelineService _media;
  final MediaCacheService _cache;
  final _transfers = <String, CancelToken>{};

  /// No ref update is cancellable. This only interrupts sending media bytes.
  void cancelTransfer(String batchId) => _transfers.remove(batchId)?.cancel();
  final Future<void> Function(String)? _finishDraft;

  UploadService({
    required GitDataService git,
    required CommitService commits,
    required UploadQueueService queue,
    required MediaPipelineService media,
    required MediaCacheService cache,
    Future<void> Function(String)? onDraftPublished,
  }) : _git = git,
       _commits = commits,
       _queue = queue,
       _media = media,
       _cache = cache,
       _finishDraft = onDraftPublished;

  /// Build a batch from picked assets and persist it before doing any work.
  ///
  /// Stage under private names so no client-side path or ID can ever be
  /// exposed. Public names are assigned only after the final bytes are known.
  Future<UploadJob> enqueue({
    required AppConfig config,
    required List<AssetEntity> assets,
    required String albumFolder,
    required QualityPreset preset,
    bool isNewAlbum = false,
    String? summary,
    String? note,
    Album? existingAlbum,
    Map<String, String> captions = const {},
    String? coverAssetId,
    String? coverFileName,
    List<String>? order,
    Map<String, String> existingCaptions = const {},
    String? draftId,
  }) async {
    final batchId = _uuid.v4();

    // A cover is a reference, never a reason to change the selection order.
    // Only local asset IDs are persisted here. File names are resolved after
    // reading the current branch, including on each retry.
    if (isNewAlbum && assets.isEmpty) {
      throw ArgumentError('Add a photo or video to create an album.');
    }
    final items = <UploadItem>[];
    for (final asset in assets) {
      final ext = targetExtensionFor(asset);
      items.add(
        UploadItem(
          id: _uuid.v4(),
          batchId: batchId,
          sourceAssetId: asset.id,
          targetName: 'stage-${items.length.toString().padLeft(6, '0')}$ext',
          caption: captions[asset.id],
          isVideo: asset.type == AssetType.video,
        ),
      );
    }

    final batch = UploadBatch(
      id: batchId,
      albumFolder: albumFolder,
      createdAt: DateTime.now(),
      isNewAlbum: isNewAlbum,
      summary: summary,
      note: note,
      qualityPresetName: preset.name,
      draftId: draftId,
      assetCount: items.length,
      order:
          order != null
              ? List.of(order)
              : [
                if (existingAlbum != null)
                  ...existingAlbum.allInDisplayOrder.map((item) => item.name),
                for (final asset in assets) asset.id,
              ],
      coverAssetId: coverAssetId,
      coverFileName: coverFileName,
      existingCaptions: Map.of(existingCaptions),
    );

    await _queue.putJob(batch, items);
    return UploadJob(batch: batch, items: items);
  }

  /// Run one batch to completion: compress, upload blobs, land one commit.
  Future<UploadOutcome> run(
    UploadBatch batch, {
    required AppConfig config,
    void Function(UploadProgress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    bool cancelled() => isCancelled?.call() ?? false;
    const stopped = UploadDeferred('Cancelled');
    if (cancelled()) return stopped;
    final items = _queue.loadItems(batch.id);
    if (batch.landedSha != null) {
      return _finishPublishedDraft(batch);
    }
    if (batch.editsAlbum &&
        batch.assetCount != null &&
        items.length != batch.assetCount) {
      return _failBatch(
        batch,
        'Missing queued media. Cancel and reopen the draft.',
      );
    }
    if (items.isEmpty && !batch.metadataOnly) {
      await _queue.removeBatch(batch.id);
      return const UploadFailed('This upload had no items left');
    }

    await _queue.putBatch(
      batch.copyWith(state: UploadBatchState.running, clearError: true),
    );

    int? current;
    var uploading = false;
    var committing = false;
    String label(int index) {
      final kind = items[index].isVideo ? 'video' : 'photo';
      return '${uploading ? 'Uploading' : 'Preparing'} $kind ${index + 1} of ${items.length}';
    }

    void report([double? fraction]) {
      if (cancelled() || onProgress == null) return;
      final index = current;
      final prepared =
          items.where((i) => i.state != UploadItemState.pending).length;
      final uploaded =
          items
              .where(
                (i) =>
                    i.state == UploadItemState.blobCreated ||
                    i.state == UploadItemState.done,
              )
              .length;
      final part = fraction?.clamp(0.0, 1.0);
      // Preparation is measured by item count. Only once all sizes are known
      // can the transfer be weighted by bytes without moving backwards.
      final job = UploadJob(batch: batch, items: items);
      final ready =
          items.isEmpty
              ? 1.0
              : (prepared + (uploading ? 0.0 : part ?? 0.0)) / items.length;
      final inFlight =
          uploading && index != null && job.totalBytes > 0
              ? (part ?? 0.0) * items[index].stagedBytes / job.totalBytes
              : 0.0;
      final progress =
          committing ? 0.98 : 0.35 * ready + 0.63 * (job.progress + inFlight);
      onProgress(
        UploadProgress(
          batchId: batch.id,
          albumFolder: batch.albumFolder,
          progress: progress.clamp(0.0, 0.98),
          done: uploading ? uploaded : prepared,
          total: job.total,
          prepared: prepared,
          uploaded: uploaded,
          committing: committing,
          itemId: index == null ? null : items[index].id,
          currentLabel: index == null ? 'Saving to GitHub' : label(index),
          itemProgress: part,
        ),
      );
    }

    try {
      // ---- Stage 1: compress everything that still needs it -------------
      Directory? staging;

      for (var index = 0; index < items.length; index++) {
        if (cancelled()) return stopped;
        final item = items[index];
        if (item.state != UploadItemState.pending &&
            item.state != UploadItemState.staged &&
            !(batch.editsAlbum && item.state == UploadItemState.failed)) {
          continue;
        }

        current = index;
        // A resumed batch can contain a mix of ready files, pending
        // selections and uploaded blobs. Only redo missing or partial files.
        final path = item.stagedPath;
        if (path != null) {
          final stat = await File(path).stat();
          if (cancelled()) return stopped;
          if (stat.type == FileSystemEntityType.file &&
              stat.size > 0 &&
              (item.stagedBytes <= 0 || stat.size == item.stagedBytes)) {
            if (item.state != UploadItemState.staged ||
                item.stagedBytes != stat.size ||
                item.error != null) {
              items[index] = item.copyWith(
                state: UploadItemState.staged,
                stagedBytes: stat.size,
                clearError: true,
              );
              await _queue.putItem(items[index]);
            }
            continue;
          }
        }
        if (item.state != UploadItemState.pending || item.error != null) {
          items[index] = item.copyWith(
            state: UploadItemState.pending,
            clearError: true,
          );
          await _queue.putItem(items[index]);
          if (cancelled()) return stopped;
        }
        report();
        try {
          staging ??= await UploadQueueService.stagingDir(batch.id);
          if (cancelled()) return stopped;
          final processed = await _stage(
            item: item,
            batch: batch,
            staging: staging,
            cancelled: cancelled,
            onVideoProgress:
                item.isVideo
                    ? (v) {
                      if (!uploading && current == index) report(v);
                    }
                    : null,
          );
          if (cancelled()) return stopped;
          items[index] = item.copyWith(
            state: UploadItemState.staged,
            stagedPath: processed.file.path,
            stagedBytes: processed.bytes,
            clearError: true,
          );
        } on MediaProcessingException catch (e) {
          if (cancelled()) return stopped;
          // A draft must retain every selected file for a manual retry.
          if (batch.editsAlbum) rethrow;
          items[index] = item.copyWith(
            state: UploadItemState.failed,
            error: '${label(index)}. ${e.message}',
          );
        }
        await _queue.putItem(items[index]);
      }

      // ---- Stage 2: one blob per file, resumable -------------------------
      uploading = true;
      for (var index = 0; index < items.length; index++) {
        if (cancelled()) return stopped;
        final item = items[index];
        if (item.state != UploadItemState.staged) continue;
        current = index;
        report();
        final bytes = await File(item.stagedPath!).readAsBytes();
        if (cancelled()) return stopped;
        if (bytes.isEmpty || bytes.length != item.stagedBytes) {
          throw const MediaProcessingException(
            'The prepared file changed. Retry to prepare it again.',
          );
        }
        final transfer = _transfers[batch.id] = CancelToken();
        final String sha;
        try {
          sha = await _git.createBlob(
            config.repoOwner,
            config.repoName,
            bytes,
            cancelToken: transfer,
            onProgress: (sent, total) {
              if (total > 0 && current == index && !transfer.isCancelled) {
                report(sent / total);
              }
            },
          );
        } finally {
          _transfers.remove(batch.id);
        }
        if (cancelled()) return stopped;
        // Persist immediately. The next run can continue with the next file.
        items[index] = item.copyWith(
          state: UploadItemState.blobCreated,
          blobSha: sha,
          clearError: true,
        );
        await _queue.putItem(items[index]);
        if (cancelled()) return stopped;
        // The cache is optional. A slow disk must not stall publication.
        try {
          await _cache
              .seed(
                blobSha: sha,
                bytes: bytes,
                fileExtension: p.extension(item.targetName),
              )
              .timeout(const Duration(seconds: 10));
        } catch (_) {
          // The viewer can fetch this blob on demand.
        }
      }

      final uploadable =
          items.where((i) => i.state == UploadItemState.blobCreated).toList();
      final skipped =
          items.where((i) => i.state == UploadItemState.failed).length;

      if (isCancelled?.call() ?? false) {
        return const UploadDeferred('Cancelled');
      }
      if (batch.editsAlbum && uploadable.length != items.length) {
        return _failBatch(
          batch,
          'Some files could not be prepared. Reopen the draft to check them.',
        );
      }
      if (uploadable.isEmpty && !batch.metadataOnly) {
        return _failBatch(batch, 'Nothing could be prepared for upload');
      }

      // ---- Stage 3: one commit ------------------------------------------
      current = null;
      committing = true;
      report();
      if (cancelled()) return stopped;
      var added = 0;
      final outcome = await _commits.commit(
        config: config,
        message:
            batch.isNewAlbum
                ? 'glickr: create album ${batch.albumFolder}'
                : 'glickr: update album ${batch.albumFolder}',
        // Rebuild against the live tree on every attempt. Blob addresses
        // survive a rebase even when media names or positions have changed.
        buildEntries: (tree) async {
          if (cancelled()) throw const MediaProcessingException('Cancelled');
          final entries = await _buildEntries(config, batch, uploadable, tree);
          if (cancelled()) throw const MediaProcessingException('Cancelled');
          added = entries.where((e) => isRenderableName(e.path)).length;
          return entries;
        },
      );

      if (cancelled()) return stopped;
      final commitSha = switch (outcome) {
        CommitApplied(commitSha: final sha) => sha,
        CommitNoop(:final commitSha) => commitSha,
      };

      if (batch.draftId != null) {
        final published = batch.copyWith(
          landedSha: commitSha,
          landedCount: added,
        );
        await _queue.putBatch(published);
        return _finishPublishedDraft(published);
      }
      for (final item in uploadable) {
        await _queue.putItem(item.copyWith(state: UploadItemState.done));
      }
      await _queue.removeBatch(batch.id);

      return UploadCommitted(
        commitSha: commitSha,
        itemCount: added,
        skippedCount: skipped,
      );
    } catch (e) {
      if (isCancelled?.call() ?? false) {
        return const UploadDeferred('Cancelled');
      }
      // A local encoder or file-read timeout is actionable immediately.
      // Connectivity changes cannot fix a broken clip or inaccessible media.
      final deferred = uploading ? _deferralFor(e) : null;
      if (deferred != null) {
        await _queue.putBatch(batch.copyWith(state: UploadBatchState.waiting));
        return deferred;
      }
      final index = current;
      final detail = e is MediaProcessingException ? e.message : e.toString();
      final message = index == null ? detail : '${label(index)}. $detail';
      if (index != null) {
        await _queue.putItem(items[index].copyWith(error: message));
        if (cancelled()) return stopped;
      }
      if (batch.editsAlbum) return _failBatch(batch, message);
      final attempts = batch.attempts + 1;
      final failed = attempts >= UploadBatch.maxAttempts;
      await _queue.putBatch(
        batch.copyWith(
          state: failed ? UploadBatchState.failed : UploadBatchState.queued,
          attempts: attempts,
          error: message,
        ),
      );
      return UploadFailed(message);
    }
  }

  Future<UploadFailed> _failBatch(UploadBatch batch, String error) async {
    await _queue.putBatch(
      batch.copyWith(
        state: UploadBatchState.failed,
        attempts: batch.attempts + 1,
        error: error,
      ),
    );
    return UploadFailed(error);
  }

  Future<UploadOutcome> _finishPublishedDraft(UploadBatch batch) async {
    try {
      final finish = _finishDraft;
      if (finish != null) {
        await finish(batch.draftId!);
      } else {
        await finishDraft(
          batch.draftId!,
          batchId: batch.id,
          folder: batch.albumFolder,
        );
      }
      await _queue.removeBatch(batch.id);
      return UploadCommitted(
        commitSha: batch.landedSha!,
        itemCount: batch.landedCount ?? batch.assetCount ?? 0,
      );
    } catch (_) {
      // A local cleanup problem after a successful push is not a reason to
      // replay edits on top of a potentially newer remote album.
      return _failBatch(
        batch,
        'Album published. Retry to clear the saved draft.',
      );
    }
  }

  Future<ProcessedMedia> _stage({
    required UploadItem item,
    required UploadBatch batch,
    required Directory staging,
    required bool Function() cancelled,
    void Function(double)? onVideoProgress,
  }) async {
    final assetId = item.sourceAssetId;
    if (assetId == null) {
      throw const MediaProcessingException('This item is no longer available');
    }
    final asset = await resolveMediaAsset(assetId).timeout(
      const Duration(minutes: 2),
      onTimeout:
          () =>
              throw const MediaProcessingException(
                'Reading the original took too long. Retry or leave it out.',
              ),
    );
    if (cancelled()) throw const MediaProcessingException('Cancelled');
    if (asset == null) {
      // The user deleted it from their gallery after queueing.
      throw const MediaProcessingException(
        'This item is no longer in your gallery',
      );
    }

    final target = p.join(staging.path, item.targetName);
    final processed =
        asset.type == AssetType.video
            ? await _media.processVideo(
              asset: asset,
              preset: batch.preset,
              targetPath: target,
              onProgress: onVideoProgress,
            )
            : await _media.processPhoto(
              asset: asset,
              preset: batch.preset,
              targetPath: target,
            );

    if (processed.bytes > MediaPipelineService.maxFileBytes) {
      await processed.file.delete().catchError((_) => processed.file);
      throw MediaProcessingException(
        '${item.displayLabel} is ${formatBytes(processed.bytes)} after '
        'compression (limit '
        '${formatBytes(MediaPipelineService.maxFileBytes)}). '
        'Try a shorter clip or a lower quality.',
      );
    }
    return processed;
  }

  /// Resolve all names against a single live tree so the media, text and
  /// layout move together, even after a retry or a late filename collision.
  Future<List<TreeEntry>> _buildEntries(
    AppConfig config,
    UploadBatch batch,
    List<UploadItem> items,
    TreeSnapshot tree,
  ) async {
    final folder = batch.albumFolder;
    final prefix = '${config.albumFolderPath(folder)}/';
    if (tree.truncated) throw StateError('The album listing is incomplete.');
    final files = <String, TreeNode>{};
    for (final node in tree.nodes) {
      if (!node.isBlob || !node.path.startsWith(prefix)) continue;
      final name = node.path.substring(prefix.length);
      if (!name.contains('/')) files[name] = node;
    }

    final sidecar = files[kCaptionsFile];
    final noteFile = files[kNoteFile];
    final existing = files.keys.where(isRenderableName).toSet();
    if (batch.metadataOnly && existing.isEmpty) {
      throw StateError('The published album could not be found.');
    }
    final published = <String, String>{
      for (final name in existing) files[name]!.sha: name,
    };

    // A bad read cannot be treated as an empty sidecar. That would silently
    // remove pre-existing captions, layout and the sequence high-water mark.
    var captions = AlbumCaptions.empty(folder);
    if (sidecar != null) {
      final text = await _git.fetchBlobText(
        config.repoOwner,
        config.repoName,
        sidecar.sha,
      );
      if (text.trim().isEmpty && sidecar.size > 0) {
        throw StateError('Could not read the album metadata. Please retry.');
      }
      captions = AlbumCaptions.parse(folder, text, strict: true);
    }
    final original = captions;

    // Preserve filename behavior for older jobs queued by a previous release.
    final pad = batch.useContentNames ? captions.pad : padWidthFor(existing);
    var next =
        batch.useContentNames
            ? captions.next
            : nextSequenceNumber(
              existingNames: existing,
              highWaterMark: captions.next,
            );
    final entries = <TreeEntry>[];
    for (final caption in batch.existingCaptions.entries) {
      if (existing.contains(caption.key)) {
        captions = captions.withCaption(caption.key, caption.value);
      }
    }

    // A previously landed batch may return after a lost response. A matching
    // SHA resolves the source ID to the existing name, including for layout.
    final localNames = <String, String>{};
    for (final item in items) {
      final sha = item.blobSha!;
      var name = published[sha];
      if (name == null) {
        final ext = p.extension(item.targetName);
        name =
            batch.useContentNames
                ? _contentName(sha, ext, existing)
                : sequenceFilename(next++, ext, pad: pad);
        existing.add(name);
        published[sha] = name;
        entries.add(TreeEntry.file('$prefix$name', sha));
        captions = captions.withCaption(name, item.caption);
      } else if (batch.useContentNames &&
          item.caption?.trim().isNotEmpty == true &&
          !batch.existingCaptions.containsKey(name)) {
        // An import of the same prepared photo reuses its existing URL.
        // Blank input must not erase the caption on the published item.
        captions = captions.withCaption(name, item.caption);
      }
      if (item.sourceAssetId != null) localNames[item.sourceAssetId!] = name;
    }
    if (entries.isNotEmpty) captions = captions.withNext(next).withPad(pad);

    // A draft can interleave existing photos, clips, and local IDs in any
    // order. Never persist a device path, stale name or duplicate. Keep any
    // extra files from a newer remote version in their own relative order.
    final order = batch.order;
    if (order != null) {
      final remaining = captions.displayOrder(existing).toSet();
      final resolved = <String>[];
      for (final id in order) {
        final name = localNames[id] ?? id;
        if (remaining.remove(name)) resolved.add(name);
      }
      captions = captions.withOrder([...resolved, ...remaining]);
    }

    final cover = localNames[batch.coverAssetId] ?? batch.coverFileName;
    if (cover != null && existing.contains(cover) && isImageName(cover)) {
      captions = captions.withCover(cover);
    }

    // Retain the old first-write-only behavior of already queued uploads.
    // In drafts, null keeps the published value and an empty string clears it.
    if (batch.summary != null &&
        (batch.editsAlbum || captions.summary.isEmpty)) {
      captions = captions.withSummary(batch.summary!);
    }
    final note = batch.note?.trim();
    if (note != null && (batch.editsAlbum || noteFile == null)) {
      if (note.isEmpty) {
        if (noteFile != null) {
          entries.add(TreeEntry.delete(noteFile.path, mode: noteFile.mode));
        }
      } else {
        final bytes = Uint8List.fromList(utf8.encode('$note\n'));
        if (noteFile?.sha != gitBlobSha(bytes)) {
          final sha = await _git.createBlob(
            config.repoOwner,
            config.repoName,
            bytes,
          );
          entries.add(TreeEntry.file('$prefix$kNoteFile', sha));
        }
      }
    }

    // Ignore 'updated' when comparing values, so re-running a successful
    // batch cannot cause a second commit solely to update the timestamp.
    final stamp = DateTime.utc(2000);
    if (captions.encode(updatedAt: stamp) !=
        original.encode(updatedAt: stamp)) {
      final sha = await _git.createBlob(
        config.repoOwner,
        config.repoName,
        Uint8List.fromList(utf8.encode(captions.encode())),
      );
      entries.add(TreeEntry.file('$prefix$kCaptionsFile', sha));
    }
    return entries;
  }

  /// The SHA comes from GitHub after uploading the processed file. An exact
  /// content match has already been reused above. If a different file owns
  /// the short name, extend the prefix rather than replacing its contents.
  String _contentName(String sha, String ext, Set<String> taken) {
    final kind = ext == '.mp4' ? 'video' : 'photo';
    for (var length = 16; length < sha.length; length += 8) {
      final name = '$kind-${sha.substring(0, length)}$ext';
      if (!taken.contains(name)) return name;
    }
    var name = '$kind-$sha$ext';
    var suffix = 2;
    while (taken.contains(name)) {
      name = '$kind-$sha-${suffix++}$ext';
    }
    return name;
  }

  /// Classify an error as "will clear on its own" rather than a failure.
  ///
  /// Getting this wrong in either direction is costly: treating a tunnel as a
  /// failure burns the retry budget and greets the user with three false
  /// errors, while treating a real failure as transient loops forever.
  UploadDeferred? _deferralFor(Object error) {
    if (error is RateBudgetExhausted) {
      return UploadDeferred(
        'GitHub limits uploads to 500 files an hour',
        retryAfter: error.resumesAt,
      );
    }
    final message = error.toString().toLowerCase();
    if (message.contains('no internet') ||
        message.contains('connection') ||
        message.contains('timed out') ||
        message.contains('timeout') ||
        message.contains('socket')) {
      return const UploadDeferred('Waiting for a connection');
    }
    if (message.contains('rate limit') || message.contains('throttl')) {
      return const UploadDeferred('GitHub is rate-limiting requests');
    }
    return null;
  }
}

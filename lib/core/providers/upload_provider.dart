import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../models/app_config.dart';
import '../models/upload_job.dart';
import '../platform.dart';
import '../services/upload_service.dart';
import 'albums_provider.dart';
import 'config_provider.dart';
import 'services_provider.dart';

part 'upload_provider.g.dart';

/// Everything the upload tray needs to render.
class UploadQueueState {
  final List<UploadJob> jobs;

  /// The batch currently running, if any.
  final String? activeBatchId;
  final UploadProgress? progress;

  /// Set while the queue is parked for a reason that will clear on its own.
  final String? waitingReason;
  final DateTime? retryAfter;

  /// The last batch that landed, so the tray can show a success state with a
  /// "View" action before dismissing itself.
  final String? completedFolder;
  final int completedCount;
  final int skippedCount;

  const UploadQueueState({
    this.jobs = const [],
    this.activeBatchId,
    this.progress,
    this.waitingReason,
    this.retryAfter,
    this.completedFolder,
    this.completedCount = 0,
    this.skippedCount = 0,
  });

  bool get isBusy => activeBatchId != null;
  bool get hasWork => jobs.isNotEmpty;
  bool containsDraft(String id) => jobs.any((job) => job.batch.draftId == id);
  bool get isWaiting => waitingReason != null;

  /// At the last step GitHub can already have changed the branch. Never
  /// unlock the draft for editing while that request or its cleanup runs.
  bool canCancelBatch(String id) =>
      !(activeBatchId == id && progress?.committing == true) &&
      jobs.any((j) => j.batch.id == id && j.batch.landedSha == null);

  bool get hasFailures =>
      jobs.any((j) => j.batch.state == UploadBatchState.failed);

  int get pendingItemCount =>
      jobs.fold(0, (sum, j) => sum + (j.total - j.completed));

  UploadQueueState copyWith({
    List<UploadJob>? jobs,
    String? activeBatchId,
    UploadProgress? progress,
    String? waitingReason,
    DateTime? retryAfter,
    String? completedFolder,
    int? completedCount,
    int? skippedCount,
    bool clearActive = false,
    bool clearWaiting = false,
    bool clearCompleted = false,
  }) {
    return UploadQueueState(
      jobs: jobs ?? this.jobs,
      activeBatchId: clearActive ? null : (activeBatchId ?? this.activeBatchId),
      progress: clearActive ? null : (progress ?? this.progress),
      waitingReason:
          clearWaiting ? null : (waitingReason ?? this.waitingReason),
      retryAfter: clearWaiting ? null : (retryAfter ?? this.retryAfter),
      completedFolder:
          clearCompleted ? null : (completedFolder ?? this.completedFolder),
      completedCount:
          clearCompleted ? 0 : (completedCount ?? this.completedCount),
      skippedCount: clearCompleted ? 0 : (skippedCount ?? this.skippedCount),
    );
  }
}

/// Owns the upload queue and drains it.
///
/// keepAlive because it must keep listening while no screen is mounted: an
/// upload started from the album screen has to survive the user navigating
/// into the viewer, out to settings, and back.
@Riverpod(keepAlive: true)
class UploadQueueNotifier extends _$UploadQueueNotifier {
  /// The drain in flight, if any.
  ///
  /// Coalesces overlapping drains, so a connectivity event and a manual retry
  /// arriving together cannot run the same batch twice. Holding the future
  /// rather than a bool also lets a second caller AWAIT the running drain
  /// instead of being told "no" by a call that returns instantly.
  Future<void>? _drain;

  /// The signal belongs to one attempt. Starting a new upload must never
  /// revive an old encoder, transfer, or late callback.
  Completer<void>? _activeStop;
  final _removing = <String>{};
  bool _anotherPass = false;
  bool _disposed = false;

  /// Bumped whenever the queue is torn down under a running drain (logout,
  /// repository change). A drain compares it against the value it captured and
  /// abandons its results if they no longer belong to the current account or
  /// repo - otherwise a commit that lands during sign-out writes the OLD
  /// repo's head sha back into the sync state that was just cleared.
  int _generation = 0;

  StreamSubscription<List<ConnectivityResult>>? _connectivity;
  AppLifecycleListener? _lifecycle;
  Timer? _resumeTimer;

  /// Seam for tests. The real probe goes through a platform channel, which is
  /// not available under `flutter_test`.
  @visibleForTesting
  Future<List<ConnectivityResult>> Function() connectivityProbe =
      () => Connectivity().checkConnectivity();

  @override
  UploadQueueState build() {
    _wireTriggers();
    ref.onDispose(() {
      _disposed = true;
      _generation++;
      final active = _activeStop;
      if (active != null && !active.isCompleted) active.complete();
      _connectivity?.cancel();
      _lifecycle?.dispose();
      _resumeTimer?.cancel();
    });

    // Anything left over from a previous run reappears immediately, already
    // showing its real progress - blob shas were persisted per item, so a
    // resumed batch says "4 of 12", not "0 of 12".
    List<UploadJob> jobs;
    try {
      jobs = ref.read(uploadQueueServiceProvider).loadJobs();
    } catch (_) {
      jobs = const [];
    }

    if (jobs.isNotEmpty) {
      // Auto-resume rather than prompting. A "Resume upload?" dialog on launch
      // is friction the user did not ask for and cannot usefully answer.
      Future.microtask(() {
        if (!_disposed) unawaited(process());
      });
    }
    return UploadQueueState(jobs: jobs);
  }

  void _wireTriggers() {
    _lifecycle = AppLifecycleListener(onResume: process);
    // On Linux the plugin connects to NetworkManager in an async onListen
    // callback. A missing service throws outside both the stream and this
    // try block. Retry waiting jobs on a timer instead, with no idle polling.
    if (isLinux) return;
    try {
      _connectivity = Connectivity().onConnectivityChanged.listen(
        (results) {
          final online = results.any((r) => r != ConnectivityResult.none);
          if (online) process();
        },
        // A platform-channel hiccup in a connectivity plugin must never take
        // the app down.
        onError: (_) {},
      );
    } catch (_) {
      // Connectivity is an optimisation; the queue still drains on resume.
    }
  }

  void _reload() {
    try {
      state = state.copyWith(
        jobs: ref.read(uploadQueueServiceProvider).loadJobs(),
      );
    } catch (_) {
      // Leave the previous list rather than blanking the tray.
    }
  }

  /// Add a batch and start draining.
  Future<void> enqueueJob(UploadJob job) async {
    state = state.copyWith(
      jobs: [...state.jobs.where((j) => j.batch.id != job.batch.id), job],
      clearCompleted: true,
      clearWaiting: true,
    );
    if (_drain != null) _anotherPass = true;
    unawaited(process());
  }

  /// Drain the queue, one batch at a time.
  ///
  /// Awaiting the returned future always means "the queue has settled", even
  /// when another trigger got there first: an overlapping call joins the drain
  /// already running rather than returning a future that is already complete.
  Future<void> process({bool manual = false}) {
    final running = _drain;
    if (running != null) return running;
    final drain = Completer<void>();
    _drain = drain.future;
    unawaited(() async {
      try {
        do {
          _anotherPass = false;
          await _drainQueue(manual: manual);
          manual = false;
        } while (_anotherPass && !_disposed);
        drain.complete();
      } catch (error, stack) {
        drain.completeError(error, stack);
      } finally {
        _drain = null;
      }
    }());
    return drain.future;
  }

  Future<void> _drainQueue({required bool manual}) async {
    _resumeTimer?.cancel();
    final config = ref.read(configNotifierProvider);
    if (config == null) return;

    final generation = _generation;
    // Compression pins the CPU and the screen going off mid-transcode can have
    // the OS reclaim the hardware encoder session.
    await _setWakelock(true);

    try {
      // Every batch is attempted at most ONCE per drain pass.
      //
      // Nothing else bounds this loop. A batch that cannot produce an
      // uploadable item is rewritten as `failed` without burning an attempt,
      // and a manual drain deliberately accepts `failed` batches, so selection
      // by state alone re-picks the same batch on the very next iteration -
      // forever, with the wakelock held and the drain never releasing. The
      // queue only ever shrinks or changes state through work done here, so
      // "already tried in this pass" is the only progress guarantee available.
      final attempted = <String>{};

      while (true) {
        if (generation != _generation) break;
        _reload();

        final next =
            state.jobs
                .map((j) => j.batch)
                .where(
                  (b) =>
                      !attempted.contains(b.id) &&
                      !_removing.contains(b.id) &&
                      b.state != UploadBatchState.done &&
                      // An auto drain leaves failed batches alone; only an
                      // explicit retry (manual) picks them back up.
                      (manual || b.state != UploadBatchState.failed),
                )
                .firstOrNull;
        if (next == null) break;
        attempted.add(next.id);

        // Enforced per drain rather than at enqueue time: the user can queue
        // on Wi-Fi and walk out of range, and this is the point where the
        // bytes would actually be spent.
        final blocked =
            next.landedSha == null && await _blockedByWifiOnly(config);
        if (generation != _generation) return;
        if (_removing.contains(next.id) ||
            !state.jobs.any((j) => j.batch.id == next.id)) {
          continue;
        }
        if (blocked) {
          state = state.copyWith(
            waitingReason: 'Waiting for Wi-Fi',
            clearActive: true,
          );
          _scheduleResume(null);
          return;
        }

        final stop = _activeStop = Completer<void>();
        bool cancelled() => stop.isCompleted || generation != _generation;

        state = state.copyWith(
          activeBatchId: next.id,
          clearWaiting: true,
          clearCompleted: true,
        );

        // Never leave the next upload behind a stalled platform Future.
        // The abandoned task checks its own immutable stop flag after awaits.
        final outcome = await Future.any<UploadOutcome>([
          ref
              .read(uploadServiceProvider)
              .run(
                next,
                config: config,
                isCancelled: cancelled,
                onProgress: (progress) {
                  if (!cancelled() && state.activeBatchId == next.id) {
                    _onProgress(progress);
                  }
                },
              ),
          stop.future.then<UploadOutcome>(
            (_) => const UploadDeferred('Cancelled'),
          ),
        ]);
        _activeStop = null;
        if (generation != _generation) return;
        if (stop.isCompleted) {
          state = state.copyWith(clearActive: true, clearWaiting: true);
          continue;
        }

        switch (outcome) {
          case UploadCommitted(
            :final itemCount,
            :final skippedCount,
            :final commitSha,
          ):
            // The commit sha we just created IS the head, so the CDN URLs
            // built from it are correct immediately - and the bytes are
            // already seeded into the cache, so nothing has to be downloaded.
            await ref
                .read(syncStateNotifierProvider.notifier)
                .save(
                  RepoSyncState(
                    commitSha: commitSha,
                    // Etag deliberately dropped: the branch definitely moved,
                    // so the next refresh must not be answered with a 304.
                    lastSynced: DateTime.now(),
                    repoBytes: ref.read(syncStateNotifierProvider).repoBytes,
                  ),
                );
            if (generation != _generation) return;
            state = state.copyWith(
              completedFolder: next.albumFolder,
              completedCount: itemCount,
              skippedCount: skippedCount,
              clearActive: true,
            );
            unawaited(ref.read(albumsNotifierProvider.notifier).refresh());

          case UploadDeferred(:final reason, :final retryAfter):
            state = state.copyWith(
              waitingReason: reason,
              retryAfter: retryAfter,
              clearActive: true,
            );
            _scheduleResume(retryAfter);
            // Stop draining: whatever blocked this batch blocks the next.
            _reload();
            return;

          case UploadFailed():
            state = state.copyWith(clearActive: true);
        }
        _reload();
      }
    } finally {
      _activeStop = null;
      if (generation == _generation) state = state.copyWith(clearActive: true);
      await _setWakelock(false);
    }
  }

  void _onProgress(UploadProgress progress) {
    // Throttled by value rather than time: the transcoder emits progress far
    // faster than the eye can read, and an unthrottled notifier would rebuild
    // the tray hundreds of times a second.
    final previous = state.progress;
    if (previous != null &&
        previous.batchId == progress.batchId &&
        previous.currentLabel == progress.currentLabel &&
        (progress.progress - previous.progress).abs() < 0.01 &&
        ((progress.itemProgress ?? 0) - (previous.itemProgress ?? 0)).abs() <
            0.02) {
      return;
    }
    if (previous?.currentLabel != progress.currentLabel) {
      _reload();
    }
    state = state.copyWith(progress: progress);
  }

  void _scheduleResume(DateTime? retryAfter) {
    _resumeTimer?.cancel();
    if (retryAfter == null) {
      if (isLinux) {
        _resumeTimer = Timer(const Duration(minutes: 1), process);
      }
      return;
    }
    final wait = retryAfter.difference(DateTime.now());
    if (wait.isNegative) return;
    _resumeTimer = Timer(wait + const Duration(seconds: 2), process);
  }

  void _stopActive() {
    final id = state.activeBatchId;
    final stop = _activeStop;
    if (stop == null || stop.isCompleted || id == null) return;
    stop.complete();
    // These are best effort. The platform channel can be the very thing
    // that's stuck, so it must not hold the draft hostage.
    if (state.progress?.itemId != null) {
      ref.read(uploadServiceProvider).cancelTransfer(id);
    }
    unawaited(
      ref
          .read(mediaPipelineServiceProvider)
          .cancelVideo()
          .catchError((Object _) {}),
    );
  }

  Future<void> cancelAll() => _remove(
    state.jobs.map((j) => j.batch.id).where(state.canCancelBatch).toSet(),
  );

  Future<void> cancelBatch(String batchId) async {
    if (state.canCancelBatch(batchId)) await _remove({batchId});
  }

  Future<void> _remove(Set<String> ids) async {
    ids.removeAll(_removing);
    if (ids.isEmpty) return;
    _removing.addAll(ids);
    _resumeTimer?.cancel();
    final generation = _generation;
    final queue = ref.read(uploadQueueServiceProvider);
    final stop = ids.contains(state.activeBatchId);
    if (stop) _stopActive();
    try {
      for (final id in ids) {
        // This only removes queue records and their private staging folder.
        // The draft, original selection and shared media remain untouched.
        await queue.removeBatch(id);
      }
    } finally {
      _removing.removeAll(ids);
      if (generation == _generation) {
        _reload();
        state = state.copyWith(
          clearActive: ids.contains(state.activeBatchId),
          clearWaiting: true,
        );
        if (!state.isBusy && state.hasWork) {
          if (_drain != null) _anotherPass = true;
          unawaited(process());
        }
      }
    }
  }

  /// Retry everything, including batches that exhausted their attempts.
  Future<void> retryAll() async {
    final generation = _generation;
    _resumeTimer?.cancel();
    for (final job in state.jobs) {
      if (generation != _generation) return;
      if (job.batch.state != UploadBatchState.failed ||
          state.activeBatchId == job.batch.id ||
          _removing.contains(job.batch.id) ||
          !state.jobs.any((j) => j.batch.id == job.batch.id)) {
        continue;
      }
      await ref
          .read(uploadQueueServiceProvider)
          .putBatch(
            job.batch.copyWith(
              state: UploadBatchState.queued,
              attempts: 0,
              clearError: true,
            ),
          );
    }
    if (generation != _generation) return;
    _reload();
    state = state.copyWith(clearWaiting: true);
    if (_drain != null) _anotherPass = true;
    await process();
  }

  void dismissCompleted() {
    state = state.copyWith(clearCompleted: true);
  }

  /// Drop everything. Called on logout and repository change: a queued batch
  /// carries its own bytes and its own target folder, and would otherwise
  /// flush into whatever repo is configured next.
  Future<void> clear() async {
    _stopActive();
    _anotherPass = false;
    _generation++;
    _resumeTimer?.cancel();
    await ref.read(uploadQueueServiceProvider).clear();
    state = const UploadQueueState();
  }

  /// True when the user asked for Wi-Fi-only uploads and the only transport
  /// available would spend mobile data.
  ///
  /// An unreadable transport counts as allowed. The switch is a courtesy about
  /// the user's data plan, and a platform-channel failure must not be able to
  /// park every upload indefinitely. `none` is allowed through for the same
  /// reason in reverse: being offline is not a Wi-Fi problem, and the upload
  /// service's own deferral says something truer about it.
  Future<bool> _blockedByWifiOnly(AppConfig config) async {
    if (!config.wifiOnlyUploads) return false;

    List<ConnectivityResult> transports;
    try {
      transports = await connectivityProbe().timeout(
        const Duration(seconds: 5),
      );
    } catch (_) {
      return false;
    }

    // vpn and other are in here because they MASK the real transport rather
    // than describing one: Android reports a VPN as `vpn` alone, so treating
    // them as metered would block a user on VPN-over-Wi-Fi forever.
    const unmetered = {
      ConnectivityResult.wifi,
      ConnectivityResult.ethernet,
      ConnectivityResult.vpn,
      ConnectivityResult.other,
    };
    if (transports.isEmpty) return false;
    if (transports.every((t) => t == ConnectivityResult.none)) return false;
    return !transports.any(unmetered.contains);
  }

  Future<void> _setWakelock(bool enable) async {
    try {
      await WakelockPlus.toggle(
        enable: enable,
      ).timeout(const Duration(seconds: 2));
    } catch (_) {
      // Keeping the screen on is a nicety, never a requirement.
    }
  }
}

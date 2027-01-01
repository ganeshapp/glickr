import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../core/app_navigator.dart';
import '../../core/models/album.dart';
import '../../core/models/app_config.dart';
import '../../core/providers/albums_provider.dart';
import '../../core/providers/config_provider.dart';
import '../../core/providers/upload_provider.dart';
import '../../core/services/desktop_media.dart';
import '../../core/services/draft_store.dart';
import '../../core/services/incoming_share.dart';
import '../../core/theme/app_theme.dart';
import '../../core/utils/album_conventions.dart';
import '../../core/widgets/remote_media.dart';
import '../uploads/presentation/uploads_screen.dart';
import 'editor.dart';

String itemCount(int n) => n == 1 ? '1 item' : '$n items';

void notice(BuildContext context, String text) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));
}

class _Square extends StatelessWidget {
  const _Square({this.album, this.draft});
  final Album? album;
  final AlbumDraft? draft;

  @override
  Widget build(BuildContext context) {
    final id = draft?.effectiveCover(album);
    final local =
        draft?.local.where((a) => a.id == id).firstOrNull ??
        draft?.local.firstOrNull;
    final remote = id == null ? album?.cover : album?.itemNamed(id);
    final fallback = ColoredBox(
      color: context.colorScheme.primaryContainer,
      child: Icon(
        Icons.collections_outlined,
        color: context.colorScheme.onPrimaryContainer,
      ),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: SizedBox.square(
        dimension: 48,
        child:
            remote != null
                ? RemoteMedia(album: album!, item: remote, decodeWidth: 150)
                : local == null
                ? fallback
                : Image(
                  image: assetThumbnail(local, 150),
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => fallback,
                ),
      ),
    );
  }
}

/// Use the same destination picker for an Android share, a desktop drop and
/// moving a selection out of the Inbox. A published album reuses its draft.
Future<AlbumDraft?> chooseDestination(
  BuildContext context,
  WidgetRef ref,
  int count, {
  bool fromInbox = false,
  int failed = 0,
}) {
  final config = ref.read(configNotifierProvider)!;
  return showModalBottomSheet<AlbumDraft>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder:
        (context) => Consumer(
          builder: (context, ref, _) {
            final albums = ref.watch(albumsNotifierProvider).albums;
            final queue = ref.watch(uploadQueueNotifierProvider);
            final drafts = draftsFor(config).where((d) => !d.inbox).toList();
            final ready = albums.where(
              (a) => !drafts.any((d) => d.folder == a.folder),
            );
            void choose(AlbumDraft d) => Navigator.pop(context, d);
            Widget heading(String label) => Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 6),
              child: Text(label, style: context.textTheme.titleSmall),
            );
            return SafeArea(
              top: false,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * .77,
                ),
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(bottom: 16),
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Add ${itemCount(count)} to…',
                            style: context.textTheme.headlineSmall,
                          ),
                          const SizedBox(height: 5),
                          const Text('Saved on this device until you publish.'),
                          if (failed > 0)
                            Text(
                              'Couldn’t import ${itemCount(failed)}. Try sharing again.',
                              style: TextStyle(
                                color: context.colorScheme.error,
                              ),
                            ),
                        ],
                      ),
                    ),
                    ListTile(
                      leading: const Icon(Icons.add_photo_alternate_outlined),
                      title: const Text('New album'),
                      subtitle: const Text('You can name it later'),
                      onTap: () => choose(destination(config)),
                    ),
                    if (!fromInbox)
                      ListTile(
                        leading: const Icon(Icons.inbox_outlined),
                        title: const Text('Save for later'),
                        subtitle: const Text('Keep in Inbox'),
                        onTap: () => choose(destination(config, inbox: true)),
                      ),
                    if (drafts.isNotEmpty) heading('Continue editing'),
                    for (final draft in drafts)
                      ListTile(
                        leading: _Square(
                          draft: draft,
                          album:
                              albums
                                  .where((a) => a.folder == draft.folder)
                                  .firstOrNull,
                        ),
                        title: Text(draft.label),
                        subtitle: Text(
                          queue.containsDraft(draft.id)
                              ? 'In upload queue · Save for the next edit'
                              : itemCount(draft.kept.length),
                        ),
                        onTap: () => choose(currentDestination(draft)),
                      ),
                    if (ready.isNotEmpty) heading('Published albums'),
                    for (final album in ready)
                      ListTile(
                        leading: _Square(album: album),
                        title: Text(album.title),
                        subtitle: Text(itemCount(album.items.length)),
                        onTap: () => choose(destination(config, album: album)),
                      ),
                  ],
                ),
              ),
            );
          },
        ),
  );
}

// A publish can finish while the picker is on screen. Never put the
// just-published selection back into the next draft.
AlbumDraft currentDestination(AlbumDraft draft) {
  if (draft.modified == 0) return draft;
  return readDraft(draft.id) ??
      AlbumDraft(
        scope: draft.scope,
        preset: draft.preset,
        title: draft.title,
        folder: draft.folder ?? folderNameFor(draft.title),
      );
}

String? queuedBatch(WidgetRef ref, String draftId) =>
    ref
        .read(uploadQueueNotifierProvider)
        .jobs
        .where((j) => j.batch.draftId == draftId)
        .firstOrNull
        ?.batch
        .id;

String _queuedLabel(AlbumDraft draft, UploadQueueState queue) {
  final job = queue.jobs.firstWhere((j) => j.batch.draftId == draft.id);
  final extra = draft.items.where((i) => i.afterBatch == job.batch.id).length;
  final status =
      job.batch.error == null ? 'In upload queue' : 'Needs attention';
  return extra == 0 ? status : '$status · $extra for the next edit';
}

String queueNotice(AlbumDraft draft) =>
    'Saved to ${draft.label}. Publish these additions after the current upload.';

Future<void> openDraft(
  BuildContext context,
  WidgetRef ref,
  AlbumDraft draft,
) async {
  if (ref.read(uploadQueueNotifierProvider).containsDraft(draft.id)) {
    await showUploadsSheet(context);
    return;
  }
  if (!draftBox.containsKey(draft.id)) await draft.save();
  if (context.mounted) {
    final route = 'draft/${draft.id}';
    if (ModalRoute.of(context)?.settings.name == route) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        settings: RouteSettings(name: route),
        builder: (_) => DraftEditor(id: draft.id),
      ),
    );
  }
}

Future<AlbumDraft?> collect(
  BuildContext context,
  WidgetRef ref,
  List<AssetEntity> assets, {
  Album? album,
  String? draftId,
  int failed = 0,
  bool incoming = false,
  List<String> incomingBatchIds = const [],
}) async {
  final config = ref.read(configNotifierProvider);
  if (config == null) return null;
  final unique = {for (final a in assets) mediaIdentity(a): a};
  AlbumDraft? draft;
  if (draftId != null) {
    draft = readDraft(draftId);
  } else if (album != null) {
    draft = destination(config, album: album);
  } else {
    draft = await chooseDestination(
      context,
      ref,
      unique.length,
      failed: failed,
    );
    // Swiping down after sharing shouldn't throw the selection away.
    if (incoming) draft ??= destination(config, inbox: true);
  }
  if (draft == null || !context.mounted) return null;
  if (draft.scope != draftScope(ref.read(configNotifierProvider) ?? config)) {
    return null;
  }
  final batch = queuedBatch(ref, draft.id);
  final added = draft.add(
    unique.values.map(DraftItem.local),
    afterBatch: batch,
  );
  if (incomingBatchIds.isNotEmpty) {
    draft.incomingBatchIds =
        {...draft.incomingBatchIds, ...incomingBatchIds}.toList();
  }
  await draft.save();
  if (incoming) await cleanIncomingCopies(assets);
  if (context.mounted &&
      (draft.inbox || added < assets.length || batch != null)) {
    notice(
      context,
      added == 0
          ? 'Already in ${draft.label}'
          : batch != null
          ? queueNotice(draft)
          : 'Added ${itemCount(added)} to ${draft.label}',
    );
  }
  return draft;
}

/// Mounted once the repo and navigator are available. Android retains its
/// private copy through authentication and any interrupted import.
IncomingShare? listenForShares(WidgetRef ref, bool Function() mounted) {
  if (!Platform.isAndroid) return null;
  RecentShare? recent;
  OverlayEntry? progress;
  var message = '';

  // A share can arrive while the editor or another route covers the library.
  // Use the root overlay for a small, non-modal progress indicator.
  void showProgress(String text) {
    message = text;
    if (text.isEmpty) {
      progress?.remove();
      progress?.dispose();
      progress = null;
      return;
    }
    if (progress != null) {
      progress!.markNeedsBuild();
      return;
    }
    final overlay = appNavigatorKey.currentState?.overlay;
    if (overlay == null || !mounted()) return;
    progress = OverlayEntry(
      builder:
          (context) => Positioned(
            left: 12,
            right: 12,
            top: 8,
            child: IgnorePointer(
              child: SafeArea(
                child: Center(
                  child: Material(
                    elevation: 6,
                    borderRadius: BorderRadius.circular(20),
                    color:
                        Theme.of(context).colorScheme.surfaceContainerHighest,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: 12),
                          Flexible(
                            child: Text(message, semanticsLabel: message),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
    );
    overlay.insert(progress!);
  }

  final subscription = IncomingShare(
    onProgress: (done, total) {
      showProgress(total == 0 ? '' : 'Reading shared media · $done of $total');
    },
    onError: () {
      showProgress('');
      final context = appNavigatorKey.currentState?.overlay?.context;
      if (mounted() && context != null) {
        notice(
          context,
          'Couldn’t save the shared media. Reopen Glickr to retry.',
        );
      }
    },
    onBatch: (batch, paths, failed) async {
      final context = appNavigatorKey.currentState?.overlay?.context;
      if (!mounted() || context == null) return;
      // A process death between saving the draft and Android deleting its
      // temporary copies must not prompt for this same delivery again.
      if (draftBox.values.any(
        (d) => (d['incomingBatchIds'] as List?)?.contains(batch) == true,
      )) {
        await IncomingShare.acknowledge(batch);
        return;
      }
      if (paths.isEmpty) {
        notice(
          context,
          'Couldn’t read the shared media. Try sharing a photo or video again.',
        );
        // No readable copies exist to recover in this failed batch.
        await IncomingShare.acknowledge(batch);
        return;
      }

      showProgress('Preparing ${itemCount(paths.length)}…');
      final List<AssetEntity> items;
      try {
        items = await copyIncoming(batch, paths);
      } finally {
        showProgress('');
      }
      if (!mounted() || !context.mounted) return;
      final identities = items.map(mediaIdentity).toSet();
      final last = recent;
      String? retry;
      if (last != null && last.covers(batch, identities, DateTime.now())) {
        final previous = readDraft(last.draftId);
        final config = ref.read(configNotifierProvider);
        if (previous != null &&
            config != null &&
            previous.scope == draftScope(config) &&
            previous.items
                .map((i) => i.identity)
                .toSet()
                .containsAll(identities)) {
          retry = previous.id;
        }
      }
      final draft = await collect(
        context,
        ref,
        items,
        draftId: retry,
        failed: failed,
        incoming: true,
        incomingBatchIds: [batch],
      );
      if (draft == null) return;
      if (retry == null) {
        recent = RecentShare(draft.id, identities, DateTime.now());
      }
      await IncomingShare.acknowledge(batch);
      if (!mounted() || !context.mounted || draft.inbox || retry != null) {
        return;
      }
      // collect already reports that this draft is queued.
      if (ref.read(uploadQueueNotifierProvider).containsDraft(draft.id)) return;

      final navigator = Navigator.of(context);
      var alreadyOpen = false;
      navigator.popUntil((r) {
        alreadyOpen = r.settings.name == 'draft/${draft.id}';
        return true;
      });
      if (alreadyOpen) {
        notice(context, 'Saved to ${draft.label}');
      } else {
        unawaited(openDraft(context, ref, draft));
      }
    },
  );
  unawaited(subscription.start());
  return subscription;
}

class DraftShelf extends ConsumerWidget {
  const DraftShelf({super.key, required this.config, required this.albums});
  final AppConfig config;
  final List<Album> albums;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!Hive.isBoxOpen(draftBoxName)) return const SizedBox.shrink();
    final queue = ref.watch(uploadQueueNotifierProvider);
    return ValueListenableBuilder(
      valueListenable: draftBox.listenable(),
      builder: (context, _, _) {
        final all = draftsFor(config);
        final inbox = all.where((d) => d.inbox).firstOrNull;
        final drafts = all.where((d) => !d.inbox).toList();
        final scheme = context.colorScheme;
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Material(
                color: scheme.primary.withValues(alpha: .10),
                borderRadius: BorderRadius.circular(18),
                child: ListTile(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18),
                  ),
                  leading: Icon(Icons.inbox_outlined, color: scheme.primary),
                  title: Text(
                    inbox == null
                        ? 'Inbox'
                        : 'Inbox · ${itemCount(inbox.items.length)}',
                  ),
                  subtitle: Text(
                    inbox == null
                        ? 'Collect photos and videos for later'
                        : 'Choose what goes into an album',
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap:
                      () => openDraft(
                        context,
                        ref,
                        inbox ?? destination(config, inbox: true),
                      ),
                ),
              ),
              if (drafts.isNotEmpty) ...[
                const SizedBox(height: 18),
                Text('Continue editing', style: context.textTheme.titleMedium),
                const SizedBox(height: 6),
                for (final draft in drafts)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: _Square(
                      draft: draft,
                      album:
                          albums
                              .where((a) => a.folder == draft.folder)
                              .firstOrNull,
                    ),
                    title: Text(
                      draft.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      queue.containsDraft(draft.id)
                          ? _queuedLabel(draft, queue)
                          : '${itemCount(draft.kept.length)} · Local draft',
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => openDraft(context, ref, draft),
                  ),
              ],
              if (albums.isNotEmpty) ...[
                const SizedBox(height: 18),
                Text('Published', style: context.textTheme.titleMedium),
              ],
            ],
          ),
        );
      },
    );
  }
}

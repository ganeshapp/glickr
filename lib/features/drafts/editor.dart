import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart' show AssetEntity;

import '../../core/models/album.dart';
import '../../core/models/app_config.dart';
import '../../core/platform.dart';
import '../../core/providers/album_actions_provider.dart';
import '../../core/providers/albums_provider.dart';
import '../../core/providers/config_provider.dart';
import '../../core/providers/pending_captions_provider.dart';
import '../../core/providers/services_provider.dart';
import '../../core/providers/upload_provider.dart';
import '../../core/services/desktop_media.dart';
import '../../core/services/draft_store.dart';
import '../../core/services/media_pipeline_service.dart';
import '../../core/theme/app_theme.dart';
import '../../core/utils/album_conventions.dart';
import '../../core/widgets/desktop_media_drop_target.dart';
import '../../core/widgets/remote_media.dart';
import '../picker/presentation/media_picker_screen.dart';
import '../uploads/presentation/uploads_screen.dart';
import 'curation_view.dart';
import 'library.dart';

class DraftEditor extends ConsumerStatefulWidget {
  const DraftEditor({super.key, required this.id});
  final String id;
  @override
  ConsumerState<DraftEditor> createState() => _DraftEditorState();
}

class _DraftEditorState extends ConsumerState<DraftEditor> {
  late AlbumDraft draft;
  late final StreamSubscription _changes;
  final selected = <String>{};
  final undo = <Map>[];
  final scroll = ScrollController();
  bool busy = false;
  String? error;
  Album? get album =>
      draft.folder == null
          ? null
          : ref.read(albumByFolderProvider(draft.folder!));

  @override
  void initState() {
    super.initState();
    draft = readDraft(widget.id)!;
    final current = album;
    if (current != null) draft.reconcile(current);
    _changes = draftBox.watch(key: widget.id).listen((event) {
      if (!mounted) return;
      if (event.deleted) {
        if (!busy && ModalRoute.of(context)?.isCurrent == true) {
          Navigator.pop(context);
        }
        return;
      }
      final latest = readDraft(widget.id);
      if (latest != null && latest.modified != draft.modified) {
        setState(() {
          draft = latest;
          undo.clear();
          selected.clear();
        });
      }
    });
  }

  @override
  void dispose() {
    _changes.cancel();
    scroll.dispose();
    super.dispose();
  }

  Future<void> save({bool rebuild = true}) async {
    if (!draftBox.containsKey(widget.id)) return;
    if (rebuild) {
      setState(() {
        error = null;
      });
    }
    try {
      await draft.save();
    } catch (_) {
      if (mounted) {
        setState(() {
          error = 'Couldn’t save the draft. Check free space.';
        });
      }
    }
  }

  void change(VoidCallback action) {
    undo.add(draft.toMap());
    if (undo.length > 24) undo.removeAt(0);
    action();
    save();
  }

  void _undo() {
    // Undo a selection, move or cover without rolling back later text edits.
    final previous = AlbumDraft.fromMap(undo.removeLast());
    final byKey = {for (final item in draft.items) item.key: item};
    draft.cover = previous.cover;
    draft.items.clear();
    for (final old in previous.items) {
      final item = byKey.remove(old.key);
      if (item == null) continue;
      item.keep = old.keep;
      draft.items.add(item);
    }
    draft.items.addAll(byKey.values);
    selected.clear();
    save();
  }

  Future<void> _pick() async {
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => MediaPickerScreen(draftId: widget.id),
      ),
    );
  }

  Future<void> _review({DraftItem? initial, bool compare = false}) async {
    final subset = selected.length >= 2 && compare ? {...selected} : null;
    final assets =
        draft.local
            .where((a) => subset == null || subset.contains(a.id))
            .toList();
    if (assets.isEmpty) return;
    // A long curation session can be interrupted by another share or by
    // Android reclaiming the app. Each decision is durable straight away.
    var changed = false;
    await curateMedia(
      context,
      assets: assets,
      selected: {
        for (final item in draft.kept)
          if (item.local && (subset == null || subset.contains(item.key)))
            item.key,
      },
      initialIndex: assets.indexWhere((a) => a.id == initial?.key),
      compare: compare,
      onKeepChanged: (key, keep) {
        if (!mounted || !draftBox.containsKey(widget.id)) return;
        final item = draft.items.where((i) => i.key == key).firstOrNull;
        if (item == null || item.keep == keep) return;
        if (!changed) {
          change(() => item.keep = keep);
          changed = true;
        } else {
          item.keep = keep;
          save();
        }
      },
    );
    if (mounted && changed) setState(selected.clear);
  }

  Future<void> _moveInbox() async {
    final ids = {
      for (final i in draft.items)
        if (selected.isEmpty ? i.keep : selected.contains(i.key)) i.key,
    };
    if (ids.isEmpty) return;
    final target = await chooseDestination(
      context,
      ref,
      ids.length,
      fromInbox: true,
    );
    if (!mounted || target == null) return;
    setState(() => busy = true);
    try {
      final batch = queuedBatch(ref, target.id);
      await moveFromInbox(draft, target, ids, afterBatch: batch);
      if (!mounted) return;
      selected.clear();
      undo.clear();
      if (batch != null) {
        notice(context, queueNotice(target));
        if (draft.items.isEmpty) Navigator.pop(context);
        return;
      }
      if (draft.items.isEmpty) {
        Navigator.pushReplacement<void, void>(
          context,
          MaterialPageRoute(
            settings: RouteSettings(name: 'draft/${target.id}'),
            builder: (_) => DraftEditor(id: target.id),
          ),
        );
      } else {
        await openDraft(context, ref, target);
      }
    } catch (_) {
      if (mounted) {
        notice(context, 'Couldn’t move these items. Please try again.');
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _discard() async {
    final yes = await showDialog<bool>(
      context: context,
      builder:
          (c) => AlertDialog(
            title: Text(draft.inbox ? 'Empty Inbox?' : 'Discard draft?'),
            content: const Text(
              'This removes the local selection and its edits. Your originals and published albums stay as they are.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c),
                child: const Text('Keep'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(c, true),
                child: Text(draft.inbox ? 'Empty Inbox' : 'Discard'),
              ),
            ],
          ),
    );
    if (yes != true || !mounted) return;
    setState(() => busy = true);
    await finishDraft(widget.id);
    if (mounted) Navigator.pop(context);
  }

  void _sort() {
    var n = 0;
    change(() => n = draft.chronological());
    notice(
      context,
      n < 2
          ? 'Too few dates available to sort.'
          : 'Sorted $n items, oldest first. Undated and published items stayed in place.',
    );
  }

  Future<void> _publish() async {
    if (busy) return;
    final config = ref.read(configNotifierProvider);
    if (config == null || draftScope(config) != draft.scope) return;
    final current = album;
    final folder = draft.folder ?? folderNameFor(draft.title);
    if (draft.folder != null && current == null) {
      notice(
        context,
        'Refresh the album list before publishing these changes.',
      );
      return;
    }
    if (folder.isEmpty || jekyllSlugify(folder).isEmpty) {
      notice(
        context,
        'Give the album a name with some letters or numbers first.',
      );
      scroll.animateTo(
        0,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
      return;
    }
    if (current == null &&
        ref
            .read(albumsNotifierProvider)
            .albums
            .any((a) => a.slug == jekyllSlugify(folder))) {
      notice(context, 'An album already has that name. Choose another name.');
      return;
    }
    if (ref
        .read(uploadQueueNotifierProvider)
        .jobs
        .any((job) => job.batch.albumFolder == folder)) {
      await showUploadsSheet(context);
      return;
    }
    if (current != null) draft.reconcile(current);
    final assets =
        draft.kept.map((i) => i.asset).whereType<AssetEntity>().toList();
    final media = ref.read(mediaPipelineServiceProvider);
    final size = projectedBatchBytes(media, assets, draft.preset);
    final total = ref.read(syncStateNotifierProvider).repoBytes + size;
    if (assets.isNotEmpty && total >= MediaPipelineService.repoBlockBytes) {
      notice(
        context,
        'Over the current-file safety budget. Try fewer items or lower quality.',
      );
      return;
    }
    final cover = draft.effectiveCover(current);
    final captions = <String, String>{};
    final published = <String, String>{};
    if (current != null) {
      final pending = ref
          .read(pendingCaptionsNotifierProvider.notifier)
          .forAlbum(folder);
      for (final item in pending.entries) {
        published[item.key] = item.value ?? '';
      }
    }
    for (final item in draft.kept) {
      if (item.caption != null) {
        (item.local ? captions : published)[item.key] = item.caption!.trim();
      }
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      // Transfer any viewer edits into the durable draft before queueing.
      for (final item in draft.items) {
        if (!item.local) item.caption ??= published[item.key];
      }
      await draft.save();
      if (!mounted) return;
      if (current != null && published.isNotEmpty) {
        await ref
            .read(pendingCaptionsNotifierProvider.notifier)
            .forget(folder, published.keys.toSet());
      }
      if (!mounted) return;
      final job = await ref
          .read(uploadServiceProvider)
          .enqueue(
            config: config,
            assets: assets,
            albumFolder: folder,
            preset: draft.preset,
            isNewAlbum: current == null,
            existingAlbum: current,
            draftId: draft.id,
            order: draft.kept.map((i) => i.key).toList(),
            coverAssetId: assets.any((a) => a.id == cover) ? cover : null,
            coverFileName:
                cover != null && current?.itemNamed(cover) != null
                    ? cover
                    : null,
            summary: draft.summary,
            note: draft.note,
            captions: captions,
            existingCaptions: published,
          );
      if (!mounted) return;
      await ref.read(uploadQueueNotifierProvider.notifier).enqueueJob(job);
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        setState(() {
          busy = false;
          error = 'Couldn’t queue this draft. $e';
        });
      }
    }
  }

  Widget _photo(DraftItem i, {bool contain = false}) {
    final fit = contain ? BoxFit.contain : BoxFit.cover;
    final a = i.asset;
    if (a != null) {
      return Image(
        image: assetThumbnail(a, contain ? 1080 : 360),
        fit: fit,
        gaplessPlayback: true,
        errorBuilder:
            (_, _, _) => const Center(child: Icon(Icons.broken_image_outlined)),
      );
    }
    final live = album;
    final remote = live?.itemNamed(i.key);
    if (live == null || remote == null) {
      return const Center(child: Icon(Icons.image_not_supported_outlined));
    }
    return RemoteMedia(
      album: live,
      item: remote,
      fit: fit,
      decodeWidth: contain ? 1080 : 360,
    );
  }

  bool _video(DraftItem i) => i.local ? i.video : isVideoName(i.key);
  String _caption(DraftItem i) {
    if (i.local || i.caption != null) return i.caption ?? '';
    final a = album;
    return a == null
        ? ''
        : ref
            .read(pendingCaptionsNotifierProvider.notifier)
            .captionFor(a, i.key);
  }

  Future<void> _detail(DraftItem i) async {
    final caption = _caption(i);
    final key = i.key;
    final action = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      builder:
          (c) => Padding(
            padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(c).bottom),
            child: SafeArea(
              top: false,
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      height: MediaQuery.sizeOf(c).height * .33,
                      width: double.infinity,
                      child: _photo(i, contain: true),
                    ),
                    const SizedBox(height: 12),
                    TextFormField(
                      initialValue: caption,
                      decoration: const InputDecoration(
                        labelText: 'Caption',
                        hintText: 'Add a memory',
                      ),
                      maxLines: 3,
                      minLines: 1,
                      onChanged: (v) {
                        i.caption = v;
                        save(rebuild: false);
                      },
                    ),
                    if (i.local)
                      ListTile(
                        leading: const Icon(Icons.fullscreen),
                        title: const Text('Review full screen'),
                        onTap: () => Navigator.pop(c, 'review'),
                      ),
                    if (!_video(i) && !draft.inbox)
                      ListTile(
                        leading: const Icon(Icons.wallpaper_outlined),
                        title: const Text('Set as cover'),
                        onTap: () => Navigator.pop(c, 'cover'),
                      ),
                    if (i.local)
                      ListTile(
                        leading: Icon(
                          i.keep
                              ? Icons.remove_circle_outline
                              : Icons.add_circle_outline,
                        ),
                        title: Text(i.keep ? 'Leave out' : 'Keep'),
                        onTap: () => Navigator.pop(c, 'toggle'),
                      ),
                    ListTile(
                      leading: const Icon(Icons.swap_vert),
                      title: const Text('Move to position'),
                      onTap: () => Navigator.pop(c, 'move'),
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: FilledButton(
                        onPressed: () => Navigator.pop(c),
                        child: const Text('Done'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
    );
    if (!mounted) return;
    final item = draft.items.where((e) => e.key == key).firstOrNull;
    if (item == null) return;
    setState(() {});
    if (action == 'review') await _review(initial: item);
    if (action == 'cover') {
      change(() {
        item.keep = true;
        draft.cover = key;
      });
    }
    if (action == 'toggle') change(() => item.keep = !item.keep);
    if (action == 'move') await _position({key});
  }

  Future<void> _position(Set<String> keys) async {
    final remaining = draft.items.where((i) => !keys.contains(i.key)).toList();
    final pos = await showDialog<int>(
      context: context,
      builder:
          (c) => SimpleDialog(
            title: const Text('Move to position'),
            children: [
              SizedBox(
                width: 310,
                height: 320,
                child: ListView.builder(
                  itemCount: remaining.length + 1,
                  itemBuilder: (c, j) {
                    final item = remaining.elementAtOrNull(j);
                    return ListTile(
                      leading:
                          item == null
                              ? const Icon(Icons.last_page)
                              : SizedBox.square(
                                dimension: 42,
                                child: _photo(item),
                              ),
                      title: Text(
                        item == null
                            ? 'At the end'
                            : '${j + 1} · Before this item',
                      ),
                      onTap: () => Navigator.pop(c, j),
                    );
                  },
                ),
              ),
            ],
          ),
    );
    if (!mounted || pos == null) return;
    change(() {
      draft.move(keys, remaining.elementAtOrNull(pos)?.key);
      selected.clear();
    });
  }

  void _select(String key) {
    setState(() {
      if (!selected.add(key)) selected.remove(key);
    });
  }

  Widget _tile(DraftItem i, String? cover, int index) {
    final on = selected.contains(i.key);
    final scheme = context.colorScheme;
    final thumb = ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: scheme.surfaceContainerHigh),
          Opacity(opacity: i.keep ? 1 : .30, child: _photo(i)),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Colors.black38,
                  Colors.transparent,
                  Colors.transparent,
                  Colors.black38,
                ],
              ),
            ),
          ),
          if (on)
            DecoratedBox(
              decoration: BoxDecoration(
                color: scheme.primary.withValues(alpha: .20),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: scheme.primary, width: 3),
              ),
            ),
          Positioned(
            top: 7,
            left: 8,
            child: Text(
              '${index + 1}',
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
                shadows: [Shadow(blurRadius: 3, color: Colors.black)],
              ),
            ),
          ),
          if (_video(i))
            const Center(
              child: Icon(
                Icons.play_circle_fill,
                color: Colors.white,
                size: 32,
              ),
            ),
          if (!i.keep)
            const Align(
              alignment: Alignment.bottomCenter,
              child: Chip(
                label: Text('Left out'),
                visualDensity: VisualDensity.compact,
              ),
            ),
          if (i.keep && i.key == cover)
            Positioned(
              bottom: 7,
              left: 6,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: Colors.black87,
                  borderRadius: BorderRadius.circular(9),
                ),
                child: const Text(
                  'Cover',
                  style: TextStyle(color: Colors.white, fontSize: 11),
                ),
              ),
            ),
          if (i.keep && _caption(i).isNotEmpty)
            const Positioned(
              right: 6,
              bottom: 7,
              child: Icon(
                Icons.chat_bubble_outline_rounded,
                size: 17,
                color: Colors.white,
              ),
            ),
        ],
      ),
    );
    final content = Stack(
      fit: StackFit.expand,
      children: [
        thumb,
        Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap:
                () =>
                    draft.inbox || selected.isNotEmpty
                        ? _select(i.key)
                        : _detail(i),
          ),
        ),
        Positioned(
          right: 0,
          top: 0,
          child: IconButton(
            style: IconButton.styleFrom(
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            tooltip: on ? 'Unselect' : 'Select',
            onPressed: () => _select(i.key),
            icon: Icon(
              on
                  ? Icons.check_circle_rounded
                  : Icons.radio_button_unchecked_rounded,
              color: Colors.white,
              shadows: const [Shadow(color: Colors.black, blurRadius: 4)],
            ),
          ),
        ),
      ],
    );
    final keys = on ? {...selected} : {i.key};
    return DragTarget<Set<String>>(
      key: ValueKey(i.key),
      onWillAcceptWithDetails: (d) => !d.data.contains(i.key),
      onAcceptWithDetails:
          (d) => change(() {
            final remaining =
                draft.items.where((e) => !d.data.contains(e.key)).toList();
            final j = remaining.indexOf(i);
            final from = draft.items.indexWhere((e) => d.data.contains(e.key));
            draft.move(
              d.data,
              remaining.elementAtOrNull(from < index ? j + 1 : j)?.key,
            );
            selected.clear();
          }),
      builder:
          (c, candidates, rejected) => DecoratedBox(
            decoration: BoxDecoration(
              color: scheme.primary,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Padding(
              padding: EdgeInsets.all(candidates.isEmpty ? 0 : 4),
              child: LongPressDraggable<Set<String>>(
                delay: Duration(milliseconds: isDesktop ? 130 : 330),
                data: keys,
                maxSimultaneousDrags: 1,
                onDragUpdate: (d) {
                  if (!scroll.hasClients) return;
                  final height = MediaQuery.sizeOf(context).height;
                  final y = d.globalPosition.dy;
                  if (y > height - 130 || y < 118) {
                    scroll.jumpTo(
                      (scroll.offset + (y > height - 130 ? 13 : -13)).clamp(
                        0.0,
                        scroll.position.maxScrollExtent,
                      ),
                    );
                  }
                },
                feedback: Material(
                  color: Colors.transparent,
                  elevation: 8,
                  child: Badge.count(
                    count: keys.length,
                    isLabelVisible: keys.length > 1,
                    child: SizedBox.square(dimension: 104, child: thumb),
                  ),
                ),
                childWhenDragging: Opacity(opacity: .35, child: content),
                child: content,
              ),
            ),
          ),
    );
  }

  Widget _heading(Album? current) {
    final localCount = draft.local.length;
    final active = selected.isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!draft.inbox && draft.folder == null) ...[
          TextFormField(
            initialValue: draft.title,
            decoration: const InputDecoration(
              labelText: 'Album name',
              hintText: 'Give it a name when you’re ready',
            ),
            textCapitalization: TextCapitalization.words,
            onChanged: (v) {
              draft.title = v;
              save();
            },
          ),
          if (folderNameFor(draft.title).isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 4, 0),
              child: Text(
                'On the site · ${albumTitle(folderNameFor(draft.title))}',
                style: context.textTheme.bodySmall,
              ),
            ),
        ],
        if (!draft.inbox)
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(bottom: 12),
            title: const Text('Description & notes'),
            children: [
              TextFormField(
                initialValue: draft.summary ?? current?.summary,
                maxLength: kSummaryMaxLength,
                decoration: const InputDecoration(labelText: 'Short summary'),
                onChanged: (v) {
                  draft.summary = v;
                  save(rebuild: false);
                },
              ),
              TextFormField(
                initialValue: draft.note ?? current?.note,
                minLines: 2,
                maxLines: 8,
                decoration: const InputDecoration(
                  labelText: 'Album introduction',
                  hintText: 'Markdown is welcome',
                ),
                onChanged: (v) {
                  draft.note = v;
                  save(rebuild: false);
                },
              ),
            ],
          ),
        if (draft.items.isNotEmpty) ...[
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Text(
                  active
                      ? '${selected.length} selected'
                      : '${draft.kept.length} of ${draft.items.length} kept',
                  style: context.textTheme.titleMedium,
                ),
              ),
              if (active)
                TextButton(
                  onPressed: () => setState(selected.clear),
                  child: const Text('Clear'),
                ),
              if (localCount > 0 && !active)
                TextButton.icon(
                  onPressed: _review,
                  icon: const Icon(Icons.fullscreen),
                  label: const Text('Review'),
                ),
              if (!active && localCount > 1)
                IconButton(
                  tooltip: 'Compare',
                  onPressed: () => _review(compare: true),
                  icon: const Icon(Icons.compare_outlined),
                ),
            ],
          ),
          if (!active)
            Text(
              draft.inbox
                  ? 'Select a few items or move all kept items to an album.'
                  : 'Hold and drag to arrange. Tap for captions and cover.',
              style: context.textTheme.bodySmall,
            ),
          const SizedBox(height: 12),
        ] else
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 54),
            child: Center(
              child: Column(
                children: [
                  Icon(
                    Icons.inbox_outlined,
                    size: 54,
                    color: context.colorScheme.primary,
                  ),
                  const SizedBox(height: 12),
                  Text('Save for later', style: context.textTheme.titleLarge),
                  const SizedBox(height: 8),
                  const Text(
                    'Share from Google Photos or add media here.\nPick an album whenever you’re ready.',
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  PreferredSizeWidget _selectionBar() {
    final localPicks =
        draft.items.where((i) => i.local && selected.contains(i.key)).length;
    return PreferredSize(
      preferredSize: const Size.fromHeight(52),
      child: SizedBox(
        height: 52,
        child: Row(
          children: [
            IconButton(
              tooltip: 'Clear selection',
              icon: const Icon(Icons.close),
              onPressed: () => setState(selected.clear),
            ),
            Text('${selected.length}', style: context.textTheme.titleMedium),
            const SizedBox(width: 8),
            Expanded(
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  TextButton.icon(
                    icon: const Icon(Icons.swap_vert, size: 18),
                    label: const Text('Move'),
                    onPressed: () => _position({...selected}),
                  ),
                  if (localPicks >= 2)
                    TextButton.icon(
                      icon: const Icon(Icons.compare_outlined, size: 18),
                      label: const Text('Compare'),
                      onPressed: () => _review(compare: true),
                    ),
                  if (localPicks > 0) ...[
                    TextButton(
                      onPressed: () => _mark(false),
                      child: const Text('Leave out'),
                    ),
                    TextButton(
                      onPressed: () => _mark(true),
                      child: const Text('Keep'),
                    ),
                    TextButton(onPressed: _remove, child: const Text('Remove')),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _mark(bool keep) {
    change(() {
      for (final i in draft.items) {
        if (i.local && selected.contains(i.key)) i.keep = keep;
      }
      selected.clear();
    });
  }

  Future<void> _remove() async {
    final ids = draft.local.map((a) => a.id).where(selected.contains).toSet();
    final yes = await showDialog<bool>(
      context: context,
      builder:
          (c) => AlertDialog(
            title: Text('Remove ${itemCount(ids.length)}?'),
            content: const Text(
              'Only the local selection changes. Your originals and published items stay as they are.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Remove'),
              ),
            ],
          ),
    );
    if (!mounted || yes != true) return;
    draft.items.removeWhere((i) => ids.contains(i.key));
    if (ids.contains(draft.cover)) draft.cover = null;
    selected.clear();
    undo.clear();
    await save();
    await releaseUnreferenced(ids);
  }

  Widget _footer(Album? current) {
    final assets =
        draft.kept.map((i) => i.asset).whereType<AssetEntity>().toList();
    final media = ref.watch(mediaPipelineServiceProvider);
    final projected = projectedBatchBytes(media, assets, draft.preset);
    final oversized = assets.any(
      (a) =>
          projectedAssetBytes(media, a, draft.preset) >
          MediaPipelineService.maxFileBytes,
    );
    final near =
        projected + ref.watch(syncStateNotifierProvider).repoBytes >=
        MediaPipelineService.repoWarnBytes;
    final blocked = current == null && draft.folder != null;
    final canMove = selected.isNotEmpty || draft.kept.isNotEmpty;
    return Material(
      color: context.colorScheme.surfaceContainer,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (error != null || blocked)
                Text(
                  error ?? 'This album is unavailable. Refresh the library.',
                  style: TextStyle(color: context.colorScheme.error),
                ),
              if (!draft.inbox && assets.isNotEmpty) ...[
                if (oversized)
                  const Text(
                    'A video may exceed 40 MB after conversion. Try a lower quality.',
                  ),
                if (near)
                  const Text(
                    'Approaching the 1 GB safety budget for current files. Published size may differ.',
                  ),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${itemCount(assets.length)} · about ${formatBytes(projected)}',
                        style: context.textTheme.bodySmall,
                      ),
                    ),
                    DropdownButton<QualityPreset>(
                      value: draft.preset,
                      isDense: true,
                      underline: const SizedBox.shrink(),
                      items: [
                        for (final v in QualityPreset.values)
                          DropdownMenuItem(
                            value: v,
                            child: Text(
                              '${v.label} quality',
                              style: context.textTheme.labelMedium,
                            ),
                          ),
                      ],
                      onChanged: (v) {
                        if (v != null) {
                          draft.preset = v;
                          save();
                        }
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 10),
              ],
              Row(
                children: [
                  IconButton.filledTonal(
                    tooltip: 'Add media',
                    onPressed: _pick,
                    icon: const Icon(Icons.add_photo_alternate_outlined),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed:
                          draft.inbox
                              ? (canMove ? _moveInbox : null)
                              : blocked ||
                                  draft.kept.isEmpty ||
                                  selected.isNotEmpty
                              ? null
                              : _publish,
                      icon: Icon(
                        draft.inbox
                            ? Icons.drive_file_move_outlined
                            : Icons.cloud_upload_outlined,
                      ),
                      label: Text(
                        draft.inbox
                            ? (selected.isEmpty
                                ? 'Add kept to album'
                                : 'Add ${selected.length} to album')
                            : selected.isNotEmpty
                            ? 'Clear selection to publish'
                            : current == null
                            ? 'Publish album'
                            : 'Publish changes',
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final config = ref.watch(configNotifierProvider);
    final current =
        draft.folder == null
            ? null
            : ref.watch(albumByFolderProvider(draft.folder!));
    if (config == null || draft.scope != draftScope(config)) {
      return const Scaffold(
        appBar: null,
        body: Center(
          child: Text('Reopen this draft from its original library.'),
        ),
      );
    }
    if (current != null) draft.reconcile(current);
    final cover = draft.inbox ? null : draft.effectiveCover(current);
    final queued = ref.watch(
      uploadQueueNotifierProvider.select((q) => q.containsDraft(widget.id)),
    );
    return DesktopMediaDropTarget(
      enabled: !busy && !queued,
      label: 'Add to ${draft.label}',
      onMedia: (assets) async {
        await collect(context, ref, assets, draftId: draft.id);
      },
      child: Scaffold(
        appBar: AppBar(
          bottom: selected.isEmpty || busy || queued ? null : _selectionBar(),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                draft.inbox || draft.folder != null ? draft.label : 'New album',
                overflow: TextOverflow.ellipsis,
              ),
              Text(
                queued
                    ? 'In upload queue'
                    : error != null
                    ? 'Save failed'
                    : 'Saved on this device',
                style: context.textTheme.bodySmall,
              ),
            ],
          ),
          actions: [
            if (undo.isNotEmpty)
              IconButton(
                tooltip: 'Undo',
                icon: const Icon(Icons.undo),
                onPressed: busy || queued ? null : _undo,
              ),
            PopupMenuButton<String>(
              enabled: !busy && !queued,
              onSelected: (value) {
                switch (value) {
                  case 'sort':
                    _sort();
                  case 'discard':
                    _discard();
                  case 'select':
                    setState(
                      () => selected.addAll(draft.items.map((i) => i.key)),
                    );
                }
              },
              itemBuilder:
                  (_) => [
                    if (draft.items.isNotEmpty)
                      const PopupMenuItem(
                        value: 'select',
                        child: Text('Select all'),
                      ),
                    if (draft.local.length > 1)
                      const PopupMenuItem(
                        value: 'sort',
                        child: Text('Oldest first'),
                      ),
                    PopupMenuItem(
                      value: 'discard',
                      child: Text(
                        draft.inbox ? 'Empty Inbox' : 'Discard draft',
                      ),
                    ),
                  ],
            ),
          ],
        ),
        body: AbsorbPointer(
          absorbing: busy || queued,
          child: CustomScrollView(
            controller: scroll,
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                sliver: SliverToBoxAdapter(child: _heading(current)),
              ),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 140),
                sliver: SliverGrid(
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 155,
                    mainAxisSpacing: 6,
                    crossAxisSpacing: 6,
                  ),
                  delegate: SliverChildBuilderDelegate(
                    (c, j) => _tile(draft.items[j], cover, j),
                    childCount: draft.items.length,
                  ),
                ),
              ),
            ],
          ),
        ),
        bottomNavigationBar:
            busy
                ? const LinearProgressIndicator()
                : queued
                ? TextButton(
                  onPressed: () => showUploadsSheet(context),
                  child: const Text('View upload queue'),
                )
                : _footer(current),
      ),
    );
  }
}

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../core/models/album.dart';
import '../../../core/models/app_config.dart';
import '../../../core/platform.dart';
import '../../../core/providers/config_provider.dart';
import '../../../core/providers/gallery_provider.dart';
import '../../../core/providers/services_provider.dart';
import '../../../core/providers/upload_provider.dart';
import '../../../core/services/desktop_media.dart';
import '../../../core/services/media_pipeline_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/desktop_media_drop_target.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/glickr_shimmer.dart';
import '../../../core/widgets/remote_media.dart' show VideoBadge;
import '../../drafts/curation_view.dart';
import '../../drafts/editor.dart' show DraftEditor;
import '../../drafts/library.dart' show collect, notice;

/// Collect local media for an album draft or the Inbox.
class MediaPickerScreen extends ConsumerStatefulWidget {
  final Album? targetAlbum;
  final String? draftId;
  final List<AssetEntity>? droppedAssets;

  const MediaPickerScreen({
    super.key,
    this.targetAlbum,
    this.draftId,
    this.droppedAssets,
  });

  @override
  ConsumerState<MediaPickerScreen> createState() => _MediaPickerScreenState();
}

class _MediaPickerScreenState extends ConsumerState<MediaPickerScreen> {
  static const int _columns = 4;
  static const double _gutter = 2;

  /// Four across on a phone in any orientation, as always; as many as fit in
  /// a desktop window.
  static SliverGridDelegate get _gridDelegate =>
      isDesktop
          ? const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 110,
            crossAxisSpacing: _gutter,
            mainAxisSpacing: _gutter,
          )
          : const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: _columns,
            crossAxisSpacing: _gutter,
            mainAxisSpacing: _gutter,
          );

  /// How close to the end of the grid triggers the next page. Roughly two rows
  /// of headroom on a phone, so the grid never actually reaches its end.
  static const double _prefetchWindow = 800;

  final ScrollController _scroll = ScrollController();

  // A photo can appear in several device albums. Keep one entry per ID
  // across folder changes, file picks and full-screen reviews.
  final Map<String, AssetEntity> _selection = {};
  Iterable<AssetEntity> get _selected => _selection.values;
  bool _busy = false;

  /// True until the OS has told us what is already granted. Without it the
  /// grid renders one frame of "Nothing to show here" - an empty gallery
  /// state - while the permission check is still in flight.
  bool _resolvingAccess = true;

  /// True while the pre-permission panel is up, before the OS dialog.
  bool _explainPermission = false;
  bool _loadingMore = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    // Providers are not readable until the first frame is being built.
    WidgetsBinding.instance.addPostFrameCallback((_) => _resolveAccess());
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// Decide between "explain, then ask" and "just load".
  ///
  /// [PhotoManager.getPermissionState] reads the current grant WITHOUT
  /// prompting, which is what makes the explainer a one-time thing: the
  /// gallery provider is autoDispose, so its access is `unknown` on every fresh
  /// open, and keying off that alone would re-explain the permission to
  /// somebody who granted it months ago.
  Future<void> _resolveAccess() async {
    if (!mounted) return;
    final dropped = widget.droppedAssets;
    if (dropped != null) {
      _addFiles(dropped);
      return;
    }
    // Show both file and folder choices before opening a native dialog.
    if (isDesktop) {
      setState(() => _resolvingAccess = false);
      return;
    }
    var granted = false;
    try {
      final state = await PhotoManager.getPermissionState(
        requestOption: const PermissionRequestOption(),
      );
      granted =
          state == PermissionState.authorized ||
          state == PermissionState.limited;
    } catch (_) {
      // Treat an unreadable permission state as "ask", never as "granted".
    }
    if (!mounted) return;
    if (granted) {
      _load();
    } else {
      setState(() {
        _resolvingAccess = false;
        _explainPermission = true;
      });
    }
  }

  Future<void> _load() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _resolvingAccess = false;
      _explainPermission = false;
    });
    try {
      await ref.read(galleryNotifierProvider.notifier).requestAndLoad();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _addFiles(List<AssetEntity> assets) {
    final visible = {
      for (final asset in ref.read(galleryNotifierProvider).assets)
        asset.id: asset,
      for (final asset in assets) asset.id: asset,
    };
    ref
        .read(galleryNotifierProvider.notifier)
        .loadDroppedMedia(visible.values.toList());
    setState(() {
      _resolvingAccess = false;
      for (final asset in assets) {
        if (isSupportedAsset(asset)) _selection[asset.id] = asset;
      }
    });
  }

  Future<void> _chooseFiles() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final files = await FileSelectorPlatform.instance.openFiles(
        acceptedTypeGroups: [
          XTypeGroup(
            label: 'Photos and videos',
            extensions: [
              for (final extension in mediaExtensions) ...[
                extension,
                // GTK uses case-sensitive globs. Camera exports often use JPG.
                if (isLinux) extension.toUpperCase(),
              ],
            ],
          ),
          if (isLinux) const XTypeGroup(label: 'All files'),
        ],
        confirmButtonText: 'Add files',
      );
      if (!mounted || files.isEmpty) return;
      final assets = await droppedMediaAssets(files.map((file) => file.path));
      if (!mounted) return;
      if (assets.isNotEmpty) _addFiles(assets);
      if (assets.length < files.length) {
        notice(
          context,
          assets.isEmpty
              ? 'Choose $mediaFormats files.'
              : 'Added ${assets.length}. Other files were skipped.',
        );
      }
    } catch (_) {
      if (mounted) notice(context, 'Could not open those files. Try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _onScroll() {
    if (!_scroll.hasClients || _loadingMore) return;
    final position = _scroll.position;
    if (position.pixels < position.maxScrollExtent - _prefetchWindow) return;

    final state = ref.read(galleryNotifierProvider);
    if (!state.hasMore || state.activeBucket == null) return;

    // GalleryNotifier.loadMore has no in-flight guard of its own, and two
    // overlapping calls would fetch the same page twice and append every asset
    // in it a second time - which would also duplicate selection badges.
    _loadingMore = true;
    ref
        .read(galleryNotifierProvider.notifier)
        .loadMore()
        .whenComplete(() => _loadingMore = false);
  }

  void _toggle(AssetEntity asset) {
    setState(() {
      if (_selection.remove(asset.id) == null) _selection[asset.id] = asset;
    });
  }

  Future<void> _review(
    Iterable<AssetEntity> items, {
    AssetEntity? initial,
    bool compare = false,
  }) async {
    final assets = items.where(isSupportedAsset).toList();
    final picks = await curateMedia(
      context,
      assets: assets,
      selected: _selection.keys.toSet(),
      initialIndex: initial == null ? 0 : assets.indexOf(initial),
      compare: compare,
    );
    if (!mounted || picks == null) return;
    // The review returns all picked IDs, including other albums' selections.
    final known = {..._selection, for (final asset in assets) asset.id: asset};
    setState(() {
      _selection
        ..clear()
        ..addEntries(picks.map((id) => MapEntry(id, known[id]!)));
    });
  }

  Future<void> _next() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final result = await collect(
        context,
        ref,
        List.of(_selected),
        album: widget.targetAlbum,
        draftId: widget.draftId,
      );
      if (!mounted || result == null) return;
      final navigator = Navigator.of(context);
      if (widget.draftId != null ||
          result.inbox ||
          ref.read(uploadQueueNotifierProvider).containsDraft(result.id)) {
        navigator.pop();
      } else {
        navigator.pushReplacement<void, void>(
          MaterialPageRoute<void>(
            settings: RouteSettings(name: 'draft/${result.id}'),
            builder: (_) => DraftEditor(id: result.id),
          ),
        );
      }
    } catch (_) {
      if (mounted) notice(context, 'Could not save your selection. Try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(galleryNotifierProvider);
    return DesktopMediaDropTarget(
      enabled: !_busy,
      label: 'Drop photos and videos to add to your selection',
      onMedia: (assets) async => _addFiles(assets),
      child: Scaffold(
        appBar: AppBar(
          title: _title(state),
          actions: [
            if (isDesktop && state.assets.isNotEmpty) ...[
              IconButton(
                icon: const Icon(Icons.add_photo_alternate_outlined),
                tooltip: 'Choose files',
                onPressed: _busy ? null : _chooseFiles,
              ),
              IconButton(
                icon: const Icon(Icons.folder_open_rounded),
                tooltip: 'Choose folder',
                onPressed: _busy ? null : _load,
              ),
            ],
            if (_selected.isNotEmpty)
              TextButton(
                onPressed: _busy ? null : () => setState(_selection.clear),
                child: const Text('Clear'),
              ),
          ],
        ),
        body: _body(state),
        bottomNavigationBar: _selected.isEmpty ? null : _bottomBar(context),
      ),
    );
  }

  Widget _title(GalleryState state) {
    final bucket = state.activeBucket;
    if (bucket == null || state.buckets.isEmpty) {
      return const Text('Add media');
    }

    return PopupMenuButton<AssetPathEntity>(
      tooltip: 'Choose an album on this device',
      position: PopupMenuPosition.under,
      onSelected:
          (selected) =>
              ref.read(galleryNotifierProvider.notifier).selectBucket(selected),
      itemBuilder:
          (context) => [
            for (final option in state.buckets)
              PopupMenuItem(
                value: option,
                child: Row(
                  children: [
                    Expanded(child: Text(option.name)),
                    if (option.id == bucket.id)
                      Icon(
                        Icons.check_rounded,
                        size: 18,
                        color: context.colorScheme.primary,
                      ),
                  ],
                ),
              ),
          ],
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(child: Text(bucket.name, overflow: TextOverflow.ellipsis)),
          const Icon(Icons.arrow_drop_down_rounded),
        ],
      ),
    );
  }

  Widget _body(GalleryState state) {
    if (_resolvingAccess) return _skeletonGrid();
    if (_explainPermission) return _permissionPanel(context);

    if (isDesktop && state.assets.isEmpty) {
      return EmptyState(
        icon: Icons.add_photo_alternate_outlined,
        title: 'Add photos and videos',
        body: state.error ?? 'Drop files here or choose $mediaFormats files.',
        action: Wrap(
          alignment: WrapAlignment.center,
          spacing: 12,
          runSpacing: 8,
          children: [
            ElevatedButton(
              onPressed: _busy ? null : _chooseFiles,
              child: const Text('Choose files'),
            ),
            OutlinedButton(
              onPressed: _busy ? null : _load,
              child: const Text('Choose folder'),
            ),
          ],
        ),
      );
    }

    if (state.access == GalleryAccess.denied) {
      return EmptyState(
        icon: Icons.no_photography_outlined,
        title: "glickr can't see your photos",
        body: 'Allow access to photos and videos to pick from your gallery.',
        action: ElevatedButton(
          onPressed:
              () => ref.read(galleryNotifierProvider.notifier).openSettings(),
          child: const Text('Open settings'),
        ),
      );
    }

    if (state.assets.isEmpty && state.isLoading) return _skeletonGrid();

    return Column(
      children: [
        if (state.access == GalleryAccess.limited)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            // Never conditional on "have they seen this": Android does not
            // revoke an asset it has already shared, so a limited grant is a
            // permanent state the user may want to widen at any point.
            child: StatusBanner(
              icon: Icons.photo_library_outlined,
              tint: context.appColors.info,
              message: "You've shared some photos",
              actionLabel: 'Manage',
              onAction:
                  () =>
                      ref
                          .read(galleryNotifierProvider.notifier)
                          .presentLimitedPicker(),
            ),
          ),
        if (state.error != null)
          StatusBanner(
            icon: Icons.error_outline_rounded,
            tint: context.colorScheme.error,
            message:
                isDesktop
                    ? "Couldn't read that folder - ${state.error}"
                    : "Couldn't read your gallery - ${state.error}",
            actionLabel: 'Retry',
            onAction: _load,
          ),
        if (state.assets.isEmpty)
          Expanded(
            // A limited grant with nothing in it is a different problem from
            // an empty device, and the fix for it is the Manage chip above.
            child:
                state.access == GalleryAccess.limited
                    ? const EmptyState(
                      icon: Icons.photo_outlined,
                      title: 'Nothing shared yet',
                      body:
                          "You haven't shared any photos with glickr. Tap Manage "
                          'to choose some.',
                    )
                    : const EmptyState(
                      icon: Icons.photo_outlined,
                      title: 'Nothing to show here',
                      body: 'This device has no photos or videos yet.',
                    ),
          )
        else ...[
          _reviewBar(state),
          Expanded(child: _grid(state)),
        ],
      ],
    );
  }

  /// The explanation that earns the OS dialog.
  ///
  /// Shown BEFORE anything is requested: a permission prompt the user does not
  /// expect gets denied, and on Android a second denial is permanent.
  Widget _permissionPanel(BuildContext context) {
    return EmptyState(
      icon: Icons.photo_library_outlined,
      title: 'Choose photos and videos',
      body:
          'Allow gallery access to select media. Your selections stay on '
          'this device until you publish an album.',
      action: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          TextButton(
            onPressed: () => Navigator.of(context).maybePop(),
            child: const Text('Not now'),
          ),
          const SizedBox(width: 12),
          ElevatedButton(onPressed: _load, child: const Text('Continue')),
        ],
      ),
    );
  }

  Widget _reviewBar(GalleryState state) {
    final available = state.assets.where(isSupportedAsset).take(2).length;
    final comparePicks = _selection.length >= 2;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              isDesktop
                  ? 'Click to select. Right-click to preview.'
                  : 'Tap to select. Hold to preview.',
              style: context.textTheme.bodySmall,
            ),
          ),
          TextButton.icon(
            icon: const Icon(Icons.fullscreen_rounded),
            label: const Text('Review'),
            onPressed: available == 0 ? null : () => _review(state.assets),
          ),
          if (available > 1 || comparePicks)
            IconButton(
              icon: const Icon(Icons.compare_rounded),
              tooltip: comparePicks ? 'Compare selected' : 'Compare',
              onPressed:
                  () => _review(
                    comparePicks ? _selected : state.assets,
                    initial: comparePicks ? null : _selected.firstOrNull,
                    compare: true,
                  ),
            ),
        ],
      ),
    );
  }

  Widget _grid(GalleryState state) {
    // Four trailing skeletons while the next page is on its way, so the grid
    // says "there is more" instead of stopping dead at a page boundary.
    final tail = state.hasMore ? _columns : 0;

    // Also checked whenever the grid's size changes, not only on scroll: a
    // large desktop window fits a whole page with nothing left to scroll, so
    // no scroll would ever ask for the next one.
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (_) {
        _onScroll();
        return false;
      },
      child: GridView.builder(
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(_gutter, 0, _gutter, _gutter),
        gridDelegate: _gridDelegate,
        itemCount: state.assets.length + tail,
        itemBuilder: (context, index) {
          if (index >= state.assets.length) {
            return const ShimmerBlock(radius: 4);
          }
          final asset = state.assets[index];
          final supported = isSupportedAsset(asset);
          return _AssetTile(
            asset: asset,
            selected: _selection.containsKey(asset.id),
            supported: supported,
            onTap: supported ? () => _toggle(asset) : null,
            onPreview:
                supported ? () => _review(state.assets, initial: asset) : null,
          );
        },
      ),
    );
  }

  Widget _skeletonGrid() {
    return GlickrShimmer(
      child: GridView.builder(
        physics: const NeverScrollableScrollPhysics(),
        padding: const EdgeInsets.all(_gutter),
        gridDelegate: _gridDelegate,
        itemCount: _columns * 6,
        itemBuilder: (_, _) => const ShimmerBlock(radius: 4),
      ),
    );
  }

  Widget _bottomBar(BuildContext context) {
    final preset =
        ref.watch(configNotifierProvider)?.quality ?? QualityPreset.medium;
    final projected = projectedBatchBytes(
      ref.watch(mediaPipelineServiceProvider),
      _selected.toList(),
      preset,
    );

    return Container(
      decoration: BoxDecoration(
        color: context.colorScheme.surfaceContainerHigh,
        border: Border(
          top: BorderSide(
            color: context.colorScheme.outline.withValues(alpha: 0.3),
          ),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: _busy ? null : _next,
                  child: Text('Next - ${_selected.length} selected'),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'about ${formatBytes(projected)} at ${preset.label}',
                style: context.textTheme.bodySmall?.copyWith(fontSize: 12),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One gallery tile.
class _AssetTile extends StatelessWidget {
  final AssetEntity asset;
  final bool selected;
  final bool supported;
  final VoidCallback? onTap;
  final VoidCallback? onPreview;

  const _AssetTile({
    required this.asset,
    required this.selected,
    required this.supported,
    this.onTap,
    this.onPreview,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final isVideo = asset.type == AssetType.video;

    return Semantics(
      button: supported,
      selected: selected,
      label: isVideo ? 'Video' : 'Photo',
      hint: supported ? 'Long press to preview' : null,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: scheme.surfaceContainer),
          // isOriginal:false with an explicit thumbnailSize is mandatory here:
          // decoding full-resolution frames four-across would exhaust the heap
          // within a screen or two of scrolling.
          Image(
            image: assetThumbnail(asset, 240),
            fit: BoxFit.cover,
            gaplessPlayback: true,
            frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
              if (wasSynchronouslyLoaded) return child;
              // Opacity rather than a staggered entrance: grid children are
              // rebuilt constantly while scrolling, and an index-based stagger
              // would re-run on every recycled tile.
              return AnimatedOpacity(
                opacity: frame == null ? 0 : 1,
                duration: context.motion(const Duration(milliseconds: 180)),
                child: child,
              );
            },
            errorBuilder:
                (_, _, _) => Icon(
                  Icons.broken_image_outlined,
                  size: 18,
                  color: scheme.onSurfaceVariant,
                ),
          ),

          if (!supported)
            Container(
              color: scheme.surface.withValues(alpha: 0.72),
              alignment: Alignment.bottomLeft,
              padding: const EdgeInsets.all(4),
              child: Text(
                'Not supported',
                style: context.textTheme.labelSmall?.copyWith(fontSize: 9),
              ),
            )
          else ...[
            if (selected)
              Container(
                decoration: BoxDecoration(
                  color: scheme.primary.withValues(alpha: 0.22),
                  border: Border.all(color: scheme.primary, width: 2),
                ),
              ),
            if (isVideo)
              Positioned(
                left: 4,
                bottom: 4,
                child: VideoBadge(
                  size: 20,
                  duration:
                      asset.duration > 0
                          ? formatDuration(asset.videoDuration)
                          : null,
                ),
              ),
            Positioned(
              top: 4,
              right: 4,
              child: _SelectionBadge(selected: selected),
            ),
            Material(
              type: MaterialType.transparency,
              child: InkWell(
                onTap: onTap,
                onLongPress: onPreview,
                onSecondaryTap: isDesktop ? onPreview : null,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _SelectionBadge extends StatelessWidget {
  final bool selected;
  const _SelectionBadge({required this.selected});

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;

    return AnimatedContainer(
      duration: context.motion(const Duration(milliseconds: 140)),
      curve: Curves.easeOutBack,
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        // Unselected still draws a ring: an empty tile gives no hint that it
        // is tappable, over a photo that may be any colour at all.
        color: selected ? scheme.primary : Colors.black.withValues(alpha: 0.28),
        border: Border.all(
          color:
              selected ? scheme.primary : Colors.white.withValues(alpha: 0.85),
          width: 1.5,
        ),
      ),
      alignment: Alignment.center,
      child:
          selected
              ? Icon(Icons.check_rounded, size: 16, color: scheme.onPrimary)
              : null,
    );
  }
}

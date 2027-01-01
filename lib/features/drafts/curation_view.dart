import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:photo_view/photo_view.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';

import '../../core/platform.dart';
import '../../core/services/desktop_media.dart';
import '../../core/theme/app_theme.dart';

/// Edit a copy of the selection. The caller may also have picks outside this
/// folder or page, so only change the IDs the user explicitly toggles.
Future<Set<String>?> curateMedia(
  BuildContext context, {
  required List<AssetEntity> assets,
  required Set<String> selected,
  void Function(String id, bool keep)? onKeepChanged,
  int initialIndex = 0,
  bool compare = false,
}) async {
  if (assets.isEmpty) return null;
  final start = assets[initialIndex.clamp(0, assets.length - 1)].id;
  final unique = {for (final asset in assets) asset.id: asset}.values.toList();
  return Navigator.of(context).push<Set<String>>(
    MaterialPageRoute(
      fullscreenDialog: true,
      builder:
          (_) => _Curation(
            assets: unique,
            picks: selected,
            onKeepChanged: onKeepChanged,
            initialIndex: unique.indexWhere((asset) => asset.id == start),
            compare: compare && unique.length > 1,
          ),
    ),
  );
}

class _Curation extends StatefulWidget {
  const _Curation({
    required this.assets,
    required this.picks,
    required this.onKeepChanged,
    required this.initialIndex,
    required this.compare,
  });

  final List<AssetEntity> assets;
  final Set<String> picks;
  final void Function(String id, bool keep)? onKeepChanged;
  final int initialIndex;
  final bool compare;

  @override
  State<_Curation> createState() => _CurationState();
}

class _CurationState extends State<_Curation> {
  late final _picks = {...widget.picks};
  late int _current;
  int? _reference;
  String? _playing;
  late PageController _pager;

  int get _count => widget.assets.length;
  bool get _comparing => _reference != null;

  // The reference stays fixed. The other pane can swipe through everything
  // except that item. All UI numbers still refer to the original list.
  int _page(int index) => _comparing && index > _reference! ? index - 1 : index;
  int _index(int page) => _comparing && page >= _reference! ? page + 1 : page;

  @override
  void initState() {
    super.initState();
    _current = widget.initialIndex;
    _setupPager(widget.compare);
  }

  void _setupPager(bool compare) {
    _playing = null;
    _reference = compare ? _current : null;
    if (compare) _current += _current + 1 < _count ? 1 : -1;
    _pager = PageController(initialPage: _page(_current), keepPage: false);
  }

  void _switch(bool compare) {
    _pager.dispose();
    setState(() => _setupPager(compare));
  }

  @override
  void dispose() {
    _pager.dispose();
    super.dispose();
  }

  void _toggle(int index) {
    final id = widget.assets[index].id;
    setState(() {
      if (!_picks.remove(id)) _picks.add(id);
    });
    widget.onKeepChanged?.call(id, _picks.contains(id));
  }

  VoidCallback? _step(int delta) {
    final to = _page(_current) + delta;
    if (to < 0 || _index(to) >= _count) return null;
    return () {
      final duration = context.motion(const Duration(milliseconds: 220));
      if (duration == Duration.zero) {
        _pager.jumpToPage(to);
      } else {
        _pager.animateToPage(to, duration: duration, curve: Curves.easeOut);
      }
    };
  }

  Widget _preview(int index) {
    final asset = widget.assets[index];
    return _Preview(
      key: ValueKey(asset.id),
      asset: asset,
      playing: _playing == asset.id,
      onPlay: () => setState(() => _playing = asset.id),
    );
  }

  Widget _pane(int index, {bool pinned = false}) {
    final kept = _picks.contains(widget.assets[index].id);
    final number = '${index + 1} / $_count';
    return Column(
      children: [
        Expanded(
          child: ClipRect(
            child:
                pinned
                    ? _preview(index)
                    : PhotoViewGestureDetectorScope(
                      axis: Axis.horizontal,
                      child: PageView.builder(
                        key: ValueKey(_reference),
                        controller: _pager,
                        itemCount: _count - (_comparing ? 1 : 0),
                        itemBuilder: (_, page) => _preview(_index(page)),
                        onPageChanged:
                            (page) => setState(() {
                              _current = _index(page);
                              _playing = null;
                            }),
                      ),
                    ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: Row(
            children: [
              if (pinned)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12),
                  child: Icon(Icons.push_pin_rounded, size: 19),
                )
              else
                IconButton(
                  tooltip: 'Previous',
                  onPressed: _step(-1),
                  icon: const Icon(Icons.chevron_left_rounded),
                ),
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    pinned ? 'Reference · $number' : number,
                    style: AppTheme.mono(context),
                  ),
                ),
              ),
              if (!pinned) ...[
                IconButton(
                  tooltip: 'Next',
                  onPressed: _step(1),
                  icon: const Icon(Icons.chevron_right_rounded),
                ),
                if (_comparing)
                  IconButton(
                    tooltip: 'Use as reference',
                    onPressed: () => _switch(true),
                    icon: const Icon(Icons.push_pin_outlined),
                  ),
              ],
              Semantics(
                toggled: kept,
                child: FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    foregroundColor:
                        kept ? context.colorScheme.onPrimary : null,
                    backgroundColor: kept ? context.colorScheme.primary : null,
                  ),
                  onPressed: () => _toggle(index),
                  icon: Icon(
                    kept ? Icons.star_rounded : Icons.star_border_rounded,
                  ),
                  label: Text(kept ? 'Kept' : 'Keep'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape):
            () => Navigator.pop(context),
        const SingleActivator(LogicalKeyboardKey.arrowLeft):
            () => _step(-1)?.call(),
        const SingleActivator(LogicalKeyboardKey.arrowRight):
            () => _step(1)?.call(),
        const SingleActivator(LogicalKeyboardKey.keyK): () => _toggle(_current),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          appBar: AppBar(
            leading: IconButton(
              tooltip: widget.onKeepChanged == null ? 'Cancel' : 'Back',
              icon: Icon(
                widget.onKeepChanged == null
                    ? Icons.close_rounded
                    : Icons.arrow_back_rounded,
              ),
              onPressed: () => Navigator.pop(context),
            ),
            title: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text('${_picks.length} kept'),
            ),
            actions: [
              if (_count > 1)
                IconButton(
                  tooltip: _comparing ? 'Single view' : 'Compare',
                  onPressed: () => _switch(!_comparing),
                  icon: Icon(
                    _comparing
                        ? Icons.crop_free_rounded
                        : Icons.compare_rounded,
                  ),
                ),
              TextButton(
                onPressed: () => Navigator.pop(context, _picks),
                child: const Text('Done'),
              ),
            ],
          ),
          body: SafeArea(
            child: LayoutBuilder(
              builder: (context, size) {
                final sideBySide =
                    size.maxWidth >= 620 && size.maxWidth > size.maxHeight;
                return Flex(
                  direction: sideBySide ? Axis.horizontal : Axis.vertical,
                  children: [
                    if (_comparing) ...[
                      Expanded(child: _pane(_reference!, pinned: true)),
                      if (sideBySide)
                        const VerticalDivider(width: 1)
                      else
                        const Divider(height: 1),
                    ],
                    Expanded(child: _pane(_current)),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _Preview extends StatefulWidget {
  const _Preview({
    super.key,
    required this.asset,
    required this.playing,
    required this.onPlay,
  });

  final AssetEntity asset;
  final bool playing;
  final VoidCallback onPlay;

  @override
  State<_Preview> createState() => _PreviewState();
}

class _PreviewState extends State<_Preview> {
  late final _file = assetSourceFile(widget.asset);
  bool _opening = false;

  Future<void> _openExternal() async {
    setState(() => _opening = true);
    bool opened = false;
    try {
      final file = await _file;
      if (file != null && mounted) opened = await launchUrl(file.uri);
    } catch (_) {
      // Handle missing media and a missing system player alike.
    }
    if (!mounted) return;
    setState(() => _opening = false);
    if (!opened) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Couldn't open this video.")),
      );
    }
  }

  Widget _thumbnail() => Image(
    image: assetThumbnail(widget.asset, 1080),
    fit: BoxFit.contain,
    errorBuilder:
        (_, _, _) => const Center(
          child: Icon(Icons.broken_image_outlined, color: Colors.white54),
        ),
  );

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: Colors.black,
      child:
          widget.asset.type == AssetType.video
              ? widget.playing
                  ? _Video(file: _file)
                  : Stack(
                    fit: StackFit.expand,
                    children: [
                      _thumbnail(),
                      Center(
                        child: IconButton.filled(
                          tooltip: isLinux ? 'Open in video player' : 'Play',
                          onPressed:
                              _opening
                                  ? null
                                  : isLinux
                                  ? _openExternal
                                  : widget.onPlay,
                          iconSize: 36,
                          style: IconButton.styleFrom(
                            foregroundColor: Colors.white,
                            backgroundColor: Colors.black54,
                          ),
                          icon: const Icon(Icons.play_arrow_rounded),
                        ),
                      ),
                    ],
                  )
              : FutureBuilder<File?>(
                future: _file,
                builder: (context, snapshot) {
                  final file = snapshot.data;
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return _thumbnail();
                  }
                  // Limit the decode size while comparing two camera originals.
                  return PhotoView(
                    imageProvider:
                        file == null
                            ? assetThumbnail(widget.asset, 1080)
                            : ResizeImage(
                              FileImage(file),
                              policy: ResizeImagePolicy.fit,
                              width: 3072,
                              height: 3072,
                            ),
                    minScale: PhotoViewComputedScale.contained,
                    initialScale: PhotoViewComputedScale.contained,
                    maxScale: PhotoViewComputedScale.contained * 6,
                    errorBuilder: (_, _, _) => _thumbnail(),
                  );
                },
              ),
    );
  }
}

// Created only after Play and discarded on page changes, including when the
// other pane starts a video. A comparison never has two clips playing at once.
class _Video extends StatefulWidget {
  const _Video({required this.file});
  final Future<File?> file;

  @override
  State<_Video> createState() => _VideoState();
}

class _VideoState extends State<_Video> {
  VideoPlayerController? _controller;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _play();
  }

  Future<void> _play() async {
    try {
      if (_failed) setState(() => _failed = false);
      final file = await widget.file;
      if (!mounted) return;
      if (file == null) throw const FormatException('Video unavailable');
      final controller = _controller = VideoPlayerController.file(file);
      await controller.initialize();
      if (!mounted) return;
      setState(() {});
      await controller.play();
    } catch (_) {
      if (!mounted) return;
      unawaited(_controller?.dispose());
      _controller = null;
      setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    unawaited(_controller?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (_failed) {
      return Center(
        child: TextButton.icon(
          onPressed: _play,
          icon: const Icon(Icons.refresh_rounded),
          label: const Text('Retry video'),
        ),
      );
    }
    if (controller == null || !controller.value.isInitialized) {
      return const Center(child: CircularProgressIndicator());
    }
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: controller,
      builder:
          (context, value, player) => Stack(
            fit: StackFit.expand,
            children: [
              Center(
                child: AspectRatio(
                  aspectRatio: value.aspectRatio,
                  child: player,
                ),
              ),
              Align(
                alignment: Alignment.bottomLeft,
                child: IconButton.filled(
                  tooltip: value.isPlaying ? 'Pause' : 'Play',
                  style: IconButton.styleFrom(
                    foregroundColor: Colors.white,
                    backgroundColor: Colors.black45,
                  ),
                  onPressed:
                      value.isPlaying ? controller.pause : controller.play,
                  icon: Icon(
                    value.isPlaying
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded,
                  ),
                ),
              ),
              Positioned(
                bottom: 2,
                left: 54,
                right: 12,
                child: VideoProgressIndicator(
                  controller,
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  allowScrubbing: true,
                ),
              ),
            ],
          ),
      child: VideoPlayer(controller),
    );
  }
}

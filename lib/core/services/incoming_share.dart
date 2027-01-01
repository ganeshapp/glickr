import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Android keeps unclaimed batches on disk. A notification is only a hint to
/// scan, so losing a notification during cold start or resume loses no files.
final class IncomingShare with WidgetsBindingObserver {
  IncomingShare({
    required this.onBatch,
    required this.onProgress,
    required this.onError,
  });

  static const _channel = MethodChannel('com.glickr.glickr/incoming_share');
  static IncomingShare? _owner;
  final Future<void> Function(String id, List<String> paths, int failed)
  onBatch;
  final void Function(int done, int total) onProgress;
  final VoidCallback onError;

  bool _busy = false;
  bool _changed = false;
  bool get _active => identical(_owner, this);

  Future<void> start() async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    _owner?.dispose();
    _owner = this;
    WidgetsBinding.instance.addObserver(this);
    _channel.setMethodCallHandler((call) async {
      if (!_active) return;
      switch (call.method) {
        case 'progress':
          final data = call.arguments as Map;
          onProgress(data['done'] as int, data['total'] as int);
        case 'changed':
          onProgress(0, 0);
          await refresh();
      }
    });
    await refresh();
  }

  void dispose() {
    if (!_active) return;
    _owner = null;
    WidgetsBinding.instance.removeObserver(this);
    _channel.setMethodCallHandler(null);
    onProgress(0, 0);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(refresh());
  }

  /// Serialize scans, including when a second share arrives with a destination
  /// sheet already open. Only a successful acknowledgement retires a batch.
  Future<void> refresh() async {
    if (!_active) return;
    _changed = true;
    if (_busy) return;
    _busy = true;
    try {
      while (_active && _changed) {
        _changed = false;
        final pending = await _channel.invokeListMethod<Map>('pending');
        for (final batch in pending ?? const <Map>[]) {
          if (!_active) return;
          try {
            await onBatch(
              batch['id'] as String,
              List<String>.from(batch['paths'] as List),
              batch['failed'] as int,
            );
          } catch (_) {
            // Leave this batch on disk but continue with unrelated imports.
            if (_active) onError();
          }
        }
      }
    } on PlatformException {
      if (_active) onError();
    } on MissingPluginException {
      if (_active) onError();
    } finally {
      _busy = false;
    }
  }

  static Future<void> acknowledge(String batchId) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    await _channel.invokeMethod<void>('acknowledge', batchId);
  }
}

/// A retry sent while the first destination sheet was open should not prompt
/// twice. Native IDs start with the time the intent arrived, not the time a
/// cloud provider finished reading it. Later intentional re-shares stay valid.
final class RecentShare {
  RecentShare(this.draftId, this.identities, this.savedAt);
  final String draftId;
  final Set<String> identities;
  final DateTime savedAt;

  bool covers(String batch, Set<String> files, DateTime now) {
    final arrival = int.tryParse(batch.split('-').first);
    return arrival != null &&
        arrival <= savedAt.millisecondsSinceEpoch &&
        now.difference(savedAt) <= const Duration(minutes: 2) &&
        files.isNotEmpty &&
        identities.containsAll(files);
  }
}

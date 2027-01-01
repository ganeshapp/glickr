import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Android owns the original, unprocessed copies until [acknowledge].
abstract final class IncomingShare {
  static const _channel = MethodChannel('com.glickr.glickr/incoming_share');

  /// Register once at startup. A new listener recovers any unclaimed batches,
  /// including copies that finished before Flutter was ready. A notification
  /// during import schedules one more scan instead of opening a second picker.
  static Future<void> listen(
    Future<void> Function(String batchId, List<String> paths, int failed)
    onBatch,
  ) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;

    final delivered = <String>{};
    var busy = false;
    var changed = false;
    Future<void> drain() async {
      changed = true;
      if (busy) return;
      busy = true;
      try {
        while (changed) {
          changed = false;
          final pending = await _channel.invokeListMethod<Map>('pending');
          for (final batch in pending ?? const <Map>[]) {
            final id = batch['id'] as String;
            if (!delivered.add(id)) continue;
            try {
              await onBatch(
                id,
                List<String>.from(batch['paths'] as List),
                batch['failed'] as int,
              );
            } catch (error, stack) {
              // Keep the batch on disk for another attempt, and don't block
              // unrelated shares queued behind it.
              delivered.remove(id);
              FlutterError.reportError(
                FlutterErrorDetails(exception: error, stack: stack),
              );
            }
          }
        }
      } finally {
        busy = false;
      }
    }

    _channel.setMethodCallHandler((call) async {
      if (call.method == 'changed') await drain();
    });
    await drain();
  }

  /// Permanently delete this batch after saving the draft or discarding it.
  static Future<void> acknowledge(String batchId) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    await _channel.invokeMethod<void>('acknowledge', batchId);
  }
}

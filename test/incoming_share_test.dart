import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glickr/core/services/incoming_share.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.glickr.glickr/incoming_share');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<Map<String, Object>> pending;
  late List<String> acknowledged;
  late int scans;
  late int errors;
  final progress = <(int, int)>[];
  late IncomingShare listener;

  Future<void> listen(
    Future<void> Function(String, List<String>, int) onBatch,
  ) {
    listener = IncomingShare(
      onBatch: onBatch,
      onProgress: (done, total) => progress.add((done, total)),
      onError: () => errors++,
    );
    addTearDown(listener.dispose);
    return listener.start();
  }

  setUp(() {
    pending = [];
    acknowledged = [];
    scans = 0;
    errors = 0;
    progress.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'pending':
          scans++;
          return pending;
        case 'acknowledge':
          final id = call.arguments as String;
          acknowledged.add(id);
          pending.removeWhere((batch) => batch['id'] == id);
          return null;
        default:
          throw MissingPluginException();
      }
    });
  });

  Future<void> changed() async {
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('changed')),
      null,
    );
  }

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    channel.setMethodCallHandler(null);
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('a cold mixed share is kept until explicit acknowledgement', () async {
    pending.add({
      'id': 'abc',
      'paths': ['/private/1.mp4', '/private/2.jpg'],
      'failed': 1,
    });
    final seen = <String>[];
    Future<void> accept(String id, List<String> paths, int failed) async {
      seen.add(id);
      expect(paths, ['/private/1.mp4', '/private/2.jpg']);
      expect(failed, 1);
    }

    await listen(accept);
    expect(seen, ['abc']);
    expect(acknowledged, isEmpty);
    // A restart with the unclaimed batch still on disk must recover it.
    await listen(accept);
    expect(seen, ['abc', 'abc']);
    await IncomingShare.acknowledge('abc');
    await listen(accept);
    expect(seen, ['abc', 'abc']);
    expect(acknowledged, ['abc']);
    expect(errors, 0);
  });

  test('arrivals during an import are delivered in order, once', () async {
    final first = Completer<void>();
    final finish = Completer<void>();
    final seen = <String>[];
    await listen((id, paths, failed) async {
      seen.add(id);
      if (id == 'one') {
        first.complete();
        await finish.future;
      } else {
        expect(paths, isEmpty);
        expect(failed, 2);
      }
      await IncomingShare.acknowledge(id);
    });
    pending.add({
      'id': 'one',
      'paths': ['a.png'],
      'failed': 0,
    });
    final receiving = changed();
    await first.future;
    pending.add({'id': 'two', 'paths': <String>[], 'failed': 2});
    await changed();
    await changed();
    expect(seen, ['one']);
    finish.complete();
    await receiving;
    expect(seen, ['one', 'two']);
    expect(acknowledged, seen);
    expect(pending, isEmpty);
    expect(errors, 0);
  });

  test('a resume recovers a missed change without another share', () async {
    final saved = Completer<void>();
    await listen((id, paths, failed) async {
      await IncomingShare.acknowledge(id);
      saved.complete();
    });
    pending.add({
      'id': 'resume',
      'paths': ['1.jpg'],
      'failed': 0,
    });
    listener.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await saved.future;
    expect(acknowledged, ['resume']);
    expect(pending, isEmpty);
    expect(errors, 0);
  });

  test(
    'unready UI and failed saves leave the first batch recoverable',
    () async {
      final attempts = <String>[];
      pending.add({
        'id': 'first',
        'paths': ['1.jpg'],
        'failed': 0,
      });
      await listen((id, paths, failed) async {
        attempts.add(id);
        if (attempts.length == 1) return;
        if (attempts.length == 2) throw StateError('disk full');
        await IncomingShare.acknowledge(id);
      });
      expect(acknowledged, isEmpty);
      await changed();
      expect(errors, 1);
      expect(acknowledged, isEmpty);
      expect(pending.single['id'], 'first');
      await listener.refresh();
      await changed();
      expect(attempts, ['first', 'first', 'first']);
      expect(acknowledged, ['first']);
    },
  );

  test('reading progress is visible before a batch is available', () async {
    await listen((_, _, _) async => fail('Unexpected share'));
    for (final done in [0, 1]) {
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(
          MethodCall('progress', {'done': done, 'total': 5}),
        ),
        null,
      );
    }
    expect(progress, [(0, 5), (1, 5)]);
    expect(scans, 1);
    await changed();
    expect(progress.last, (0, 0));
    expect(errors, 0);
  });

  test('a disposed screen cannot rescan or detach a new listener', () async {
    await listen((_, _, _) async => fail('Stale listener'));
    final old = listener;
    await listen((id, _, _) => IncomingShare.acknowledge(id));
    pending.add({
      'id': 'warm',
      'paths': ['2.mp4'],
      'failed': 0,
    });
    old.dispose();
    await old.refresh();
    expect(scans, 2);
    await changed();
    expect(acknowledged, ['warm']);
    expect(errors, 0);
  });

  test('5 then 4 retries reuse the destination only while picking', () {
    final saved = DateTime.fromMillisecondsSinceEpoch(20000);
    final share = RecentShare('trip', {'a', 'b', 'c', 'd', 'e'}, saved);
    final now = saved.add(const Duration(seconds: 2));
    const four = {'d', 'c', 'b', 'a'};
    expect(share.covers('19000-second-4', four, now), isTrue);
    expect(share.covers('19000-second-5', share.identities, now), isTrue);
    expect(share.covers('19000-other-4', {'f', 'g', 'h', 'i'}, now), isFalse);
    expect(share.covers('19000-new-5', {...four, 'f'}, now), isFalse);
    expect(share.covers('21000-redo-4', four, now), isFalse);
    expect(
      share.covers(
        '19000-second-4',
        four,
        saved.add(const Duration(minutes: 3)),
      ),
      isFalse,
    );
  });

  test('desktop platforms never touch the Android channel', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    await listen((_, _, _) async => fail('Unexpected share'));
    await IncomingShare.acknowledge('abc');
    expect(scans, 0);
    expect(acknowledged, isEmpty);
  });
}

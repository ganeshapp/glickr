import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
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

  setUp(() {
    pending = [];
    acknowledged = [];
    scans = 0;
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

    await IncomingShare.listen(accept);
    await changed();
    expect(seen, ['abc']);
    expect(acknowledged, isEmpty);
    // A restart with the unclaimed batch still on disk must recover it.
    await IncomingShare.listen(accept);
    expect(seen, ['abc', 'abc']);
    await IncomingShare.acknowledge('abc');
    await IncomingShare.listen(accept);
    expect(seen, ['abc', 'abc']);
    expect(acknowledged, ['abc']);
  });

  test('arrivals during an import are delivered in order, once', () async {
    final first = Completer<void>();
    final finish = Completer<void>();
    final seen = <String>[];
    await IncomingShare.listen((id, paths, failed) async {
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
  });

  test('desktop platforms never touch the Android channel', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    await IncomingShare.listen((_, _, _) async => fail('Unexpected share'));
    await IncomingShare.acknowledge('abc');
    expect(scans, 0);
    expect(acknowledged, isEmpty);
  });
}

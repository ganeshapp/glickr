import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:image/image.dart' as img;

import 'package:glickr/core/models/app_config.dart';
import 'package:glickr/core/providers/config_provider.dart';
import 'package:glickr/core/providers/upload_provider.dart';
import 'package:glickr/core/services/desktop_media.dart';
import 'package:glickr/core/services/draft_store.dart';
import 'package:glickr/core/theme/app_theme.dart';
import 'package:glickr/features/drafts/editor.dart';

final _config = AppConfig(repoOwner: 'owner', repoName: 'gallery');

class _Config extends ConfigNotifier {
  @override
  AppConfig build() => _config;
}

class _Sync extends SyncStateNotifier {
  @override
  RepoSyncState build() => const RepoSyncState();
}

class _Queue extends UploadQueueNotifier {
  @override
  UploadQueueState build() => const UploadQueueState();
}

void main() {
  late Directory folder;
  late List<String> paths;
  late String id;

  setUpAll(() {
    folder = Directory.systemTemp.createTempSync('glickr-editor-');
    final png = img.encodePng(img.Image(width: 90, height: 120));
    paths = List.generate(3, (index) {
      final file = File('${folder.path}/$index.png')..writeAsBytesSync(png);
      return file.path;
    });
  });
  tearDownAll(() => folder.deleteSync(recursive: true));

  setUp(() async {
    await Hive.openBox<Map>(draftBoxName, bytes: Uint8List(0));
    final draft = destination(_config);
    draft.add(paths.map((path) => DraftItem.local(fileAsset(path))));
    await draft.save();
    id = draft.id;
  });
  tearDown(Hive.close);

  Future<void> open(WidgetTester tester) async {
    await tester.tap(find.text('Open draft'));
    await tester.pumpAndSettle();
    expect(find.text('Saved on this device'), findsOneWidget);
  }

  Future<void> start(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 780);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          configNotifierProvider.overrideWith(_Config.new),
          syncStateNotifierProvider.overrideWith(_Sync.new),
          uploadQueueNotifierProvider.overrideWith(_Queue.new),
        ],
        child: MaterialApp(
          theme: AppTheme.darkTheme,
          home: Scaffold(
            body: Center(
              child: Builder(
                builder:
                    (context) => TextButton(
                      onPressed:
                          () => Navigator.push<void>(
                            context,
                            MaterialPageRoute<void>(
                              builder: (_) => DraftEditor(id: id),
                            ),
                          ),
                      child: const Text('Open draft'),
                    ),
              ),
            ),
          ),
        ),
      ),
    );
    await open(tester);
    expect(find.text('3 of 3 kept'), findsOneWidget);
    expect(find.text('Publish album'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }

  Future<void> select(WidgetTester tester, int index) async {
    await tester.tap(
      find.descendant(
        of: find.byKey(ValueKey(paths[index])),
        matching: find.byTooltip('Select'),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('back and reopen restores a name typed without submitting', (
    tester,
  ) async {
    await start(tester);
    await tester.enterText(find.byType(TextFormField).first, 'Sunday hike');
    await tester.pump();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(DraftEditor), findsNothing);
    expect(readDraft(id)!.title, 'Sunday hike');

    await open(tester);
    final input = tester.widget<EditableText>(find.byType(EditableText).first);
    expect(input.controller.text, 'Sunday hike');
    expect(find.text('3 of 3 kept'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'moving a group preserves its order and undo restores the draft',
    (tester) async {
      await start(tester);
      // Select in reverse order. Moving the group should keep album order.
      await select(tester, 1);
      await select(tester, 0);
      expect(find.text('2 selected'), findsOneWidget);
      await tester.tap(find.text('Move'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('At the end'));
      await tester.pumpAndSettle();
      expect(readDraft(id)!.items.map((item) => item.key), [
        paths[2],
        paths[0],
        paths[1],
      ]);
      expect(find.text('3 of 3 kept'), findsOneWidget);
      await tester.enterText(find.byType(TextFormField).first, 'Still here');
      await tester.pump();
      await tester.tap(find.byTooltip('Undo'));
      await tester.pumpAndSettle();
      expect(readDraft(id)!.items.map((item) => item.key), paths);
      expect(readDraft(id)!.title, 'Still here');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('compare changes only the selected photos and saves the choice', (
    tester,
  ) async {
    await start(tester);
    await select(tester, 0);
    await select(tester, 2);
    await tester.tap(find.text('Compare'));
    // The toolbar works even while the full resolution files are loading.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Reference · 1 / 2'), findsOneWidget);
    expect(find.text('2 kept'), findsOneWidget);
    expect(find.text('2 / 2'), findsOneWidget);
    await tester.tap(find.text('Kept').last);
    await tester.pump();
    expect(readDraft(id)!.kept.map((item) => item.key), paths.take(2));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('2 of 3 kept'), findsOneWidget);
    expect(readDraft(id)!.kept.map((item) => item.key), paths.take(2));
    expect(tester.takeException(), isNull);
  });
}

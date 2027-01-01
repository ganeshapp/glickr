import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glickr/core/models/upload_job.dart';
import 'package:glickr/core/providers/upload_provider.dart';
import 'package:glickr/core/theme/app_theme.dart';
import 'package:glickr/features/uploads/presentation/uploads_screen.dart';

class _Queue extends UploadQueueNotifier {
  _Queue(this.job);

  final UploadJob job;
  String? cancelled;

  @override
  UploadQueueState build() => UploadQueueState(jobs: [job]);

  @override
  Future<void> cancelBatch(String batchId) async {
    cancelled = batchId;
  }
}

void main() {
  Widget sheet(_Queue queue) => ProviderScope(
    overrides: [uploadQueueNotifierProvider.overrideWith(() => queue)],
    child: MaterialApp(
      theme: AppTheme.lightTheme,
      home: const Scaffold(body: UploadsScreen()),
    ),
  );

  testWidgets('failed edits can leave the queue without losing the draft', (
    tester,
  ) async {
    final queue = _Queue(
      UploadJob(
        batch: UploadBatch(
          id: 'batch',
          draftId: 'draft',
          albumFolder: 'trip',
          createdAt: DateTime.utc(2026),
          assetCount: 0,
          order: const ['0002.jpg', '0001.jpg'],
          state: UploadBatchState.failed,
          error: 'Could not save changes',
        ),
        items: const [],
      ),
    );
    await tester.pumpWidget(sheet(queue));
    expect(find.text('Album edits'), findsOneWidget);
    expect(find.text('0 of 0'), findsNothing);
    expect(find.text('Could not save changes'), findsOneWidget);
    await tester.tap(find.text('Remove from queue and keep draft'));
    expect(queue.cancelled, 'batch');
  });

  testWidgets('uploads show captions or media types, never staging names', (
    tester,
  ) async {
    final queue = _Queue(
      UploadJob(
        batch: UploadBatch(
          id: 'batch',
          draftId: 'draft',
          albumFolder: 'trip',
          createdAt: DateTime.utc(2026),
          assetCount: 2,
        ),
        items: const [
          UploadItem(
            id: 'one',
            batchId: 'batch',
            targetName: 'stage-000000.jpg',
            caption: 'Sunset',
          ),
          UploadItem(
            id: 'two',
            batchId: 'batch',
            targetName: 'stage-000001.mp4',
            isVideo: true,
          ),
        ],
      ),
    );
    await tester.pumpWidget(sheet(queue));
    expect(find.text('Sunset'), findsOneWidget);
    expect(find.text('Video'), findsOneWidget);
    expect(find.text('0 of 2'), findsNothing);
    await tester.tap(find.text('Stop and edit draft'));
    expect(queue.cancelled, 'batch');
    expect(find.textContaining('stage-'), findsNothing);
  });
}

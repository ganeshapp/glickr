import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:glickr/core/utils/album_captions.dart';

void main() {
  group('parsing', () {
    test('reads the bare-string form a human would type', () {
      final captions = AlbumCaptions.parse('trip', '''
{
  "version": 1,
  "album": "trip",
  "pad": 4,
  "next": 3,
  "items": {
    "0001.jpg": "6am start, still dark",
    "0002.jpg": "Puncture #1"
  }
}
''');
      expect(captions.captionFor('0001.jpg'), '6am start, still dark');
      expect(captions.captionFor('0002.jpg'), 'Puncture #1');
      expect(captions.next, 3);
      expect(captions.pad, 4);
    });

    test('reads the object form and its caption key', () {
      final captions = AlbumCaptions.parse(
        'trip',
        '{"items":{"0001.jpg":{"caption":"Summit","taken":"2019-03-02"}}}',
      );
      expect(captions.captionFor('0001.jpg'), 'Summit');
    });

    test('returns empty rather than throwing on mangled JSON', () {
      // Losing captions to a bad hand-edit is acceptable; losing the ability
      // to open the album is not.
      expect(AlbumCaptions.parse('trip', '{not json').items, isEmpty);
      expect(AlbumCaptions.parse('trip', '').items, isEmpty);
      expect(AlbumCaptions.parse('trip', null).items, isEmpty);
      expect(AlbumCaptions.parse('trip', '[]').items, isEmpty);
    });

    test('ignores entries whose value is neither a string nor an object', () {
      final captions = AlbumCaptions.parse(
        'trip',
        '{"items":{"a.jpg":42,"b.jpg":"ok"}}',
      );
      expect(captions.items.containsKey('a.jpg'), isFalse);
      expect(captions.captionFor('b.jpg'), 'ok');
    });
  });

  group('optional layout', () {
    const names = ['0003.jpg', '0001.jpg', '0002.mp4', '0004.png'];

    test('legacy albums sort by filename and use the first photo', () {
      final metadata = AlbumCaptions.empty('trip');
      expect(metadata.displayOrder(names), [
        '0001.jpg',
        '0002.mp4',
        '0003.jpg',
        '0004.png',
      ]);
      expect(metadata.coverFor(names), '0001.jpg');
      expect(jsonDecode(metadata.encode()), isNot(contains('order')));
      expect(jsonDecode(metadata.encode()), isNot(contains('cover')));
    });

    test(
      'unlisted files append in sorted order, ignoring stale or repeated names',
      () {
        final metadata = AlbumCaptions.parse(
          'trip',
          '{"order":["0002.mp4","0003.jpg",4,"gone.jpg","0002.mp4"],"cover":"0001.jpg"}',
        );
        expect(metadata.displayOrder(names), [
          '0002.mp4',
          '0003.jpg',
          '0001.jpg',
          '0004.png',
        ]);
        expect(metadata.coverFor(names), '0001.jpg');
        final copy = AlbumCaptions.parse(
          'trip',
          metadata.withCaption('0003.jpg', 'Sunrise').encode(),
        );
        expect(copy.cover, '0001.jpg');
        expect(copy.order, ['0002.mp4', '0003.jpg', 'gone.jpg']);
        expect(copy.extras, isEmpty);
      },
    );

    test(
      'a missing or non-image cover falls back to the first ordered photo',
      () {
        for (final cover in ['0002.mp4', 'gone.jpg', 42, false, null]) {
          final metadata = AlbumCaptions.parse(
            'trip',
            jsonEncode({
              'order': ['0002.mp4', '0003.jpg'],
              'cover': cover,
            }),
          );
          expect(metadata.coverFor(names), '0003.jpg');
          expect(metadata.coverFor(['0002.mp4']), isNull);
        }
        final malformed = AlbumCaptions.parse(
          'trip',
          '{"order":42,"summary":"Trip"}',
        );
        expect(malformed.summary, 'Trip');
        expect(malformed.coverFor(names), '0001.jpg');
      },
    );

    test(
      'deleting a cover clears references and retains the rest of the order',
      () {
        final layout = AlbumCaptions.empty('trip')
            .withOrder(names)
            .withCover('0004.png')
            .withCaption('0004.png', 'Old cover')
            .withoutFiles(['0004.png']);
        expect(layout.order, names.take(3));
        expect(layout.cover, isNull);
        expect(layout.items, isEmpty);
        expect(layout.coverFor(names.take(3)), '0003.jpg');
        expect(jsonDecode(layout.encode()), isNot(contains('cover')));
      },
    );
  });

  group('encoding', () {
    test('emits exactly one line per item', () {
      // This is the property git's line-based merge depends on: two devices
      // captioning different photos must not conflict.
      final captions = AlbumCaptions.parse(
        'trip',
        '{"items":{"0002.jpg":{"caption":"b","taken":"x"},"0001.jpg":"a"}}',
      );
      final lines = captions.encode().split('\n');
      final itemLines = lines.where((l) => l.startsWith('    "')).toList();
      expect(itemLines.length, 2);
      for (final line in itemLines) {
        expect(line.contains('\n'), isFalse);
      }
    });

    test('round-trips through a JSON parser', () {
      final captions = AlbumCaptions.empty(
        'trip',
      ).withCaption('0001.jpg', 'hello').withNext(9);
      final decoded = jsonDecode(captions.encode()) as Map<String, dynamic>;
      expect(decoded['album'], 'trip');
      expect(decoded['next'], 9);
      expect((decoded['items'] as Map)['0001.jpg'], 'hello');
    });

    test('sorts keys, so two devices produce byte-identical files', () {
      final captions = AlbumCaptions.empty('trip')
          .withCaption('0003.jpg', 'c')
          .withCaption('0001.jpg', 'a')
          .withCaption('0002.jpg', 'b');
      final body = captions.encode();
      expect(body.indexOf('"0001.jpg"') < body.indexOf('"0002.jpg"'), isTrue);
      expect(body.indexOf('"0002.jpg"') < body.indexOf('"0003.jpg"'), isTrue);
    });

    test('preserves top-level keys a human added', () {
      // Someone adds "credits" by hand; the next app write must not eat it.
      final captions = AlbumCaptions.parse(
        'trip',
        '{"credits":"Photos by G","items":{"0001.jpg":"a"}}',
      );
      final decoded =
          jsonDecode(captions.withCaption('0002.jpg', 'b').encode()) as Map;
      expect(decoded['credits'], 'Photos by G');
    });

    test('preserves extra keys inside an object-form entry', () {
      final captions = AlbumCaptions.parse(
        'trip',
        '{"items":{"0001.jpg":{"caption":"old","taken":"2019-03-02"}}}',
      ).withCaption('0001.jpg', 'new');
      final entry =
          (jsonDecode(captions.encode()) as Map)['items']['0001.jpg'] as Map;
      expect(entry['caption'], 'new');
      expect(entry['taken'], '2019-03-02');
    });
  });

  group('summary', () {
    test('is owned: read, rewritten on its own line, not kept as an extra', () {
      final captions = AlbumCaptions.parse(
        'trip',
        '{"summary":" Ride to the coast ","items":{"0001.jpg":"a"}}',
      );
      expect(captions.summary, 'Ride to the coast');
      expect(captions.extras, isEmpty);

      final body = captions.withSummary('Coast ride').encode();
      expect(body, contains('\n  "summary": "Coast ride",\n'));
      expect((jsonDecode(body) as Map)['items'], {'0001.jpg': 'a'});
    });

    test('is not written when empty', () {
      final captions = AlbumCaptions.empty(
        'trip',
      ).withSummary('Ride').withCaption('0001.jpg', 'a').withSummary('  ');
      expect(jsonDecode(captions.encode()), isNot(contains('summary')));
    });

    test('of the wrong type is dropped without costing the captions', () {
      final captions = AlbumCaptions.parse(
        'trip',
        '{"summary":5,"items":{"0001.jpg":"a"}}',
      );
      expect(captions.summary, '');
      expect(captions.items, {'0001.jpg': 'a'});
    });

    test('on its own is enough to keep the file', () {
      expect(AlbumCaptions.empty('trip').withSummary('Ride').isEmpty, isFalse);
    });
  });

  group('caption mutation', () {
    test('clearing a bare-string caption removes the entry entirely', () {
      final captions = AlbumCaptions.empty(
        'trip',
      ).withCaption('0001.jpg', 'a').withCaption('0001.jpg', '');
      expect(captions.items.containsKey('0001.jpg'), isFalse);
    });

    test('clearing an object-form caption keeps its other data', () {
      final captions = AlbumCaptions.parse(
        'trip',
        '{"items":{"0001.jpg":{"caption":"a","taken":"x"}}}',
      ).withCaption('0001.jpg', null);
      expect(captions.captionFor('0001.jpg'), '');
      expect((captions.items['0001.jpg'] as Map)['taken'], 'x');
    });

    test('a whitespace-only caption counts as no caption', () {
      final captions = AlbumCaptions.empty(
        'trip',
      ).withCaption('0001.jpg', '   ');
      expect(captions.items, isEmpty);
    });

    test('trims stored captions', () {
      expect(
        AlbumCaptions.empty(
          'trip',
        ).withCaption('a.jpg', '  hi  ').captionFor('a.jpg'),
        'hi',
      );
    });
  });

  group('filename reuse defences', () {
    test('next is monotonic and a deletion never lowers it', () {
      // The core protection: a deleted 0003.jpg must never have its number
      // handed to a later upload, or the new photo inherits a dead caption.
      var captions = AlbumCaptions.empty('trip').withNext(10);
      expect(captions.next, 10);

      captions = captions.withoutFiles({'0003.jpg'});
      expect(captions.next, 10);

      captions = captions.withNext(4);
      expect(captions.next, 10, reason: 'withNext must never lower the mark');
    });

    test('withoutFiles drops the captions of removed files', () {
      final captions = AlbumCaptions.empty('trip')
          .withCaption('0001.jpg', 'a')
          .withCaption('0002.jpg', 'b')
          .withoutFiles({'0001.jpg'});
      expect(captions.items.keys, ['0002.jpg']);
    });

    test('withoutOrphans clears entries whose file no longer exists', () {
      // The backstop for a file deleted through github.com, where glickr never
      // saw the removal.
      final captions = AlbumCaptions.empty('trip')
          .withCaption('0001.jpg', 'a')
          .withCaption('0009.jpg', 'ghost')
          .withoutOrphans({'0001.jpg'});
      expect(captions.items.keys, ['0001.jpg']);
    });

    test('writing to a filename clobbers any stale entry under that key', () {
      final captions = AlbumCaptions.empty('trip')
          .withCaption('0003.jpg', 'the old photo')
          .withCaption('0003.jpg', 'the new one');
      expect(captions.captionFor('0003.jpg'), 'the new one');
    });
  });

  group('renaming', () {
    test('keeps the caption when a file is renamed', () {
      final captions = AlbumCaptions.empty(
        'trip',
      ).withCaption('0004.jpg', 'the good one').renamed('0004.jpg', '0.jpg');
      expect(captions.captionFor('0.jpg'), 'the good one');
      expect(captions.items.containsKey('0004.jpg'), isFalse);
    });

    test('is a no-op for a name that has no entry', () {
      final captions = AlbumCaptions.empty(
        'trip',
      ).withCaption('a.jpg', 'x').renamed('missing.jpg', 'b.jpg');
      expect(captions.items.keys, ['a.jpg']);
    });
  });

  test('isEmpty is true only when there is genuinely nothing to store', () {
    expect(AlbumCaptions.empty('trip').isEmpty, isTrue);
    expect(
      AlbumCaptions.empty('trip').withCaption('a.jpg', 'x').isEmpty,
      isFalse,
    );
    expect(AlbumCaptions.empty('trip').withNext(5).isEmpty, isFalse);
  });
}

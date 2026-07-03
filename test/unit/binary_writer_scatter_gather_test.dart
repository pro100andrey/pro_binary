import 'dart:typed_data';

import 'package:pro_binary/pro_binary.dart';
import 'package:test/test.dart';

Uint8List _concat(List<Uint8List> chunks) {
  final b = BytesBuilder();
  for (final c in chunks) {
    b.add(c);
  }

  return b.toBytes();
}

void main() {
  group('writeView / takeChunks — zero copy', () {
    test('borrowed payload appears by identity, header is sealed', () {
      final payload = Uint8List.fromList([1, 2, 3, 4, 5]);
      final w = BinaryWriter()
        ..writeUint32(0xAABBCCDD)
        ..writeView(payload);

      final chunks = w.takeChunks();

      expect(chunks.length, equals(2));
      expect(chunks[0], equals([0xAA, 0xBB, 0xCC, 0xDD]));
      expect(identical(chunks[1], payload), isTrue, reason: 'no payload copy');
    });

    test('concatenation equals a fully-copying writer', () {
      final payload = Uint8List.fromList([10, 20, 30]);

      final scatter = BinaryWriter()
        ..writeUint32(0xAABBCCDD)
        ..writeView(payload);
      final gathered = _concat(scatter.takeChunks());

      final copying =
          (BinaryWriter()
                ..writeUint32(0xAABBCCDD)
                ..writeBytes(payload))
              .takeBytes();

      expect(gathered, equals(copying));
    });

    test('interleaved multi-frame preserves segment order', () {
      final payload = Uint8List.fromList([0x99, 0x98, 0x97]);
      final w = BinaryWriter()
        // frame 1: scalar only
        ..writeUint8(1)
        ..writeUint8(2)
        // frame 2: header + borrowed payload
        ..writeUint8(3)
        ..writeView(payload)
        // frame 3: scalar only
        ..writeUint8(4);

      final chunks = w.takeChunks();

      expect(_concat(chunks), equals([1, 2, 3, 0x99, 0x98, 0x97, 4]));
      // the payload segment is still the borrowed instance
      expect(chunks.any((c) => identical(c, payload)), isTrue);
    });

    test('two consecutive views produce two borrowed segments, no empties', () {
      final a = Uint8List.fromList([1, 1]);
      final b = Uint8List.fromList([2, 2]);
      final chunks =
          (BinaryWriter()
                ..writeView(a)
                ..writeView(b))
              .takeChunks();

      expect(chunks.length, equals(2));
      expect(identical(chunks[0], a), isTrue);
      expect(identical(chunks[1], b), isTrue);
    });

    test('empty view adds no segment', () {
      final chunks =
          (BinaryWriter()
                ..writeUint8(0x7F)
                ..writeView(Uint8List(0)))
              .takeChunks();

      expect(chunks.length, equals(1));
      expect(chunks[0], equals([0x7F]));
    });

    test('empty view is a no-op: writer stays on the zero-copy path', () {
      // A no-op writeView must not flip toBytes()/takeBytes() into copy mode.
      final w = BinaryWriter()
        ..writeView(Uint8List(0))
        ..writeUint32(0x01020304);

      // Still contiguous: a single chunk, and toBytes() is a live view.
      final view = w.toBytes();
      w.setUint8(0, 0xFF); // mutate through the writer
      expect(view[0], equals(0xFF), reason: 'toBytes should be a live view');

      final chunks = w.takeChunks();
      expect(chunks.length, equals(1));
      expect(chunks[0], equals([0xFF, 0x02, 0x03, 0x04]));
    });

    test('empty view before pending scalars still seals nothing', () {
      final payload = Uint8List.fromList([1, 2]);
      final chunks =
          (BinaryWriter()
                ..writeUint8(0xAA)
                ..writeView(Uint8List(0)) // no-op
                ..writeView(payload))
              .takeChunks();

      // Header sealed once, payload borrowed once — no empty segment between.
      expect(chunks.length, equals(2));
      expect(chunks[0], equals([0xAA]));
      expect(identical(chunks[1], payload), isTrue);
    });

    test('view with no pending scalars appends without an empty prefix', () {
      final payload = Uint8List.fromList([5, 6, 7]);
      final chunks = (BinaryWriter()..writeView(payload)).takeChunks();

      expect(chunks.length, equals(1));
      expect(identical(chunks[0], payload), isTrue);
    });
  });

  group('contiguous fast path is unchanged', () {
    test('takeChunks without writeView returns a single chunk', () {
      final w = BinaryWriter()..writeUint32(0x01020304);
      final chunks = w.takeChunks();

      expect(chunks.length, equals(1));
      expect(chunks[0], equals([1, 2, 3, 4]));
      expect(w.bytesWritten, equals(0), reason: 'writer was reset');
    });

    test('takeChunks on an empty writer returns an empty list', () {
      expect(BinaryWriter().takeChunks(), isEmpty);
    });

    test('takeChunks result is growable on every path (incl. empty)', () {
      // The empty path must not return an unmodifiable const [] while the
      // non-empty paths return growable lists — that would be an
      // input-dependent crash for a caller that appends.
      final empty = BinaryWriter().takeChunks();
      expect(() => empty.add(Uint8List(0)), returnsNormally);

      final nonEmpty = (BinaryWriter()..writeUint8(1)).takeChunks();
      expect(() => nonEmpty.add(Uint8List(0)), returnsNormally);
    });
  });

  group('writeTo streams segments in order', () {
    test('sink receives header then borrowed payload', () {
      final payload = Uint8List.fromList([0xAA, 0xBB]);
      final builder = BytesBuilder();

      (BinaryWriter()
            ..writeUint8(0x01)
            ..writeView(payload))
          .writeTo(builder.add);

      expect(builder.toBytes(), equals([0x01, 0xAA, 0xBB]));
    });
  });

  group('takeBytes / toBytes after writeView (constraint #3)', () {
    test('takeBytes flattens to the contiguous byte stream and resets', () {
      final payload = Uint8List.fromList([0xEE, 0xEF]);
      final w = BinaryWriter()
        ..writeUint16(0x0102)
        ..writeView(payload)
        ..writeUint8(0x03);

      expect(w.takeBytes(), equals([0x01, 0x02, 0xEE, 0xEF, 0x03]));
      expect(w.bytesWritten, equals(0));
      // reset back to contiguous mode
      expect((w..writeUint8(0x42)).takeChunks().length, equals(1));
    });

    test('toBytes returns a flattened snapshot without resetting', () {
      final payload = Uint8List.fromList([7, 8]);
      final w = BinaryWriter()
        ..writeUint8(1)
        ..writeView(payload)
        ..writeUint8(2);

      expect(w.toBytes(), equals([1, 7, 8, 2]));
      expect(w.pendingLength, equals(4), reason: 'not reset');
    });
  });

  group('pendingLength', () {
    test('sums sealed segments and the current tail', () {
      final w = BinaryWriter()
        ..writeUint16(0x0102)
        ..writeView(Uint8List.fromList([1, 2, 3]));
      expect(w.pendingLength, equals(5));

      w.writeUint8(9);
      expect(w.pendingLength, equals(6));
    });

    test('equals bytesWritten on the contiguous path', () {
      final w = BinaryWriter()..writeUint32(0x01020304);
      expect(w.pendingLength, equals(w.bytesWritten));
    });
  });

  group('pooling clears segments (constraint #2)', () {
    test('a reused writer emits no stale segment and segments == null', () {
      final pool = BinaryWriterPool(
        maxPoolSize: 4,
        initialBufferSize: 64,
        maxReusableCapacity: 1024,
      );

      final payload = Uint8List.fromList([9, 9, 9]);
      final w = pool.acquireInstance()
        ..writeUint8(0x01)
        ..writeView(payload);
      pool.releaseInstance(w);

      // Re-acquire (reuses the released state) and write a fresh message.
      final w2 = pool.acquireInstance()..writeUint8(0x42);

      // No stale header/payload segment survived the release.
      expect(w2.takeBytes(), equals([0x42]));
      // And it is back on the contiguous path (single chunk).
      expect((w2..writeUint8(0x43)).takeChunks().length, equals(1));
    });

    test('reset() clears segments', () {
      final payload = Uint8List.fromList([1, 2, 3]);
      final w = BinaryWriter()
        ..writeUint8(0x01)
        ..writeView(payload)
        ..reset()
        ..writeUint8(0x55);

      final chunks = w.takeChunks();
      expect(chunks.length, equals(1));
      expect(chunks[0], equals([0x55]));
    });
  });
}

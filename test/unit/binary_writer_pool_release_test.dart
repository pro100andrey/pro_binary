import 'dart:typed_data';

import 'package:pro_binary/pro_binary.dart';
import 'package:test/test.dart';

void main() {
  group('A released writer', () {
    setUp(BinaryWriterPool.clear);
    tearDown(() {
      BinaryWriterPool.configure();
      BinaryWriterPool.clear();
    });

    test('cannot write into the buffer it gave back', () {
      final stale = BinaryWriterPool.acquire()..writeUint8(1);
      BinaryWriterPool.release(stale);

      final current = BinaryWriterPool.acquire()..writeUint8(2);
      expect(BinaryWriterPool.stats.acquireHit, 1, reason: 'buffer is reused');

      final writes = <void Function()>[
        () => stale.writeUint8(9),
        () => stale.writeInt8(9),
        () => stale.writeUint16(9),
        () => stale.writeUint24(9),
        () => stale.writeUint32(9),
        () => stale.writeUint64(9),
        () => stale.writeFloat32(9),
        () => stale.writeFloat64(9),
        () => stale.writeVarUint(9),
        () => stale.writeVarUint(900),
        () => stale.writeBytes([9]),
        () => stale.writeString('9'),
        () => stale.writeVarString('9'),
        () => stale.writeView(Uint8List(1)),
        () => stale.reserve(1),
        stale.takeBytes,
        stale.toBytes,
        stale.takeChunks,
      ];
      for (final (i, write) in writes.indexed) {
        expect(write, throwsStateError, reason: 'operation $i');
      }
      expect(() => stale.setUint8(0, 9), throwsRangeError);

      expect(current.takeBytes(copy: true), [2]);
    });

    test('can be released again without affecting the new owner', () {
      final stale = BinaryWriterPool.acquire()..writeUint8(1);
      BinaryWriterPool.release(stale);

      final a = BinaryWriterPool.acquire()..writeUint8(2);
      BinaryWriterPool.release(stale);
      final b = BinaryWriterPool.acquire()..writeUint8(3);

      expect(a.takeBytes(copy: true), [2]);
      expect(b.takeBytes(copy: true), [3]);
    });

    test('is unusable even if the pool did not keep its buffer', () {
      BinaryWriterPool.configure(
        initialBufferSize: 64,
        maxReusableCapacity: 64,
      );
      final large = BinaryWriterPool.acquire(1024);
      BinaryWriterPool.release(large);

      expect(BinaryWriterPool.stats.discardedLargeBuffers, 1);
      expect(() => large.writeUint8(1), throwsStateError);
    });
  });
}

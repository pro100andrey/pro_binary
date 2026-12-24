import 'dart:typed_data';

import 'package:pro_binary/pro_binary.dart';
import 'package:test/test.dart';

void main() {
  /// Expects [tagged] to produce the same bytes as a tag byte and [plain].
  void expectSame(
    void Function(BinaryWriter w) tagged,
    void Function(BinaryWriter w) plain, {
    String? reason,
  }) {
    // Starting at every offset makes the buffer grow in the middle of a write.
    for (var prefix = 48; prefix <= 64; prefix++) {
      final a = BinaryWriter(initialBufferSize: 64)
        ..writeBytes(Uint8List(prefix));
      final b = BinaryWriter(initialBufferSize: 64)
        ..writeBytes(Uint8List(prefix))
        ..writeUint8(0xAB);
      tagged(a);
      plain(b);
      expect(a.takeBytes(), b.takeBytes(), reason: '$reason after $prefix');
    }
  }

  group('BinaryWriterTagged', () {
    test('writes the tag followed by the value', () {
      for (final v in [0, 1, 200, 255]) {
        expectSame((w) => w.writeTaggedUint8(0xAB, v), (w) => w.writeUint8(v));
      }
      for (final v in [-128, -1, 0, 127]) {
        expectSame((w) => w.writeTaggedInt8(0xAB, v), (w) => w.writeInt8(v));
      }

      for (final e in [Endian.big, Endian.little]) {
        for (final v in [0, 258, 65535]) {
          expectSame(
            (w) => w.writeTaggedUint16(0xAB, v, e),
            (w) => w.writeUint16(v, e),
          );
        }
        for (final v in [-32768, -2, 32767]) {
          expectSame(
            (w) => w.writeTaggedInt16(0xAB, v, e),
            (w) => w.writeInt16(v, e),
          );
        }
        for (final v in [0, 0x01020304, 0xFFFFFFFF]) {
          expectSame(
            (w) => w.writeTaggedUint32(0xAB, v, e),
            (w) => w.writeUint32(v, e),
          );
          expectSame(
            (w) => w.writeTaggedUint64(0xAB, v * 1000, e),
            (w) => w.writeUint64(v * 1000, e),
          );
        }
        for (final v in [-2147483648, -2, 2147483647]) {
          expectSame(
            (w) => w.writeTaggedInt32(0xAB, v, e),
            (w) => w.writeInt32(v, e),
          );
          expectSame(
            (w) => w.writeTaggedInt64(0xAB, v * 1000, e),
            (w) => w.writeInt64(v * 1000, e),
          );
        }
        for (final v in [0.0, -1.5, double.infinity]) {
          expectSame(
            (w) => w.writeTaggedFloat32(0xAB, v, e),
            (w) => w.writeFloat32(v, e),
          );
          expectSame(
            (w) => w.writeTaggedFloat64(0xAB, v, e),
            (w) => w.writeFloat64(v, e),
          );
        }
      }
    });

    test('checks the tag and the value, writing nothing on failure', () {
      final w = BinaryWriter();
      for (final write in <void Function()>[
        () => w.writeTaggedUint8(256, 0),
        () => w.writeTaggedUint8(-1, 0),
        () => w.writeTaggedUint8(0, 256),
        () => w.writeTaggedInt8(0, 128),
        () => w.writeTaggedUint16(0, 65536),
        () => w.writeTaggedInt16(0, -32769),
        () => w.writeTaggedUint32(0, -1),
        () => w.writeTaggedInt32(0, 2147483648),
        () => w.writeTaggedUint64(0, -1),
        () => w.writeTaggedFloat64(256, 0),
      ]) {
        expect(write, throwsRangeError);
      }
      expect(w.bytesWritten, 0);
    });
  });

  group('insertGap', () {
    test('moves the following bytes right', () {
      final w = BinaryWriter()
        ..writeBytes([1, 2, 3, 4])
        ..insertGap(1, 2);
      expect(w.bytesWritten, 6);
      w
        ..setUint8(1, 8)
        ..setUint8(2, 9);
      expect(w.takeBytes(), [1, 8, 9, 2, 3, 4]);
    });

    test('grows the buffer and accepts the edges', () {
      final body = List.generate(64, (i) => i);
      final w = BinaryWriter(initialBufferSize: 64)
        ..writeBytes(body)
        ..insertGap(0, 1)
        ..setUint8(0, 99)
        ..insertGap(65, 1)
        ..setUint8(65, 77)
        ..insertGap(10, 0);
      expect(w.takeBytes(), [99, ...body, 77]);
    });

    test('rejects invalid arguments', () {
      final w = BinaryWriter()..writeUint8(1);
      expect(() => w.insertGap(2, 1), throwsRangeError);
      expect(() => w.insertGap(-1, 1), throwsRangeError);
      expect(() => w.insertGap(0, -1), throwsRangeError);
    });
  });

  group('shiftBytes', () {
    test('moves blocks of every size around the short-copy limit', () {
      for (var size = 1; size <= 20; size++) {
        final body = List.generate(size, (i) => i + 1);
        final w = BinaryWriter()
          ..reserve(5)
          ..writeBytes(body);
        w.shiftBytes(5, w.bytesWritten, 2);
        expect(w.takeBytes().sublist(2), body, reason: 'size $size');
      }
    });
  });

  group('readString', () {
    test('decodes the same text at every length and position', () {
      for (final char in ['a', 'я', '世', '🚀']) {
        for (final count in [1, 2, 31, 32, 33, 63, 64, 65, 200]) {
          for (final text in [char * count, '${'a' * count}$char']) {
            final w = BinaryWriter()
              ..writeUint8(0xFF)
              ..writeString(text);
            final end = w.bytesWritten;
            w.writeUint8(0xFF);

            // Read through a view so that the buffer offset is not zero.
            final view = Uint8List.sublistView(w.takeBytes(), 1);
            final r = BinaryReader(view);
            expect(r.readString(end - 1), text);
            expect(r.readUint8(), 0xFF);
          }
        }
      }
    });

    test('reports malformed input unless allowed', () {
      final bytes = Uint8List.fromList([0x61, 0xFF, 0x62]);
      expect(() => BinaryReader(bytes).readString(3), throwsFormatException);
      expect(
        BinaryReader(bytes).readString(3, allowMalformed: true),
        'a\uFFFDb',
      );
    });
  });
}

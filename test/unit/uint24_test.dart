import 'dart:typed_data';

import 'package:pro_binary/pro_binary.dart';
import 'package:test/test.dart';

void main() {
  const boundaries = <int>[
    0,
    1,
    0xFF,
    0x100,
    0xFFFF,
    0x10000,
    0x123456,
    0xFFFFFF,
  ];

  group('Uint24 round-trip (BinaryWriter -> BinaryReader)', () {
    test('big-endian sweep', () {
      for (final v in boundaries) {
        final bytes = (BinaryWriter()..writeUint24(v)).takeBytes();
        expect(bytes.length, equals(3), reason: 'v=$v');
        expect(BinaryReader(bytes).readUint24(), equals(v), reason: 'v=$v');
      }
    });

    test('little-endian sweep', () {
      for (final v in boundaries) {
        final bytes = (BinaryWriter()..writeUint24(v, Endian.little))
            .takeBytes();
        expect(bytes.length, equals(3), reason: 'v=$v');
        expect(
          BinaryReader(bytes).readUint24(Endian.little),
          equals(v),
          reason: 'v=$v',
        );
      }
    });

    test('interleaves with other widths', () {
      final bytes =
          (BinaryWriter()
                ..writeUint8(0xAB)
                ..writeUint24(0x123456)
                ..writeUint32(0xDEADBEEF))
              .takeBytes();

      final reader = BinaryReader(bytes);
      expect(reader.readUint8(), equals(0xAB));
      expect(reader.readUint24(), equals(0x123456));
      expect(reader.readUint32(), equals(0xDEADBEEF));
      expect(reader.availableBytes, equals(0));
    });
  });

  group('Uint24 byte order', () {
    test('big-endian emits [hi, mid, lo]', () {
      final bytes = (BinaryWriter()..writeUint24(0x123456)).takeBytes();
      expect(bytes, equals([0x12, 0x34, 0x56]));
    });

    test('little-endian emits [lo, mid, hi]', () {
      final bytes = (BinaryWriter()..writeUint24(0x123456, Endian.little))
          .takeBytes();
      expect(bytes, equals([0x56, 0x34, 0x12]));
    });
  });

  group('Uint24 range and bounds checks', () {
    test('writeUint24 rejects value > 0xFFFFFF', () {
      expect(
        () => BinaryWriter().writeUint24(0x1000000),
        throwsA(isA<RangeError>()),
      );
    });

    test('writeUint24 rejects negative value', () {
      expect(
        () => BinaryWriter().writeUint24(-1),
        throwsA(isA<RangeError>()),
      );
    });

    test('readUint24 throws on underflow (2-byte buffer)', () {
      final reader = BinaryReader(Uint8List.fromList([0x12, 0x34]));
      expect(reader.readUint24, throwsA(isA<RangeError>()));
    });
  });

  group('StreamBinaryReader.readUint24', () {
    test('reads within a single chunk', () {
      final reader = StreamBinaryReader()..addChunk([0x12, 0x34, 0x56]);
      expect(reader.readUint24(), equals(0x123456));
      expect(reader.availableBytes, equals(0));
    });

    test('little-endian within a single chunk', () {
      final reader = StreamBinaryReader()..addChunk([0x56, 0x34, 0x12]);
      expect(reader.readUint24(Endian.little), equals(0x123456));
    });

    test('cross-chunk split 1+2', () {
      final reader = StreamBinaryReader()
        ..addChunk([0x12])
        ..addChunk([0x34, 0x56]);
      expect(reader.readUint24(), equals(0x123456));
      expect(reader.availableBytes, equals(0));
    });

    test('cross-chunk split 2+1', () {
      final reader = StreamBinaryReader()
        ..addChunk([0x12, 0x34])
        ..addChunk([0x56]);
      expect(reader.readUint24(), equals(0x123456));
    });

    test('cross-chunk split 1+1+1', () {
      final reader = StreamBinaryReader()
        ..addChunk([0x12])
        ..addChunk([0x34])
        ..addChunk([0x56]);
      expect(reader.readUint24(), equals(0x123456));
    });

    test('cross-chunk little-endian split 1+1+1', () {
      final reader = StreamBinaryReader()
        ..addChunk([0x56])
        ..addChunk([0x34])
        ..addChunk([0x12]);
      expect(reader.readUint24(Endian.little), equals(0x123456));
    });

    test('throws NotEnoughDataException on underflow', () {
      final reader = StreamBinaryReader()..addChunk([0x12, 0x34]);
      expect(reader.readUint24, throwsA(isA<NotEnoughDataException>()));
    });

    test('rollback restores state when a chunk is incomplete', () {
      final reader = StreamBinaryReader()
        ..addChunk([0x12, 0x34])
        ..bookmark();
      try {
        reader.readUint24();
        fail('expected NotEnoughDataException');
      } on NotEnoughDataException {
        reader.rollback();
      }

      // More data arrives; the read now succeeds across the boundary.
      reader.addChunk([0x56]);
      expect(reader.readUint24(), equals(0x123456));
    });
  });
}

// Runs on every platform: `dart test` (VM), `dart test -p node` (dart2js) and
// `dart test -p node -c dart2wasm`. Keep every int literal within ±(2^53 - 1)
// so the file still compiles to JavaScript.
import 'dart:typed_data';

import 'package:pro_binary/pro_binary.dart';
import 'package:test/test.dart';

/// Whether `int` is a JavaScript number here.
const bool _isJs = identical(0, 0.0);

const _maxSafe = 9007199254740991;

void main() {
  const unsigned = {
    0: [0, 0, 0, 0, 0, 0, 0, 0],
    1: [0, 0, 0, 0, 0, 0, 0, 1],
    0xFFFFFFFF: [0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF],
    0x100000000: [0, 0, 0, 1, 0, 0, 0, 0],
    1798122218924: [0x00, 0x00, 0x01, 0xA2, 0xA8, 0x6F, 0xA5, 0xAC],
    _maxSafe: [0, 0x1F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF],
  };

  const signed = {
    -1: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF],
    -0x80000001: [0xFF, 0xFF, 0xFF, 0xFF, 0x7F, 0xFF, 0xFF, 0xFF],
    -0x100000000: [0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0],
    -_maxSafe: [0xFF, 0xE0, 0, 0, 0, 0, 0, 1],
  };

  group('64-bit integers on every platform', () {
    for (final MapEntry(key: value, value: bytes) in unsigned.entries) {
      test('uint64 $value', () {
        final big = (BinaryWriter()..writeUint64(value)).takeBytes();
        final little = (BinaryWriter()..writeUint64(value, Endian.little))
            .takeBytes();

        expect(big, bytes);
        expect(little, bytes.reversed);
        expect(BinaryReader(big).readUint64(), value);
        expect(BinaryReader(little).readUint64(Endian.little), value);
      });
    }

    for (final MapEntry(key: value, value: bytes) in {
      ...unsigned,
      ...signed,
    }.entries) {
      test('int64 $value', () {
        final big = (BinaryWriter()..writeInt64(value)).takeBytes();
        final little = (BinaryWriter()..writeInt64(value, Endian.little))
            .takeBytes();

        expect(big, bytes);
        expect(little, bytes.reversed);
        expect(BinaryReader(big).readInt64(), value);
        expect(BinaryReader(little).readInt64(Endian.little), value);
      });
    }

    test('random access get/set', () {
      final w = BinaryWriter()
        ..reserve(16)
        ..setUint64(0, 1798122218924)
        ..setInt64(8, -1099511627776);

      expect(w.getUint64(0), 1798122218924);
      expect(w.getInt64(8), -1099511627776);

      final r = BinaryReader(w.takeBytes());
      expect(r.getUint64(0), 1798122218924);
      expect(r.getInt64(8), -1099511627776);
    });

    test('StreamBinaryReader reads within and across chunks', () {
      final bytes =
          (BinaryWriter()
                ..writeUint64(1798122218924)
                ..writeInt64(-1099511627776))
              .takeBytes();

      for (var cut = 0; cut <= bytes.length; cut++) {
        final r = StreamBinaryReader()
          ..addChunk(bytes.sublist(0, cut))
          ..addChunk(bytes.sublist(cut));

        expect(r.readUint64(), 1798122218924, reason: 'cut at $cut');
        expect(r.readInt64(), -1099511627776, reason: 'cut at $cut');
      }
    });
  });

  group('values a JavaScript number cannot hold', () {
    // 2^53 is the first integer whose neighbour is not representable.
    final tooBig = Uint8List.fromList([0, 0x20, 0, 0, 0, 0, 0, 0]);
    final tooSmall = Uint8List.fromList([0xFF, 0xE0, 0, 0, 0, 0, 0, 0]);

    test('throw instead of being rounded', () {
      for (final read in [
        () => BinaryReader(tooBig).readUint64(),
        () => BinaryReader(tooBig).readInt64(),
        () => BinaryReader(tooSmall).readUint64(),
        () => BinaryReader(tooSmall).readInt64(),
      ]) {
        expect(read, throwsUnsupportedError);
      }
    }, skip: _isJs ? false : 'int is 64-bit here');

    test('are read exactly where int is 64-bit', () {
      expect(BinaryReader(tooBig).readUint64(), _maxSafe + 1);
      expect(BinaryReader(tooSmall).readInt64(), -_maxSafe - 1);
    }, skip: _isJs ? 'int is a double here' : false);
  });
}

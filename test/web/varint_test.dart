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
  const signed = {
    0: [0],
    -1: [1],
    1: [2],
    -5: [9],
    63: [126],
    -64: [127],
    64: [0x80, 1],
    -65: [0x81, 1],
    -1000000: [0xFF, 0x88, 0x7A],
    0x3FFFFFFF: [0xFE, 0xFF, 0xFF, 0xFF, 0x07],
    0x7FFFFFFF: [0xFE, 0xFF, 0xFF, 0xFF, 0x0F],
    -0x80000000: [0xFF, 0xFF, 0xFF, 0xFF, 0x0F],
    0x80000000: [0x80, 0x80, 0x80, 0x80, 0x10],
    -0x80000001: [0x81, 0x80, 0x80, 0x80, 0x10],
    0x100000000: [0x80, 0x80, 0x80, 0x80, 0x20],
    1798122218924: [0xD8, 0x96, 0xFD, 0x86, 0xD5, 0x68],
    _maxSafe: [0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x1F],
    -_maxSafe: [0xFD, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x1F],
  };

  const unsigned = {
    0: [0],
    127: [127],
    128: [0x80, 1],
    0x0FFFFFFF: [0xFF, 0xFF, 0xFF, 0x7F],
    0x10000000: [0x80, 0x80, 0x80, 0x80, 1],
    0xFFFFFFFF: [0xFF, 0xFF, 0xFF, 0xFF, 0x0F],
    0x100000000: [0x80, 0x80, 0x80, 0x80, 0x10],
    1798122218924: [0xAC, 0xCB, 0xBE, 0xC3, 0xAA, 0x34],
    _maxSafe: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F],
    // Negative values take the two's complement form.
    -1: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 1],
    -5: [0xFB, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 1],
  };

  group('VarInt on every platform', () {
    void check(
      Map<int, List<int>> values,
      void Function(BinaryWriter, int) write,
      int Function(BinaryReader) read,
      int Function(StreamBinaryReader) readStream,
    ) {
      for (final MapEntry(key: value, value: bytes) in values.entries) {
        test('$value', () {
          final w = BinaryWriter()..writeUint8(0xAA);
          write(w, value);
          w.writeUint8(0x55);
          final data = w.takeBytes();
          expect(data, [0xAA, ...bytes, 0x55]);

          final r = BinaryReader(data)..skip(1);
          expect(read(r), value);
          expect(r.readUint8(), 0x55);

          for (var cut = 0; cut <= data.length; cut++) {
            final s = StreamBinaryReader()
              ..addChunk(data.sublist(0, cut))
              ..addChunk(data.sublist(cut))
              ..skip(1);
            expect(readStream(s), value, reason: 'cut at $cut');
            expect(s.readUint8(), 0x55, reason: 'cut at $cut');
          }
        });
      }
    }

    group('signed', () {
      check(
        signed,
        (w, v) => w.writeVarInt(v),
        (r) => r.readVarInt(),
        (r) => r.readVarInt(),
      );
    });

    group('unsigned', () {
      check(
        unsigned,
        (w, v) => w.writeVarUint(v),
        (r) => r.readVarUint(),
        (r) => r.readVarUint(),
      );
    });

    test('round-trips around every power of two', () {
      var power = 1;
      for (var bit = 0; bit < 53; bit++, power *= 2) {
        for (final v in [power - 1, power, -power, 1 - power]) {
          final w = BinaryWriter()
            ..writeVarInt(v)
            ..writeVarUint(v);
          final r = BinaryReader(w.takeBytes());
          expect(r.readVarInt(), v);
          expect(r.readVarUint(), v);
          expect(r.availableBytes, 0);
        }
      }
    });

    test('reports malformed and truncated input, keeping the position', () {
      final endless = Uint8List.fromList(List.filled(11, 0x80));
      final cut = Uint8List.fromList(List.filled(5, 0x80));

      for (final read in <int Function(BinaryReader)>[
        (r) => r.readVarInt(),
        (r) => r.readVarUint(),
      ]) {
        final r = BinaryReader(endless);
        expect(() => read(r), throwsFormatException);
        expect(r.offset, 0);
        expect(() => read(BinaryReader(cut)), throwsRangeError);
        expect(() => read(BinaryReader(Uint8List(0))), throwsRangeError);
      }

      expect(
        () => (StreamBinaryReader()..addChunk(cut)).readVarInt(),
        throwsA(isA<NotEnoughDataException>()),
      );
      expect(
        () => (StreamBinaryReader()..addChunk(endless)).readVarInt(),
        throwsFormatException,
      );
    });
  });

  group('VarInts a JavaScript number cannot hold', () {
    // 2^53, the first integer whose neighbour is not representable.
    final tooBig = Uint8List.fromList([...List.filled(7, 0x80), 0x20]);
    final tooSmall = Uint8List.fromList([0xFF, ...List.filled(6, 0xFF), 0x1F]);
    final tooBigUnsigned = Uint8List.fromList([...List.filled(7, 0x80), 0x10]);

    test('throw instead of being rounded', () {
      for (final read in [
        () => BinaryReader(tooBig).readVarInt(),
        () => BinaryReader(tooSmall).readVarInt(),
        () => BinaryReader(tooBigUnsigned).readVarUint(),
        () => (StreamBinaryReader()..addChunk(tooBig)).readVarInt(),
      ]) {
        expect(read, throwsUnsupportedError);
      }

      final w = BinaryWriter();
      expect(() => w.writeVarInt(_maxSafe + 1), throwsRangeError);
      expect(() => w.writeVarInt(-_maxSafe - 1), throwsRangeError);
      expect(() => w.writeVarUint(_maxSafe + 1), throwsRangeError);
      expect(w.bytesWritten, 0);
    }, skip: _isJs ? false : 'int is 64-bit here');

    test('are handled exactly where int is 64-bit', () {
      expect(BinaryReader(tooBig).readVarInt(), _maxSafe + 1);
      expect(BinaryReader(tooSmall).readVarInt(), -_maxSafe - 1);
      expect(BinaryReader(tooBigUnsigned).readVarUint(), _maxSafe + 1);
    }, skip: _isJs ? 'int is a double here' : false);
  });
}

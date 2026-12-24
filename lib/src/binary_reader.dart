import 'dart:convert';
import 'dart:typed_data';

import 'constants.dart';
import 'int64.dart' as int64;
import 'internal.dart';

/// A high-performance binary reader for decoding data from a byte buffer.
///
/// Provides methods for reading various data types including:
/// - Variable-length integers (VarInt, ZigZag)
/// - Fixed-width integers (8, 16, 32, 64-bit signed and unsigned)
/// - Floating-point numbers (32 and 64-bit)
/// - Byte arrays and strings
///
/// The reader maintains an internal offset that advances as data is read.
/// Use [seek] with position `0` to restart reading from the beginning.
///
/// Example:
/// ```dart
/// final bytes = Uint8List.fromList([0x00, 0x01, 0x02, 0x03]);
/// final reader = BinaryReader(bytes);
/// // Read various data types
/// final id = reader.readUint32();
/// final value = reader.readFloat64();
/// // Read length-prefixed string
/// final stringLength = reader.readVarUint();
/// final text = reader.readString(stringLength);
/// // Check remaining data
/// print('Bytes left: ${reader.availableBytes}');
/// ```
extension type BinaryReader._(_ReaderState _rs) {
  /// Creates a new [BinaryReader] from the given byte buffer.
  ///
  /// The reader will start at position 0 and can read up to `buffer.length`
  /// bytes.
  BinaryReader(Uint8List buffer) : this._(_ReaderState(buffer));

  /// Creates a new [BinaryReader] from the given byte list.
  ///
  /// The input list will be copied into a [Uint8List] buffer.
  /// This is useful when you have a [List<int>] instead of [Uint8List].
  ///
  /// Example:
  /// ```dart
  /// final bytes = <int>[0x01, 0x02, 0x03, 0x04];
  /// final reader = BinaryReader.fromList(bytes);
  /// final value = reader.readUint32();
  /// ```
  factory BinaryReader.fromList(List<int> buffer) =>
      BinaryReader(Uint8List.fromList(buffer));
}

/// Core properties, operators, and lifecycle methods for [BinaryReader].
///
/// Provides access to the reader's state ([offset],[length],[availableBytes]),
/// random-access operator (`[]`), byte reading ([call]), and buffer rebinding
/// ([rebind]).
///
/// Example:
/// ```dart
/// final reader = BinaryReader(Uint8List.fromList([0x00, 0x01, 0x02, 0x03]));
/// print(reader.offset);    // 0
/// print(reader[0]);        // 0x00
///
/// reader.readUint32();
/// print(reader.offset);    // 4
/// print(reader.availableBytes);  // 0
///
/// // Rebind to new buffer
/// reader.rebind(Uint8List.fromList([0xFF]));
/// print(reader.offset);    // 0
/// ```
extension BinaryReaderCore on BinaryReader {
  /// Returns the number of bytes remaining to be read.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int get availableBytes => _rs.length - _rs.offset;

  /// Returns the current read position in the buffer.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int get offset => _rs.offset;

  /// Returns the total length of the buffer in bytes.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int get length => _rs.length;

  /// Returns the byte at the specified absolute [index] in the buffer.
  ///
  /// This allows random access without affecting the current [offset].
  ///
  /// Example:
  /// ```dart
  /// final firstByte = reader[0];
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int operator [](int index) => _rs.list[index];

  /// Reads [length] bytes from the current position.
  ///
  /// This is a concise alias for [readBytes].
  ///
  /// Example:
  /// ```dart
  /// final data = reader(10); // Same as reader.readBytes(10)
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  Uint8List call(int length) => readBytes(length);

  /// Rebinds the reader to a new buffer without creating a new [BinaryReader].
  ///
  /// Resets the read position and replaces the internal buffer with [buffer].
  /// This is useful for streaming scenarios where you want to reuse a reader
  /// with new data without allocating a new [BinaryReader] or [_ReaderState].
  ///
  /// After rebinding, the reader starts at position 0 of the new buffer.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void rebind(Uint8List buffer) {
    _rs.rebind(buffer);
  }
}

/// Variable-length integer reading methods for [BinaryReader].
///
/// Provides methods for reading VarInt and ZigZag encoded integers.
///
/// **VarInt:** Uses 7 bits per byte for data, 1 bit as continuation flag.
/// Small values (0-127) fit in a single byte.
///
/// **ZigZag:** Decodes signed integers: 0→0, 1→-1, 2→1, 3→-2, etc.
/// Ensures small absolute values (positive and negative) decode efficiently.
///
/// Example:
/// ```dart
/// final a = reader.readVarUint();     // 1 byte for values 0-127
/// final b = reader.readVarInt();      // Signed with ZigZag
/// ```
extension BinaryReaderVarInt on BinaryReader {
  /// Reads an unsigned variable-length integer encoded using VarInt format.
  ///
  /// VarInt encoding uses the lower 7 bits of each byte for data and the
  /// highest bit as a continuation flag. This format is space-efficient
  /// for small unsigned numbers (1-5 bytes for typical 32-bit values).
  ///
  /// The algorithm:
  /// 1. Read a byte and extract the lower 7 bits
  /// 2. If the 8th bit is set, continue reading
  /// 3. Shift and combine all 7-bit chunks
  ///
  /// **Use this for:** Lengths, counts, sizes, unsigned IDs.
  ///
  /// For signed integers (especially with negative values), use [readVarInt]
  /// which uses ZigZag decoding for better compression of negative numbers.
  ///
  /// Example:
  /// ```dart
  /// final count = reader.readVarUint();        // Read array length
  /// for (var i = 0; i < count; i++) {
  ///   // Process array elements
  /// }
  /// ```
  ///
  /// Throws [FormatException] if the VarInt exceeds 10 bytes (malformed data).
  /// Throws [RangeError] if attempting to read past buffer end.
  /// When compiled to JavaScript, throws [UnsupportedError] if the value is
  /// outside ±(2^53 - 1).
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int readVarUint() {
    final list = _rs.list;
    final len = _rs.length;

    var offset = _rs.offset;
    if (offset >= len) {
      throw RangeError('VarInt out of bounds: offset=$offset length=$len');
    }

    // Fast path: single byte (0-127) — most common case
    var byte = list[offset++];
    if ((byte & 0x80) == 0) {
      _rs.offset = offset;

      return byte;
    }

    // Multi-byte VarInt (Optimized: unrolled first 3 bytes)
    var result = byte & 0x7f;

    // 2nd byte
    if (offset >= len) {
      throw RangeError('VarInt out of bounds (truncated)');
    }

    byte = list[offset++];
    result |= (byte & 0x7f) << 7;

    if ((byte & 0x80) == 0) {
      _rs.offset = offset;

      return result;
    }

    // 3rd byte
    if (offset >= len) {
      throw RangeError('VarInt out of bounds (truncated)');
    }

    byte = list[offset++];
    result |= (byte & 0x7f) << 14;

    if ((byte & 0x80) == 0) {
      _rs.offset = offset;

      return result;
    }

    // JavaScript shifts work on 32 bits and would cut the value off.
    if (int64.isJs) {
      return _readVarJs(zigZag: false);
    }

    // Fallback loop for remaining bytes (up to 10 total)
    var shift = 21;
    for (var i = 3; i < 10; i++) {
      if (offset >= len) {
        throw RangeError('VarInt out of bounds (truncated)');
      }

      byte = list[offset++];
      result |= (byte & 0x7f) << shift;

      if ((byte & 0x80) == 0) {
        _rs.offset = offset;

        return result;
      }

      shift += 7;
    }

    throw const FormatException('VarInt is too long (more than 10 bytes)');
  }

  /// Reads a signed variable-length integer using ZigZag decoding.
  ///
  /// ZigZag encoding maps signed integers to unsigned values such that
  /// small absolute values (both positive and negative) use fewer bytes:
  /// - 0 => 0, -1 => 1, 1 => 2, -2 => 3, 2 => 4, etc.
  ///
  /// First reads an unsigned VarInt, then applies ZigZag decoding.
  /// Decoding formula: (n >>> 1) ^ -(n & 1)
  /// This reverses the encoding: (n << 1) ^ (n >> 63)
  ///
  /// **Use this for:** Signed values, deltas, offsets, coordinates.
  ///
  /// Example:
  /// ```dart
  /// final delta = reader.readVarInt();  // Can be positive or negative
  /// final position = lastPosition + delta;
  /// ```
  ///
  /// When compiled to JavaScript, throws [UnsupportedError] if the value is
  /// outside ±(2^53 - 1).
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int readVarInt() {
    // XOR gives an unsigned 32-bit result in JavaScript, never a negative one.
    if (int64.isJs) {
      return _readVarJs(zigZag: true);
    }

    final v = readVarUint();
    // Decode: right shift by 1, XOR with sign-extended LSB
    return (v >>> 1) ^ -(v & 1);
  }

  /// Reads a VarInt of any size on JavaScript.
  int _readVarJs({required bool zigZag}) {
    final list = _rs.list;
    final len = _rs.length;
    final start = _rs.offset;

    var end = start;
    do {
      if (end - start == 10) {
        throw const FormatException('VarInt is too long (more than 10 bytes)');
      }
      if (end >= len) {
        throw RangeError('VarInt out of bounds: offset=$start length=$len');
      }
    } while ((list[end++] & 0x80) != 0);

    final value = int64.getVarInt(list, start, end, zigZag: zigZag);
    _rs.offset = end;

    return value;
  }
}

/// Fixed-width numeric reading methods for [BinaryReader].
///
/// Reads primitive types at their natural, fixed size. All multi-byte
/// integers use configurable endianness (defaults to big-endian).
///
/// **Type sizes:**
/// - `bool`: 1 byte (0 or 1)
/// - `Uint8`/`Int8`: 1 byte
/// - `Uint16`/`Int16`: 2 bytes
/// - `Uint32`/`Int32`: 4 bytes
/// - `Uint64`/`Int64`: 8 bytes
/// - `Float32`: 4 bytes (IEEE 754)
/// - `Float64`: 8 bytes (IEEE 754)
///
/// Example:
/// ```dart
/// final version = reader.readUint8();
/// final timestamp = reader.readUint32();
/// final value = reader.readFloat64(Endian.little);
/// ```
extension BinaryReaderNumeric on BinaryReader {
  /// Reads an 8-bit unsigned integer (0-255).
  ///
  /// Example:
  /// ```dart
  /// final version = reader.readUint8();  // Protocol version
  /// ```
  ///
  /// Throws [RangeError] if insufficient bytes are available.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int readUint8() {
    _checkBounds(1, 'Uint8');

    return _rs.data.getUint8(_rs.offset++);
  }

  /// Reads an 8-bit signed integer (-128 to 127).
  ///
  /// Example:
  /// ```dart
  /// final offset = reader.readInt8();  // Small delta value
  /// ```
  ///
  /// Throws [RangeError] if insufficient bytes are available.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int readInt8() {
    _checkBounds(1, 'Int8');

    return _rs.data.getInt8(_rs.offset++);
  }

  /// Reads a 16-bit unsigned integer (0-65535).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// final port = reader.readUint16();  // Network port number
  /// ```
  ///
  /// Throws [RangeError] if insufficient bytes are available.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int readUint16([Endian endian = .big]) {
    _checkBounds(2, 'Uint16');

    final value = _rs.data.getUint16(_rs.offset, endian);
    _rs.offset += 2;

    return value;
  }

  /// Reads a 16-bit signed integer (-32768 to 32767).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// final temperature = reader.readInt16();  // -100 to 100°C
  /// ```
  ///
  /// Throws [RangeError] if insufficient bytes are available.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int readInt16([Endian endian = .big]) {
    _checkBounds(2, 'Int16');

    final value = _rs.data.getInt16(_rs.offset, endian);
    _rs.offset += 2;

    return value;
  }

  /// Reads a 24-bit unsigned integer (0 to 16,777,215).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// [ByteData] has no native 24-bit accessor, so the value is composed from
  /// three bytes. This is web-safe (pure byte ops, no 64-bit path).
  ///
  /// Counterpart to `BinaryWriter.writeUint24`; used e.g. for the HTTP/2 frame
  /// header length (RFC 7540 §4.1).
  ///
  /// Example:
  /// ```dart
  /// final frameLength = reader.readUint24();
  /// ```
  ///
  /// Throws [RangeError] if insufficient bytes are available.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int readUint24([Endian endian = .big]) {
    _checkBounds(3, 'Uint24');

    final data = _rs.data;
    final o = _rs.offset;
    final b0 = data.getUint8(o);
    final b1 = data.getUint8(o + 1);
    final b2 = data.getUint8(o + 2);
    _rs.offset = o + 3;

    return endian == .big
        ? (b0 << 16) | (b1 << 8) | b2
        : b0 | (b1 << 8) | (b2 << 16);
  }

  /// Reads a 32-bit unsigned integer (0 to 4,294,967,295).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// final timestamp = reader.readUint32();  // Unix timestamp
  /// ```
  ///
  /// Throws [RangeError] if insufficient bytes are available.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int readUint32([Endian endian = .big]) {
    _checkBounds(4, 'Uint32');

    final value = _rs.data.getUint32(_rs.offset, endian);
    _rs.offset += 4;

    return value;
  }

  /// Reads a 32-bit signed integer (-2,147,483,648 to 2,147,483,647).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// final coordinate = reader.readInt32();  // GPS coordinate
  /// ```
  ///
  /// Throws [RangeError] if insufficient bytes are available.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int readInt32([Endian endian = .big]) {
    _checkBounds(4, 'Int32');

    final value = _rs.data.getInt32(_rs.offset, endian);
    _rs.offset += 4;

    return value;
  }

  /// Reads a 64-bit unsigned integer.
  ///
  /// **Note:** Since Dart's `int` type is a signed 64-bit integer, this method
  /// will return negative values for numbers greater than 2^63 - 1.
  ///
  /// Where `int` is a JavaScript number, throws [UnsupportedError] for values
  /// above 2^53 - 1 instead of rounding them. WebAssembly has full 64-bit ints.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// final id = reader.readUint64();  // Large unique identifier
  /// ```
  ///
  /// Throws [RangeError] if insufficient bytes are available.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int readUint64([Endian endian = .big]) {
    _checkBounds(8, 'Uint64');

    final value = int64.getUint64(_rs.data, _rs.offset, endian);
    _rs.offset += 8;

    return value;
  }

  /// Reads a 64-bit signed integer.
  ///
  /// Where `int` is a JavaScript number, throws [UnsupportedError] for values
  /// outside ±(2^53 - 1) instead of rounding them. WebAssembly has full 64-bit
  /// ints.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// final nanoseconds = reader.readInt64();  // High-precision time
  /// ```
  ///
  /// Throws [RangeError] if insufficient bytes are available.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int readInt64([Endian endian = .big]) {
    _checkBounds(8, 'Int64');

    final value = int64.getInt64(_rs.data, _rs.offset, endian);
    _rs.offset += 8;

    return value;
  }

  /// Reads a 32-bit floating-point number (IEEE 754 single precision).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// final temperature = reader.readFloat32();  // 25.5°C
  /// ```
  ///
  /// Throws [RangeError] if insufficient bytes are available.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  double readFloat32([Endian endian = .big]) {
    _checkBounds(4, 'Float32');

    final value = _rs.data.getFloat32(_rs.offset, endian);
    _rs.offset += 4;

    return value;
  }

  /// Reads a 64-bit floating-point number (IEEE 754 double precision).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// final price = reader.readFloat64();  // $123.45
  /// ```
  ///
  /// Throws [RangeError] if insufficient bytes are available.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  double readFloat64([Endian endian = .big]) {
    _checkBounds(8, 'Float64');

    final value = _rs.data.getFloat64(_rs.offset, endian);
    _rs.offset += 8;

    return value;
  }
}

/// Byte array and string reading methods for [BinaryReader].
///
/// Provides methods for reading raw byte sequences and UTF-8 encoded strings,
/// with optional length prefixing for self-describing data.
///
/// **Reading patterns:**
/// - Raw bytes: [readBytes], [readRemainingBytes] — direct byte extraction
/// - Length-prefixed: [readVarBytes] — VarUint length + data
/// - Strings: [readString] — UTF-8 encoded with specified byte length
/// - Length-prefixed strings: [readVarString] — VarUint length + UTF-8
/// - Fixed-length strings: [readStringFixed] — length prefix with fixed size
///
/// **Performance:** All methods use zero-copy buffer views where possible.
///
/// Example:
/// ```dart
/// // Raw bytes
/// final header = reader.readBytes(4);
/// final remaining = reader.readRemainingBytes();
///
/// // Length-prefixed binary blob
/// final data = reader.readVarBytes();
///
/// // Strings
/// final byteLength = reader.readVarUint();
/// final text = reader.readString(byteLength);
/// final varText = reader.readVarString();
/// ```
extension BinaryReaderBytesString on BinaryReader {
  /// Reads a sequence of bytes and returns them as a [Uint8List].
  ///
  /// Returns a view of the underlying buffer without copying data,
  /// which is efficient for large byte sequences.
  ///
  /// [length] specifies the number of bytes to read.
  ///
  /// Example:
  /// ```dart
  /// final header = reader.readBytes(4);  // Read 4-byte header
  /// final payload = reader.readBytes(256);  // Read payload
  /// ```
  ///
  /// **Performance:** Zero-copy operation using buffer views.
  ///
  /// Throws [RangeError] if insufficient bytes are available.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  Uint8List readBytes(int length) {
    if (length < 0) {
      throw RangeError.value(length, 'length', 'Length must be non-negative');
    }

    _checkBounds(length, 'Bytes');

    // Create a view of the underlying buffer without copying
    final bOffset = _rs.baseOffset;
    final offset = _rs.offset;
    final view = _rs.data.buffer.asUint8List(bOffset + offset, length);

    _rs.offset += length;

    return view;
  }

  /// Reads all remaining bytes from the current position to the end of the
  /// buffer.
  ///
  /// Returns a view of the remaining bytes without copying data.
  /// Useful for reading trailing data or payloads of unknown length.
  ///
  /// Example:
  /// ```dart
  /// final payload = reader.readRemainingBytes();
  /// print('Payload length: ${payload.length}');
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  Uint8List readRemainingBytes() => readBytes(availableBytes);

  /// Reads a length-prefixed byte array.
  ///
  /// First reads the length as a VarUint, then reads that many bytes.
  /// Returns a view of the underlying buffer without copying data.
  ///
  /// This is the counterpart to `BinaryWriter.writeVarBytes`.
  ///
  /// Example:
  /// ```dart
  /// final data = reader.readVarBytes();
  /// print('Read ${data.length} bytes');
  /// ```
  ///
  /// This is equivalent to:
  /// ```dart
  /// final length = reader.readVarUint();
  /// final data = reader.readBytes(length);
  /// ```
  ///
  /// **Performance:** Zero-copy operation using buffer views.
  ///
  /// Throws [RangeError] if insufficient bytes are available.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  Uint8List readVarBytes() {
    final length = readVarUint();

    return readBytes(length);
  }

  /// Reads a UTF-8 encoded string of the specified byte length.
  ///
  /// [length] is the number of UTF-8 bytes to read (not the number of
  /// characters). The string is decoded directly from the buffer without
  /// copying.
  ///
  /// [allowMalformed] controls how invalid UTF-8 sequences are handled:
  /// - If true: replaces malformed sequences with U+FFFD (�)
  /// - If false (default): throws [FormatException] on invalid UTF-8
  ///
  /// **Common pattern:** Read length first, then string:
  ///
  /// ```dart
  /// // Length-prefixed string
  /// final byteLength = reader.readVarUint();
  /// final text = reader.readString(byteLength);
  /// // Fixed-length magic string
  /// final magic = reader.readString(4);  // e.g., "PNG\n"
  /// ```
  ///
  /// **Performance:** Zero-copy operation using buffer views.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  String readString(int length, {bool allowMalformed = false}) {
    if (length == 0) {
      return '';
    }

    _checkBounds(length, 'String');

    final start = _rs.offset;
    final end = start + length;
    _rs.offset = end;

    return _decodeUtf8(_rs.list, start, end, allowMalformed);
  }

  /// Reads a length-prefixed UTF-8 encoded string.
  ///
  /// First reads the UTF-8 byte length as a VarUint, then reads and decodes
  /// the UTF-8 string data.
  ///
  /// [allowMalformed] controls how invalid UTF-8 sequences are handled:
  /// - If true: replaces invalid sequences with U+FFFD (�)
  /// - If false (default): throws [FormatException] on malformed UTF-8
  ///
  /// This is the counterpart to `BinaryWriter.writeVarString`.
  ///
  /// Example:
  /// ```dart
  /// final text = reader.readVarString();
  /// print(text); // 'Hello, 世界! 🌍'
  /// ```
  ///
  /// Throws [RangeError] if attempting to read past buffer end.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  String readVarString({bool allowMalformed = false}) {
    final length = readVarUint();

    return readString(length, allowMalformed: allowMalformed);
  }

  /// Reads a UTF-8 encoded string prefixed with a fixed-width length.
  ///
  /// The length prefix size is determined by [lengthEncoding].
  ///
  /// [lengthEncoding] specifies the size of the length prefix (defaults to
  /// [LengthEncoding.u8]).
  /// [allowMalformed] if true, malformed UTF-8 sequences will be replaced
  /// with U+FFFD.
  ///
  /// This is the counterpart to `BinaryWriter.writeStringFixed`.
  ///
  /// Example:
  /// ```dart
  /// final text = reader.readStringFixed(lengthEncoding: LengthEncoding.u16);
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  String readStringFixed({
    LengthEncoding lengthEncoding = .u8,
    bool allowMalformed = false,
  }) {
    final length = _readLength(lengthEncoding);

    return readString(length, allowMalformed: allowMalformed);
  }

  /// Reads a boolean value (1 byte).
  ///
  /// A byte value of 0 is interpreted as `false`, any non-zero value as `true`.
  ///
  /// Example:
  /// ```dart
  /// final isActive = reader.readBool();  // Read active flag
  /// ```
  /// Throws [RangeError] if insufficient bytes are available.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  bool readBool() {
    final value = readUint8();

    return value != 0;
  }
}

/// Random access read methods for [BinaryReader].
///
/// These methods allow reading from arbitrary positions in the buffer without
/// changing the current read position (offset). This is useful for inspecting
/// data at known offsets or peeking ahead.
///
/// **Important:** Unlike regular read methods, these do NOT advance the read
/// position — they only read bytes at the specified `position`.
///
/// **Read methods** (`get*`): return values at `position` without modification.
///
/// Example:
/// ```dart
/// final reader = BinaryReader(Uint8List.fromList(
///   [0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07],
/// ));
///
/// // Read at arbitrary position without advancing offset
/// print(reader.getUint32(0));  // 0x00010203
/// print(reader.getUint32(4));  // 0x04050607
///
/// // Read same data multiple times
/// print(reader.getUint32(0));  // 0x00010203
/// ```
extension BinaryReaderRandomAccess on BinaryReader {
  /// Reads a 8-bit unsigned integer at the specified [position] without
  /// changing the current read position.
  ///
  /// Throws [RangeError] if [position] is negative or beyond the buffer.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getUint8(int position) => _rs.data.getUint8(position);

  /// Reads a 8-bit signed integer at the specified [position] without
  /// changing the current read position.
  ///
  /// Throws [RangeError] if [position] is negative or beyond the buffer.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getInt8(int position) => _rs.data.getInt8(position);

  /// Reads a 16-bit unsigned integer at the specified [position] without
  /// changing the current read position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or beyond `length - 1`.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getUint16(int position, [Endian endian = Endian.big]) =>
      _rs.data.getUint16(position, endian);

  /// Reads a 16-bit signed integer at the specified [position] without changing
  /// the current read position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or beyond `length - 1`.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getInt16(int position, [Endian endian = Endian.big]) =>
      _rs.data.getInt16(position, endian);

  /// Reads a 32-bit unsigned integer at the specified [position] without
  /// changing the current read position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or beyond `length - 3`.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getUint32(int position, [Endian endian = Endian.big]) =>
      _rs.data.getUint32(position, endian);

  /// Reads a 32-bit signed integer at the specified [position] without changing
  /// the current read position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or beyond `length - 3`.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getInt32(int position, [Endian endian = Endian.big]) =>
      _rs.data.getInt32(position, endian);

  /// Reads a 64-bit unsigned integer at the specified [position] without
  /// changing the current read position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or beyond `length - 7`.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getUint64(int position, [Endian endian = Endian.big]) =>
      int64.getUint64(_rs.data, position, endian);

  /// Reads a 64-bit signed integer at the specified [position] without changing
  /// the current read position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or beyond `length - 7`.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getInt64(int position, [Endian endian = Endian.big]) =>
      int64.getInt64(_rs.data, position, endian);

  /// Reads a 32-bit floating-point number at the specified [position] without
  /// changing the current read position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or beyond `length - 3`.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  double getFloat32(int position, [Endian endian = Endian.big]) =>
      _rs.data.getFloat32(position, endian);

  /// Reads a 64-bit floating-point number at the specified [position] without
  /// changing the current read position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or beyond `length - 7`.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  double getFloat64(int position, [Endian endian = Endian.big]) =>
      _rs.data.getFloat64(position, endian);

  /// Reads bytes without advancing the read position.
  ///
  /// This allows inspecting upcoming data without consuming it.
  /// Useful for protocol parsing where you need to look ahead.
  ///
  /// [length] specifies the number of bytes to peek at.
  /// [offset] specifies where to start peeking (defaults to current position).
  ///
  /// Returns a view of the buffer without copying data.
  /// Throws [RangeError] if peeking past buffer end.
  ///
  /// Example:
  /// ```dart
  /// // Check message type without consuming the byte
  /// final typeBytes = reader.peekBytes(1);
  /// if (typeBytes[0] == 0x42) {
  ///   // Handle type 0x42
  /// }
  /// final actualType = reader.readUint8();  // Now read it
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  Uint8List peekBytes(int length, [int? offset]) {
    if (length < 0) {
      throw RangeError.value(length, 'length', 'Length must be non-negative');
    }

    if (length == 0) {
      return emptyUintList_;
    }

    final peekOffset = offset ?? _rs.offset;

    _checkBounds(length, 'Peek Bytes', peekOffset);

    final bOffset = _rs.baseOffset;
    final view = _rs.data.buffer.asUint8List(bOffset + peekOffset, length);

    return view;
  }
}

/// Position management methods for [BinaryReader].
///
/// Controls the read position (offset) within the buffer and provides
/// utilities for navigating through binary data.
///
/// **Key methods:**
/// - [hasBytes]: check if enough bytes are available
/// - [skip]: advance position without reading
/// - [seek]: jump to any position within buffer
/// - [rewind]: move backwards to re-read data
///
/// Example:
/// ```dart
/// // Check and read conditionally
/// if (reader.hasBytes(4)) {
///   final value = reader.readUint32();
/// }
///
/// // Skip unknown data
/// reader.skip(100);
///
/// // Jump to specific position
/// reader.seek(0);  // Restart from beginning
///
/// // Re-read previous data
/// reader.rewind(4);
/// ```
extension BinaryReaderPosition on BinaryReader {
  /// Checks if there are at least [length] bytes available to read.
  ///
  /// Returns `true` if enough bytes are available, `false` otherwise.
  ///
  /// Useful for conditional reads when the data format may vary.
  /// Example:
  /// ```dart
  /// if (reader.hasBytes(4)) {
  ///   final value = reader.readUint32();
  ///   // Process value
  /// } else {
  ///   // Handle missing data
  /// }
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  bool hasBytes(int length) {
    if (length < 0) {
      throw RangeError.value(length, 'length', 'Length must be non-negative');
    }

    return (_rs.offset + length) <= _rs.length;
  }

  /// Advances the read position by the specified number of bytes.
  ///
  /// This is useful for skipping over data you don't need to process.
  /// More efficient than reading and discarding data.
  ///
  /// Throws [RangeError] if skipping past buffer end.
  ///
  /// Example:
  /// ```dart
  /// // Skip optional padding or reserved fields
  /// reader.skip(4);  // Skip 4 bytes of padding
  /// // Skip unknown message payload
  /// final payloadSize = reader.readUint32();
  /// reader.skip(payloadSize);
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void skip(int length) {
    if (length < 0) {
      throw RangeError.value(length, 'length', 'Length must be non-negative');
    }

    _checkBounds(length, 'Skip');

    _rs.offset += length;
  }

  /// Sets the read position to the specified byte offset.
  ///
  /// This allows random access within the buffer.
  /// Throws [RangeError] if position is out of range.
  ///
  /// Example:
  /// ```dart
  /// // Jump to a specific offset to read data
  /// reader.seek(128);  // Move to byte offset 128
  /// final value = reader.readUint32();
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void seek(int position) {
    if (position < 0 || position > _rs.length) {
      throw RangeError.range(position, 0, _rs.length, 'position');
    }

    _rs.offset = position;
  }

  /// Moves the read position backwards by the specified number of bytes.
  ///
  /// This allows re-reading previously read data.
  /// Throws [RangeError] if rewinding before the start of the buffer.
  ///
  /// Example:
  /// ```dart
  /// // Re-read the last 4 bytes
  /// reader.rewind(4);
  /// final value = reader.readUint32();
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void rewind(int length) {
    if (length < 0) {
      throw RangeError.value(length, 'length', 'Length must be non-negative');
    }

    if (_rs.offset - length < 0) {
      throw RangeError(
        'Cannot rewind $length bytes from offset ${_rs.offset}',
      );
    }

    _rs.offset -= length;
  }
}

/// Internal methods for [BinaryReader].
extension _BinaryReaderInternal on BinaryReader {
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int _readLength(LengthEncoding encoding) => switch (encoding) {
    .u8 => readUint8(),
    .u16 => readUint16(),
    .u32 => readUint32(),
    .u64 => readUint64(),
  };

  /// Internal method to check if enough bytes are available to read.
  ///
  /// Throws an assertion error in debug mode if not enough bytes.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void _checkBounds(int bytes, String type, [int? offset]) {
    final start = offset ?? _rs.offset;

    if (start < 0 || start + bytes > _rs.length) {
      _throwOutOfBounds(start, bytes, type);
    }
  }

  /// Kept out of line so that inlined reads stay small.
  @pragma('vm:never-inline')
  Never _throwOutOfBounds(int start, int bytes, String type) {
    if (start < 0 || start > _rs.length) {
      throw RangeError.range(start, 0, _rs.length, 'offset');
    }

    throw RangeError(
      'Not enough bytes to read $type: required $bytes bytes, available '
      '${_rs.length - _rs.offset} bytes at offset ${_rs.offset}',
    );
  }
}

/// Longest string worth scanning for ASCII before the general decoder.
///
/// Short strings are mostly keys and identifiers, and for them the setup cost
/// of the general decoder dominates. Long ones it handles faster itself.
const _asciiScanLimit = 64;

/// Decodes `bytes[start, end)` in place, without creating a view of the range.
String _decodeUtf8(Uint8List bytes, int start, int end, bool allowMalformed) {
  if (end - start <= _asciiScanLimit) {
    var i = start;
    while (i < end && bytes[i] < 0x80) {
      i++;
    }

    if (i == end) {
      return String.fromCharCodes(bytes, start, end);
    }
  }

  return Utf8Decoder(
    allowMalformed: allowMalformed,
  ).convert(bytes, start, end);
}

/// Internal state holder for [BinaryReader].
///
/// Stores the buffer, read position, and provides efficient typed access
/// through [ByteData]. Separated from the extension type to enable
/// zero-cost abstractions and efficient inline operations.
final class _ReaderState {
  _ReaderState(Uint8List buffer)
    : list = buffer,
      data = ByteData.sublistView(buffer),
      buffer = buffer.buffer,
      length = buffer.length,
      baseOffset = buffer.offsetInBytes,
      offset = 0;

  /// Direct access to the underlying byte list.
  Uint8List list;

  /// Efficient view for typed data access (getInt32, getFloat64, etc.).
  ByteData data;

  /// The underlying byte buffer.
  ByteBuffer buffer;

  /// Total length of the buffer in bytes.
  int length;

  /// Current read position in the buffer.
  int offset;

  /// Offset of the buffer view within its underlying [ByteBuffer].
  /// Necessary for creating accurate subviews.
  int baseOffset;

  /// Rebinds this state to a new buffer without creating a new [_ReaderState].
  ///
  /// Updates all buffer-related fields and resets [offset] to 0.
  /// The old buffer is discarded and becomes eligible for GC.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void rebind(Uint8List newBuffer) {
    list = newBuffer;
    data = ByteData.sublistView(newBuffer);
    buffer = newBuffer.buffer;
    length = newBuffer.length;
    baseOffset = newBuffer.offsetInBytes;
    offset = 0;
  }
}

import 'dart:typed_data';

import 'constants.dart';
import 'int64.dart' as int64;
import 'internal.dart';

part 'binary_writer_pool.dart';
part 'string_utils.dart';

/// A high-performance binary writer for encoding data into a byte buffer.
///
/// Provides methods for writing various data types including:
/// - Variable-length integers (VarInt, ZigZag)
/// - Fixed-width integers (8, 16, 32, 64-bit signed and unsigned)
/// - Floating-point numbers (32 and 64-bit)
/// - Byte arrays
/// - UTF-8 encoded strings
///
/// The writer automatically expands its internal buffer as needed.
///
/// Example:
/// ```dart
/// final writer = BinaryWriter();
/// // Write various data types
/// writer.writeUint32(42);
/// writer.writeFloat64(3.14);
/// // Write length-prefixed string
/// final text = 'Hello, World!';
/// writer.writeVarString(text);
/// // Extract bytes and optionally reuse writer
/// final bytes = writer.takeBytes(); // Resets writer for reuse
/// // or: final bytes = writer.toBytes(); // Keeps writer state
/// ```
extension type BinaryWriter._(_WriterState _ws) {
  /// Creates a new [BinaryWriter] with the specified initial buffer size.
  ///
  /// The buffer will automatically expand as needed when writing data.
  /// A larger initial size can improve performance if you know approximately
  /// how much data will be written.
  ///
  /// [initialBufferSize] defaults to 128 bytes.
  BinaryWriter({int initialBufferSize = 128})
    : this._(_WriterState(initialBufferSize));
}

/// Core properties, operators, and lifecycle methods for [BinaryWriter].
///
/// Provides access to the writer's state ([bytesWritten], [capacity]),
/// random-access operators (`[]`, `[]=`), byte extraction ([takeBytes],
/// [toBytes]), and reset functionality.
///
/// Example:
/// ```dart
/// final writer = BinaryWriter();
/// writer.writeUint32(42);
///
/// print(writer.bytesWritten);  // 4
/// print(writer[0]);            // 0x2A
///
/// writer[0] = 0xFF;            // Overwrite first byte
///
/// final bytes = writer.takeBytes();  // Extract and reset
/// ```
extension BinaryWriterCore on BinaryWriter {
  /// Returns the total number of bytes written to the buffer.
  int get bytesWritten => _ws.offset;

  /// Returns the current capacity of the internal buffer.
  int get capacity => _ws.capacity;

  /// Returns the byte at the specified [index] without changing the current
  /// write position.
  ///
  /// Throws [RangeError] if [index] is negative or greater than or equal to
  /// [bytesWritten].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int operator [](int index) {
    if (index < 0 || index >= _ws.offset) {
      throw RangeError.range(index, 0, _ws.offset - 1, 'index');
    }
    return _ws.list[index];
  }

  /// Writes a byte at the specified [index] without changing the current
  /// write position.
  ///
  /// This operator is used to overwrite already written bytes. To append data,
  /// use the standard `write*` methods.
  ///
  /// Throws [RangeError] if [index] is negative or greater than or equal to
  /// [bytesWritten].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void operator []=(int index, int value) {
    if (index < 0 || index >= _ws.offset) {
      throw RangeError.range(index, 0, _ws.offset - 1, 'index');
    }

    _checkRange(value, 0, 255, 'Uint8');
    _ws.list[index] = value;
  }

  /// Writes a sequence of bytes.
  ///
  /// This is a concise alias for [writeBytes].
  ///
  /// Example:
  /// ```dart
  /// writer([1, 2, 3]); // Same as writer.writeBytes([1, 2, 3])
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void call(List<int> bytes) => writeBytes(bytes);

  /// Extracts all written bytes and resets the writer.
  ///
  /// [copy] determines how the bytes are extracted:
  /// - If `true`: The written bytes are copied into a new [Uint8List]. The
  ///   internal buffer is retained and its offset is reset to 0. This is
  ///   highly efficient for pooling (e.g., [BinaryWriterPool]) as the same
  ///   large buffer is reused for subsequent operations without re-allocation.
  /// - If `false` (default): A view of the internal buffer is returned, and
  ///   the writer detaches from it by allocating a fresh initial-sized buffer.
  ///   While the returned bytes are "zero-copy" relative to the old buffer,
  ///   this forces the writer to re-allocate memory, which is less efficient
  ///   for pooling long-term.
  ///
  /// After calling this method, the writer is reset and ready for reuse.
  ///
  /// **Scatter-gather mode:** if [writeView] has been called, the sealed
  /// segments and pending tail are flattened into one contiguous [Uint8List]
  /// (always a copy — this includes copying the borrowed [writeView] payloads),
  /// and the [copy] flag is ignored. To avoid copying payloads, use
  /// [takeChunks] / [writeTo] instead.
  ///
  /// Example:
  /// ```dart
  /// final writer = BinaryWriter();
  /// writer.writeUint32(42);
  /// // For best pooling performance (retains internal buffer):
  /// final packet = writer.takeBytes(copy: true);
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  Uint8List takeBytes({bool copy = false}) {
    _ws._checkNotReleased();

    // Scatter-gather mode: flatten sealed segments + the pending tail into one
    // contiguous buffer (a copy) so the classic contiguous contract still holds
    // even after a writeView. See [writeView].
    if (_ws.segments != null) {
      final result = _flattenSegments();
      _ws._initializeBuffer();

      return result;
    }

    if (copy) {
      final result = _ws.list.sublist(0, _ws.offset);
      _ws.offset = 0;

      return result;
    }

    final result = Uint8List.sublistView(_ws.list, 0, _ws.offset);
    _ws._initializeBuffer();

    return result;
  }

  /// Returns a view of the written bytes (from index 0 up to the current
  /// [bytesWritten]) without resetting the writer.
  ///
  /// Unlike [takeBytes], this does not reset the writer's state.
  /// Subsequent writes will continue appending to the buffer.
  ///
  /// **Note:** Since this returns a view, the content of the returned list
  /// will change if you continue writing to this writer.
  ///
  /// **Scatter-gather mode:** if [writeView] has been called, a live view can't
  /// represent the whole output, so this returns a flattened **copy** (a
  /// snapshot) without resetting — it will *not* reflect subsequent writes.
  ///
  /// **Use case:** When you need to inspect or copy data mid-stream.
  ///
  /// Example:
  /// ```dart
  /// final writer = BinaryWriter();
  /// writer.writeUint32(42);
  /// final snapshot = writer.toBytes();  // Peek at current data
  /// writer.writeUint32(100);            // Continue writing
  /// final final = writer.takeBytes();   // Get all data
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  Uint8List toBytes() {
    _ws._checkNotReleased();

    // In scatter-gather mode a live view can't represent the whole output, so
    // return a flattened snapshot (a copy) without resetting the writer.
    if (_ws.segments != null) {
      return _flattenSegments();
    }

    return Uint8List.sublistView(_ws.list, 0, _ws.offset);
  }

  /// Resets the writer to its initial state, discarding all written data.
  @pragma('vm:prefer-inline')
  void reset() => _ws._initializeBuffer();
}

/// Variable-length integer writing methods for [BinaryWriter].
///
/// Provides space-efficient encoding for integers that vary widely in
/// magnitude. Uses VarInt encoding for unsigned values and ZigZag + VarInt
/// for signed values.
///
/// **VarInt:** Uses 7 bits per byte for data, 1 bit as continuation flag.
/// Small values (0-127) fit in a single byte.
///
/// **ZigZag:** Maps signed integers to unsigned: 0→0, -1→1, 1→2, -2→3, etc.
/// Ensures small absolute values (positive and negative) encode efficiently.
///
/// Example:
/// ```dart
/// writer.writeVarUint(42);         // 1 byte
/// writer.writeVarUint(2000);       // 2 bytes
/// writer.writeVarInt(-1);          // 1 byte (ZigZag: -1 → 1)
/// writer.writeVarInt(1000000);     // 3 bytes
/// ```
extension BinaryWriterVarInt on BinaryWriter {
  /// Writes an unsigned variable-length integer using VarInt encoding.
  ///
  /// VarInt encoding uses the lower 7 bits of each byte for data and the
  /// highest bit as a continuation flag. This is more space-efficient for
  /// small unsigned numbers (1-5 bytes for typical 32-bit values).
  ///
  /// **When to use:**
  /// - Counts, lengths, array sizes (always non-negative)
  /// - IDs, indices, and other naturally unsigned values
  /// - When values are typically small (< 128 uses only 1 byte)
  ///
  /// **Performance:** Values 0-127 use fast single-byte path.
  ///
  /// For signed integers that may be negative, use [writeVarInt] instead,
  /// which uses ZigZag encoding to efficiently handle negative values.
  ///
  /// Example:
  /// ```dart
  /// writer.writeVarUint(42);        // 1 byte
  /// writer.writeVarUint(300);       // 2 bytes
  /// writer.writeVarUint(1000000);   // 3 bytes
  /// ```
  ///
  /// When compiled to JavaScript, throws [RangeError] if [value] is outside
  /// ±(2^53 - 1).
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeVarUint(int value) {
    // Fast path: single-byte (0-127)
    var offset = _ws.offset;
    if (value < 0x80 && value >= 0) {
      _ws.ensureOneByte();
      _ws.list[offset++] = value;
      _ws.offset = offset;

      return;
    }

    // JavaScript shifts work on 32 bits and would cut the value off.
    if (int64.isJs && (value < 0 || value > 0xFFFFFFFF)) {
      _writeVarJs(value, zigZag: false);

      return;
    }

    _ws.ensureSize(10);
    // Slow path: multi-byte VarInt
    final list = _ws.list;

    // First byte (always has continuation bit)
    list[offset++] = (value & 0x7F) | 0x80;
    var v = value >>> 7;

    // Unrolled 2-byte case (covers 0-16383, ~90% of real-world values)
    if (v < 0x80) {
      list[offset++] = v;
      _ws.offset = offset;

      return;
    }

    // Second byte
    list[offset++] = (v & 0x7F) | 0x80;
    v >>>= 7;

    // Unrolled 3-byte case (covers 0-2097151)
    if (v < 0x80) {
      list[offset++] = v;
      _ws.offset = offset;

      return;
    }

    // Third byte
    list[offset++] = (v & 0x7F) | 0x80;
    v >>>= 7;

    // Unrolled 4-byte case (covers 0-268435455, ~99.9% of 32-bit values)
    if (v < 0x80) {
      list[offset++] = v;
      _ws.offset = offset;

      return;
    }

    // Generic loop for remaining bytes (rare large 64-bit numbers)
    while (v >= 0x80) {
      list[offset++] = (v & 0x7F) | 0x80;
      v >>>= 7;
    }

    list[offset++] = v; // Last byte without continuation bit
    _ws.offset = offset;
  }

  /// Writes a signed variable-length integer using ZigZag encoding.
  ///
  /// ZigZag encoding maps signed integers to unsigned integers in a way that
  /// small absolute values (both positive and negative) use fewer bytes:
  /// - 0 => 0, -1 => 1, 1 => 2, -2 => 3, 2 => 4, etc.
  ///
  /// The encoded value is then written using VarInt format. This is more
  /// efficient than [writeVarUint] for signed values that may be negative.
  ///
  /// **When to use:**
  /// - Signed values where negatives are common (deltas, offsets)
  /// - Values centered around zero
  /// - Temperature readings, coordinate deltas, etc.
  ///
  /// **Performance:** Small absolute values (both + and -) encode efficiently.
  ///
  /// Example:
  /// ```dart
  /// writer.writeVarInt(0);    // 1 byte
  /// writer.writeVarInt(-1);   // 1 byte
  /// writer.writeVarInt(42);   // 1 byte
  /// writer.writeVarInt(-42);  // 1 byte
  /// ```
  ///
  /// When compiled to JavaScript, throws [RangeError] if [value] is outside
  /// ±(2^53 - 1).
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeVarInt(int value) {
    if (int64.isJs) {
      if (value >= -0x80000000 && value <= 0x7FFFFFFF) {
        writeVarUint(value < 0 ? -2 * value - 1 : 2 * value);
      } else {
        _writeVarJs(value, zigZag: true);
      }

      return;
    }

    // ZigZag: (n << 1) ^ (n >> 63)
    // Maps: 0=>0, -1=>1, 1=>2, -2=>3, 2=>4, -3=>5, 3=>6
    final encoded = (value << 1) ^ (value >> 63);
    writeVarUint(encoded);
  }

  /// Writes a value that does not fit into 32 bits on JavaScript.
  void _writeVarJs(int value, {required bool zigZag}) {
    _checkRange(value, kMinInt64, kMaxInt64, 'VarInt');

    _ws
      ..ensureSize(10)
      ..offset = int64.setVarInt(_ws.list, _ws.offset, value, zigZag: zigZag);
  }
}

/// Fixed-width numeric writing methods for [BinaryWriter].
///
/// Writes primitive types at their natural, fixed size. All multi-byte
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
/// writer.writeBool(true);
/// writer.writeUint32(0x12345678);
/// writer.writeFloat64(3.14, Endian.little);
/// ```
extension BinaryWriterNumeric on BinaryWriter {
  /// Writes a boolean value as a single byte.
  ///
  /// `true` is written as `1` and `false` as `0`.
  ///
  /// Example:
  /// ```dart
  /// writer.writeBool(true);   // Writes byte 0x01
  /// writer.writeBool(false);  // Writes byte 0x00
  /// ```
  ///
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  // Disable lint to allow positional boolean parameter for simplicity
  void writeBool(bool value) {
    writeUint8(value ? 1 : 0);
  }

  /// Writes an 8-bit unsigned integer (0-255).
  ///
  /// Example:
  /// ```dart
  /// writer.writeUint8(0x42);  // Write message type
  /// ```
  ///
  /// Throws [RangeError] if [value] is outside the valid range.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeUint8(int value) {
    _checkRange(value, 0, 255, 'Uint8');

    _ws.ensureOneByte();
    _ws.list[_ws.offset++] = value;
  }

  /// Writes an 8-bit signed integer (-128 to 127).
  ///
  /// Example:
  /// ```dart
  /// writer.writeInt8(-50);  // Write temperature offset
  /// ```
  ///
  /// Throws [RangeError] if [value] is outside the valid range.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeInt8(int value) {
    _checkRange(value, -128, 127, 'Int8');

    _ws.ensureOneByte();
    _ws.list[_ws.offset++] = value;
  }

  /// Writes a 16-bit unsigned integer (0-65535).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// writer.writeUint16(8080);  // Port number
  /// ```
  ///
  /// Throws [RangeError] if [value] is outside the valid range.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeUint16(int value, [Endian endian = .big]) {
    _checkRange(value, 0, 65535, 'Uint16');

    _ws.ensureTwoBytes();
    _ws.data.setUint16(_ws.offset, value, endian);
    _ws.offset += 2;
  }

  /// Writes a 16-bit signed integer (-32768 to 32767).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// writer.writeInt16(-100);  // Temperature in Celsius
  /// ```
  ///
  /// Throws [RangeError] if [value] is outside the valid range.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeInt16(int value, [Endian endian = .big]) {
    _checkRange(value, -32768, 32767, 'Int16');

    _ws.ensureTwoBytes();
    _ws.data.setInt16(_ws.offset, value, endian);
    _ws.offset += 2;
  }

  /// Writes a 24-bit unsigned integer (0 to 16,777,215).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// [ByteData] has no native 24-bit accessor, so the value is composed from
  /// three bytes. This is web-safe (pure byte ops, no 64-bit path).
  ///
  /// Used by protocols with 24-bit length fields, notably the HTTP/2 frame
  /// header length (RFC 7540 §4.1).
  ///
  /// Example:
  /// ```dart
  /// writer.writeUint24(0x123456);  // Big-endian: [0x12, 0x34, 0x56]
  /// ```
  ///
  /// Throws [RangeError] if [value] is outside the valid range.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeUint24(int value, [Endian endian = .big]) {
    _checkRange(value, 0, 0xffffff, 'Uint24');

    _ws.ensureSize(3);
    final data = _ws.data;
    final o = _ws.offset;
    final hi = (value >> 16) & 0xff;
    final mid = (value >> 8) & 0xff;
    final lo = value & 0xff;
    if (endian == .big) {
      data
        ..setUint8(o, hi)
        ..setUint8(o + 1, mid)
        ..setUint8(o + 2, lo);
    } else {
      data
        ..setUint8(o, lo)
        ..setUint8(o + 1, mid)
        ..setUint8(o + 2, hi);
    }

    _ws.offset = o + 3;
  }

  /// Writes a 32-bit unsigned integer (0 to 4,294,967,295).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// writer.writeUint32(1640995200);  // Unix timestamp
  /// ```
  ///
  /// Throws [RangeError] if [value] is outside the valid range.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeUint32(int value, [Endian endian = .big]) {
    _checkRange(value, 0, 4294967295, 'Uint32');

    _ws.ensureFourBytes();
    _ws.data.setUint32(_ws.offset, value, endian);
    _ws.offset += 4;
  }

  /// Writes a 32-bit signed integer (-2,147,483,648 to 2,147,483,647).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// writer.writeInt32(-500000);  // Account balance in cents
  /// ```
  ///
  /// Throws [RangeError] if [value] is outside the valid range.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeInt32(int value, [Endian endian = .big]) {
    _checkRange(value, -2147483648, 2147483647, 'Int32');

    _ws.ensureFourBytes();
    _ws.data.setInt32(_ws.offset, value, endian);
    _ws.offset += 4;
  }

  /// Writes a 64-bit unsigned integer.
  ///
  /// **Note:** Since Dart's `int` type is a signed 64-bit integer, this method
  /// is limited to the range 0 to 2^63 - 1 (9,223,372,036,854,775,807).
  /// Values above this cannot be represented as positive integers in Dart.
  ///
  /// Where `int` is a JavaScript number, the limit is 2^53 - 1.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// writer.writeUint64(9007199254740991);  // Max safe JS int
  /// ```
  ///
  /// Throws [RangeError] if [value] is outside the valid range.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeUint64(int value, [Endian endian = .big]) {
    _checkRange(value, 0, kMaxInt64, 'Uint64');

    _ws.ensureEightBytes();
    int64.setUint64(_ws.data, _ws.offset, value, endian);
    _ws.offset += 8;
  }

  /// Writes a 64-bit signed integer.
  ///
  /// Where `int` is a JavaScript number, the range is ±(2^53 - 1).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// writer.writeInt64(1234567890123456);  // Large ID
  /// ```
  ///
  /// Throws [RangeError] if [value] is outside the valid range.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeInt64(int value, [Endian endian = .big]) {
    _checkRange(value, kMinInt64, kMaxInt64, 'Int64');

    _ws.ensureEightBytes();
    int64.setInt64(_ws.data, _ws.offset, value, endian);
    _ws.offset += 8;
  }

  /// Writes a 32-bit floating-point number (IEEE 754 single precision).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// writer.writeFloat32(3.14);  // Pi approximation
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeFloat32(double value, [Endian endian = .big]) {
    _ws.ensureFourBytes();
    _ws.data.setFloat32(_ws.offset, value, endian);
    _ws.offset += 4;
  }

  /// Writes a 64-bit floating-point number (IEEE 754 double precision).
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Example:
  /// ```dart
  /// writer.writeFloat64(3.14159265359);  // High-precision pi
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeFloat64(double value, [Endian endian = .big]) {
    _ws.ensureEightBytes();
    _ws.data.setFloat64(_ws.offset, value, endian);
    _ws.offset += 8;
  }
}

/// Byte array and string writing methods for [BinaryWriter].
///
/// Provides methods for writing raw byte sequences and UTF-8 encoded strings,
/// with optional length prefixing for self-describing data.
///
/// **Writing patterns:**
/// - Raw bytes: [writeBytes] — direct byte copy
/// - Length-prefixed: [writeVarBytes] — VarUint length + data
/// - Strings: [writeString] — UTF-8 encoded
/// - Length-prefixed strings: [writeVarString] — VarUint length + UTF-8
///
/// Example:
/// ```dart
/// // Raw bytes
/// writer.writeBytes([1, 2, 3]);
///
/// // Length-prefixed binary blob
/// writer.writeVarBytes(imageData);
///
/// // Strings
/// writer.writeString('Hello');
/// writer.writeVarString('Hello, 世界! 🌍');
/// ```
extension BinaryWriterBytesString on BinaryWriter {
  /// Writes a sequence of bytes from the given list.
  ///
  /// [offset] specifies the starting position in [bytes] (defaults to 0).
  /// [length] specifies how many bytes to write (defaults to remaining bytes).
  ///
  /// Example:
  /// ```dart
  /// final data = [1, 2, 3, 4, 5];
  /// writer.writeBytes(data);           // Write all 5 bytes
  /// writer.writeBytes(data, 2);        // Write [3, 4, 5]
  /// writer.writeBytes(data, 1, 3);     // Write [2, 3, 4]
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeBytes(List<int> bytes, [int offset = 0, int? length]) {
    if (offset < 0) {
      throw RangeError.value(offset, 'offset', 'Offset must be non-negative');
    }

    if (offset > bytes.length) {
      throw RangeError.range(offset, 0, bytes.length, 'offset');
    }

    final len = length ?? (bytes.length - offset);

    if (len < 0) {
      throw RangeError.value(len, 'length', 'Length must be non-negative');
    }

    if (offset + len > bytes.length) {
      throw RangeError(
        'Offset + length exceeds list length: '
        'offset=$offset length=$len '
        'listLength=${bytes.length}',
      );
    }

    _ws.ensureSize(len);

    _ws.list.setRange(_ws.offset, _ws.offset + len, bytes, offset);
    _ws.offset += len;
  }

  /// Writes a length-prefixed byte array.
  ///
  /// First writes the length as a VarUint, followed by the byte data.
  /// This is useful for serializing binary blobs of unknown size.
  ///
  /// This is the counterpart to `BinaryReader.readVarBytes`.
  ///
  /// Example:
  /// ```dart
  /// final imageData = [/* ... binary data ... */];
  /// writer.writeVarBytes(imageData);
  /// // Length is automatically written as VarUint
  /// ```
  ///
  /// This is equivalent to:
  /// ```dart
  /// writer.writeVarUint(bytes.length);
  /// writer.writeBytes(bytes);
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeVarBytes(List<int> bytes) {
    writeVarUint(bytes.length);
    writeBytes(bytes);
  }

  /// Writes a UTF-8 encoded string.
  ///
  /// The string is encoded directly to UTF-8 bytes with optimized handling for:
  /// - ASCII fast path (unrolled loops for better performance)
  /// - Multi-byte UTF-8 sequences (Cyrillic, CJK, emojis, etc.)
  /// - Proper surrogate pair handling for characters outside the BMP
  ///
  /// [allowMalformed] controls how invalid UTF-16 sequences are handled:
  /// - If true (default): replaces lone surrogates with U+FFFD (�)
  /// - If false: throws [FormatException] on malformed input
  ///
  /// **Important:** This does NOT write the string length. For self-describing
  /// data, write the length first:
  ///
  /// Example:
  /// ```dart
  /// // 1. Easy way (highly optimized)
  /// writer.writeVarString('Hello, 世界! 🌍');
  ///
  /// // 2. Manual length-prefixed string (if data is already encoded)
  /// final text = 'Hello, 世界! 🌍';
  /// final utf8Bytes = utf8.encode(text);
  /// writer.writeVarUint(utf8Bytes.length);  // Write byte length
  /// writer.writeBytes(utf8Bytes);            // Write pre-encoded string data
  ///
  /// // 3. Fixed-length strings (no prefix)
  /// writer.writeString('MAGIC');
  /// ```
  ///
  /// **Performance:** Highly optimized for ASCII-heavy strings.
  @pragma('vm:never-inline')
  void writeString(String value, {bool allowMalformed = true}) {
    final len = value.length;
    if (len == 0) {
      return;
    }

    // Pre-allocate buffer: worst case is 3 bytes per UTF-16 code unit
    // Most common case: 1 byte/char (ASCII) or 2-3 bytes/char (non-ASCII)
    // Surrogate pairs: 2 units -> 4 bytes UTF-8 (2 bytes per unit average)
    _ws.ensureSize(len * 3);

    final list = _ws.list;
    var offset = _ws.offset;
    var i = 0;

    while (i < len) {
      var c = value.codeUnitAt(i);

      if (c < 0x80) {
        // -------------------------------------------------------
        // ASCII Fast Path: Optimized for common case
        // Most strings contain primarily ASCII, so we optimize this path
        // with unrolled loops to process 4 characters at a time.
        // -------------------------------------------------------
        list[offset++] = c;
        i++;

        // Unrolled loop: process 4 ASCII chars at once
        // Bitwise OR (|) checks if any char >= 0x80 in one operation
        while (i <= len - 4) {
          final c0 = value.codeUnitAt(i);
          final c1 = value.codeUnitAt(i + 1);
          final c2 = value.codeUnitAt(i + 2);
          final c3 = value.codeUnitAt(i + 3);

          if ((c0 | c1 | c2 | c3) < 0x80) {
            list[offset] = c0;
            list[offset + 1] = c1;
            list[offset + 2] = c2;
            list[offset + 3] = c3;
            offset += 4;
            i += 4;
          } else {
            break;
          }
        }

        // Catch remaining ASCII characters before multi-byte logic
        while (i < len) {
          c = value.codeUnitAt(i);
          if (c >= 0x80) {
            break;
          }
          list[offset++] = c;
          i++;
        }

        if (i == len) {
          break;
        }
      }

      // -------------------------------------------------------
      // Multi-byte UTF-8 encoding
      // UTF-8 uses 2-4 bytes for non-ASCII characters
      // -------------------------------------------------------
      if (c < 0x800) {
        // 2-byte sequence: U+0080 to U+07FF
        // Covers: Latin Extended, Greek, Cyrillic, Arabic, Hebrew, etc.
        list[offset++] = 0xC0 | (c >> 6);
        list[offset++] = 0x80 | (c & 0x3F);
        i++;
      } else if (c < 0xD800 || c > 0xDFFF) {
        // 3-byte sequence: U+0800 to U+FFFF (excluding surrogates)
        // Covers: CJK characters, most world scripts, symbols, etc.
        list[offset++] = 0xE0 | (c >> 12);
        list[offset++] = 0x80 | ((c >> 6) & 0x3F);
        list[offset++] = 0x80 | (c & 0x3F);
        i++;
      } else if (c <= 0xDBFF && i + 1 < len) {
        // 4-byte sequence: U+10000 to U+10FFFF via surrogate pairs
        // High surrogate (0xD800-0xDBFF) must be followed by low
        // (0xDC00-0xDFFF)
        // Covers: Emojis, historic scripts, rare CJK, musical notation, etc.
        final next = value.codeUnitAt(i + 1);
        if (next >= 0xDC00 && next <= 0xDFFF) {
          // Valid surrogate pair: combine high and low surrogates
          // Formula: 0x10000 + ((high & 0x3FF) << 10) + (low & 0x3FF)
          final codePoint = 0x10000 + ((c & 0x3FF) << 10) + (next & 0x3FF);
          list[offset++] = 0xF0 | (codePoint >> 18);
          list[offset++] = 0x80 | ((codePoint >> 12) & 0x3F);
          list[offset++] = 0x80 | ((codePoint >> 6) & 0x3F);
          list[offset++] = 0x80 | (codePoint & 0x3F);
          i += 2;
        } else {
          // Invalid: high surrogate not followed by low surrogate
          offset = _handleMalformed(value, i, offset, allowMalformed);
          i++;
        }
      } else {
        // Malformed UTF-16: lone low surrogate or high surrogate at end
        offset = _handleMalformed(value, i, offset, allowMalformed);
        i++;
      }
    }

    _ws.offset = offset;
  }

  /// Writes a length-prefixed UTF-8 encoded string.
  ///
  /// First writes the UTF-8 byte length as a VarUint, followed by the
  /// UTF-8 encoded string data.
  ///
  /// [allowMalformed] controls how invalid UTF-16 sequences are handled:
  /// - If true (default): replaces lone surrogates with U+FFFD (�)
  /// - If false: throws [FormatException] on malformed input
  ///
  /// Example:
  /// ```dart
  /// final text = 'Hello, 世界! 🌍';
  /// writer.writeVarString(text);
  /// ```
  /// This is equivalent to:
  /// ```dart
  /// final byteLength = getUtf8Length(text);
  /// writer.writeVarUint(byteLength);
  /// writer.writeString(text);
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeVarString(String value, {bool allowMalformed = true}) {
    final len = value.length;
    if (len == 0) {
      writeVarUint(0);
      return;
    }

    // 1. Optimistically estimate the VarInt size based on string character
    // length. For pure ASCII strings, byte length matches character length
    // exactly.
    final estimatedSize = _varIntSize(len);

    // Cache the initial offset locally to avoid redundant heap lookups.
    final startOffset = _ws.offset;

    // Ensure enough space for the prefix and the worst-case UTF-8 scenario
    // (3 bytes per unit).
    _ws
      ..ensureSize(estimatedSize + len * 3)
      // 2. Reserve space for the estimated length prefix using a fast direct
      // assignment.
      ..offset = startOffset + estimatedSize;

    // 3. Write the actual string data directly into the buffer.
    writeString(value, allowMalformed: allowMalformed);

    // Cache the offset immediately after writing to determine the exact byte
    // length.
    var currentOffset = _ws.offset;
    final byteLength = currentOffset - (startOffset + estimatedSize);

    // 4. Determine the actual VarInt size required for the encoded byte length.
    final actualSize = _varIntSize(byteLength);

    // 5. If the optimistic estimate was wrong (e.g., due to multi-byte UTF-8
    // characters), shift the written string data to accommodate the actual
    //VarInt size.
    if (actualSize != estimatedSize) {
      final shift = actualSize - estimatedSize;
      if (shift > 0) {
        _ws.ensureSize(shift);
      }

      // Perform a fast native memory shift (memmove) using setRange.
      _ws.list.setRange(
        startOffset + actualSize,
        currentOffset + shift,
        _ws.list,
        startOffset + estimatedSize,
      );

      // Adjust the local tracker instead of modifying the heap property
      // repeatedly.
      currentOffset += shift;
    }

    // 6. Backtrack to the start offset and write the authentic VarInt length
    // prefix.
    _ws.offset = startOffset;
    writeVarUint(byteLength);

    // 7. Advance the buffer's final offset to the absolute end of the payload.
    _ws.offset = currentOffset;
  }

  /// Writes a UTF-8 encoded string prefixed with a fixed-width length.
  ///
  /// The length prefix size is determined by [lengthEncoding].
  ///
  /// [value] is the string to write.
  /// [lengthEncoding] specifies the size of the length prefix (defaults to
  /// [LengthEncoding.u8]).
  /// [allowMalformed] if true, malformed UTF-8 sequences will be replaced
  /// with U+FFFD.
  ///
  /// This is useful when you want to avoid VarInt encoding for lengths or
  /// when the format requires a specific fixed-width length prefix.
  ///
  /// Example:
  /// ```dart
  /// writer.writeStringFixed('Hello', lengthEncoding: LengthEncoding.u16);
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeStringFixed(
    String value, {
    LengthEncoding lengthEncoding = .u8,
    bool allowMalformed = true,
  }) {
    final len = value.length;
    if (len == 0) {
      _writeLength(0, lengthEncoding);
      return;
    }

    final sizeInBytes = lengthEncoding.sizeInBytes;
    _ws.ensureSize(sizeInBytes + len * 3);

    final startOffset = _ws.offset;

    _ws.offset = startOffset + sizeInBytes;

    writeString(value, allowMalformed: allowMalformed);

    final finalOffset = _ws.offset;
    final byteLength = finalOffset - (startOffset + sizeInBytes);

    _ws.offset = startOffset;
    _writeLength(byteLength, lengthEncoding);
    _ws.offset = finalOffset;
  }
}

/// Scatter-gather (zero-copy) output methods for [BinaryWriter].
///
/// Instead of copying every payload into the writer's growing buffer, these
/// methods let the writer accumulate an ordered list of **segments** — its own
/// small owned buffers (headers, scalar fields) interleaved with **borrowed
/// views** ([writeView], no copy) — and yield them as a chunk list
/// ([takeChunks]) or stream them to a sink ([writeTo]). This is the classic
/// `writev`/iovec pattern, ideal for network protocols that emit large borrowed
/// payloads (e.g. an HTTP/2 DATA frame body) that must not be copied.
///
/// The segment list is **lazy** — allocated only on the first [writeView] — so
/// code that never calls [writeView] behaves exactly as before, with zero
/// overhead on the contiguous path.
///
/// Example:
/// ```dart
/// w
///   ..writeUint24(payload.length)  // frame header (owned)
///   ..writeUint8(0x0)              // type = DATA
///   ..writeUint8(endStream ? 0x1 : 0)
///   ..writeUint32(streamId)
///   ..writeView(payload);         // header sealed as a segment, body borrowed
/// w.writeTo(socket.add);          // ordered segments → socket, no payload copy
/// ```
extension BinaryWriterScatterGather on BinaryWriter {
  /// Appends [view] to the output as a **borrowed** segment — its bytes are
  /// **not** copied.
  ///
  /// Any scalar bytes written since the last segment are first sealed as a
  /// preceding owned segment (a tight copy — a header is only tens of bytes),
  /// after which the writer reuses its backing buffer for subsequent writes.
  /// The payload [view] itself is never copied.
  ///
  /// The caller **MUST NOT** mutate [view] until the output is consumed via
  /// [takeChunks] / [takeBytes] / [writeTo] — the writer holds the reference,
  /// not a copy.
  ///
  /// Semantics:
  /// - An empty [view] is a complete no-op — nothing is sealed or appended, and
  ///   the writer stays on the zero-copy contiguous path.
  /// - With no pending scalar bytes (`bytesWritten == 0`), the view is appended
  ///   without an empty owned segment in front of it.
  ///
  /// **After a [writeView], only [takeChunks], [takeBytes], [toBytes],
  /// [writeTo] and [pendingLength] describe the whole output.** [bytesWritten],
  /// [capacity], and the position / random-access surface ([seek], [skip],
  /// [reserve], [shiftBytes], `set*`/`get*`, `operator []`/`[]=`) operate only
  /// on the current unsealed tail: bytes already sealed into segments are not
  /// reachable, so offsets captured before a [writeView] no longer refer to
  /// them. Building and back-patching the *current* (tail) frame's header
  /// before its [writeView] is fine; reaching back into an earlier sealed
  /// header is not.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeView(Uint8List view) {
    _ws._checkNotReleased();

    // An empty view is a complete no-op: it must not allocate the segment list
    // or flip the writer off the zero-copy contiguous path.
    if (view.isEmpty) {
      return;
    }

    final segs = _ws.segments ??= <Uint8List>[];
    final offset = _ws.offset;
    if (offset > 0) {
      // Copy the small owned prefix (a frame header is tens of bytes) into a
      // right-sized segment, then reuse the same backing buffer: no oversized
      // retention, no realloc, and the pooled buffer stays hot.
      final head = Uint8List(offset)..setRange(0, offset, _ws.list);
      segs.add(head);
      _ws.offset = 0;
    }

    segs.add(view);
  }

  /// Returns the ordered output as a list of segments (owned buffers + borrowed
  /// views) and resets the writer (like [takeBytes]).
  ///
  /// Concatenating the returned segments yields exactly what a copying
  /// [takeBytes] would have produced. Borrowed payloads passed to [writeView]
  /// appear as the **same** [Uint8List] instances (no copy).
  ///
  /// If [writeView] was never called, returns a single contiguous chunk (or an
  /// empty list when nothing was written).
  List<Uint8List> takeChunks() {
    _ws._checkNotReleased();

    final segs = _ws.segments;
    final offset = _ws.offset;

    if (segs == null) {
      // Never segmented — one contiguous chunk (a view, like takeBytes).
      final one = Uint8List.sublistView(_ws.list, 0, offset);
      _ws._initializeBuffer();

      // Return a growable list on every path (the segmented path returns the
      // internal growable list too) so callers get a consistent mutable result.
      return one.isEmpty ? <Uint8List>[] : <Uint8List>[one];
    }

    if (offset > 0) {
      // Seal the trailing scalar bytes as a final owned segment. This is a view
      // into the current buffer, which _initializeBuffer() then detaches.
      segs.add(Uint8List.sublistView(_ws.list, 0, offset));
    }
    // _initializeBuffer() nulls _ws.segments; we return the captured list.
    _ws._initializeBuffer();

    return segs;
  }

  /// Streams the ordered segments to [sink] (e.g. `socket.add`) and resets the
  /// writer. Equivalent to `for (final s in takeChunks()) sink(s);`.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeTo(void Function(List<int> bytes) sink) {
    for (final seg in takeChunks()) {
      sink(seg);
    }
  }

  /// The total number of bytes buffered across all sealed scatter-gather
  /// segments plus the current unsealed tail.
  ///
  /// Unlike [bytesWritten] — which reflects only the current backing buffer —
  /// this accounts for bytes moved into segments by [writeView], so it always
  /// equals the length of the concatenated output.
  int get pendingLength {
    final segs = _ws.segments;
    var total = _ws.offset;
    if (segs != null) {
      for (final s in segs) {
        total += s.length;
      }
    }

    return total;
  }
}

/// Random access read/write methods for [BinaryWriter].
///
/// These methods allow reading from and writing to arbitrary positions in the
/// buffer without changing the current write position (offset). This is useful
/// for inspecting already-written data or backpatching values at known offsets.
///
/// **Important:** Unlike [seek], these methods do NOT advance the write
/// position
///
/// — they only access/modify bytes at the specified `position`.
///
/// **Read methods** (`get*`): return values at `position` without modification.
/// **Write methods** (`set*`): overwrite bytes at `position` without changing
/// the current offset.
///
/// **Writing beyond [bytesWritten]:** If you write to a position beyond the
/// current `bytesWritten`, the data is stored in the buffer but will NOT be
/// included in `takeBytes()` or `toBytes()` output. To include such data,
/// advance the offset first using [seek]:
///
/// Example:
/// ```dart
/// final writer = BinaryWriter();
/// writer.writeUint32(0x12345678);  // writes 4 bytes
///
/// // Read at arbitrary position without advancing offset
/// print(writer.getUint32(0));  // 0x12345678
///
/// // Overwrite at arbitrary position
/// writer.setUint32(0, 0xDEADBEEF);
///
/// // Write beyond bytesWritten — data stored but NOT in output
/// writer.setUint32(100, 0xABCDEF00);
/// writer.toBytes().length;  // 4, position 100 is excluded
///
/// // Fix: advance offset first, then write
/// writer.seek(100);
/// writer.setUint32(100, 0xABCDEF00);
/// writer.toBytes().length;  // 104, position 100 is now included
/// ```
extension BinaryWriterRandomAccess on BinaryWriter {
  /// Reads an 8-bit unsigned value at the specified [position] without changing
  /// the current write position.
  ///
  /// Throws [RangeError] if [position] is negative or if the position + size
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getUint8(int position) => _ws.data.getUint8(position);

  /// Reads an 8-bit signed integer at the specified [position] without changing
  /// the current write position.
  ///
  /// Throws [RangeError] if [position] is negative or if the position + size
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getInt8(int position) => _ws.data.getInt8(position);

  /// Reads a 16-bit unsigned integer at the specified [position] without
  /// changing the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 2`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getUint16(int position, [Endian endian = Endian.big]) =>
      _ws.data.getUint16(position, endian);

  /// Reads a 16-bit signed integer at the specified [position] without changing
  /// the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 2`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getInt16(int position, [Endian endian = Endian.big]) =>
      _ws.data.getInt16(position, endian);

  /// Reads a 32-bit unsigned integer at the specified [position] without
  /// changing the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 4`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getUint32(int position, [Endian endian = Endian.big]) =>
      _ws.data.getUint32(position, endian);

  /// Reads a 32-bit signed integer at the specified [position] without changing
  /// the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 4`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getInt32(int position, [Endian endian = Endian.big]) =>
      _ws.data.getInt32(position, endian);

  /// Reads a 64-bit unsigned integer at the specified [position] without
  /// changing the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 8`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getUint64(int position, [Endian endian = Endian.big]) =>
      int64.getUint64(_ws.data, position, endian);

  /// Reads a 64-bit signed integer at the specified [position] without changing
  /// the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 8`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int getInt64(int position, [Endian endian = Endian.big]) =>
      int64.getInt64(_ws.data, position, endian);

  /// Reads a 32-bit floating-point number at the specified [position] without
  /// changing the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 4`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  double getFloat32(int position, [Endian endian = Endian.big]) =>
      _ws.data.getFloat32(position, endian);

  /// Reads a 64-bit floating-point number at the specified [position] without
  /// changing the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 8`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  double getFloat64(int position, [Endian endian = Endian.big]) =>
      _ws.data.getFloat64(position, endian);

  /// Writes an 8-bit unsigned value at the specified [position] without
  /// changing the current write position.
  ///
  /// Throws [RangeError] if [position] is negative or if the position + size
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void setUint8(int position, int value) {
    _checkRange(value, 0, 255, 'Uint8');
    _ws.list[position] = value;
  }

  /// Writes an 8-bit signed value at the specified [position] without changing
  /// the current write position.
  ///
  /// Throws [RangeError] if [position] is negative or if the position + size
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void setInt8(int position, int value) {
    _checkRange(value, -128, 127, 'Int8');
    _ws.list[position] = value;
  }

  /// Writes a 16-bit unsigned integer at the specified [position] without
  /// changing the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 2`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void setUint16(int position, int value, [Endian endian = Endian.big]) {
    _checkRange(value, 0, 65535, 'Uint16');
    _ws.data.setUint16(position, value, endian);
  }

  /// Writes a 16-bit signed integer at the specified [position] without
  /// changing the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 2`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void setInt16(int position, int value, [Endian endian = Endian.big]) {
    _checkRange(value, -32768, 32767, 'Int16');
    _ws.data.setInt16(position, value, endian);
  }

  /// Writes a 32-bit unsigned integer at the specified [position] without
  /// changing the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 4`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void setUint32(int position, int value, [Endian endian = Endian.big]) {
    _checkRange(value, 0, 4294967295, 'Uint32');
    _ws.data.setUint32(position, value, endian);
  }

  /// Writes a 32-bit signed integer at the specified [position] without
  /// changing the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 4`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void setInt32(int position, int value, [Endian endian = Endian.big]) {
    _checkRange(value, -2147483648, 2147483647, 'Int32');
    _ws.data.setInt32(position, value, endian);
  }

  /// Writes a 64-bit unsigned integer at the specified [position] without
  /// changing the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 8`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void setUint64(int position, int value, [Endian endian = Endian.big]) {
    _checkRange(value, 0, kMaxInt64, 'Uint64');
    int64.setUint64(_ws.data, position, value, endian);
  }

  /// Writes a 64-bit signed integer at the specified [position] without
  /// changing the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 8`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void setInt64(int position, int value, [Endian endian = Endian.big]) {
    _checkRange(value, kMinInt64, kMaxInt64, 'Int64');
    int64.setInt64(_ws.data, position, value, endian);
  }

  /// Writes a 32-bit floating-point number at the specified [position] without
  /// changing the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 4`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void setFloat32(int position, double value, [Endian endian = Endian.big]) {
    _ws.data.setFloat32(position, value, endian);
  }

  /// Writes a 64-bit floating-point number at the specified [position] without
  /// changing the current write position.
  ///
  /// [endian] specifies byte order (defaults to big-endian).
  ///
  /// Throws [RangeError] if [position] is negative or if `position + 8`
  /// exceeds the buffer [capacity].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void setFloat64(int position, double value, [Endian endian = Endian.big]) {
    _ws.data.setFloat64(position, value, endian);
  }
}

/// Position management methods for [BinaryWriter].
///
/// Controls the write position (offset) within the buffer and provides
/// utilities for the "Reserve & Backpatch" pattern.
///
/// **Key methods:**
/// - [seek]: move to any position within written bytes
/// - [skip]: advance position without writing (reserve space)
/// - [reserve]: reserve space and return starting position
/// - [shiftBytes]: compact buffer by shifting payload left
///
/// **Reserve & Backpatch pattern:**
/// ```dart
/// final headerPos = writer.reserve(8);  // Reserve 8 bytes for header
/// writer.writeUint32(0x12345678);       // Write payload
///
/// // Backpatch header at reserved position
/// writer.seek(headerPos);
/// writer.writeUint32(0xCAFEBABE);
/// ```
///
/// **Compacting reserved space:**
/// ```dart
/// final headerPos = writer.reserve(8);
/// writer.writeUint32(0x11111111);
/// writer.writeUint32(0x22222222);
/// // Shift payload left to overwrite unused reserved space
/// writer.shiftBytes(headerPos + 2, writer.bytesWritten, 0);
/// ```
extension BinaryWriterPosition on BinaryWriter {
  /// Sets the write position to the specified byte offset.
  ///
  /// Subsequent writes will start from this new position.
  /// Use to go back and overwrite data, or to skip ahead.
  ///
  /// Throws [RangeError] if [position] is negative or exceeds [bytesWritten].
  ///
  /// Example:
  /// ```dart
  /// writer.writeUint32(42);
  /// writer.writeUint32(100);
  /// writer.seek(0);  // Go back to the beginning
  /// writer.writeUint32(99);  // Overwrite 42 with 99
  /// ```
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void seek(int position) {
    if (position < 0 || position > _ws.offset) {
      throw RangeError.range(position, 0, _ws.offset, 'position');
    }

    _ws.offset = position;
  }

  /// Advances the write position by [count] bytes without writing data.
  ///
  /// The skipped bytes may contain garbage. This is primarily used to reserve
  /// space for a header that will be written later
  /// (Reserve & Backpatch pattern).
  ///
  /// Throws [RangeError] if [count] is negative.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void skip(int count) {
    if (count < 0) {
      throw RangeError.value(count, 'count', 'must be non-negative');
    }

    if (count == 0) {
      return;
    }

    _ws
      ..ensureSize(count)
      ..offset += count;
  }

  /// Reserves [count] bytes for later backpatching and returns the starting
  /// offset of the reserved block.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int reserve(int count) {
    final currentOffset = _ws.offset;
    skip(count);

    return currentOffset;
  }

  /// Shifts a block of written bytes within the buffer.
  ///
  /// Used for the "Reserve & Backpatch" pattern when the reserved header space
  /// was larger than actually needed. This allows shifting the payload left to
  /// overwrite the unused reserved space, avoiding a new array allocation.
  ///
  /// [start] - The starting index of the block to shift.
  /// [end] - The ending index (exclusive) of the block to shift.
  /// [target] - The index where the block should be moved to
  ///   (must be <= start).
  ///
  /// **Contract (debug-only):** the arguments must satisfy
  /// `0 <= target <= start <= end <= bytesWritten`. These invariants are
  /// checked with [assert]s, so they are enforced in debug/test builds but
  /// compiled out in release. This keeps the hot "Reserve & Backpatch" path
  /// allocation- and branch-free in production; callers are responsible for
  /// passing valid ranges. Violating the contract in release mode results in
  /// undefined behavior (buffer corruption or a low-level error from the
  /// underlying copy).
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void shiftBytes(int start, int end, int target) {
    assert(start >= 0, 'start must be non-negative');
    assert(end >= start, 'end must be >= start');
    assert(end <= _ws.offset, 'end exceeds current bytesWritten');
    assert(target >= 0, 'target must be non-negative');
    assert(target <= start, 'target must be <= start (can only shift left)');

    final length = end - start;
    if (length == 0) {
      return;
    }

    final list = _ws.list;
    if (length <= 8) {
      // Cheaper than a call for a handful of bytes, e.g. a small extension.
      for (var i = 0; i < length; i++) {
        list[target + i] = list[start + i];
      }
    } else {
      list.setRange(target, target + length, list, start);
    }

    if (end == _ws.offset) {
      _ws.offset = target + length;
    }
  }

  /// Opens a gap of [count] bytes at [position] by moving everything written
  /// after it to the right.
  ///
  /// The counterpart of [shiftBytes] for a header that turned out to be larger
  /// than the reserved space. The gap keeps whatever bytes were there; fill it
  /// with the `set*` methods.
  ///
  /// Throws [RangeError] if [position] is outside `0..bytesWritten` or [count]
  /// is negative.
  ///
  /// Example:
  /// ```dart
  /// final start = writer.reserve(1);
  /// writer.writeString(text);
  /// writer.insertGap(start + 1, 2); // the length needs 3 bytes, not 1
  /// ```
  void insertGap(int position, int count) {
    final end = _ws.offset;
    RangeError.checkValueInInterval(position, 0, end, 'position');
    RangeError.checkNotNegative(count, 'count');

    _ws.ensureSize(count);
    _ws.list.setRange(position + count, end + count, _ws.list, position);
    _ws.offset = end + count;
  }
}

/// Writing a one-byte tag together with the number it describes.
///
/// Self-describing formats such as MessagePack and CBOR put a type byte in
/// front of every value. Each method here produces the same bytes as
/// `writeUint8(tag)` followed by the matching `write*` call, but reserves space
/// for both at once, which is noticeably cheaper on a hot path.
///
/// Example:
/// ```dart
/// writer.writeTaggedUint16(0xCD, 1000); // CD 03 E8
/// ```
extension BinaryWriterTagged on BinaryWriter {
  /// Writes the byte [tag] followed by [value] as an unsigned 8-bit integer.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeTaggedUint8(int tag, int value) {
    _checkRange(tag, 0, 255, 'tag');
    _checkRange(value, 0, 255, 'Uint8');

    _ws.ensureSize(2);
    final offset = _ws.offset;
    _ws.list[offset] = tag;
    _ws.list[offset + 1] = value;
    _ws.offset = offset + 2;
  }

  /// Writes the byte [tag] followed by [value] as an unsigned 16-bit integer.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeTaggedUint16(
    int tag,
    int value, [
    Endian endian = .big,
  ]) {
    _checkRange(tag, 0, 255, 'tag');
    _checkRange(value, 0, 65535, 'Uint16');

    _ws.ensureSize(3);
    final offset = _ws.offset;
    _ws.list[offset] = tag;
    _ws.data.setUint16(offset + 1, value, endian);
    _ws.offset = offset + 3;
  }

  /// Writes the byte [tag] followed by [value] as an unsigned 32-bit integer.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeTaggedUint32(
    int tag,
    int value, [
    Endian endian = .big,
  ]) {
    _checkRange(tag, 0, 255, 'tag');
    _checkRange(value, 0, 4294967295, 'Uint32');

    _ws.ensureSize(5);
    final offset = _ws.offset;
    _ws.list[offset] = tag;
    _ws.data.setUint32(offset + 1, value, endian);
    _ws.offset = offset + 5;
  }

  /// Writes the byte [tag] followed by [value] as an unsigned 64-bit integer.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeTaggedUint64(
    int tag,
    int value, [
    Endian endian = .big,
  ]) {
    _checkRange(tag, 0, 255, 'tag');
    _checkRange(value, 0, kMaxInt64, 'Uint64');

    _ws.ensureSize(9);
    final offset = _ws.offset;
    _ws.list[offset] = tag;
    int64.setUint64(_ws.data, offset + 1, value, endian);
    _ws.offset = offset + 9;
  }

  /// Writes the byte [tag] followed by [value] as a signed 8-bit integer.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeTaggedInt8(int tag, int value) {
    _checkRange(tag, 0, 255, 'tag');
    _checkRange(value, -128, 127, 'Int8');

    _ws.ensureSize(2);
    final offset = _ws.offset;
    _ws.list[offset] = tag;
    _ws.list[offset + 1] = value;
    _ws.offset = offset + 2;
  }

  /// Writes the byte [tag] followed by [value] as a signed 16-bit integer.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeTaggedInt16(
    int tag,
    int value, [
    Endian endian = .big,
  ]) {
    _checkRange(tag, 0, 255, 'tag');
    _checkRange(value, -32768, 32767, 'Int16');

    _ws.ensureSize(3);
    final offset = _ws.offset;
    _ws.list[offset] = tag;
    _ws.data.setInt16(offset + 1, value, endian);
    _ws.offset = offset + 3;
  }

  /// Writes the byte [tag] followed by [value] as a signed 32-bit integer.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeTaggedInt32(
    int tag,
    int value, [
    Endian endian = .big,
  ]) {
    _checkRange(tag, 0, 255, 'tag');
    _checkRange(value, -2147483648, 2147483647, 'Int32');

    _ws.ensureSize(5);
    final offset = _ws.offset;
    _ws.list[offset] = tag;
    _ws.data.setInt32(offset + 1, value, endian);
    _ws.offset = offset + 5;
  }

  /// Writes the byte [tag] followed by [value] as a signed 64-bit integer.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeTaggedInt64(
    int tag,
    int value, [
    Endian endian = .big,
  ]) {
    _checkRange(tag, 0, 255, 'tag');
    _checkRange(value, kMinInt64, kMaxInt64, 'Int64');

    _ws.ensureSize(9);
    final offset = _ws.offset;
    _ws.list[offset] = tag;
    int64.setInt64(_ws.data, offset + 1, value, endian);
    _ws.offset = offset + 9;
  }

  /// Writes the byte [tag] followed by [value] as a 32-bit float.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeTaggedFloat32(
    int tag,
    double value, [
    Endian endian = .big,
  ]) {
    _checkRange(tag, 0, 255, 'tag');

    _ws.ensureSize(5);
    final offset = _ws.offset;
    _ws.list[offset] = tag;
    _ws.data.setFloat32(offset + 1, value, endian);
    _ws.offset = offset + 5;
  }

  /// Writes the byte [tag] followed by [value] as a 64-bit float.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void writeTaggedFloat64(
    int tag,
    double value, [
    Endian endian = .big,
  ]) {
    _checkRange(tag, 0, 255, 'tag');

    _ws.ensureSize(9);
    final offset = _ws.offset;
    _ws.list[offset] = tag;
    _ws.data.setFloat64(offset + 1, value, endian);
    _ws.offset = offset + 9;
  }
}

/// Internal methods for [BinaryWriter].
extension _BinaryWriterInternal on BinaryWriter {
  /// Concatenates all sealed scatter-gather `segments` and the current tail
  /// into one contiguous buffer (a copy). Callers guarantee `segments != null`.
  Uint8List _flattenSegments() {
    final segs = _ws.segments!;
    final offset = _ws.offset;

    final result = Uint8List(pendingLength);
    var pos = 0;
    for (final s in segs) {
      result.setRange(pos, pos + s.length, s);
      pos += s.length;
    }

    if (offset > 0) {
      result.setRange(pos, pos + offset, _ws.list);
    }

    return result;
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int _varIntSize(int value) => switch (value) {
    < 0x80 => 1,
    < 0x4000 => 2,
    < 0x200000 => 3,
    < 0x10000000 => 4,
    _ => 5,
  };

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void _writeLength(int length, LengthEncoding encoding) {
    switch (encoding) {
      case .u8:
        writeUint8(length);
      case .u16:
        writeUint16(length);
      case .u32:
        writeUint32(length);
      case .u64:
        writeUint64(length);
    }
  }

  /// Handles malformed UTF-16 sequences (lone surrogates).
  ///
  /// If [allow] is false, throws [FormatException].
  /// Otherwise, writes the Unicode replacement character U+FFFD (�)
  /// encoded as UTF-8: 0xEF 0xBF 0xBD
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  int _handleMalformed(String v, int i, int offset, bool allow) {
    if (!allow) {
      throw FormatException('Invalid UTF-16: lone surrogate at index $i', v, i);
    }
    // Write UTF-8 encoding of U+FFFD replacement character (�)
    final list = _ws.list;
    list[offset] = 0xEF;
    list[offset + 1] = 0xBF;
    list[offset + 2] = 0xBD;

    return offset + 3;
  }

  @pragma('vm:prefer-inline')
  void _checkRange(int value, int min, int max, String typeName) {
    if (value < min || value > max) {
      _throwOutOfRange(value, min, max, typeName);
    }
  }

  /// Kept out of line so that inlined writes stay small.
  @pragma('vm:never-inline')
  Never _throwOutOfRange(int value, int min, int max, String typeName) =>
      throw RangeError.range(value, min, max, typeName);
}

final _emptyByteData = ByteData(0);

/// Internal state holder for [BinaryWriter].
///
/// Manages the underlying buffer, capacity tracking, and expansion logic.
/// Separated from the extension type to allow efficient inline operations.
final class _WriterState {
  _WriterState(int initialBufferSize)
    : this._(
        _validateInitialBufferSize(initialBufferSize),
        Uint8List((initialBufferSize + 63) & ~63),
      );

  _WriterState._(this._size, this.list)
    : _isReleased = false,
      capacity = list.length,
      offset = 0,
      data = ByteData.sublistView(list);

  /// Takes over the buffer of [other], starting empty.
  _WriterState._adopt(_WriterState other)
    : _size = other._size,
      _isReleased = false,
      capacity = other.capacity,
      offset = 0,
      list = other.list,
      data = other.data;

  static int _validateInitialBufferSize(int value) {
    if (value <= 0) {
      throw RangeError.value(
        value,
        'initialBufferSize',
        'Initial buffer size must be positive',
      );
    }
    return value;
  }

  /// Current write position in the buffer.
  int offset;

  /// Cached buffer capacity to avoid repeated length checks.
  int capacity;

  /// Underlying byte buffer.
  Uint8List list;

  /// ByteData view of the underlying buffer for efficient writes.
  ByteData data;

  /// Initial buffer size.
  final int _size;

  /// Whether this writer was given back to a pool and lost its buffer.
  bool _isReleased;

  /// Sealed scatter-gather output segments (owned prefixes + borrowed views).
  ///
  /// `null` until the first `BinaryWriter.writeView` — the contiguous fast path
  /// pays nothing (no allocation, no branch on the numeric write path).
  List<Uint8List>? segments;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void _initializeBuffer() {
    final alignedSize = (_size + 63) & ~63;
    list = Uint8List(alignedSize);
    data = list.buffer.asByteData();
    capacity = alignedSize;
    offset = 0;
    _isReleased = false;
    // Scatter-gather segments must not survive a reset: a retained segment
    // would leak borrowed payload views or emit stale data on reuse.
    segments = null;
  }

  /// Moves the buffer into a new state and leaves this one without any.
  ///
  /// The pool stores the returned state, so whoever still holds the old writer
  /// cannot reach a buffer that now belongs to someone else. Zero capacity
  /// sends every later write into [_expand], which reports the misuse; the
  /// regular write path needs no extra check.
  _WriterState _release() {
    final next = _WriterState._adopt(this);

    _isReleased = true;
    list = emptyUintList_;
    data = _emptyByteData;
    capacity = 0;
    offset = 0;
    segments = null;

    return next;
  }

  void _checkNotReleased() {
    if (_isReleased) {
      throw StateError(
        'This BinaryWriter was released to its pool and cannot be used.',
      );
    }
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void ensureSize(int size) {
    if (offset + size > capacity) {
      _expand(size);
    }
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void ensureOneByte() {
    if (offset + 1 > capacity) {
      _expand(1);
    }
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void ensureTwoBytes() {
    if (offset + 2 > capacity) {
      _expand(2);
    }
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void ensureFourBytes() {
    if (offset + 4 > capacity) {
      _expand(4);
    }
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  void ensureEightBytes() {
    if (offset + 8 > capacity) {
      _expand(8);
    }
  }

  /// Expands the buffer to accommodate additional data.
  ///
  /// Uses exponential growth (1.5x) for better memory efficiency,
  /// but ensures the buffer is always large enough for the requested size.
  @pragma('vm:never-inline')
  void _expand(int size) {
    _checkNotReleased();

    final req = offset + size;
    // Grow by 1.5x (exponential growth with better memory efficiency)
    var newCapacity = capacity + (capacity >> 1);

    // Ensure we meet the minimum requirement
    if (newCapacity < req) {
      newCapacity = req;
    }
    // Align to 64-byte boundary
    newCapacity = (newCapacity + 63) & ~63;

    list = Uint8List(newCapacity)..setRange(0, offset, list);

    data = list.buffer.asByteData();
    capacity = newCapacity;
  }
}

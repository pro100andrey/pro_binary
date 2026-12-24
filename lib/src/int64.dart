import 'dart:typed_data';

/// Whether `int` is a JavaScript number (dart2js and DDC). There
/// `ByteData`'s own 64-bit accessors throw [UnsupportedError].
///
/// This is a compile-time constant, so native and WebAssembly builds drop the
/// JavaScript branches below entirely.
const bool isJs = identical(0, 0.0);

const _twoPow32 = 0x100000000;

/// Reads an unsigned 64-bit integer from [data] at [offset].
///
/// On JavaScript, throws [UnsupportedError] if the value is above 2^53 - 1:
/// failing is safer than returning a silently rounded number.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
int getUint64(ByteData data, int offset, Endian endian) => isJs
    ? _getJs(data, offset, endian, signed: false)
    : data.getUint64(offset, endian);

/// Reads a signed 64-bit integer from [data] at [offset].
///
/// On JavaScript, throws [UnsupportedError] if the value is outside
/// ±(2^53 - 1).
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
int getInt64(ByteData data, int offset, Endian endian) => isJs
    ? _getJs(data, offset, endian, signed: true)
    : data.getInt64(offset, endian);

/// Writes [value] into [data] at [offset] as an unsigned 64-bit integer.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
void setUint64(ByteData data, int offset, int value, Endian endian) => isJs
    ? _setJs(data, offset, value, endian)
    : data.setUint64(offset, value, endian);

/// Writes [value] into [data] at [offset] as a signed 64-bit integer.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
void setInt64(ByteData data, int offset, int value, Endian endian) => isJs
    ? _setJs(data, offset, value, endian)
    : data.setInt64(offset, value, endian);

int _getJs(ByteData data, int offset, Endian endian, {required bool signed}) {
  final isBig = endian == Endian.big;
  final highOffset = isBig ? offset : offset + 4;
  final high = signed
      ? data.getInt32(highOffset, endian)
      : data.getUint32(highOffset, endian);
  final low = data.getUint32(isBig ? offset + 4 : offset, endian);

  return _combine(high, low, offset);
}

/// Joins the signed [high] and unsigned [low] halves of a 64-bit integer that
/// was read at [offset].
int _combine(int high, int low, int offset) {
  // ±(2^53 - 1) means high is within -2^21..2^21 - 1, and -2^53 itself
  // (high == -2^21, low == 0) is already out of range.
  if (high > 0x1FFFFF || high < -0x200000 || (high == -0x200000 && low == 0)) {
    throw UnsupportedError(
      '64-bit integer at offset $offset does not fit into a JavaScript number '
      'without losing precision.',
    );
  }

  return high * _twoPow32 + low;
}

void _setJs(ByteData data, int offset, int value, Endian endian) {
  // Flooring keeps `low` non-negative, which yields two's complement for
  // negative values.
  final high = (value / _twoPow32).floor();
  final low = value - high * _twoPow32;
  final isBig = endian == Endian.big;

  data
    ..setInt32(isBig ? offset : offset + 4, high, endian)
    ..setUint32(isBig ? offset + 4 : offset, low, endian);
}

/// Writes [value] into [list] at [offset] as a VarInt, ZigZag-encoded if
/// [zigZag] is set, and returns the offset after it.
///
/// Produces the same bytes as 64-bit arithmetic does, but only needs 32-bit
/// operations, which is all JavaScript has. ZigZag doubles the value, so the
/// encoded number may not even be representable there and is never formed.
///
/// [value] must be within ±(2^53 - 1).
int setVarInt(Uint8List list, int offset, int value, {required bool zigZag}) {
  // ZigZag stores the sign in the lowest bit, followed by `value` or `~value`.
  final isInverted = zigZag && value < 0;
  final bits = isInverted ? -value - 1 : value;

  // Flooring yields two's complement for negative values, as in `_setJs`.
  final bitsHigh = (bits / _twoPow32).floor();
  var low = bits - bitsHigh * _twoPow32;
  var high = bitsHigh & 0xFFFFFFFF;

  if (zigZag) {
    high = (high << 1) | (low >>> 31);
    low = ((low << 1) & 0xFFFFFFFF) | (isInverted ? 1 : 0);
  }

  var position = offset;
  while (high != 0 || low >= 0x80) {
    list[position++] = (low & 0x7F) | 0x80;
    low = (low >>> 7) | ((high & 0x7F) << 25);
    high >>>= 7;
  }
  list[position++] = low;

  return position;
}

/// Decodes the VarInt that takes up the bytes of [list] from [start] to [end],
/// at most 10 of them. The counterpart of [setVarInt].
///
/// Throws [UnsupportedError] if the value is outside ±(2^53 - 1).
int getVarInt(Uint8List list, int start, int end, {required bool zigZag}) {
  var low = 0;
  var high = 0;

  for (var i = start, shift = 0; i < end; i++, shift += 7) {
    final bits = list[i] & 0x7F;

    if (shift < 28) {
      low |= bits << shift;
    } else if (shift == 28) {
      // The fifth byte is split between the halves.
      low |= (bits & 0x0F) << 28;
      high = bits >>> 4;
    } else {
      high |= (bits << (shift - 32)) & 0xFFFFFFFF;
    }
  }

  if (zigZag) {
    final isInverted = low.isOdd;
    low = (low >>> 1) | ((high & 1) << 31);
    high >>>= 1;

    return isInverted
        ? _combine(-high - 1, 0xFFFFFFFF - low, start)
        : _combine(high, low, start);
  }

  return _combine(high >= 0x80000000 ? high - _twoPow32 : high, low, start);
}

import 'dart:typed_data';

/// Whether `int` is a JavaScript number (dart2js and DDC). There
/// `ByteData`'s own 64-bit accessors throw [UnsupportedError].
///
/// This is a compile-time constant, so native and WebAssembly builds drop the
/// JavaScript branches below entirely.
const bool _isJs = identical(0, 0.0);

const _twoPow32 = 0x100000000;

/// Reads an unsigned 64-bit integer from [data] at [offset].
///
/// On JavaScript, throws [UnsupportedError] if the value is above 2^53 - 1:
/// failing is safer than returning a silently rounded number.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
int getUint64(ByteData data, int offset, Endian endian) => _isJs
    ? _getJs(data, offset, endian, signed: false)
    : data.getUint64(offset, endian);

/// Reads a signed 64-bit integer from [data] at [offset].
///
/// On JavaScript, throws [UnsupportedError] if the value is outside
/// ±(2^53 - 1).
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
int getInt64(ByteData data, int offset, Endian endian) => _isJs
    ? _getJs(data, offset, endian, signed: true)
    : data.getInt64(offset, endian);

/// Writes [value] into [data] at [offset] as an unsigned 64-bit integer.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
void setUint64(ByteData data, int offset, int value, Endian endian) => _isJs
    ? _setJs(data, offset, value, endian)
    : data.setUint64(offset, value, endian);

/// Writes [value] into [data] at [offset] as a signed 64-bit integer.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
void setInt64(ByteData data, int offset, int value, Endian endian) => _isJs
    ? _setJs(data, offset, value, endian)
    : data.setInt64(offset, value, endian);

int _getJs(ByteData data, int offset, Endian endian, {required bool signed}) {
  final isBig = endian == Endian.big;
  final highOffset = isBig ? offset : offset + 4;
  final high = signed
      ? data.getInt32(highOffset, endian)
      : data.getUint32(highOffset, endian);
  final low = data.getUint32(isBig ? offset + 4 : offset, endian);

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

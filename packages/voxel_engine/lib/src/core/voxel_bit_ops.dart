// Shared 32-bit bitmask helpers for greedy meshing and hierarchical occupancy.
// Safe on native 64-bit VMs, dart2wasm, and dart2js (32-bit bitwise ops).
import 'dart:typed_data';

/// Count trailing zeros of a non-zero 32-bit unsigned mask.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
@pragma('wasm:prefer-inline')
int ctz32(int bits) => (bits & -bits).toUnsigned(32).bitLength - 1;

/// Returns a 32-bit mask with [count] contiguous 1-bits (`1..32`) starting at [start] (`0..31`).
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
@pragma('wasm:prefer-inline')
int bitRange32(int start, int count) => count >= 32 ? 0xFFFFFFFF : (((1 << count) - 1) << start).toUnsigned(32);

/// Transposes a `32 × 32` bit matrix stored as 32 consecutive `uint32` words
/// in [m] in place (`out[col]` receives bit `row` from `in[row]` bit `col`).
void transpose32x32(Uint32List m) {
  for (var k = 0; k < 16; k++) {
    final a = m[k];
    final b = m[k + 16];
    final t = ((a >>> 16) ^ b) & 0x0000FFFF;
    m[k + 16] = (b ^ t).toUnsigned(32);
    m[k] = (a ^ (t << 16)).toUnsigned(32);
  }
  for (var base = 0; base < 32; base += 16) {
    for (var k = base; k < base + 8; k++) {
      final a = m[k];
      final b = m[k + 8];
      final t = ((a >>> 8) ^ b) & 0x00FF00FF;
      m[k + 8] = (b ^ t).toUnsigned(32);
      m[k] = (a ^ (t << 8)).toUnsigned(32);
    }
  }
  for (var base = 0; base < 32; base += 8) {
    for (var k = base; k < base + 4; k++) {
      final a = m[k];
      final b = m[k + 4];
      final t = ((a >>> 4) ^ b) & 0x0F0F0F0F;
      m[k + 4] = (b ^ t).toUnsigned(32);
      m[k] = (a ^ (t << 4)).toUnsigned(32);
    }
  }
  for (var base = 0; base < 32; base += 4) {
    for (var k = base; k < base + 2; k++) {
      final a = m[k];
      final b = m[k + 2];
      final t = ((a >>> 2) ^ b) & 0x33333333;
      m[k + 2] = (b ^ t).toUnsigned(32);
      m[k] = (a ^ (t << 2)).toUnsigned(32);
    }
  }
  for (var k = 0; k < 32; k += 2) {
    final a = m[k];
    final b = m[k + 1];
    final t = ((a >>> 1) ^ b) & 0x55555555;
    m[k + 1] = (b ^ t).toUnsigned(32);
    m[k] = (a ^ (t << 1)).toUnsigned(32);
  }
}

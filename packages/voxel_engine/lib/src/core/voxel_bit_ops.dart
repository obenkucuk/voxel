/// Shared 32-bit bitmask helpers for greedy meshing and hierarchical occupancy.
/// Safe on native 64-bit VMs, dart2wasm, and dart2js (32-bit bitwise ops).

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

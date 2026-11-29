import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:voxel_engine/meshing.dart';

void main() {
  Uint16List filledMask(int value) => Uint16List(8)..fillRange(0, 8, value);

  test('sealed opaque cave walls remain visible while chunks behind them are culled', () {
    final culler = TerrainVisibilityCuller();
    // 5x1 strip of chunks at cz = 0: cx = 0..4.
    // Camera in cx = 0 (open air), cx = 1 is completely solid (0x0000), cx = 2..4 are open caves behind the wall.
    final masks = <int, Uint16List>{
      0: filledMask(SectionVisibilityMask.all.raw),
      1: filledMask(SectionVisibilityMask.none.raw),
      2: filledMask(SectionVisibilityMask.all.raw),
      3: filledMask(SectionVisibilityMask.all.raw),
      4: filledMask(SectionVisibilityMask.all.raw),
    };

    final visible = culler.cull(
      cameraX: 8,
      cameraY: 32,
      cameraZ: 8,
      minCx: 0,
      maxCx: 4,
      minCz: 0,
      maxCz: 0,
      sectionMasksAt: (cx, cz) => masks[cx],
    );

    expect(visible, 2);
    expect(culler.isChunkVisible(0, 0), isTrue);
    expect(culler.isChunkVisible(1, 0), isTrue, reason: 'Solid wall chunk itself must still render');
    expect(culler.isChunkVisible(2, 0), isFalse);
    expect(culler.isChunkVisible(3, 0), isFalse);
    expect(culler.isChunkVisible(4, 0), isFalse);
  });

  test('opening a single face-pair portal propagates visibility behind the wall', () {
    final culler = TerrainVisibilityCuller();
    final wall = filledMask(SectionVisibilityMask.none.raw);
    // Connect -X (face 2) <-> +X (face 3) in section sy = 2 (y = 32..47).
    final bit = TerrainVisibilityBuilder.pairBit[2 * 6 + 3];
    wall[2] = 1 << bit;

    final masks = <int, Uint16List>{
      0: filledMask(SectionVisibilityMask.all.raw),
      1: wall,
      2: filledMask(SectionVisibilityMask.all.raw),
      3: filledMask(SectionVisibilityMask.all.raw),
    };

    final visible = culler.cull(
      cameraX: 8,
      cameraY: 36,
      cameraZ: 8,
      minCx: 0,
      maxCx: 3,
      minCz: 0,
      maxCz: 0,
      sectionMasksAt: (cx, cz) => masks[cx],
    );

    expect(visible, 4);
    expect(culler.isChunkVisible(2, 0), isTrue);
    expect(culler.isChunkVisible(3, 0), isTrue);
    expect(culler.visibleSectionBits(1, 0) & (1 << 2), isNonZero);
  });

  test('camera above y=128 sees sky-exposed chunks and respects frustum callback', () {
    final culler = TerrainVisibilityCuller();
    final masks = <(int, int), Uint16List>{
      for (var cx = 0; cx < 3; cx++)
        for (var cz = 0; cz < 3; cz++) (cx, cz): filledMask(SectionVisibilityMask.all.raw),
    };

    final allVisible = culler.cull(
      cameraX: 24,
      cameraY: 160,
      cameraZ: 24,
      minCx: 0,
      maxCx: 2,
      minCz: 0,
      maxCz: 2,
      sectionMasksAt: (cx, cz) => masks[(cx, cz)],
    );
    expect(allVisible, 9);

    // Frustum only includes cx == 0 (minX < 16).
    final frustumVisible = culler.cull(
      cameraX: 8,
      cameraY: 40,
      cameraZ: 24,
      minCx: 0,
      maxCx: 2,
      minCz: 0,
      maxCz: 2,
      sectionMasksAt: (cx, cz) => masks[(cx, cz)],
      intersectsFrustum: (minX, minY, minZ, maxX, maxY, maxZ) => minX < 16.0,
    );
    expect(frustumVisible, 3);
    expect(culler.isChunkVisible(0, 1), isTrue);
    expect(culler.isChunkVisible(1, 1), isFalse);
    expect(culler.isChunkVisible(2, 1), isFalse);
  });
}

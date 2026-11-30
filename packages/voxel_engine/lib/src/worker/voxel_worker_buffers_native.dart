import 'dart:isolate';
import 'dart:typed_data';

import '../core/voxel_chunk.dart';
import '../core/voxel_coords.dart';
import '../core/voxel_model.dart';

/// Packs [bytes] into a [TransferableTypedData] for zero-copy isolate transfer.
Object packBytes(Uint8List bytes) => TransferableTypedData.fromList([bytes]);

/// Materializes a [Uint8List] from a packed [TransferableTypedData] [data].
Uint8List unpackBytes(Object data) => (data as TransferableTypedData).materialize().asUint8List();

/// Packs [model] into a single [TransferableTypedData] binary buffer for O(1)
/// isolate transfer, retaining chunk insertion order, revisions, and
/// durability overrides directly on native platforms.
Object packModel(VoxelModel model) {
  final parts = <TypedData>[];
  final header = ByteData(40)
    ..setUint32(0, model.width, Endian.host)
    ..setUint32(4, model.height, Endian.host)
    ..setUint32(8, model.depth, Endian.host)
    ..setUint32(12, model.chunkCount, Endian.host)
    ..setUint64(16, model.revision, Endian.host)
    ..setUint64(24, model.lastNonRemovalRevision, Endian.host)
    ..setUint64(32, model.durabilityRevision, Endian.host);
  parts.add(header);
  for (final key in model.chunkKeys) {
    final chunk = model.chunkReader(key) as VoxelChunk;
    final snap = chunk.snapshotBytes();
    final durCount = chunk.durabilityPayloadCount;
    final chunkMeta = ByteData(28 + durCount * 8)
      ..setUint32(0, key.x, Endian.host)
      ..setUint32(4, key.y, Endian.host)
      ..setUint32(8, key.z, Endian.host)
      ..setUint32(12, snap.length, Endian.host)
      ..setUint32(16, durCount, Endian.host)
      ..setUint64(20, chunk.revision, Endian.host);
    if (durCount > 0) {
      var durOffset = 28;
      for (final entry in chunk.durabilityEntries) {
        chunkMeta
          ..setUint32(durOffset, entry.key, Endian.host)
          ..setUint32(durOffset + 4, entry.value, Endian.host);
        durOffset += 8;
      }
    }
    parts
      ..add(chunkMeta)
      ..add(snap);
  }
  return TransferableTypedData.fromList(parts);
}

/// Unpacks a [VoxelModel] received across an isolate boundary from [data],
/// handling both binary [TransferableTypedData] buffers and direct [VoxelModel]
/// fallbacks.
VoxelModel unpackModel(Object data) {
  if (data is VoxelModel) return data;
  final bytes = (data as TransferableTypedData).materialize().asUint8List();
  final view = ByteData.sublistView(bytes);
  final width = view.getUint32(0, Endian.host);
  final height = view.getUint32(4, Endian.host);
  final depth = view.getUint32(8, Endian.host);
  final chunkCount = view.getUint32(12, Endian.host);
  final revision = view.getUint64(16, Endian.host);
  final lastNonRemovalRevision = view.getUint64(24, Endian.host);
  final durabilityRevision = view.getUint64(32, Endian.host);
  var offset = 40;
  final chunks = <({ChunkKey key, VoxelChunk chunk})>[];
  for (var i = 0; i < chunkCount; i++) {
    final cx = view.getUint32(offset, Endian.host);
    final cy = view.getUint32(offset + 4, Endian.host);
    final cz = view.getUint32(offset + 8, Endian.host);
    final snapLen = view.getUint32(offset + 12, Endian.host);
    final durCount = view.getUint32(offset + 16, Endian.host);
    final chunkRev = view.getUint64(offset + 20, Endian.host);
    offset += 28;
    final durEntriesOffset = offset;
    offset += durCount * 8;
    final snapBytes = Uint8List.sublistView(bytes, offset, offset + snapLen);
    offset += snapLen;
    final chunk = VoxelChunk.fromSnapshotBytes(snapBytes)..revision = chunkRev;
    for (var d = 0; d < durCount; d++) {
      final localIndex = view.getUint32(durEntriesOffset + d * 8, Endian.host);
      final value = view.getUint32(durEntriesOffset + d * 8 + 4, Endian.host);
      chunk.setDurabilityOverride(localIndex, value);
    }
    chunks.add((key: (x: cx, y: cy, z: cz), chunk: chunk));
  }
  return VoxelModel.fromTransferredChunks(
    width: width,
    height: height,
    depth: depth,
    revision: revision,
    lastNonRemovalRevision: lastNonRemovalRevision,
    durabilityRevision: durabilityRevision,
    chunks: chunks,
  );
}

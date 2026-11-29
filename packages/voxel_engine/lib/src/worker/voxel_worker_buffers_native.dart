import 'dart:isolate';
import 'dart:typed_data';

import '../core/voxel_model.dart';

/// Packs [bytes] into a [TransferableTypedData] for zero-copy isolate transfer.
Object packBytes(Uint8List bytes) => TransferableTypedData.fromList([bytes]);

/// Materializes a [Uint8List] from a packed [TransferableTypedData] [data].
Uint8List unpackBytes(Object data) => (data as TransferableTypedData).materialize().asUint8List();

/// Packs [model] for isolate transfer, retaining sparse insertion order,
/// revisions, and durability directly on native platforms.
Object packModel(VoxelModel model) => model;

/// Unpacks a [VoxelModel] received across an isolate boundary from [data].
VoxelModel unpackModel(Object data) => data as VoxelModel;

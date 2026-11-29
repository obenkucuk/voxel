import 'dart:isolate';
import 'dart:typed_data';

import '../core/voxel_model.dart';

Object packBytes(Uint8List bytes) => TransferableTypedData.fromList([bytes]);
Uint8List unpackBytes(Object data) => (data as TransferableTypedData).materialize().asUint8List();

// Native retains the model's sparse insertion order, revisions and durability.
Object packModel(VoxelModel model) => model;
VoxelModel unpackModel(Object data) => data as VoxelModel;

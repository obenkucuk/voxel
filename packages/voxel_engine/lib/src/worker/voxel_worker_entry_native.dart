import 'package:squadron/squadron.dart';

import 'voxel_worker_service.dart';

EntryPoint get voxelWorkerEntry => _start;
void _start(WorkerRequest request) => run((_) => VoxelWorkerService(), request);

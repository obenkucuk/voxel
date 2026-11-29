/// Opt-in startup timing; no timers, per-cell work, or frame wakeups.
const voxelPreparationProfiling = bool.fromEnvironment('VOXEL_PREPARATION_PROFILE');
final _clock = Stopwatch()..start();

int preparationNowMicros() => voxelPreparationProfiling ? _clock.elapsedMicroseconds : 0;

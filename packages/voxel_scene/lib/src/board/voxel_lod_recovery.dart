import 'dart:async';
import 'dart:math' as math;

import 'voxel_renderer_config.dart';

/// Adaptive LOD pressure-bias and quiet-headroom recovery state machine.
final class VoxelLodRecovery {
  /// Creates an LOD recovery controller using [config].
  VoxelLodRecovery({required this.config});

  /// The renderer configuration controlling budgets and recovery delays.
  final VoxelRendererConfig config;

  /// The current adaptive LOD bias applied under memory pressure.
  int bias = 0;
  bool _ready = false;
  bool _recovering = false;
  bool _blocked = false;
  int? _blockedBytes;
  Timer? _timer;

  /// Whether a quiet-headroom recovery probe is ready to be consumed.
  bool get ready => _ready;

  /// Consumes a pending quiet-headroom recovery probe when conditions still hold.
  bool consumeReadyProbe({required bool settled, required bool hasForcedStep, required int residentBytes}) {
    if (!_ready) return false;
    _ready = false;
    final canRecover = !hasForcedStep && bias > 0 && settled && residentBytes < config.meshBudgetBytes ~/ 8;
    if (canRecover && !_blocked) {
      bias--;
      _recovering = true;
      return true;
    }
    return false;
  }

  /// Increases LOD bias under memory pressure and latches failed recovery probes.
  void onPressure() {
    bias = math.min(5, bias + 1);
    if (_recovering) {
      _blocked = true;
      _blockedBytes = null;
      _recovering = false;
    }
    cancel();
  }

  /// Clears recovery latches after geometry edits that may have freed memory.
  void onGeometryEdited() {
    _blocked = false;
    _blockedBytes = null;
    cancel();
  }

  /// Evaluates quiet-headroom recovery when the renderer has settled.
  void update({
    required bool settled,
    required bool hasForcedStep,
    required int residentBytes,
    required void Function() onProbeReady,
  }) {
    if (!settled) {
      cancel();
      return;
    }
    _recovering = false;
    if (_blocked) {
      final previous = _blockedBytes;
      if (previous == null) {
        _blockedBytes = residentBytes;
      } else if (residentBytes < previous ~/ 2) {
        _blocked = false;
        _blockedBytes = null;
      }
    }
    final canRecover = !hasForcedStep && bias > 0 && residentBytes < config.meshBudgetBytes ~/ 8;
    if (!canRecover || _blocked) {
      cancel();
      return;
    }
    // A timer wakes an idle scene once, instead of keeping frame rendering
    // alive solely to count down the recovery delay.
    _timer ??= Timer(config.lodRecoveryDelay, () {
      _timer = null;
      _ready = true;
      onProbeReady();
    });
  }

  /// Cancels any pending recovery timer and clears the ready flag.
  void cancel() {
    _timer?.cancel();
    _timer = null;
    _ready = false;
  }

  /// Disposes the recovery controller and cancels any active timer.
  void dispose() => cancel();
}

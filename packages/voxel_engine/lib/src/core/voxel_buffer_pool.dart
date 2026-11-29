import 'dart:collection';

/// Handle to a leased power-of-two GPU buffer from [QuarantinedBufferPool].
final class PooledBufferLease<B> {
  PooledBufferLease._(this.buffer, this.capacityBytes);

  final B buffer;
  final int capacityBytes;
  bool _released = false;

  bool get isReleased => _released;
}

/// Frame-quarantined power-of-two buffer pool for dynamic GPU region streams.
///
/// Released buffers wait [quarantineFrames] rendered frames before becoming
/// eligible for reuse, guaranteeing in-flight Vulkan/Metal command buffers on
/// the raster thread never race with a subsequent CPU overwrite.
final class QuarantinedBufferPool<B> {
  QuarantinedBufferPool({
    required this.allocate,
    this.onEvict,
    this.quarantineFrames = 4,
    this.minBucketBytes = 4096,
    this.maxPooledBytes = 16 * 1024 * 1024,
  }) : assert(quarantineFrames >= 1),
       assert(minBucketBytes >= 16),
       assert(maxPooledBytes >= 0);

  final B Function(int capacityBytes) allocate;
  final void Function(B buffer)? onEvict;
  final int quarantineFrames;
  final int minBucketBytes;
  final int maxPooledBytes;

  final SplayTreeMap<int, ListQueue<({B buffer, int capacityBytes, int releasedAtFrame})>> _buckets = SplayTreeMap();

  int _frame = 0;
  int _allocatedCount = 0;
  int _reusedCount = 0;
  int _pooledBytes = 0;
  int _pooledCount = 0;

  int get currentFrame => _frame;
  int get allocatedCount => _allocatedCount;
  int get reusedCount => _reusedCount;
  int get pooledBytes => _pooledBytes;
  int get pooledBufferCount => _pooledCount;

  void advanceFrame() {
    _frame++;
  }

  PooledBufferLease<B> acquire(int requiredBytes) {
    final targetBucket = _bucketFor(requiredBytes);
    // Check exact bucket first, then one bucket up so a region shrinking after
    // cube removals immediately recycles its own previous buffer.
    for (var attempt = 0; attempt < 2; attempt++) {
      final candidateBucket = attempt == 0 ? targetBucket : targetBucket << 1;
      final queue = _buckets[candidateBucket];
      if (queue == null || queue.isEmpty) continue;
      // Entries are appended monotonically by _frame, so the head is always oldest.
      final oldest = queue.first;
      if (_frame - oldest.releasedAtFrame >= quarantineFrames) {
        queue.removeFirst();
        if (queue.isEmpty) _buckets.remove(candidateBucket);
        _pooledBytes -= oldest.capacityBytes;
        _pooledCount--;
        _reusedCount++;
        return PooledBufferLease._(oldest.buffer, oldest.capacityBytes);
      }
    }
    _allocatedCount++;
    return PooledBufferLease._(allocate(targetBucket), targetBucket);
  }

  void release(PooledBufferLease<B> lease) {
    if (lease._released) return;
    lease._released = true;
    final queue = _buckets.putIfAbsent(lease.capacityBytes, ListQueue.new);
    queue.addLast((buffer: lease.buffer, capacityBytes: lease.capacityBytes, releasedAtFrame: _frame));
    _pooledBytes += lease.capacityBytes;
    _pooledCount++;
    trimReady();
  }

  /// Drops quarantine-ready idle buffers until [pooledBytes] <= [maxBytes]
  /// (defaults to [maxPooledBytes]). Buffers still inside the quarantine window
  /// remain untouched until their frame fence expires.
  void trimReady({int? maxBytes}) {
    final limit = maxBytes ?? maxPooledBytes;
    if (_pooledBytes <= limit) return;
    final emptyBuckets = <int>[];
    for (final entry in _buckets.entries) {
      final queue = entry.value;
      while (_pooledBytes > limit && queue.isNotEmpty) {
        final oldest = queue.first;
        if (_frame - oldest.releasedAtFrame < quarantineFrames) break;
        queue.removeFirst();
        _pooledBytes -= oldest.capacityBytes;
        _pooledCount--;
        onEvict?.call(oldest.buffer);
      }
      if (queue.isEmpty) emptyBuckets.add(entry.key);
      if (_pooledBytes <= limit) break;
    }
    for (final key in emptyBuckets) {
      _buckets.remove(key);
    }
  }

  /// Evicts every pooled buffer immediately (ignoring [quarantineFrames]) and
  /// clears pool accounting on teardown.
  void dispose() {
    for (final queue in _buckets.values) {
      for (final entry in queue) {
        onEvict?.call(entry.buffer);
      }
    }
    _buckets.clear();
    _pooledBytes = 0;
    _pooledCount = 0;
  }

  int _bucketFor(int requiredBytes) {
    if (requiredBytes <= minBucketBytes) return minBucketBytes;
    return 1 << (requiredBytes - 1).bitLength;
  }
}

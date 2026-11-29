import 'package:voxel_engine/src/core/voxel_buffer_pool.dart';
import 'package:test/test.dart';

final class _FakeDeviceBuffer {
  _FakeDeviceBuffer(this.id, this.sizeInBytes);
  final int id;
  final int sizeInBytes;
}

void main() {
  test('quarantines released buffers for 4 frames before reuse and avoids active aliasing', () {
    var nextId = 0;
    final pool = QuarantinedBufferPool<_FakeDeviceBuffer>(
      allocate: (bytes) => _FakeDeviceBuffer(++nextId, bytes),
      quarantineFrames: 4,
      minBucketBytes: 4096,
      maxPooledBytes: 1024 * 1024,
    );

    final first = pool.acquire(3000);
    expect(first.capacityBytes, 4096);
    expect(pool.allocatedCount, 1);
    expect(pool.reusedCount, 0);

    // Release on frame 0: frames 0, 1, 2, 3 must NOT reuse it while GPU may still read it.
    pool.release(first);
    expect(pool.pooledBytes, 4096);

    final duringQuarantine = <PooledBufferLease<_FakeDeviceBuffer>>[];
    for (var frame = 1; frame <= 3; frame++) {
      pool.advanceFrame();
      final lease = pool.acquire(3000);
      expect(lease.buffer.id, isNot(first.buffer.id), reason: 'aliased at frame $frame before quarantine expired');
      duringQuarantine.add(lease);
    }
    expect(pool.allocatedCount, 4);
    expect(pool.reusedCount, 0);

    // Frame 4: 4 - 0 >= 4, so the first buffer is safe to reuse!
    pool.advanceFrame();
    final recycled = pool.acquire(2400);
    expect(recycled.buffer.id, first.buffer.id);
    expect(pool.allocatedCount, 4);
    expect(pool.reusedCount, 1);
    expect(pool.pooledBytes, 0);

    for (final lease in duringQuarantine) {
      pool.release(lease);
    }
    pool.release(recycled);
  });

  test('100 region remesh cycles plateau at quarantineFrames + 1 allocations instead of 100', () {
    var nextId = 0;
    final pool = QuarantinedBufferPool<_FakeDeviceBuffer>(
      allocate: (bytes) => _FakeDeviceBuffer(++nextId, bytes),
      quarantineFrames: 4,
      minBucketBytes: 4096,
      maxPooledBytes: 16 * 1024 * 1024,
    );

    var active = pool.acquire(12000); // 16 KB bucket
    for (var frame = 0; frame < 100; frame++) {
      pool.advanceFrame();
      // Remesh shrinks gradually as cubes are destroyed; still fits in 16 KB or 8 KB bucket.
      final nextBytes = 12000 - (frame * 60);
      final replacement = pool.acquire(nextBytes);
      expect(replacement.buffer.id, isNot(active.buffer.id));
      pool.release(active);
      active = replacement;
    }

    // Without pooling this would allocate 101 DeviceBuffers (~1.6 MB churn).
    // With 4-frame quarantine + 1-bucket-up reuse on shrink, total allocations cap at <= 6!
    expect(pool.allocatedCount, lessThanOrEqualTo(6));
    expect(pool.reusedCount, greaterThanOrEqualTo(95));
  });

  test('double release is idempotent and maxPooledBytes trims only quarantine-ready idle buffers', () {
    var nextId = 0;
    final pool = QuarantinedBufferPool<_FakeDeviceBuffer>(
      allocate: (bytes) => _FakeDeviceBuffer(++nextId, bytes),
      quarantineFrames: 2,
      minBucketBytes: 4096,
      maxPooledBytes: 8192,
    );

    final a = pool.acquire(4096);
    final b = pool.acquire(4096);
    pool.release(a);
    pool.release(a); // Idempotent second release must be ignored.
    expect(pool.pooledBufferCount, 1);
    expect(pool.pooledBytes, 4096);

    pool.release(b);
    expect(pool.pooledBytes, 8192);

    // Advance past quarantine for a & b, then release c (8192 bytes) to exceed maxPooledBytes.
    final c = pool.acquire(8192);
    pool.advanceFrame();
    pool.advanceFrame();
    final d = pool.acquire(8192);
    pool.advanceFrame();
    pool.advanceFrame();
    pool.release(c); // Still quarantined at current frame!
    expect(pool.pooledBytes, lessThanOrEqualTo(8192));
    // Releasing d while c is still quarantined cannot evict c prematurely,
    // and trims ready buffers as soon as quarantine expires on subsequent frames.
    pool.release(d);
    pool.advanceFrame();
    pool.advanceFrame();
    pool.trimReady();
    expect(pool.pooledBytes, lessThanOrEqualTo(8192));
  });

  test('onEvict releases only quarantine-ready evicted buffers and never active or reused ones', () {
    var nextId = 0;
    final evicted = <int>[];
    final pool = QuarantinedBufferPool<_FakeDeviceBuffer>(
      allocate: (bytes) => _FakeDeviceBuffer(++nextId, bytes),
      onEvict: (buffer) => evicted.add(buffer.id),
      quarantineFrames: 2,
      minBucketBytes: 4096,
      maxPooledBytes: 4096,
    );

    final a = pool.acquire(4096);
    final b = pool.acquire(4096);
    final c = pool.acquire(4096);
    pool.release(a);
    pool.release(a); // Double release must not duplicate eviction.
    pool.advanceFrame();
    pool.advanceFrame();

    // Releasing b exceeds maxPooledBytes (4096): a is quarantine-ready so a is evicted; b is still quarantined.
    pool.release(b);
    expect(evicted, [a.buffer.id]);
    expect(pool.pooledBufferCount, 1);

    // While b is still quarantined, releasing c cannot evict b or c prematurely.
    pool.release(c);
    expect(evicted, [a.buffer.id]);
    expect(pool.pooledBufferCount, 2);

    // Once quarantine expires, acquiring reuses b without evicting it, then trimReady(maxBytes: 0) evicts c.
    pool.advanceFrame();
    pool.advanceFrame();
    final reused = pool.acquire(4096);
    expect(reused.buffer.id, b.buffer.id);
    expect(evicted, [a.buffer.id]);

    pool.trimReady(maxBytes: 0);
    expect(evicted, [a.buffer.id, c.buffer.id]);
    expect(pool.pooledBufferCount, 0);
    pool.release(reused);
  });

  test('dispose immediately evicts newly released quarantined buffers and resets counts', () {
    var nextId = 0;
    final evicted = <int>[];
    final pool = QuarantinedBufferPool<_FakeDeviceBuffer>(
      allocate: (bytes) => _FakeDeviceBuffer(++nextId, bytes),
      onEvict: (buffer) => evicted.add(buffer.id),
      quarantineFrames: 4,
      minBucketBytes: 4096,
      maxPooledBytes: 1024 * 1024,
    );

    final a = pool.acquire(4096);
    final b = pool.acquire(8192);
    pool.release(a);
    pool.release(b);
    expect(pool.pooledBufferCount, 2);
    expect(pool.pooledBytes, 4096 + 8192);

    // Both buffers are still inside quarantineFrames (frame 0), yet dispose evicts them immediately.
    pool.dispose();
    expect(pool.pooledBytes, 0);
    expect(pool.pooledBufferCount, 0);
    expect(evicted, unorderedEquals([a.buffer.id, b.buffer.id]));
  });
}

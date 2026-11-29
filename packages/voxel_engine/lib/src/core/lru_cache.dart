import 'dart:collection';

/// Generic O(1) LRU cache with entry-count and optional byte-budget eviction.
final class LruCache<K, V> {
  /// Creates an LRU cache bounded by [maxEntries] and optionally [maxBytes].
  LruCache({required this.maxEntries, this.maxBytes, this.sizeOf})
    : assert(maxBytes == null || sizeOf != null, 'sizeOf is required when maxBytes is set');

  /// Maximum number of cached entries retained before evicting the oldest.
  final int maxEntries;

  /// Optional maximum total byte budget across cached entries.
  final int? maxBytes;

  /// Optional byte-size estimator for each cached value, required when [maxBytes] is set.
  final int Function(V value)? sizeOf;
  final LinkedHashMap<K, V> _entries = LinkedHashMap();
  int _bytes = 0;

  /// Number of entries currently stored in the cache.
  int get length => _entries.length;

  /// Whether the cache contains no entries.
  bool get isEmpty => _entries.isEmpty;

  /// Total tracked byte size of all cached entries.
  int get bytes => _bytes;

  /// Removes and returns the entry for [key], updating tracked byte usage.
  V? take(K key) {
    final removed = _entries.remove(key);
    if (removed != null && sizeOf != null) {
      _bytes -= sizeOf!(removed);
    }
    return removed;
  }

  /// Looks up [key] and promotes it to most-recently-used if present.
  V? get(K key) {
    final value = _entries.remove(key);
    if (value != null) _entries[key] = value;
    return value;
  }

  /// Inserts or updates [key] as most-recently-used and enforces entry/byte caps.
  /// Entries larger than [maxBytes] are skipped rather than clearing the cache.
  void put(K key, V value) {
    if (maxEntries <= 0) return;
    final entryBytes = sizeOf?.call(value) ?? 0;
    final byteCap = maxBytes;
    if (byteCap != null && (byteCap <= 0 || entryBytes > byteCap)) {
      take(key);
      return;
    }
    final previous = _entries.remove(key);
    if (previous != null && sizeOf != null) {
      _bytes -= sizeOf!(previous);
    }
    _entries[key] = value;
    _bytes += entryBytes;
    while (_entries.length > maxEntries || (byteCap != null && _bytes > byteCap)) {
      final oldestKey = _entries.keys.first;
      final evicted = _entries.remove(oldestKey) as V;
      if (sizeOf != null) _bytes -= sizeOf!(evicted);
    }
  }

  /// Removes all entries from the cache and resets tracked byte usage.
  void clear() {
    _entries.clear();
    _bytes = 0;
  }
}

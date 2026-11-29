import 'package:flutter/foundation.dart' as flutter;
import 'package:listen/listen.dart' as listen;

final Expando<_ListenFlutterBridge> _bridgeCache = Expando<_ListenFlutterBridge>('ListenFlutterBridge');

/// Convenience wrapper for [ListenFlutterAdapter.asFlutterListenable].
flutter.Listenable asFlutterListenable(listen.Listenable source) => source.asFlutterListenable;

/// Bridges pure-Dart `package:listen` [listen.Listenable]s (such as
/// `VoxelDocument`) to Flutter's [flutter.Listenable] widget rebuild contracts.
extension ListenFlutterAdapter on listen.Listenable {
  /// A cached Flutter [flutter.Listenable] adapter backed by this listenable.
  flutter.Listenable get asFlutterListenable => _bridgeCache[this] ??= _ListenFlutterBridge(this);
}

final class _ListenFlutterBridge implements flutter.Listenable {
  _ListenFlutterBridge(this._source);

  final listen.Listenable _source;

  @override
  void addListener(flutter.VoidCallback listener) => _source.addListener(listener);

  @override
  void removeListener(flutter.VoidCallback listener) => _source.removeListener(listener);
}

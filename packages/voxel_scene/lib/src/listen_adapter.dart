import 'package:flutter/foundation.dart' as flutter;
import 'package:listen/listen.dart' as listen;

final Expando<_ListenFlutterBridge> _bridgeCache = Expando<_ListenFlutterBridge>('ListenFlutterBridge');

/// Convenience wrapper for [ListenFlutterAdapter.asFlutterListenable].
flutter.Listenable asFlutterListenable(listen.Listenable source) => source.asFlutterListenable;

/// Bridges pure-Dart `package:listen` [listen.Listenable]s (such as
/// `VoxelDocument`) to Flutter's [flutter.Listenable] widget rebuild contracts.
extension ListenFlutterAdapter on listen.Listenable {
  flutter.Listenable get asFlutterListenable => _bridgeCache[this] ??= _ListenFlutterBridge(this);
}

final class _ListenFlutterBridge implements flutter.Listenable {
  _ListenFlutterBridge(this._source);

  final listen.Listenable _source;
  final Map<flutter.VoidCallback, listen.VoidCallback> _wrapped = {};

  @override
  void addListener(flutter.VoidCallback listener) {
    void forward() => listener();
    _wrapped[listener] = forward;
    _source.addListener(forward);
  }

  @override
  void removeListener(flutter.VoidCallback listener) {
    final forward = _wrapped.remove(listener);
    if (forward != null) {
      _source.removeListener(forward);
    }
  }
}

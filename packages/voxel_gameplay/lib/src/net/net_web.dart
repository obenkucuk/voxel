import 'message.dart';

UnsupportedError _unsupported() => UnsupportedError('TCP sockets are not supported on Web');

/// Web stub for [NetConnection]; TCP sockets are unavailable on Web.
class NetConnection {
  /// Throws [UnsupportedError] because TCP sockets are not supported on Web.
  NetConnection(Object socket) {
    throw _unsupported();
  }

  /// Unsupported on Web.
  Object get socket => throw _unsupported();

  /// Unsupported on Web.
  void listen(NetHandler? handler) => throw _unsupported();

  /// Unsupported on Web.
  Future<NetMessage> next() => throw _unsupported();

  /// Unsupported on Web.
  Future<void> get done => throw _unsupported();

  /// Unsupported on Web.
  bool get isClosed => throw _unsupported();

  /// Unsupported on Web.
  void send(NetMessage message) => throw _unsupported();

  /// Unsupported on Web.
  void sendEncoded(EncodedMessage message) => throw _unsupported();

  /// Unsupported on Web.
  Future<void> close() => throw _unsupported();
}

/// A peer of a [NetHost]: its number and its connection.
class NetPeer {
  /// Peer [id] on [connection].
  NetPeer(this.id, this.connection);

  /// The number the host gave it (the host itself is 1; peers start at 2).
  final int id;

  /// The connection.
  final NetConnection connection;

  /// Sends [message] to this peer.
  void send(NetMessage message) => connection.send(message);
}

/// Web stub for [NetHost]; TCP sockets are unavailable on Web.
class NetHost {
  NetHost._();

  /// Throws [UnsupportedError] because TCP sockets are not supported on Web.
  static Future<NetHost> bind({int port = 7777}) async => throw _unsupported();

  /// Unsupported on Web.
  int get port => throw _unsupported();

  /// The connected peers by id.
  final Map<int, NetPeer> peers = {};

  /// A client connected.
  void Function(NetPeer peer)? onJoin;

  /// A client sent a message.
  void Function(NetPeer peer, NetMessage message)? onMessage;

  /// A client left.
  void Function(NetPeer peer)? onLeave;

  /// Unsupported on Web.
  void broadcast(NetMessage message, {int? except}) => throw _unsupported();

  /// Unsupported on Web.
  Future<void> close() async => throw _unsupported();
}

/// Throws [UnsupportedError] because TCP sockets are not supported on Web.
Future<NetConnection> connectToHost(
  String address, {
  int port = 7777,
  Duration timeout = const Duration(seconds: 5),
}) async => throw _unsupported();

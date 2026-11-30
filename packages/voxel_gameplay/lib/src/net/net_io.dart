import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'message.dart';

/// One end of a TCP connection carrying [NetMessage]s, one JSON object a
/// line. TCP is a stream, so a message of any size arrives whole and in
/// order.
class NetConnection {
  /// A connection over [socket].
  NetConnection(this.socket) {
    socket.setOption(SocketOption.tcpNoDelay, true);
    _sub = socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            if (line.isEmpty) return;
            final Object? decoded;
            try {
              decoded = jsonDecode(line);
            } on FormatException {
              unawaited(close());
              return;
            }
            if (decoded is! Map<String, Object?>) {
              unawaited(close());
              return;
            }
            final h = _handler;
            if (h == null) {
              _buffer.add(decoded);
            } else {
              h(decoded);
            }
          },
          onError: (Object e) => _close(),
          onDone: _close,
          cancelOnError: true,
        );
    // A write to a peer that is gone fails here, after [sendEncoded] has
    // returned: that is the peer hanging up, as the read side's end is.
    _flushed = socket.done.then<void>((_) => _close(), onError: (Object error) => _close());
  }

  /// The socket.
  final Socket socket;

  late final StreamSubscription<String> _sub;
  late final Future<void> _flushed;
  final Completer<void> _done = Completer<void>();
  NetHandler? _handler;
  final ListQueue<NetMessage> _buffer = ListQueue();

  /// Hands every message, in order, to [handler] from now on, the ones that
  /// arrived while no handler was set first. A later call replaces it; null
  /// holds the messages until the next handler.
  void listen(NetHandler? handler) {
    _handler = handler;
    if (handler == null) return;
    while (_buffer.isNotEmpty && identical(_handler, handler)) {
      handler(_buffer.removeFirst());
    }
  }

  /// The next message: waits for it, and holds the ones after it for the
  /// next [listen].
  Future<NetMessage> next() {
    if (_buffer.isNotEmpty) return Future.value(_buffer.removeFirst());
    final c = Completer<NetMessage>();
    _handler = (m) {
      _handler = null;
      c.complete(m);
    };
    return c.future;
  }

  /// Completes when the connection closes, from either end.
  Future<void> get done => _done.future;

  /// Whether the connection is closed.
  bool get isClosed => _done.isCompleted;

  /// Sends [message] (of type `message['t']`).
  void send(NetMessage message) => sendEncoded(EncodedMessage(message));

  /// Sends a message already encoded, in one write: the same [message] can go
  /// to every connection without encoding it again. The write finishes later:
  /// if the peer has hung up by then, the message is lost and [done] completes.
  void sendEncoded(EncodedMessage message) {
    if (isClosed) return;
    socket.add(message.bytes);
  }

  void _close() {
    if (_done.isCompleted) return;
    _done.complete();
  }

  /// Closes the connection.
  Future<void> close() async {
    _close();
    await _sub.cancel();
    unawaited(socket.close());
    socket.destroy();
    await _flushed;
  }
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

/// The authoritative side: listens on a port, numbers each client that joins
/// and tells the game through [onJoin], [onMessage] and [onLeave].
class NetHost {
  NetHost._(this._server) {
    _sub = _server.listen((socket) {
      final peer = NetPeer(_nextId++, NetConnection(socket));
      peers[peer.id] = peer;
      onJoin?.call(peer);
      peer.connection.listen((m) => onMessage?.call(peer, m));
      peer.connection.done.then((_) {
        if (peers.remove(peer.id) != null) onLeave?.call(peer);
        // The client hung up: release the host's end of the socket too.
        return peer.connection.close();
      });
    });
  }

  /// Listens on [port] of every interface (0 picks a free one).
  static Future<NetHost> bind({int port = 7777}) async =>
      NetHost._(await ServerSocket.bind(InternetAddress.anyIPv4, port));

  final ServerSocket _server;
  late final StreamSubscription<Socket> _sub;
  int _nextId = 2;

  /// The port listened on.
  int get port => _server.port;

  /// The connected peers by id.
  final Map<int, NetPeer> peers = {};

  /// A client connected.
  void Function(NetPeer peer)? onJoin;

  /// A client sent a message.
  void Function(NetPeer peer, NetMessage message)? onMessage;

  /// A client left.
  void Function(NetPeer peer)? onLeave;

  /// Sends [message] to every peer but [except], encoded once for all.
  void broadcast(NetMessage message, {int? except}) {
    if (peers.isEmpty) return;
    final encoded = EncodedMessage(message);
    for (final p in peers.values) {
      if (p.id != except) p.connection.sendEncoded(encoded);
    }
  }

  /// Stops listening and drops every peer.
  Future<void> close() async {
    await _sub.cancel();
    await _server.close();
    for (final p in List.of(peers.values)) {
      await p.connection.close();
    }
    peers.clear();
  }
}

/// Connects to a host at [address]:[port].
Future<NetConnection> connectToHost(
  String address, {
  int port = 7777,
  Duration timeout = const Duration(seconds: 5),
}) async => NetConnection(await Socket.connect(address, port, timeout: timeout));

import 'dart:convert';
import 'dart:typed_data';

/// A message: a JSON object whose `t` names its type.
typedef NetMessage = Map<String, Object?>;

/// Callback invoked for each incoming [NetMessage] on a [NetConnection].
typedef NetHandler = void Function(NetMessage message);

/// A [NetMessage] encoded once for the wire: its JSON line, newline included,
/// in UTF-8. One encoding goes to any number of connections
/// (`NetConnection.sendEncoded`), which only read it.
extension type const EncodedMessage._(Uint8List bytes) {
  /// Encodes [message].
  EncodedMessage(NetMessage message) : this._(utf8.encode('${jsonEncode(message)}\n'));
}

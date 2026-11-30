import 'dart:io';
import 'dart:typed_data';

/// Decodes gzip-compressed [bytes] using native `dart:io` zlib.
Uint8List gunzipBytes(Uint8List bytes) {
  try {
    final decoded = gzip.decode(bytes);
    return decoded is Uint8List ? decoded : Uint8List.fromList(decoded);
  } on FormatException {
    rethrow;
  } catch (e) {
    throw FormatException('Invalid gzip data: $e');
  }
}

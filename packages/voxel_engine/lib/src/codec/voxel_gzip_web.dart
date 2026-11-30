import 'dart:typed_data';

import 'package:archive/archive.dart';

/// Decodes gzip-compressed [bytes] using `package:archive` on web targets.
Uint8List gunzipBytes(Uint8List bytes) => const GZipDecoder().decodeBytes(bytes, verify: true, throwOnError: true);

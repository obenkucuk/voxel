// Both JS and Wasm Flutter apps can use this independently compiled JS worker.
// Resolve against <base href> (including applications hosted below a subpath).
import 'dart:js_interop';

@JS('document.baseURI')
external JSString get _baseUri;

Uri get voxelWorkerEntry => Uri.parse(_baseUri.toDart).resolve('workers/voxel_worker.js?v=2');

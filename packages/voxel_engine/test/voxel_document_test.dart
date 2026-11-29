import 'package:test/test.dart';
import 'package:voxel_engine/core.dart';

void main() {
  test('VoxelDocument emits pure-Dart listen notifications and settles idle compaction', () async {
    final model = VoxelModel(width: 16, height: 16, depth: 32);
    final doc = VoxelDocument(model);
    var notifications = 0;
    doc.addListener(() => notifications++);

    doc.paint([(x: 1, y: 2, z: 3), (x: 1, y: 2, z: 4)], 0xFFFF0000);
    expect(notifications, 1);
    expect(doc.lastChange.chunks, contains((x: 0, y: 0, z: 0)));
    expect(model.colorAt(1, 2, 3), 0xFFFF0000);

    await doc.fillLayer(0, 0xFF00FF00);
    expect(notifications, 3);
    expect(model.colorAt(15, 0, 31), 0xFF00FF00);

    doc.clear();
    expect(doc.lastChange.reset, isTrue);
    expect(model.blockCount, 0);

    doc.resize(width: 8, height: 8, depth: 8);
    expect(doc.lastChange.resized, isTrue);
    expect((model.width, model.height, model.depth), (8, 8, 8));

    // Wait past idle compaction debounce and ensure dispose silences further edits.
    await Future<void>.delayed(const Duration(milliseconds: 350));
    final countBeforeDispose = notifications;
    doc.dispose();
    doc.paint([(x: 0, y: 0, z: 0)], 0xFFFFFFFF);
    expect(notifications, countBeforeDispose);
  });
}

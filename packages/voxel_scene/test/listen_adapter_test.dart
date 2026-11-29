import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_scene/voxel_scene.dart';

void main() {
  testWidgets('asFlutterListenable bridges VoxelDocument updates to ListenableBuilder', (tester) async {
    final model = VoxelModel(width: 8, height: 8, depth: 8);
    final doc = VoxelDocument(model);
    addTearDown(doc.dispose);

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: ListenableBuilder(
          listenable: doc.asFlutterListenable,
          builder: (context, _) => Text('blocks:${model.blockCount}'),
        ),
      ),
    );
    expect(find.text('blocks:0'), findsOneWidget);

    doc.paint([(x: 1, y: 2, z: 3), (x: 4, y: 2, z: 3)], 0xFFFF2244);
    await tester.pump();
    expect(find.text('blocks:2'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 350));
  });

  test('removing a duplicate listener twice unsubscribes all registrations without leaking closures', () {
    final model = VoxelModel(width: 4, height: 4, depth: 4);
    final doc = VoxelDocument(model);
    addTearDown(doc.dispose);
    final bridge = doc.asFlutterListenable;

    var calls = 0;
    void cb() => calls++;

    bridge.addListener(cb);
    bridge.addListener(cb);

    doc.paint([(x: 0, y: 0, z: 0)], 0xFFFFFFFF);
    expect(calls, greaterThan(0));
    final callsBeforeRemoval = calls;

    bridge.removeListener(cb);
    bridge.removeListener(cb);

    doc.paint([(x: 1, y: 0, z: 0)], 0xFFFFFFFF);
    expect(calls, callsBeforeRemoval);
  });
}

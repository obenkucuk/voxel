import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:voxel_gameplay/net.dart';

void main() {
  group('NetHost & NetConnection', () {
    test('exchanges messages, buffers before listen, broadcasts with except, and notifies leave', () async {
      final host = await NetHost.bind(port: 0);
      addTearDown(host.close);

      final joined = <int>[];
      final left = <int>[];
      final receivedByHost = <(int, NetMessage)>[];
      final twoJoined = Completer<void>();
      final firstLeft = Completer<void>();

      host.onJoin = (peer) {
        joined.add(peer.id);
        if (joined.length == 2 && !twoJoined.isCompleted) twoJoined.complete();
      };
      host.onLeave = (peer) {
        left.add(peer.id);
        if (!firstLeft.isCompleted) firstLeft.complete();
      };
      host.onMessage = (peer, msg) => receivedByHost.add((peer.id, msg));

      final c1 = await connectToHost(InternetAddress.loopbackIPv4.address, port: host.port);
      final c2 = await connectToHost(InternetAddress.loopbackIPv4.address, port: host.port);
      addTearDown(() async {
        await c1.close();
        await c2.close();
      });

      await twoJoined.future.timeout(const Duration(seconds: 2));
      expect(joined, [2, 3]);
      expect(host.peers.keys, containsAll([2, 3]));

      // Broadcast excluding peer 2 -> only c2 should receive
      host.broadcast({'t': 'hello', 'n': 42}, except: 2);
      final m2 = await c2.next().timeout(const Duration(seconds: 2));
      expect(m2, {'t': 'hello', 'n': 42});

      // Send two messages to c1 before attaching a listener -> buffered in order
      host.peers[2]!.send({'t': 'a'});
      host.peers[2]!.send({'t': 'b'});
      final c1Got = <NetMessage>[];
      final c1Both = Completer<void>();
      c1.listen((m) {
        c1Got.add(m);
        if (c1Got.length == 2 && !c1Both.isCompleted) c1Both.complete();
      });
      await c1Both.future.timeout(const Duration(seconds: 2));
      expect(c1Got, [
        {'t': 'a'},
        {'t': 'b'},
      ]);

      // Client to host
      final gotFromClient = Completer<void>();
      host.onMessage = (peer, msg) {
        receivedByHost.add((peer.id, msg));
        if (!gotFromClient.isCompleted) gotFromClient.complete();
      };
      c1.send({'t': 'ping', 'ok': true});
      await gotFromClient.future.timeout(const Duration(seconds: 2));
      expect(receivedByHost.last.$1, 2);
      expect(receivedByHost.last.$2, {'t': 'ping', 'ok': true});

      // Closing c1 notifies onLeave and sending after close is a no-op
      await c1.close();
      expect(c1.isClosed, isTrue);
      c1.send({'t': 'after_close'});
      await firstLeft.future.timeout(const Duration(seconds: 2));
      expect(left, [2]);
      expect(host.peers.containsKey(2), isFalse);
    });

    test('host survives malformed JSON or non-object frame without crashing zone', () async {
      final uncaught = <Object>[];
      await runZonedGuarded(
        () async {
          final host = await NetHost.bind(port: 0);
          final left = Completer<void>();
          host.onLeave = (_) {
            if (!left.isCompleted) left.complete();
          };
          final raw = await Socket.connect(InternetAddress.loopbackIPv4, host.port);
          try {
            raw.add(utf8.encode('[1, 2, 3]\n'));
            await raw.flush();
            await left.future.timeout(const Duration(seconds: 1));
          } finally {
            await raw.close();
            await host.close();
          }
        },
        (error, stack) {
          uncaught.add(error);
        },
      );
      expect(uncaught, isEmpty, reason: 'Malformed wire JSON leaked an uncaught zone error: $uncaught');
    });
  });
}

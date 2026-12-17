// «Seguir viendo en…» (2.6.0): finding the other devices and sending the
// video over the network, and the small window on top without borders
// (Windows). No Flutter binding here: it would fake every HTTP request.
import 'package:cryptography/cryptography.dart' show SecretKey;
import 'package:eterotv/platform/win_window.dart';
import 'package:eterotv/sync/handoff.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('network', () {
    late SecretKey key;
    late HandoffServer tv;
    final requests = <HandoffRequest>[];
    var answering = true;
    var plays = true;

    setUp(() async {
      requests.clear();
      answering = true;
      plays = true;
      key = await handoffKey('x:8080', 'u', 'secreta');
      tv = HandoffServer(
        id: 'tv1',
        name: 'Bravia sala',
        kind: DeviceKind.tv,
        key: () async => key,
        listening: () async => answering,
        port: 0,
        onPlay: (r) async {
          requests.add(r);
          return plays;
        },
      );
      expect(await tv.start(), isTrue);
    });
    tearDown(() => tv.close());

    test('finds the TV with the same account, and sends it the video', () async {
      final found = await HandoffClient.find(key, selfId: 'pc', hosts: ['127.0.0.1'], port: tv.boundPort);
      expect(found, hasLength(1));
      expect(found.single.name, 'Bravia sala');
      expect(found.single.kind, DeviceKind.tv);

      await HandoffClient.send(found.single, key, selfId: 'pc', selfName: 'PC', item: {'id': 'm1', 'pos': 1234});
      expect(requests.single.item, {'id': 'm1', 'pos': 1234});
      expect(requests.single.fromName, 'PC');
    });

    test('a device with another account finds nothing and cannot start a video', () async {
      final other = await handoffKey('x:8080', 'u', 'otra');
      expect(await HandoffClient.find(other, selfId: 'pc', hosts: ['127.0.0.1'], port: tv.boundPort), isEmpty);
      final d = HandoffDevice(host: '127.0.0.1', port: tv.boundPort, id: 'tv1', name: 'TV', kind: DeviceKind.tv);
      await expectLater(
        HandoffClient.send(d, other, selfId: 'pc', selfName: 'PC', item: {'id': 'm1'}),
        throwsA(isA<HandoffException>().having((e) => e.reason, 'reason', 'refused')),
      );
      expect(requests, isEmpty);
    });

    test('itself, a device in the background and an old request are left out', () async {
      expect(await HandoffClient.find(key, selfId: 'tv1', hosts: ['127.0.0.1'], port: tv.boundPort), isEmpty);
      answering = false;
      expect(await HandoffClient.find(key, selfId: 'pc', hosts: ['127.0.0.1'], port: tv.boundPort), isEmpty);
      answering = true;
      final d = HandoffDevice(host: '127.0.0.1', port: tv.boundPort, id: 'tv1', name: 'TV', kind: DeviceKind.tv);
      await expectLater(
        HandoffClient.send(
          d,
          key,
          selfId: 'pc',
          selfName: 'PC',
          item: {'id': 'm1'},
          clock: () => DateTime.now().subtract(const Duration(hours: 1)),
        ),
        throwsA(isA<HandoffException>().having((e) => e.reason, 'reason', 'refused')),
      );
      expect(requests, isEmpty);
    });

    test('when the video does not start there, the sender is told', () async {
      plays = false;
      final d = HandoffDevice(host: '127.0.0.1', port: tv.boundPort, id: 'tv1', name: 'TV', kind: DeviceKind.tv);
      await expectLater(
        HandoffClient.send(d, key, selfId: 'pc', selfName: 'PC', item: {'id': 'm1'}),
        throwsA(isA<HandoffException>().having((e) => e.reason, 'reason', 'not_started')),
      );
    });
  });

  group('small window on top', () {
    test('loses its title bar and borders, nothing else', () {
      const overlapped = 0x00CF0000; // WS_OVERLAPPEDWINDOW
      const visible = 0x10000000;
      final s = WinMini.borderlessStyle(overlapped | visible);
      expect(s & 0x00C00000, 0, reason: 'no title bar');
      expect(s & 0x00040000, 0, reason: 'no resizing border');
      expect(s & visible, visible);
    });

    test('the mouse wheel keeps the shape and the bottom right corner', () {
      expect(WinMini.heightFor(480, 1920, 1080), 270);
      final (x, y, w, h) = WinMini.scaled(1000, 600, 480, 270, 1.5, 3000);
      expect((w, h), (720, 405));
      expect((x + w, y + h), (1480, 870));
      final (_, _, small, _) = WinMini.scaled(1000, 600, 480, 270, 0.1, 3000);
      expect(small, WinMini.minWidth);
    });
  });
}

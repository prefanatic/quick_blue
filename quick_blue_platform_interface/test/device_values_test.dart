import 'dart:async';
import 'dart:typed_data';

import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';
import 'package:test/test.dart';

import 'test_support/fake_quick_blue_platform.dart';

void main() {
  test('a packet for another device queues no listener work', () async {
    final platform = FakeQuickBluePlatform();
    addTearDown(platform.dispose);
    final other = platform
        .device('other')
        .characteristicValueStream
        .listen((_) => fail('unexpected packet'));
    var scheduled = 0;
    runZoned(
      () => platform.handleCharacteristicValueChanged(
        'device',
        '180f',
        '2a19',
        Uint8List(20),
      ),
      zoneSpecification: ZoneSpecification(
        scheduleMicrotask: (self, parent, zone, task) {
          scheduled++;
          parent.scheduleMicrotask(zone, task);
        },
      ),
    );
    await other.cancel();
    expect(scheduled, 0);
  });

  test(
    'global and device streams share each event and preserve order',
    () async {
      final platform = FakeQuickBluePlatform();
      addTearDown(platform.dispose);
      final global = <BluetoothCharacteristicValue>[];
      final local = <BluetoothCharacteristicValue>[];
      final device = platform.device('a');
      final stream = device.characteristicValueStream;
      expect(stream.isBroadcast, isTrue);
      final first = stream.listen(local.add);
      final all = platform.characteristicValueStream.listen(global.add);
      final payload = Uint8List(1);
      for (var i = 0; i < 100; i++) {
        payload[0] = i;
        platform.handleCharacteristicValueChanged(
          i.isEven ? 'a' : 'b',
          i % 4 == 0 ? '' : '180f',
          '2a19',
          payload,
        );
      }
      expect(local, isEmpty);
      await Future<void>.delayed(Duration.zero);
      expect(global, hasLength(100));
      expect(local, hasLength(50));
      for (var i = 0; i < local.length; i++) {
        expect(local[i], same(global[i * 2]));
        expect(local[i].value.single, i * 2);
      }
      await first.cancel();
      await all.cancel();
    },
  );

  test('retained device streams survive cancellation and link loss', () async {
    final platform = FakeQuickBluePlatform();
    addTearDown(platform.dispose);
    final device = platform.device('a');
    final old = device.characteristicValueStream;
    final ids = <int>[];
    void receive(BluetoothCharacteristicValue event) =>
        ids.add(event.value.single);
    void send(int n) => platform.handleCharacteristicValueChanged(
      'a',
      '180f',
      '2a19',
      Uint8List.fromList([n]),
    );
    send(0);
    final first = old.listen(receive);
    send(1);
    await first.cancel();
    send(2);
    final newer = device.characteristicValueStream.listen(receive);
    final again = old.listen(receive)..pause();
    final third = old.listen(receive);
    send(3);
    await Future<void>.delayed(Duration.zero);
    expect(ids, [3, 3]);
    await third.cancel();
    await newer.cancel();
    platform.handleConnectionStateChanged(
      'a',
      BlueConnectionState.disconnected,
      BleStatus.failure,
    );
    platform.handleConnectionStateChanged(
      'a',
      BlueConnectionState.connected,
      BleStatus.success,
    );
    send(4);
    again.resume();
    await Future<void>.delayed(Duration.zero);
    await again.cancel();
    expect(ids, [3, 3, 3, 4]);
    expect(platform.calls, isEmpty);
  });

  test('platform stream overrides retain data, errors and close', () async {
    final platform = _OverridePlatform();
    addTearDown(platform.dispose);
    final stream = platform.device('a').characteristicValueStream;
    BluetoothCharacteristicValue event(String id) =>
        BluetoothCharacteristicValue(
          deviceId: id,
          serviceId: '',
          characteristicId: '2a19',
          value: Uint8List(0),
        );
    final valid = event('a');
    final result = expectLater(
      stream,
      emitsInOrder([same(valid), emitsError('lost'), emitsDone]),
    );
    platform.events.add(event('b'));
    platform.events.add(valid);
    platform.events.addError('lost');
    await platform.events.close();
    await result;
  });
}

class _OverridePlatform extends FakeQuickBluePlatform {
  final events = StreamController<BluetoothCharacteristicValue>.broadcast();
  @override
  Stream<BluetoothCharacteristicValue> get characteristicValueStream =>
      events.stream;
}

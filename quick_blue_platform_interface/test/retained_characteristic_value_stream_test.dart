import 'dart:typed_data';

import 'package:quick_blue_platform_interface/src/characteristic_lifecycle.dart';
import 'package:test/test.dart';

import 'test_support/fake_quick_blue_platform.dart';

void main() {
  test(
    'legacy routing preserves service order and isolates device and UUID',
    () async {
      final platform = FakeQuickBluePlatform();
      addTearDown(platform.dispose);
      final received = <String>[];
      final bytes = Uint8List.fromList([42]);

      void listen(
        String device,
        String service,
        String characteristic,
        String label,
      ) {
        final subscription = platform
            .characteristicValueStreamFor(device, service, characteristic)
            .listen((value) => received.add('$label ${value.single}'));
        addTearDown(subscription.cancel);
      }

      listen('a', '180D', '2a37', 'first');
      listen('b', '180D', '2a37', 'other device');
      listen('a', '', '2a37', 'empty');
      listen('a', '180D', '2a38', 'other characteristic');
      listen('a', '180F', '2A37', 'second');
      listen('a', '180d', '2A37', 'first again');

      platform.onValueChanged!(
        'a',
        '00002a37-0000-1000-8000-00805f9b34fb',
        bytes,
      );
      await pumpEventQueue();
      expect(received, ['empty 42', 'first 42', 'first again 42', 'second 42']);
      received.clear();

      platform.handleCharacteristicValueChanged('a', '180f', '2a37', bytes);
      await pumpEventQueue();
      expect(received, ['second 42']);
    },
  );

  test(
    'last scoped cancellation leaves global events and callbacks intact',
    () async {
      final platform = FakeQuickBluePlatform();
      addTearDown(platform.dispose);
      final received = <String>[];
      final global = platform.characteristicValueStream.listen(
        (event) => received.add('global ${event.value.single}'),
      );
      addTearDown(global.cancel);
      platform.onValueChanged = (_, _, value) =>
          received.add('callback ${value.single}');

      final scoped = platform
          .characteristicValueStreamFor('a', '180d', '2a37')
          .listen((_) => fail('cancelled listener'));
      await scoped.cancel();
      platform.handleCharacteristicValueChanged(
        'a',
        '',
        '2a37',
        Uint8List.fromList([1]),
      );
      platform.handleCharacteristicValueChanged(
        'a',
        '180d',
        '2a37',
        Uint8List.fromList([2]),
      );
      await pumpEventQueue();
      expect(received, ['callback 1', 'callback 2', 'global 1', 'global 2']);
    },
  );

  test(
    'raw value routing only registers controllers while listening',
    () async {
      final routing = CharacteristicLifecycleCoordinator(
        setNotifiable: (_, _, _, _) async {},
        setNotifiableWithSecurityRecovery: (_, _, _, _, _) async {},
      );
      final retained = routing.valueStreamFor('device-a', '180f', '2a19');
      routing.valueStreamFor('device-b', '180f', '2a19');
      expect(routing.activeValueKeyCount, 0);
      final listener = retained.listen((_) {});
      expect(routing.activeValueKeyCount, 1);
      await listener.cancel();
      expect(routing.activeValueKeyCount, 0);
    },
  );

  for (final legacy in <bool>[false, true]) {
    for (final cancelOldFirst in <bool>[false, true]) {
      test('old and fresh streams overlap: legacy=$legacy, '
          'cancelOldFirst=$cancelOldFirst', () async {
        final platform = FakeQuickBluePlatform();
        addTearDown(platform.dispose);
        final characteristic = platform
            .device('device-a')
            .characteristic('180d', '2a37');
        final oldStream = characteristic.valueStream;
        final initial = oldStream.listen((_) {});
        await initial.cancel();

        final freshStream = characteristic.valueStream;
        final freshValues = <Uint8List>[];
        final fresh = freshStream.listen(freshValues.add);
        addTearDown(fresh.cancel);
        final oldValues = <Uint8List>[];
        final old = oldStream.listen(oldValues.add);
        addTearDown(old.cancel);

        void emit(int value) {
          platform.handleCharacteristicValueChanged(
            'device-a',
            legacy ? '' : '180d',
            '2a37',
            Uint8List.fromList(<int>[value]),
          );
        }

        emit(1);
        await pumpEventQueue();
        expect(oldValues.map((value) => value.toList()), <List<int>>[
          <int>[1],
        ]);
        expect(freshValues.map((value) => value.toList()), <List<int>>[
          <int>[1],
        ]);

        await (cancelOldFirst ? old : fresh).cancel();
        emit(2);
        await pumpEventQueue();
        final remainingValues = cancelOldFirst ? freshValues : oldValues;
        expect(remainingValues.map((value) => value.toList()), <List<int>>[
          <int>[1],
          <int>[2],
        ]);
        final cancelledValues = cancelOldFirst ? oldValues : freshValues;
        expect(cancelledValues.length, 1);

        // A getter obtained during overlap still routes to a live stream.
        final getterValues = <Uint8List>[];
        final getter = characteristic.valueStream.listen(getterValues.add);
        addTearDown(getter.cancel);
        emit(3);
        await pumpEventQueue();
        expect(getterValues.single.toList(), <int>[3]);
        expect(remainingValues.last.toList(), <int>[3]);
        expect(platform.calls, isEmpty);
      });
    }
  }

  test(
    'overlapping listeners on one retained stream survive cancellation',
    () async {
      final platform = FakeQuickBluePlatform();
      addTearDown(platform.dispose);
      final stream = platform
          .device('device-a')
          .characteristic('180d', '2a37')
          .valueStream;
      final firstValues = <Uint8List>[];
      final secondValues = <Uint8List>[];
      final first = stream.listen(firstValues.add);
      final second = stream.listen(secondValues.add);
      addTearDown(first.cancel);
      addTearDown(second.cancel);
      await first.cancel();
      platform.handleCharacteristicValueChanged(
        'device-a',
        '180d',
        '2a37',
        Uint8List.fromList(<int>[1]),
      );
      await pumpEventQueue();
      expect(firstValues, isEmpty);
      expect(secondValues.single.toList(), <int>[1]);
      await second.cancel();
      final resumedValues = <Uint8List>[];
      final resumed = stream.listen(resumedValues.add);
      addTearDown(resumed.cancel);
      platform.handleCharacteristicValueChanged(
        'device-a',
        '180d',
        '2a37',
        Uint8List.fromList(<int>[2]),
      );
      await pumpEventQueue();
      expect(resumedValues.single.toList(), <int>[2]);
      expect(platform.calls, isEmpty);
    },
  );

  test(
    'retained raw characteristic value stream delivers after re-listen',
    () async {
      final platform = FakeQuickBluePlatform();
      addTearDown(platform.dispose);
      final stream = platform
          .device('device-a')
          .characteristic('180d', '2a37')
          .valueStream;
      final initialValues = <Uint8List>[];
      final firstSubscription = stream.listen(initialValues.add);
      addTearDown(firstSubscription.cancel);

      platform.handleCharacteristicValueChanged(
        'device-a',
        '180d',
        '2a37',
        Uint8List.fromList(<int>[1]),
      );
      await pumpEventQueue();
      expect(initialValues.map((value) => value.toList()), <List<int>>[
        <int>[1],
      ]);
      await firstSubscription.cancel();

      // Reuse the exact stream, rather than obtaining a new getter result.
      final resumedValues = <Uint8List>[];
      final secondSubscription = stream.listen(resumedValues.add);
      addTearDown(secondSubscription.cancel);
      platform.handleCharacteristicValueChanged(
        'device-a',
        '180d',
        '2a37',
        Uint8List.fromList(<int>[2]),
      );
      await pumpEventQueue();

      expect(resumedValues.map((value) => value.toList()), <List<int>>[
        <int>[2],
      ]);
      expect(
        platform.calls,
        isEmpty,
        reason: 'Raw streams do not enable notifications.',
      );
    },
  );
}

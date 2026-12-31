import 'dart:async';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';
import 'test_support/fake_quick_blue_platform.dart';

void main() {
  test(
    'disconnect during pending release leaves replacement independent',
    () async {
      final release = Completer<void>();
      final platform = FakeQuickBluePlatform(
        setNotifiableCompletions: [Completer<void>()..complete(), release],
      );
      addTearDown(platform.dispose);
      final device = platform.device('device-a');
      final characteristic = device.characteristic('180f', '2a19');
      final old = characteristic.notifications().listen((_) {});
      await pumpEventQueue();
      final cancelling = old.cancel();
      await pumpEventQueue();
      expect(platform.calls.last, 'setNotifiable device-a 180f 2a19 disabled');
      await device.disconnect();
      await device.connect();
      final fresh = characteristic.notifications().listen((_) {});
      addTearDown(fresh.cancel);
      await pumpEventQueue();
      expect(
        platform.calls.last,
        'setNotifiable device-a 180f 2a19 notification',
      );
      release.complete();
      await cancelling;
      await platform.device('other').disconnect();
      final peer = characteristic.notifications().listen((_) {});
      addTearDown(peer.cancel);
      await pumpEventQueue();
      await fresh.cancel();
      await peer.cancel();
      expect(platform.calls.where((call) => call.startsWith('setNotifiable')), [
        'setNotifiable device-a 180f 2a19 notification',
        'setNotifiable device-a 180f 2a19 disabled',
        'setNotifiable device-a 180f 2a19 notification',
        'setNotifiable device-a 180f 2a19 disabled',
      ]);
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  test(
    'late authentication failure cannot pair a replacement connection',
    () async {
      final gate = Completer<void>();
      final platform = FakeQuickBluePlatform(
        setNotifiableCompletions: [gate],
        securityRecoveryResult: QuickBlueSecurityRecoveryResult.recovered,
      );
      addTearDown(platform.dispose);
      final device = platform.device('device-a');
      final old = device
          .characteristic('180f', '2a19')
          .notifications()
          .listen((_) {});
      await pumpEventQueue();
      expect(platform.calls.single, startsWith('setNotifiable'));
      await device.disconnect();
      await device.connect();
      gate.completeError(
        const QuickBlueSecurityException(
          reason: QuickBlueSecurityErrorReason.insufficientAuthentication,
          nativeDomain: 'test',
          nativeCode: 5,
          operation: 'setNotifiable',
          message: 'Pair',
        ),
      );
      await pumpEventQueue();
      await old.cancel();
      expect(
        platform.calls.where(
          (call) => call.startsWith('performSecurityRecovery'),
        ),
        isEmpty,
      );
    },
  );

  for (final pending in [false, true]) {
    test(
      'disconnect retires notification ownership, pending setup: $pending',
      () async {
        final gate = Completer<void>();
        final platform = FakeQuickBluePlatform(
          setNotifiableCompletions: [if (pending) gate],
        );
        addTearDown(platform.dispose);
        final device = platform.device('device-a');
        final characteristic = device.characteristic('180f', '2a19');
        final stale = <Uint8List>[];
        var closed = false;
        final old = characteristic.notifications().listen(
          stale.add,
          onDone: () => closed = true,
        );
        await pumpEventQueue();
        final peer = platform
            .device('device-b')
            .characteristic('180f', '2a19')
            .notifications()
            .listen((_) {});
        addTearDown(peer.cancel);
        await pumpEventQueue();
        await device.disconnect();
        await device.connect();
        final received = <Uint8List>[];
        final fresh = characteristic.notifications().listen(received.add);
        addTearDown(fresh.cancel);
        await pumpEventQueue();
        final enables = platform.calls
            .where((call) => call.endsWith('notification'))
            .toList();
        if (pending) gate.complete();
        expect(enables, [
          'setNotifiable device-a 180f 2a19 notification',
          'setNotifiable device-b 180f 2a19 notification',
          'setNotifiable device-a 180f 2a19 notification',
        ]);
        await pumpEventQueue();
        platform.handleCharacteristicValueChanged(
          'device-a',
          '180f',
          '2a19',
          Uint8List.fromList([42]),
        );
        await pumpEventQueue();
        expect(closed, isTrue);
        expect(stale, isEmpty);
        expect(received.single, [42]);
        await old.cancel();
        expect(
          platform.calls.where((call) => call.endsWith('disabled')),
          isEmpty,
        );
        await fresh.cancel();
        await peer.cancel();
        expect(platform.calls.where((call) => call.endsWith('disabled')), [
          'setNotifiable device-a 180f 2a19 disabled',
          'setNotifiable device-b 180f 2a19 disabled',
        ]);
      },
      timeout: const Timeout(Duration(seconds: 3)),
    );
  }

  test(
    'disconnect during recovery does not enable a retired subscription',
    () async {
      final gate = Completer<void>();
      final platform = FakeQuickBluePlatform(
        setNotifiableError: const QuickBlueSecurityException(
          reason: QuickBlueSecurityErrorReason.insufficientAuthentication,
          nativeDomain: 'test',
          nativeCode: 5,
          operation: 'setNotifiable',
          message: 'Pair',
        ),
        securityRecoveryResult: QuickBlueSecurityRecoveryResult.recovered,
        securityRecoveryCompleter: gate,
      );
      addTearDown(platform.dispose);
      final device = platform.device('device-a');
      final old = device
          .characteristic('180f', '2a19')
          .notifications()
          .listen((_) {});
      await pumpEventQueue();
      expect(platform.calls.last, contains('performSecurityRecovery'));
      await device.disconnect();
      platform.setNotifiableError = null;
      gate.complete();
      await pumpEventQueue();
      await old.cancel();
      expect(
        platform.calls.where((call) => call.startsWith('setNotifiable')),
        hasLength(1),
      );
    },
  );

  for (final (delayed, cancel) in [
    (false, false),
    (true, false),
    (false, true),
  ]) {
    test('terminal notification setup failure permits retry '
        '(delayed: $delayed, explicit cancellation: $cancel)', () async {
      final error = StateError('terminal setup failure');
      final enable = Completer<void>();
      final platform = FakeQuickBluePlatform(
        setNotifiableError: delayed ? null : error,
        setNotifiableCompletions: delayed
            ? <Completer<void>>[enable]
            : <Completer<void>>[],
      );
      addTearDown(platform.dispose);
      final characteristic = platform
          .device('device-a')
          .characteristic('service-a', 'characteristic-a');
      final events = <Object>[];
      final done = Completer<void>();
      final subscription = characteristic.notifications().listen(
        events.add,
        onError: (Object failure) => events.add(failure),
        onDone: cancel
            ? null
            : () {
                events.add('done');
                done.complete();
              },
      );
      addTearDown(subscription.cancel);
      await pumpEventQueue();
      if (delayed) {
        platform.handleCharacteristicValueChanged(
          'device-a',
          'service-a',
          'characteristic-a',
          Uint8List.fromList(<int>[1]),
        );
        await pumpEventQueue();
        expect(events, isEmpty);
        enable.completeError(error);
      }
      await pumpEventQueue();
      expect(events.whereType<StateError>(), <Object>[error]);
      expect(platform.calls, hasLength(1));
      if (cancel) {
        await subscription.cancel();
      } else {
        await done.future.timeout(const Duration(seconds: 2));
      }
      await pumpEventQueue();
      expect(events, <Object>[error, if (!cancel) 'done']);
      expect(platform.calls, <String>[
        'setNotifiable device-a service-a characteristic-a notification',
      ]);

      // A failed subscription owns no claim, even without explicit cancellation.
      platform.setNotifiableError = null;
      final retry = characteristic.notifications().listen((_) {});
      await pumpEventQueue();
      await retry.cancel();
      expect(platform.calls, <String>[
        'setNotifiable device-a service-a characteristic-a notification',
        'setNotifiable device-a service-a characteristic-a notification',
        'setNotifiable device-a service-a characteristic-a disabled',
      ]);
    });
  }

  for (final (succeeds, buffered) in [
    (true, true),
    (false, true),
    (true, false),
  ]) {
    test('cancelled pending notification setup settles its claim '
        '(success: $succeeds, buffered: $buffered)', () async {
      final enable = Completer<void>();
      final disable = Completer<void>();
      final platform = FakeQuickBluePlatform(
        setNotifiableCompletions: <Completer<void>>[enable, disable],
      );
      addTearDown(platform.dispose);
      final characteristic = platform
          .device('device-a')
          .characteristic('service-a', 'characteristic-a');
      final events = <Object>[];
      final subscription = characteristic.notifications().listen(
        events.add,
        onError: buffered ? events.add : null,
        onDone: () => events.add('done'),
      );
      await pumpEventQueue();
      if (buffered) {
        platform.handleCharacteristicValueChanged(
          'device-a',
          'service-a',
          'characteristic-a',
          Uint8List.fromList(<int>[2]),
        );
        await pumpEventQueue();
      }
      var cancelled = false;
      final cancellation = subscription.cancel().then((_) => cancelled = true);
      await pumpEventQueue();
      expect(cancelled, isFalse);
      expect(platform.calls, hasLength(1));
      if (succeeds) {
        enable.complete();
      } else {
        enable.completeError(StateError('late setup failure'));
      }
      await pumpEventQueue();
      if (succeeds) {
        expect(cancelled, isFalse);
        expect(platform.calls, <String>[
          'setNotifiable device-a service-a characteristic-a notification',
          'setNotifiable device-a service-a characteristic-a disabled',
        ]);
        disable.complete();
      }
      await cancellation.timeout(const Duration(seconds: 2));
      await subscription.cancel();
      await pumpEventQueue();
      expect(events, isEmpty);
      expect(platform.calls, <String>[
        'setNotifiable device-a service-a characteristic-a notification',
        if (succeeds)
          'setNotifiable device-a service-a characteristic-a disabled',
      ]);
    });
  }

  test(
    'conflicting notification setup closes without releasing the owner',
    () async {
      final platform = FakeQuickBluePlatform();
      addTearDown(platform.dispose);
      final characteristic = platform
          .device('device-a')
          .characteristic('service-a', 'characteristic-a');
      final values = <Uint8List>[];
      final owner = characteristic.notifications().listen(values.add);
      addTearDown(owner.cancel);
      await pumpEventQueue();
      final events = <Object>[];
      final done = Completer<void>();
      final conflict = characteristic
          .notifications(bleInputProperty: BleInputProperty.indication)
          .listen(
            events.add,
            onError: (Object error) => events.add(error),
            onDone: () {
              events.add('done');
              done.complete();
            },
          );
      addTearDown(conflict.cancel);
      await pumpEventQueue();
      expect(events.whereType<QuickBlueException>(), hasLength(1));
      expect(platform.calls, hasLength(1));
      await done.future.timeout(const Duration(seconds: 2));
      await pumpEventQueue();
      expect(events, <Matcher>[
        isA<QuickBlueException>()
            .having(
              (error) => error.code,
              'code',
              QuickBlueErrorCode.invalidState,
            )
            .having((error) => error.operation, 'operation', 'notifications'),
        equals('done'),
      ]);
      await conflict.cancel();
      expect(platform.calls, <String>[
        'setNotifiable device-a service-a characteristic-a notification',
      ]);
      platform.handleCharacteristicValueChanged(
        'device-a',
        'service-a',
        'characteristic-a',
        Uint8List.fromList(<int>[3]),
      );
      await pumpEventQueue();
      expect(values.single, Uint8List.fromList(<int>[3]));
      await owner.cancel();
      expect(platform.calls, <String>[
        'setNotifiable device-a service-a characteristic-a notification',
        'setNotifiable device-a service-a characteristic-a disabled',
      ]);
    },
  );

  test(
    'BluetoothCharacteristic notifications enable and disable notify',
    () async {
      final platform = FakeQuickBluePlatform();
      addTearDown(platform.dispose);

      final values = <Uint8List>[];
      final characteristic = platform
          .device('device-a')
          .characteristic('service-a', 'characteristic-a');

      final subscription = characteristic.notifications().listen(values.add);
      await pumpEventQueue();

      expect(platform.calls, <String>[
        'setNotifiable device-a service-a characteristic-a notification',
      ]);

      platform.handleCharacteristicValueChanged(
        'device-a',
        'service-a',
        'characteristic-a',
        Uint8List.fromList(<int>[7, 8, 9]),
      );
      await pumpEventQueue();

      expect(values.single, Uint8List.fromList(<int>[7, 8, 9]));

      await subscription.cancel();

      expect(platform.calls, <String>[
        'setNotifiable device-a service-a characteristic-a notification',
        'setNotifiable device-a service-a characteristic-a disabled',
      ]);
    },
  );

  test(
    'BluetoothCharacteristic notifications recover security setup errors',
    () async {
      const securityError = QuickBlueSecurityException(
        reason: QuickBlueSecurityErrorReason.insufficientEncryption,
        nativeDomain: 'test.security',
        nativeCode: 15,
        operation: 'setNotifiable',
        deviceId: 'device-a',
        message: 'Encryption required',
      );
      final platform = FakeQuickBluePlatform(
        setNotifiableError: securityError,
        clearSecurityErrorsOnPair: true,
      );
      addTearDown(platform.dispose);

      final errors = <Object>[];
      final subscription = platform
          .device('device-a')
          .characteristic('service-a', 'characteristic-a')
          .notifications()
          .listen((_) {}, onError: errors.add);
      await pumpEventQueue();

      expect(errors, isEmpty);
      expect(platform.calls, <String>[
        'setNotifiable device-a service-a characteristic-a notification',
        'bondState device-a',
        'pair device-a',
        'setNotifiable device-a service-a characteristic-a notification',
      ]);

      await subscription.cancel();
    },
  );

  test(
    'BluetoothCharacteristic notifications waits for notify before forwarding',
    () async {
      final enableNotify = Completer<void>();
      final platform = FakeQuickBluePlatform(
        setNotifiableCompletions: <Completer<void>>[enableNotify],
      );
      addTearDown(platform.dispose);

      final values = <Uint8List>[];
      final characteristic = platform
          .device('device-a')
          .characteristic('service-a', 'characteristic-a');

      final subscription = characteristic.notifications().listen(values.add);
      await pumpEventQueue();

      expect(platform.calls, <String>[
        'setNotifiable device-a service-a characteristic-a notification',
      ]);

      platform.handleCharacteristicValueChanged(
        'device-a',
        'service-a',
        'characteristic-a',
        Uint8List.fromList(<int>[7, 8, 9]),
      );
      await pumpEventQueue();

      expect(values, isEmpty);

      enableNotify.complete();
      await pumpEventQueue();

      expect(values.single, Uint8List.fromList(<int>[7, 8, 9]));

      await subscription.cancel();
    },
  );

  test(
    'BluetoothCharacteristic notifications share native listener ownership',
    () async {
      final platform = FakeQuickBluePlatform();
      addTearDown(platform.dispose);

      final firstValues = <Uint8List>[];
      final secondValues = <Uint8List>[];
      final device = platform.device('device-a');
      final firstCharacteristic = device.characteristic(
        'service-a',
        'characteristic-a',
      );
      final secondCharacteristic = device.characteristic(
        'service-a',
        'characteristic-a',
      );

      final firstSubscription = firstCharacteristic.notifications().listen(
        firstValues.add,
      );
      final secondSubscription = secondCharacteristic.notifications().listen(
        secondValues.add,
      );
      await pumpEventQueue();

      expect(platform.calls, <String>[
        'setNotifiable device-a service-a characteristic-a notification',
      ]);

      await firstSubscription.cancel();
      expect(platform.calls, hasLength(1));

      platform.handleCharacteristicValueChanged(
        'device-a',
        'service-a',
        'characteristic-a',
        Uint8List.fromList(<int>[1, 2, 3]),
      );
      await pumpEventQueue();

      expect(firstValues, isEmpty);
      expect(secondValues.single, Uint8List.fromList(<int>[1, 2, 3]));

      await secondSubscription.cancel();
      expect(platform.calls, <String>[
        'setNotifiable device-a service-a characteristic-a notification',
        'setNotifiable device-a service-a characteristic-a disabled',
      ]);
    },
  );

  test(
    'BluetoothCharacteristic can re-enable after failed final disable',
    () async {
      final platform = FakeQuickBluePlatform();
      addTearDown(platform.dispose);
      final characteristic = platform
          .device('device-a')
          .characteristic('service-a', 'characteristic-a');

      final subscription = characteristic.notifications().listen((_) {});
      await pumpEventQueue();

      final disableError = StateError('disable failed');
      platform.setNotifiableError = disableError;
      await expectLater(subscription.cancel(), throwsA(same(disableError)));

      platform.setNotifiableError = null;
      final retrySubscription = characteristic.notifications().listen((_) {});
      await pumpEventQueue();
      await retrySubscription.cancel();

      expect(platform.calls, <String>[
        'setNotifiable device-a service-a characteristic-a notification',
        'setNotifiable device-a service-a characteristic-a disabled',
        'setNotifiable device-a service-a characteristic-a notification',
        'setNotifiable device-a service-a characteristic-a disabled',
      ]);
    },
  );
}

import 'dart:async';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';
import 'test_support/fake_quick_blue_platform.dart';

void main() {
  test('service-scoped duplicate characteristics remain ambiguous', () async {
    final platform = FakeQuickBluePlatform(
      discoveredServices: [
        BluetoothService(
          deviceId: 'device-a',
          uuid: '180f',
          characteristics: const ['2a19', '2a19'],
        ),
      ],
    );
    addTearDown(platform.dispose);
    final gatt = await platform.device('device-a').discoverGatt();
    for (final service in [null, '180F']) {
      expect(gatt.hasCharacteristic('2A19', service: service), isTrue);
      expect(gatt.hasCharacteristic('2a18', service: service), isFalse);
      expect(
        () => gatt.characteristic('2a19', service: service),
        throwsA(
          isA<QuickBlueException>()
              .having((e) => e.code, 'code', QuickBlueErrorCode.ambiguous)
              .having(
                (e) => e.message,
                'message',
                allOf(
                  contains('180f'),
                  isNot(contains('multiple services')),
                  isNot(contains('Specify a service')),
                ),
              ),
        ),
      );
    }
  });

  test(
    'native discovery failure rejects partial results and permits immediate retry',
    () async {
      final platform = FakeQuickBluePlatform(completesServiceDiscovery: false);
      addTearDown(platform.dispose);
      final device = platform.device('device-a');
      const error = QuickBlueException(
        code: QuickBlueErrorCode.operationFailed,
        operation: 'discoverServices',
        deviceId: 'device-a',
        message: 'native failure',
      );
      final completions = <String>[];
      final subscription = platform.serviceDiscoveryCompleteStream.listen(
        completions.add,
      );
      addTearDown(subscription.cancel);
      final first = expectLater(
        device.discoverServices(),
        throwsA(same(error)),
      );
      final joined = expectLater(device.discoverGatt(), throwsA(same(error)));
      final peer = platform.device('device-b').discoverServices();
      await pumpEventQueue();
      platform.handleServiceDiscovered('device-a', 'partial', []);
      platform.handleServiceDiscoveryFailed('device-a', error);
      final retry = device.discoverServices();
      await pumpEventQueue();
      platform.onServiceDiscoveryComplete('device-b');
      platform.handleServiceDiscovered('device-a', 'new', []);
      platform.onServiceDiscoveryComplete('device-a');
      await Future.wait([first, joined]);
      expect(await peer, isEmpty);
      expect((await retry).single.uuid, 'new');
      expect(completions, ['device-b', 'device-a']);
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  test('BluetoothDevice.discoverGatt exposes discovered services', () async {
    final discoveredServices = <BluetoothService>[
      BluetoothService(
        deviceId: 'device-a',
        uuid: 'service-a',
        characteristics: const <String>['characteristic-a'],
      ),
    ];
    final platform = FakeQuickBluePlatform(
      discoveredServices: discoveredServices,
    );
    addTearDown(platform.dispose);

    final gatt = await platform.device('device-a').discoverGatt();

    expect(gatt.deviceId, 'device-a');
    expect(gatt.services, discoveredServices);
    expect(platform.calls, <String>['discoverServices device-a']);
  });

  test('fixture snapshots stay valid without an invalidation callback', () {
    final platform = FakeQuickBluePlatform();
    addTearDown(platform.dispose);

    // ignore: invalid_use_of_internal_member
    final gatt = BluetoothGatt.internal(
      device: platform.device('device-a'),
      services: const <BluetoothService>[],
    );

    expect(gatt.isValid, isTrue);
  });

  test(
    'indexed lookups preserve aliases, duplicate order and validity',
    () async {
      const fullService = '0000180A-0000-1000-8000-00805F9B34FB';
      const fullChar = '00002A29-0000-1000-8000-00805F9B34FB';
      final platform = FakeQuickBluePlatform(
        discoveredServices: [
          BluetoothService(
            deviceId: 'device-a',
            uuid: '180a',
            characteristics: ['2a29', '2a24'],
          ),
          BluetoothService(
            deviceId: 'device-a',
            uuid: fullService,
            characteristics: [fullChar, '2a25'],
          ),
          BluetoothService(
            deviceId: 'device-a',
            uuid: 'other',
            characteristics: ['2a29'],
          ),
        ],
      );
      addTearDown(platform.dispose);
      final gatt = await platform.device('device-a').discoverGatt();
      for (var pass = 0; pass < 2; pass++) {
        expect(
          gatt.characteristicInfo('2A24', service: fullService).uuid,
          '2a24',
        );
        expect(gatt.characteristicInfo('2A25', service: '180a').uuid, '2a25');
        expect(gatt.hasCharacteristic('2a25', service: 'other'), isFalse);
        expect(
          gatt.characteristicInfo(fullChar, service: 'other').uuid,
          '2a29',
        );
        for (final service in [null, '180A']) {
          expect(
            () => gatt.characteristicInfo('2a29', service: service),
            throwsA(
              isA<QuickBlueException>()
                  .having((e) => e.code, 'code', QuickBlueErrorCode.ambiguous)
                  .having(
                    (e) => e.details,
                    'services',
                    service == null
                        ? '180a, $fullService, other'
                        : '180a, $fullService',
                  ),
            ),
          );
        }
      }
      platform.handleGattServicesChanged('device-a');
      expect(
        () => gatt.hasCharacteristic('2a24', service: '180a'),
        throwsA(
          isA<QuickBlueException>().having(
            (e) => e.code,
            'code',
            QuickBlueErrorCode.invalidState,
          ),
        ),
      );
    },
  );

  test('an opaque identifier cannot alias a normalized UUID key', () async {
    const opaque = '{012345678901234567890123456789}';
    final platform = FakeQuickBluePlatform(
      discoveredServices: [
        BluetoothService(
          deviceId: 'device-a',
          uuid: 'service',
          characteristics: [opaque],
        ),
      ],
    );
    addTearDown(platform.dispose);
    final gatt = await platform.device('device-a').discoverGatt();
    expect(gatt.hasCharacteristic(opaque), isTrue);
    expect(gatt.hasCharacteristic('{$opaque}'), isFalse);
  });

  test('service changes invalidate discovered GATT snapshots', () async {
    final platform = FakeQuickBluePlatform(
      discoveredServices: <BluetoothService>[
        BluetoothService(
          deviceId: 'device-a',
          uuid: 'service-a',
          characteristics: const <String>['characteristic-a'],
        ),
      ],
    );
    addTearDown(platform.dispose);

    final gatt = await platform.device('device-a').discoverGatt();
    expect(gatt.isValid, isTrue);

    platform.handleGattServicesChanged('device-a');

    expect(gatt.isValid, isFalse);
    expect(
      () => gatt.characteristic('characteristic-a'),
      throwsA(
        isA<QuickBlueException>()
            .having(
              (error) => error.code,
              'code',
              QuickBlueErrorCode.invalidState,
            )
            .having(
              (error) => error.operation,
              'operation',
              'resolveCharacteristic',
            ),
      ),
    );
  });

  test(
    'BluetoothGatt.characteristic resolves a discovered characteristic',
    () async {
      final platform = FakeQuickBluePlatform(
        readValueResult: Uint8List.fromList(<int>[1, 2, 3]),
        discoveredServices: <BluetoothService>[
          BluetoothService(
            deviceId: 'device-a',
            uuid: 'service-a',
            characteristics: const <String>['characteristic-a'],
          ),
        ],
      );
      addTearDown(platform.dispose);

      final gatt = await platform.device('device-a').discoverGatt();
      final value = await gatt.characteristic('characteristic-a').read();

      expect(value, Uint8List.fromList(<int>[1, 2, 3]));
      expect(platform.calls, <String>[
        'discoverServices device-a',
        'readValue device-a service-a characteristic-a',
      ]);
    },
  );

  test('BluetoothGatt.characteristic matches short and full UUIDs', () async {
    final platform = FakeQuickBluePlatform(
      readValueResult: Uint8List.fromList(<int>[4, 5, 6]),
      discoveredServices: <BluetoothService>[
        BluetoothService(
          deviceId: 'device-a',
          uuid: '0000180d-0000-1000-8000-00805f9b34fb',
          characteristics: const <String>[
            '00002a37-0000-1000-8000-00805f9b34fb',
          ],
        ),
      ],
    );
    addTearDown(platform.dispose);

    final gatt = await platform.device('device-a').discoverGatt();
    final value = await gatt.characteristic('2a37', service: '180d').read();

    expect(value, Uint8List.fromList(<int>[4, 5, 6]));
    expect(platform.calls, <String>[
      'discoverServices device-a',
      'readValue device-a '
          '0000180d-0000-1000-8000-00805f9b34fb '
          '00002a37-0000-1000-8000-00805f9b34fb',
    ]);
  });

  test('BluetoothGatt.characteristic exposes characteristic info', () async {
    final platform = FakeQuickBluePlatform(
      discoveredServices: <BluetoothService>[
        BluetoothService(
          deviceId: 'device-a',
          uuid: 'service-a',
          characteristics: const <String>['characteristic-a'],
          characteristicDetails: <BluetoothCharacteristicInfo>[
            BluetoothCharacteristicInfo(
              uuid: 'characteristic-a',
              canRead: true,
            ),
          ],
        ),
      ],
    );
    addTearDown(platform.dispose);

    final gatt = await platform.device('device-a').discoverGatt();

    expect(gatt.characteristicInfo('characteristic-a').canRead, isTrue);
  });

  test(
    'BluetoothGatt.hasCharacteristic returns true when discovered',
    () async {
      final platform = FakeQuickBluePlatform(
        discoveredServices: <BluetoothService>[
          BluetoothService(
            deviceId: 'device-a',
            uuid: 'service-a',
            characteristics: const <String>['characteristic-a'],
          ),
        ],
      );
      addTearDown(platform.dispose);

      final gatt = await platform.device('device-a').discoverGatt();

      expect(gatt.hasCharacteristic('characteristic-a'), isTrue);
    },
  );

  test(
    'BluetoothGatt.hasCharacteristic returns false when not found',
    () async {
      final platform = FakeQuickBluePlatform(
        discoveredServices: <BluetoothService>[
          BluetoothService(
            deviceId: 'device-a',
            uuid: 'service-a',
            characteristics: const <String>['characteristic-a'],
          ),
        ],
      );
      addTearDown(platform.dispose);

      final gatt = await platform.device('device-a').discoverGatt();

      expect(gatt.hasCharacteristic('missing-characteristic'), isFalse);
    },
  );

  test('BluetoothGatt.hasCharacteristic applies service filters', () async {
    final platform = FakeQuickBluePlatform(
      discoveredServices: <BluetoothService>[
        BluetoothService(
          deviceId: 'device-a',
          uuid: 'service-a',
          characteristics: const <String>['characteristic-a'],
        ),
        BluetoothService(
          deviceId: 'device-a',
          uuid: 'service-b',
          characteristics: const <String>['characteristic-b'],
        ),
      ],
    );
    addTearDown(platform.dispose);

    final gatt = await platform.device('device-a').discoverGatt();

    expect(
      gatt.hasCharacteristic('characteristic-a', service: 'service-a'),
      isTrue,
    );
    expect(
      gatt.hasCharacteristic('characteristic-a', service: 'service-b'),
      isFalse,
    );
  });

  test(
    'BluetoothGatt.hasCharacteristic matches short and full UUIDs',
    () async {
      final platform = FakeQuickBluePlatform(
        discoveredServices: <BluetoothService>[
          BluetoothService(
            deviceId: 'device-a',
            uuid: '0000180d-0000-1000-8000-00805f9b34fb',
            characteristics: const <String>[
              '00002a37-0000-1000-8000-00805f9b34fb',
            ],
          ),
        ],
      );
      addTearDown(platform.dispose);

      final gatt = await platform.device('device-a').discoverGatt();

      expect(gatt.hasCharacteristic('2a37', service: '180d'), isTrue);
    },
  );

  test('BluetoothGatt.hasCharacteristic returns true when ambiguous', () async {
    final platform = FakeQuickBluePlatform(
      discoveredServices: <BluetoothService>[
        BluetoothService(
          deviceId: 'device-a',
          uuid: 'service-a',
          characteristics: const <String>['characteristic-a'],
        ),
        BluetoothService(
          deviceId: 'device-a',
          uuid: 'service-b',
          characteristics: const <String>['characteristic-a'],
        ),
      ],
    );
    addTearDown(platform.dispose);

    final gatt = await platform.device('device-a').discoverGatt();

    expect(gatt.hasCharacteristic('characteristic-a'), isTrue);
  });

  test('BluetoothGatt.characteristic throws with service filter and missing '
      'characteristic context', () async {
    final platform = FakeQuickBluePlatform(
      discoveredServices: <BluetoothService>[
        BluetoothService(
          deviceId: 'device-a',
          uuid: 'service-b',
          characteristics: const <String>['characteristic-a'],
        ),
      ],
    );
    addTearDown(platform.dispose);

    final gatt = await platform.device('device-a').discoverGatt();
    expect(
      () => gatt.characteristic('characteristic-a', service: 'service-a'),
      throwsA(
        isA<QuickBlueException>()
            .having((error) => error.code, 'code', QuickBlueErrorCode.notFound)
            .having(
              (error) => error.message,
              'message',
              contains('under service service-a'),
            ),
      ),
    );
  });

  test('BluetoothGatt.characteristic throws when not found', () async {
    final platform = FakeQuickBluePlatform(
      discoveredServices: <BluetoothService>[
        BluetoothService(
          deviceId: 'device-a',
          uuid: 'service-a',
          characteristics: const <String>['characteristic-a'],
        ),
      ],
    );
    addTearDown(platform.dispose);

    final gatt = await platform.device('device-a').discoverGatt();

    expect(
      () => gatt.characteristic('missing-characteristic'),
      throwsA(
        isA<QuickBlueException>()
            .having((error) => error.code, 'code', QuickBlueErrorCode.notFound)
            .having(
              (error) => error.message,
              'message',
              contains('Characteristic missing-characteristic not found'),
            ),
      ),
    );
  });

  test(
    'BluetoothGatt.characteristic throws when characteristic is ambiguous',
    () async {
      final platform = FakeQuickBluePlatform(
        discoveredServices: <BluetoothService>[
          BluetoothService(
            deviceId: 'device-a',
            uuid: 'service-a',
            characteristics: const <String>['characteristic-a'],
          ),
          BluetoothService(
            deviceId: 'device-a',
            uuid: 'service-b',
            characteristics: const <String>['characteristic-a'],
          ),
        ],
      );
      addTearDown(platform.dispose);

      final gatt = await platform.device('device-a').discoverGatt();

      expect(
        () => gatt.characteristic('characteristic-a'),
        throwsA(
          isA<QuickBlueException>()
              .having(
                (error) => error.code,
                'code',
                QuickBlueErrorCode.ambiguous,
              )
              .having(
                (error) => error.message,
                'message',
                allOf(contains('multiple services'), contains('service-a')),
              ),
        ),
      );
    },
  );

  test(
    'BluetoothGatt.characteristic resolves ambiguous characteristic by service',
    () async {
      final platform = FakeQuickBluePlatform(
        readValueResult: Uint8List.fromList(<int>[7, 8, 9]),
        discoveredServices: <BluetoothService>[
          BluetoothService(
            deviceId: 'device-a',
            uuid: 'service-a',
            characteristics: const <String>['characteristic-a'],
          ),
          BluetoothService(
            deviceId: 'device-a',
            uuid: 'service-b',
            characteristics: const <String>['characteristic-a'],
          ),
        ],
      );
      addTearDown(platform.dispose);

      final gatt = await platform.device('device-a').discoverGatt();
      final value = await gatt
          .characteristic('characteristic-a', service: 'service-b')
          .read();

      expect(value, Uint8List.fromList(<int>[7, 8, 9]));
      expect(platform.calls, <String>[
        'discoverServices device-a',
        'readValue device-a service-b characteristic-a',
      ]);
    },
  );

  test('BluetoothDevice.discoverServices propagates platform errors', () async {
    final error = StateError('discover failed');
    final platform = FakeQuickBluePlatform(discoverServicesError: error);
    addTearDown(platform.dispose);

    await expectLater(
      platform.device('device-a').discoverServices(),
      throwsA(same(error)),
    );

    expect(platform.calls, <String>['discoverServices device-a']);
  });

  test(
    'BluetoothDevice.discoverServices coalesces concurrent device requests',
    () async {
      final discovery = Completer<void>();
      final platform = FakeQuickBluePlatform(
        discoveredServices: <BluetoothService>[
          BluetoothService(
            deviceId: 'device-a',
            uuid: 'service-a',
            characteristics: const <String>['characteristic-a'],
          ),
        ],
        discoverServicesCompletion: discovery,
      );
      addTearDown(platform.dispose);

      final device = platform.device('device-a');
      final firstDiscovery = device.discoverServices();
      final secondDiscovery = device.discoverServices();
      await pumpEventQueue();

      expect(platform.calls, <String>['discoverServices device-a']);

      discovery.complete();
      final results = await Future.wait(<Future<List<BluetoothService>>>[
        firstDiscovery,
        secondDiscovery,
      ]);

      expect(results[0].map((service) => service.uuid), <String>['service-a']);
      expect(results[1].map((service) => service.uuid), <String>['service-a']);
      expect(results[0], same(results[1]));
    },
  );

  test('BluetoothDevice.discoverServices can retry after failure', () async {
    final error = StateError('discover failed');
    final platform = FakeQuickBluePlatform(
      discoveredServices: <BluetoothService>[
        BluetoothService(
          deviceId: 'device-a',
          uuid: 'service-a',
          characteristics: const <String>['characteristic-a'],
        ),
      ],
      discoverServicesError: error,
    );
    addTearDown(platform.dispose);

    final device = platform.device('device-a');
    await expectLater(device.discoverServices(), throwsA(same(error)));

    platform.discoverServicesError = null;
    final services = await device.discoverServices();

    expect(services.map((service) => service.uuid), <String>['service-a']);
    expect(platform.calls, <String>[
      'discoverServices device-a',
      'discoverServices device-a',
    ]);
  });

  test(
    'BluetoothDevice.discoverServices retries after timeout and disconnect',
    () async {
      final platform = FakeQuickBluePlatform(completesServiceDiscovery: false);
      addTearDown(platform.dispose);

      final device = platform.device('device-a');
      await device.connect();
      final discovery = device.discoverServices();
      await expectLater(
        discovery.timeout(Duration.zero),
        throwsA(isA<TimeoutException>()),
      );
      final cancellationExpectation = expectLater(
        discovery,
        throwsA(
          isA<QuickBlueException>()
              .having(
                (error) => error.code,
                'code',
                QuickBlueErrorCode.cancelled,
              )
              .having(
                (error) => error.operation,
                'operation',
                'discoverServices',
              )
              .having((error) => error.deviceId, 'deviceId', 'device-a'),
        ),
      );

      await device.disconnect();
      await cancellationExpectation;

      platform.completesServiceDiscovery = true;
      final services = await device.discoverServices();

      expect(services, isEmpty);
      expect(
        platform.calls.where((call) => call == 'discoverServices device-a'),
        hasLength(2),
      );
    },
  );

  test(
    'BluetoothDevice.discoverServices retries after GATT services change',
    () async {
      final platform = FakeQuickBluePlatform(completesServiceDiscovery: false);
      addTearDown(platform.dispose);

      final device = platform.device('device-a');
      final discovery = device.discoverServices();
      final cancellationExpectation = expectLater(
        discovery,
        throwsA(
          isA<QuickBlueException>()
              .having(
                (error) => error.code,
                'code',
                QuickBlueErrorCode.cancelled,
              )
              .having(
                (error) => error.message,
                'message',
                contains('GATT service database changed'),
              ),
        ),
      );

      platform.handleGattServicesChanged('device-a');
      await cancellationExpectation;

      platform.completesServiceDiscovery = true;
      expect(await device.discoverServices(), isEmpty);
      expect(
        platform.calls.where((call) => call == 'discoverServices device-a'),
        hasLength(2),
      );
    },
  );

  test(
    'an immediate discovery retry ignores the previous GATT cancellation',
    () async {
      final platform = FakeQuickBluePlatform(completesServiceDiscovery: false);
      addTearDown(platform.dispose);

      final device = platform.device('device-a');
      final cancelledDiscovery = device.discoverServices();

      platform.handleGattServicesChanged('device-a');
      platform.completesServiceDiscovery = true;
      final retry = device.discoverServices();

      await expectLater(
        cancelledDiscovery,
        throwsA(
          isA<QuickBlueException>().having(
            (error) => error.code,
            'code',
            QuickBlueErrorCode.cancelled,
          ),
        ),
      );
      expect(await retry, isEmpty);
    },
  );

  test('a disconnect while the native discovery start is still pending reports '
      'the disconnect', () async {
    final platform = FakeQuickBluePlatform(
      discoverServicesCompletion: Completer<void>(),
    );
    addTearDown(platform.dispose);

    final discovery = platform.device('device-a').discoverServices();
    await pumpEventQueue();

    platform.handleConnectionStateChanged(
      'device-a',
      BlueConnectionState.disconnected,
      BleStatus.success,
    );

    await expectLater(
      discovery,
      throwsA(
        isA<QuickBlueException>()
            .having((error) => error.code, 'code', QuickBlueErrorCode.cancelled)
            .having(
              (error) => error.message,
              'message',
              contains('because the device disconnected'),
            ),
      ),
    );
  });

  test(
    'a GATT services change while the native discovery start is still pending '
    'reports the change',
    () async {
      final platform = FakeQuickBluePlatform(
        discoverServicesCompletion: Completer<void>(),
      );
      addTearDown(platform.dispose);

      final discovery = platform.device('device-a').discoverServices();
      await pumpEventQueue();

      platform.handleGattServicesChanged('device-a');

      await expectLater(
        discovery,
        throwsA(
          isA<QuickBlueException>()
              .having(
                (error) => error.code,
                'code',
                QuickBlueErrorCode.cancelled,
              )
              .having(
                (error) => error.message,
                'message',
                contains('because its GATT service database changed'),
              ),
        ),
      );
    },
  );

  test('BluetoothDevice.setNotifiable propagates platform errors', () async {
    final error = StateError('notify failed');
    final platform = FakeQuickBluePlatform(setNotifiableError: error);
    addTearDown(platform.dispose);

    await expectLater(
      platform
          .device('device-a')
          .setNotifiable(
            'service-a',
            'characteristic-a',
            BleInputProperty.notification,
          ),
      throwsA(same(error)),
    );

    expect(platform.calls, <String>[
      'setNotifiable device-a service-a characteristic-a notification',
    ]);
  });

  test(
    'BluetoothDevice.readValue completes with the matching value event',
    () async {
      final platform = FakeQuickBluePlatform(
        readValueResult: Uint8List.fromList(<int>[4, 5, 6]),
      );
      addTearDown(platform.dispose);

      final device = platform.device('device-a');

      await expectLater(
        device.readValue('service-a', 'characteristic-a'),
        completion(Uint8List.fromList(<int>[4, 5, 6])),
      );
    },
  );

  test(
    'BluetoothCharacteristic.valueStream matches short and full UUIDs',
    () async {
      final platform = FakeQuickBluePlatform();
      addTearDown(platform.dispose);

      final characteristic = platform
          .device('device-a')
          .characteristic('180d', '2a37');

      final value = expectLater(
        characteristic.valueStream,
        emits(Uint8List.fromList(<int>[1, 2, 3])),
      );

      platform.handleCharacteristicValueChanged(
        'device-a',
        '0000180d-0000-1000-8000-00805f9b34fb',
        '00002a37-0000-1000-8000-00805f9b34fb',
        Uint8List.fromList(<int>[1, 2, 3]),
      );

      await value;
    },
  );

  test(
    'BluetoothCharacteristic.valueStream receives direct and legacy values',
    () async {
      final platform = FakeQuickBluePlatform();
      addTearDown(platform.dispose);

      final device = platform.device('device-a');
      final characteristic = device.characteristic('180d', '2a37');
      final otherCharacteristic = device.characteristic('180d', '2a38');
      final values = <Uint8List>[];
      final otherValues = <Uint8List>[];
      final subscription = characteristic.valueStream.listen(values.add);
      final otherSubscription = otherCharacteristic.valueStream.listen(
        otherValues.add,
      );

      platform.handleCharacteristicValueChanged(
        'device-a',
        '0000180d-0000-1000-8000-00805f9b34fb',
        '00002a37-0000-1000-8000-00805f9b34fb',
        Uint8List.fromList(<int>[1, 2, 3]),
      );
      platform.onValueChanged?.call(
        'device-a',
        '00002a37-0000-1000-8000-00805f9b34fb',
        Uint8List.fromList(<int>[4, 5, 6]),
      );
      platform.handleCharacteristicValueChanged(
        'device-a',
        '0000180d-0000-1000-8000-00805f9b34fb',
        '00002a38-0000-1000-8000-00805f9b34fb',
        Uint8List.fromList(<int>[7, 8, 9]),
      );
      await pumpEventQueue();

      expect(values.map((value) => value.toList()), [
        <int>[1, 2, 3],
        <int>[4, 5, 6],
      ]);
      expect(otherValues.map((value) => value.toList()), [
        <int>[7, 8, 9],
      ]);

      await subscription.cancel();
      await otherSubscription.cancel();
    },
  );

  test('BluetoothCharacteristic.setNotifiable delegates to platform', () async {
    final platform = FakeQuickBluePlatform();
    addTearDown(platform.dispose);

    final characteristic = platform
        .device('device-a')
        .characteristic('service-a', 'characteristic-a');

    await characteristic.setNotifiable(BleInputProperty.notification);
    await characteristic.setNotifiable(BleInputProperty.disabled);

    expect(platform.calls, <String>[
      'setNotifiable device-a service-a characteristic-a notification',
      'setNotifiable device-a service-a characteristic-a disabled',
    ]);
  });

  test(
    'BluetoothCharacteristic.setNotifiable propagates platform errors',
    () async {
      final error = StateError('notify failed');
      final platform = FakeQuickBluePlatform(setNotifiableError: error);
      addTearDown(platform.dispose);

      final characteristic = platform
          .device('device-a')
          .characteristic('service-a', 'characteristic-a');

      await expectLater(
        characteristic.setNotifiable(BleInputProperty.notification),
        throwsA(same(error)),
      );
      expect(platform.calls, <String>[
        'setNotifiable device-a service-a characteristic-a notification',
      ]);
    },
  );

  test('BluetoothDevice.readValue propagates platform errors', () async {
    final error = StateError('read failed');
    final platform = FakeQuickBluePlatform(readValueError: error);
    addTearDown(platform.dispose);

    await expectLater(
      platform.device('device-a').readValue('service-a', 'characteristic-a'),
      throwsA(same(error)),
    );

    expect(platform.calls, <String>[
      'readValue device-a service-a characteristic-a',
    ]);
  });

  test(
    'BluetoothDevice.readValue pairs and retries a security failure',
    () async {
      const securityError = QuickBlueSecurityException(
        reason: QuickBlueSecurityErrorReason.insufficientAuthentication,
        nativeDomain: 'test.security',
        nativeCode: 5,
        operation: 'readValue',
        deviceId: 'device-a',
        serviceId: 'service-a',
        characteristicId: 'characteristic-a',
        message: 'Authentication required',
      );
      final platform = FakeQuickBluePlatform(
        readValueResult: Uint8List.fromList(<int>[7, 8]),
        readValueError: securityError,
        clearSecurityErrorsOnPair: true,
      );
      addTearDown(platform.dispose);

      final value = await platform
          .device('device-a')
          .readValue('service-a', 'characteristic-a');

      expect(value, Uint8List.fromList(<int>[7, 8]));
      expect(platform.calls, <String>[
        'readValue device-a service-a characteristic-a',
        'bondState device-a',
        'pair device-a',
        'readValue device-a service-a characteristic-a',
      ]);
    },
  );

  test('security recovery stops after one failed retry', () async {
    const securityError = QuickBlueSecurityException(
      reason: QuickBlueSecurityErrorReason.insufficientAuthentication,
      nativeDomain: 'test.security',
      nativeCode: 5,
      operation: 'readValue',
      deviceId: 'device-a',
      message: 'Authentication required',
    );
    final platform = FakeQuickBluePlatform(readValueError: securityError);
    addTearDown(platform.dispose);

    await expectLater(
      platform.device('device-a').readValue('service-a', 'characteristic-a'),
      throwsA(
        isA<QuickBlueSecurityException>().having(
          (error) => error.recoveryResult,
          'recoveryResult',
          QuickBlueSecurityRecoveryResult.userActionRequired,
        ),
      ),
    );

    expect(platform.calls, <String>[
      'readValue device-a service-a characteristic-a',
      'bondState device-a',
      'pair device-a',
      'readValue device-a service-a characteristic-a',
    ]);
  });

  test(
    'bonded security failures require user action without retrying',
    () async {
      const securityError = QuickBlueSecurityException(
        reason: QuickBlueSecurityErrorReason.peerRemovedPairingInformation,
        nativeDomain: 'test.security',
        nativeCode: 14,
        operation: 'readValue',
        deviceId: 'device-a',
        message: 'Peer removed pairing information',
      );
      final platform = FakeQuickBluePlatform(
        readValueError: securityError,
        currentBondState: BluetoothBondState.bonded,
      );
      addTearDown(platform.dispose);

      await expectLater(
        platform.device('device-a').readValue('service-a', 'characteristic-a'),
        throwsA(
          isA<QuickBlueSecurityException>().having(
            (error) => error.recoveryResult,
            'recoveryResult',
            QuickBlueSecurityRecoveryResult.userActionRequired,
          ),
        ),
      );

      expect(platform.calls, <String>[
        'readValue device-a service-a characteristic-a',
        'bondState device-a',
      ]);
    },
  );

  test('BluetoothDevice.writeValue propagates platform errors', () async {
    final error = StateError('write failed');
    final platform = FakeQuickBluePlatform(writeValueError: error);
    addTearDown(platform.dispose);

    await expectLater(
      platform
          .device('device-a')
          .writeValue(
            'service-a',
            'characteristic-a',
            Uint8List.fromList(<int>[1, 2, 3]),
            BleOutputProperty.withResponse,
          ),
      throwsA(same(error)),
    );

    expect(platform.calls, <String>[
      'writeValue device-a service-a characteristic-a withResponse [1, 2, 3]',
    ]);
  });

  test('BluetoothCharacteristic.writeInChunks writes serial chunks', () async {
    final completions = List<Completer<void>>.generate(
      3,
      (_) => Completer<void>(),
    );
    final platform = FakeQuickBluePlatform(writeValueCompletions: completions);
    addTearDown(platform.dispose);
    final characteristic = platform
        .device('device-a')
        .characteristic('service-a', 'characteristic-a');
    final value = Uint8List.fromList(<int>[1, 2, 3, 4, 5]);

    final write = characteristic.writeInChunks(
      value,
      BleOutputProperty.withResponse,
      chunkSize: 2,
    );
    await pumpEventQueue();
    value.fillRange(0, value.length, 9);

    expect(platform.calls, <String>[
      'writeValue device-a service-a characteristic-a withResponse [1, 2]',
    ]);

    completions[0].complete();
    await pumpEventQueue();
    expect(platform.calls, <String>[
      'writeValue device-a service-a characteristic-a withResponse [1, 2]',
      'writeValue device-a service-a characteristic-a withResponse [3, 4]',
    ]);

    completions[1].complete();
    await pumpEventQueue();
    expect(platform.calls, <String>[
      'writeValue device-a service-a characteristic-a withResponse [1, 2]',
      'writeValue device-a service-a characteristic-a withResponse [3, 4]',
      'writeValue device-a service-a characteristic-a withResponse [5]',
    ]);

    completions[2].complete();
    await write;
  });

  test('BluetoothDevice.writeValueInChunks preserves an empty write', () async {
    final platform = FakeQuickBluePlatform();
    addTearDown(platform.dispose);

    await platform
        .device('device-a')
        .writeValueInChunks(
          'service-a',
          'characteristic-a',
          Uint8List(0),
          BleOutputProperty.withoutResponse,
          chunkSize: 20,
        );

    expect(platform.calls, <String>[
      'writeValue device-a service-a characteristic-a withoutResponse []',
    ]);
  });

  test('BluetoothCharacteristic.writeInChunks rejects invalid sizes', () async {
    final platform = FakeQuickBluePlatform();
    addTearDown(platform.dispose);
    final characteristic = platform
        .device('device-a')
        .characteristic('service-a', 'characteristic-a');

    await expectLater(
      characteristic.writeInChunks(
        Uint8List.fromList(<int>[1]),
        BleOutputProperty.withResponse,
        chunkSize: 0,
      ),
      throwsArgumentError,
    );

    expect(platform.calls, isEmpty);
  });

  test('BluetoothCharacteristic.writeInChunks stops on first error', () async {
    final error = StateError('second chunk failed');
    final platform = FakeQuickBluePlatform(
      writeValueErrors: <Object?>[null, error],
    );
    addTearDown(platform.dispose);
    final characteristic = platform
        .device('device-a')
        .characteristic('service-a', 'characteristic-a');

    await expectLater(
      characteristic.writeInChunks(
        Uint8List.fromList(<int>[1, 2, 3]),
        BleOutputProperty.withResponse,
        chunkSize: 1,
      ),
      throwsA(same(error)),
    );

    expect(platform.calls, <String>[
      'writeValue device-a service-a characteristic-a withResponse [1]',
      'writeValue device-a service-a characteristic-a withResponse [2]',
    ]);
  });
}

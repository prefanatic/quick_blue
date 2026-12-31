import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_blue_example/multi_engine_worker.dart'
    show nextNotification;
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

import '../../integration_test/ble_characteristic_benchmark_test.dart'
    show benchmarkTarget;
import '../../integration_test/ble_lifecycle_stress_test.dart'
    show countDisconnectedOperations;
import '../../integration_test/ble_smoke_test.dart'
    show activeProfile, expectAdvertisement, smokeCandidates;
import '../../integration_test/ios_multi_engine_test.dart'
    show primeKnownPeripheral;
import '../../integration_test/support/ble_test_support.dart'
    show SwitchTargetMatcher;
import '../fake_quick_blue_platform.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('handoff observes only new target values without reclaiming', () async {
    final platform = FakeQuickBluePlatform();
    addTearDown(platform.dispose);
    final target = platform.device('42').characteristic('180f', '2a19');
    void emit(String id, int byte) => platform.handleCharacteristicValueChanged(
      '42',
      '180f',
      id,
      Uint8List.fromList([byte]),
    );

    emit('2a19', 1);
    final received = nextNotification(target);
    emit('2a20', 2);
    emit('2a19', 3);
    expect(await received, [3]);
    await expectLater(
      nextNotification(target, timeout: Duration.zero),
      throwsA(isA<TimeoutException>()),
    );
    expect(platform.calls, isEmpty);
  });

  test('overlapping switch patterns require two distinct peripherals', () {
    final both = BlueScanResult(deviceId: 'A', name: 'sensor hub', rssi: -40);
    final sensor = BlueScanResult(deviceId: 'B', name: 'sensor', rssi: -50);
    final matcher = SwitchTargetMatcher(RegExp('sensor'), RegExp('hub'));
    expect(matcher.add(both), isNull);
    expect(matcher.add(both), isNull);
    expect(matcher.add(sensor), (first: sensor, second: both));
    final reverse = SwitchTargetMatcher(RegExp('hub'), RegExp('sensor'));
    expect(reverse.add(both), isNull);
    expect(reverse.add(sensor), (first: both, second: sensor));
  });

  for (final os in [
    TargetPlatform.windows,
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.macOS,
    TargetPlatform.linux,
  ]) {
    test('system device attachment for smoke and benchmark on $os', () async {
      final previous = QuickBluePlatform.instance;
      final platform = FakeQuickBluePlatform()..connectedDeviceIds = ['42'];
      QuickBluePlatform.instance = platform;
      debugDefaultTargetPlatformOverride = os;
      addTearDown(() async {
        debugDefaultTargetPlatformOverride = null;
        QuickBluePlatform.instance = previous;
        await platform.dispose();
      });
      final candidate = (await smokeCandidates(
        scanFilter: ScanFilter(),
        profile: activeProfile(profileJson: '{"deviceId":"42"}'),
        shouldConnect: true,
      )).single;
      final benchmark = (await benchmarkTarget(deviceId: '42'))!;
      for (final attach in [candidate.shouldConnect, benchmark.shouldConnect]) {
        expect(attach, os != TargetPlatform.linux);
      }
      if (candidate.shouldConnect) {
        await candidate.device.connect();
        await candidate.device.disconnect();
        expect(
          platform.calls,
          containsAllInOrder(['connect 42', 'disconnect 42']),
        );
      }
    });
  }

  test('disconnect race rejects unexpected GATT failures', () {
    for (final error in [
      StateError('failed read'),
      PlatformException(code: 'ReadValueFailed', details: 2),
      const QuickBlueException(
        code: QuickBlueErrorCode.operationFailed,
        message: 'notification setup failed',
      ),
    ]) {
      expect(
        () => countDisconnectedOperations([null, error]),
        throwsA(same(error)),
      );
    }
  });

  test('disconnect race accepts cancellations and transport disconnects', () {
    expect(
      countDisconnectedOperations([
        null,
        const QuickBlueException(
          code: QuickBlueErrorCode.cancelled,
          message: 'cancelled',
        ),
        const QuickBlueException(
          code: QuickBlueErrorCode.operationFailed,
          message: 'lost',
          failureReason: QuickBlueFailureReason.remoteDisconnected,
        ),
      ]),
      2,
    );
  });

  test('disconnect race recognizes WinRT Unreachable for GATT operations', () {
    expect(
      countDisconnectedOperations([
        PlatformException(code: 'ReadValueFailed', details: 1),
        PlatformException(code: 'SetNotifiableFailed', details: 1),
      ]),
      2,
    );
  });

  test('explicit max attempts overrides built-in and JSON values', () {
    expect(
      activeProfile(profileName: 'valve_lighthouse').maxConnectAttempts,
      1,
    );
    expect(
      activeProfile(
        profileName: 'valve_lighthouse',
        profileJson: '{"maxConnectAttempts":2}',
        maxConnectAttempts: 3,
      ).maxConnectAttempts,
      3,
    );
  });

  for (final (name, profile) in [
    ('advertised services', activeProfile(advertisedServices: '180f')),
    ('manufacturer bytes', activeProfile(manufacturerData: 'aa')),
    ('minimum RSSI', activeProfile(minRssi: -60)),
  ]) {
    test('direct $name requires advertisement evidence', () {
      expect(() => expectAdvertisement(null, profile), throwsStateError);
      expect(profile.targetsDevice, isTrue);
      expect(
        () => expectAdvertisement(
          BlueScanResult(name: 'example', deviceId: 'A', rssi: -90),
          profile,
        ),
        throwsStateError,
      );
    });
  }

  test(
    'priming an absent iOS peripheral releases scan ownership at timeout',
    () async {
      final previous = QuickBluePlatform.instance;
      final platform = FakeQuickBluePlatform();
      QuickBluePlatform.instance = platform;
      addTearDown(() async {
        QuickBluePlatform.instance = previous;
        await platform.dispose();
      });
      await expectLater(
        primeKnownPeripheral(
          deviceId: 'A',
          timeout: const Duration(milliseconds: 50),
        ),
        throwsA(isA<TimeoutException>()),
      );
      await pumpEventQueue();
      expect(platform.calls, containsAllInOrder(['startScan', 'stopScan']));
    },
  );
}

import 'dart:async';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_blue_example/src/ble_explorer_controller.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

import '../fake_quick_blue_platform.dart';

class _HeldReadPlatform extends FakeQuickBluePlatform {
  final result = Completer<Uint8List>();
  @override
  Future<Uint8List> readCharacteristicValue(
    String id,
    String service,
    String characteristic,
  ) {
    calls.add('read $id');
    return result.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _HeldReadPlatform platform;
  late BleExplorerController controller;
  late QuickBluePlatform previous;

  setUp(() async {
    previous = QuickBluePlatform.instance;
    platform = _HeldReadPlatform();
    QuickBluePlatform.instance = platform;
    controller = BleExplorerController();
    await controller.initialBluetoothCheck;
  });
  tearDown(() async {
    await controller.shutdown();
    controller.dispose();
    QuickBluePlatform.instance = previous;
    await platform.dispose();
  });

  test('one stop releases both immediate start requests', () async {
    await Future.wait([controller.startScan(), controller.startScan()]);
    await pumpEventQueue();
    await controller.stopScan();
    await pumpEventQueue();
    platform.addScanResult(
      BlueScanResult(name: 'late', deviceId: 'late', rssi: -51),
    );
    await pumpEventQueue();
    expect(platform.calls, contains('stopScan'));
    expect(controller.discoveredDevices, isEmpty);
  });

  test('shutdown during start cannot create a late listener', () async {
    await Future.wait([controller.startScan(), controller.shutdown()]);
    await pumpEventQueue();
    expect(platform.calls, isNot(contains('startScan')));
  });

  for (final fail in [false, true]) {
    test(
      'late read after A to B to A cannot update selection (failure=$fail)',
      () async {
        await controller.selectDevice('A');
        platform.discoveredServices = [
          BluetoothService(
            deviceId: 'A',
            uuid: '180f',
            characteristics: ['2a19'],
          ),
        ];
        await controller.connectSelected();
        final read = controller.readCharacteristic(
          controller.services.single,
          '2a19',
        );
        await pumpEventQueue();
        expect(platform.calls, contains('read A'));
        await controller.selectDevice('B');
        await controller.selectDevice('A');
        final before = controller.status;
        if (fail) {
          platform.result.completeError(StateError('stale failure'));
        } else {
          platform.result.complete(Uint8List.fromList([77]));
        }
        await read;
        expect(controller.latestValues, isEmpty);
        expect(controller.status, before);
        expect(controller.message, isNull);
      },
    );
  }
}

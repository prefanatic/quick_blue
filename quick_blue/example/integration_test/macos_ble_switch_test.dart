import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:quick_blue/quick_blue.dart';
import 'package:quick_blue_example/src/ble_explorer_controller.dart';

import 'support/ble_test_support.dart';

const _scanSeconds = int.fromEnvironment(
  'QUICK_BLUE_SWITCH_SCAN_SECONDS',
  defaultValue: 15,
);
const _connectTimeoutSeconds = int.fromEnvironment(
  'QUICK_BLUE_SWITCH_CONNECT_TIMEOUT_SECONDS',
  defaultValue: 8,
);
const _secondConnectTimeoutSeconds = int.fromEnvironment(
  'QUICK_BLUE_SWITCH_SECOND_CONNECT_TIMEOUT_SECONDS',
  defaultValue: 12,
);
const _switchDelayMilliseconds = int.fromEnvironment(
  'QUICK_BLUE_SWITCH_DELAY_MILLISECONDS',
  defaultValue: 600,
);
const _bluetoothReadyTimeoutSeconds = int.fromEnvironment(
  'QUICK_BLUE_SWITCH_BLUETOOTH_READY_TIMEOUT_SECONDS',
  defaultValue: 8,
);
const _firstNamePattern = String.fromEnvironment(
  'QUICK_BLUE_SWITCH_FIRST_NAME_PATTERN',
  defaultValue: 'govee',
);
const _secondNamePattern = String.fromEnvironment(
  'QUICK_BLUE_SWITCH_SECOND_NAME_PATTERN',
  defaultValue: 'nest\\s*hub|nesthub',
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('switches devices while the first connection is still pending', (
    _,
  ) async {
    if (defaultTargetPlatform != TargetPlatform.macOS) {
      markTestSkipped(
        'This switch regression targets the macOS CoreBluetooth path.',
      );
      return;
    }

    final bluetoothAvailable = await waitForBluetooth(
      _bluetoothReadyTimeoutSeconds,
    );
    if (!bluetoothAvailable) {
      markTestSkipped(
        'Bluetooth is not powered on, unavailable, or permission was denied.',
      );
      return;
    }

    final targets = await _scanForSwitchTargets();
    final first = targets.first;
    final second = targets.second;

    final controller = BleExplorerController(
      connectTimeout: seconds(_connectTimeoutSeconds, 8),
    );
    addTearDown(controller.dispose);
    addTearDown(controller.shutdown);
    await controller.initialBluetoothCheck;
    controller.devices[first.deviceId] = first;
    controller.devices[second.deviceId] = second;

    await controller.selectDevice(first.deviceId);
    final firstConnect = controller.connectSelected().catchError((
      Object error,
      StackTrace stackTrace,
    ) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'quick_blue_example_test',
          context: ErrorDescription('while connecting first BLE target'),
        ),
      );
    });

    await Future<void>.delayed(
      Duration(milliseconds: positive(_switchDelayMilliseconds, 600)),
    );
    expect(
      controller.connecting,
      isTrue,
      reason:
          'First connection settled before the switch. Reduce QUICK_BLUE_SWITCH_DELAY_MILLISECONDS.',
    );
    expect(controller.connected, isFalse);
    await controller.selectDevice(second.deviceId);
    await controller.connectSelected().timeout(
      seconds(_secondConnectTimeoutSeconds, 12),
    );

    expect(controller.selectedDeviceId, second.deviceId);
    expect(controller.connecting, isFalse);
    expect(controller.connectionState, BlueConnectionState.connected);

    await bestEffortDisconnect(QuickBlue.device(second.deviceId));
    await firstConnect;
  }, timeout: const Timeout(Duration(minutes: 2)));
}

Future<SwitchTargets> _scanForSwitchTargets() async {
  SwitchTargets? targets;
  final matcher = SwitchTargetMatcher(
    RegExp(_firstNamePattern, caseSensitive: false),
    RegExp(_secondNamePattern, caseSensitive: false),
  );
  final seen = <String, BlueScanResult>{};
  final errors = <Object>[];

  final subscription = QuickBlue.scanResults().listen((result) {
    seen[result.deviceId] = result;
    targets ??= matcher.add(result);
  }, onError: errors.add);

  final deadline = DateTime.now().add(seconds(_scanSeconds, 15));
  while (targets == null && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  await subscription.cancel();

  if (errors.isNotEmpty) {
    throw StateError('BLE scan failed: ${errors.first}');
  }
  final pair = targets;
  if (pair == null) {
    final advertised = seen.values.map(describeScanResult).join('\n');
    fail(
      'Could not find two distinct BLE switch targets.\n'
      'First pattern: $_firstNamePattern\n'
      'Second pattern: $_secondNamePattern\n'
      'Seen advertisements:\n$advertised',
    );
  }

  return pair;
}

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:quick_blue_example/main.dart';
import 'package:quick_blue_example/src/ble_explorer_controller.dart';

import 'support/ble_test_support.dart';

const _scanSeconds = int.fromEnvironment(
  'QUICK_BLUE_SWITCH_SCAN_SECONDS',
  defaultValue: 15,
);
const _switchDelayMilliseconds = int.fromEnvironment(
  'QUICK_BLUE_SWITCH_DELAY_MILLISECONDS',
  defaultValue: 600,
);
const _secondConnectTimeoutSeconds = int.fromEnvironment(
  'QUICK_BLUE_SWITCH_SECOND_CONNECT_TIMEOUT_SECONDS',
  defaultValue: 15,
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

  testWidgets(
    'connects another device after backing out of a pending detail connection',
    (tester) async {
      if (!_supportsUiSwitchRegression(defaultTargetPlatform)) {
        markTestSkipped(
          'This UI switch regression targets macOS CoreBluetooth and '
          'Linux BlueZ paths.',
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

      tester.view.physicalSize = const Size(500, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(const MyApp());
      await _waitForEnabledButton(
        tester,
        find.byKey(const ValueKey('ble_scan_button')),
      );

      await tester.tap(find.byKey(const ValueKey('ble_scan_button')));
      await tester.pump();

      final controller = tester
          .widgetList<AnimatedBuilder>(find.byType(AnimatedBuilder))
          .map((builder) => builder.animation)
          .whereType<BleExplorerController>()
          .single;
      final matcher = SwitchTargetMatcher(
        RegExp(_firstNamePattern, caseSensitive: false),
        RegExp(_secondNamePattern, caseSensitive: false),
      );
      SwitchTargets? pair;
      await _waitForCondition(tester, seconds(_scanSeconds, 15), () {
        for (final device in controller.devices.values) {
          pair = matcher.add(device);
          if (pair != null) return true;
        }
        return false;
      }, 'Expected two distinct matching peripherals.');
      final targets = pair!;
      await _tapVisible(tester, find.byKey(ValueKey(targets.first.deviceId)));
      await _waitForFinder(
        tester,
        find.byKey(const ValueKey('ble_connect_button')),
        const Duration(seconds: 5),
      );

      await tester.tap(find.byKey(const ValueKey('ble_connect_button')));
      await tester.pump();
      await Future<void>.delayed(
        Duration(milliseconds: positive(_switchDelayMilliseconds, 600)),
      );

      await tester.pump();
      expect(
        find.text('Connecting'),
        findsOneWidget,
        reason: 'First connection must still be pending at handoff.',
      );
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();

      await _tapVisible(
        tester,
        find.byKey(ValueKey(targets.second.deviceId)),
        beforeTap: () {
          expect(controller.selectedDeviceId, targets.first.deviceId);
          expect(
            controller.connecting,
            isTrue,
            reason: 'First connection settled before the second selection.',
          );
          expect(controller.connected, isFalse);
        },
      );
      await _waitForFinder(
        tester,
        find.byKey(const ValueKey('ble_connect_button')),
        const Duration(seconds: 5),
      );

      await tester.tap(find.byKey(const ValueKey('ble_connect_button')));
      await _waitForFinder(
        tester,
        find.text('connected'),
        seconds(_secondConnectTimeoutSeconds, 15),
      );

      expect(controller.selectedDeviceId, targets.second.deviceId);
      expect(controller.connected, isTrue);
      final disconnect = find.text('Disconnect');
      if (disconnect.evaluate().isNotEmpty) {
        await tester.tap(disconnect);
        await tester.pump();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

bool _supportsUiSwitchRegression(TargetPlatform platform) {
  return platform == TargetPlatform.macOS || platform == TargetPlatform.linux;
}

Future<void> _waitForEnabledButton(WidgetTester tester, Finder finder) async {
  await _waitForCondition(tester, const Duration(seconds: 8), () {
    if (finder.evaluate().isEmpty) {
      return false;
    }
    final button = tester.widget<ButtonStyleButton>(finder);
    return button.onPressed != null;
  }, 'Timed out waiting for enabled button: $finder');
}

Future<void> _waitForFinder(
  WidgetTester tester,
  Finder finder,
  Duration timeout,
) async {
  await _waitForCondition(
    tester,
    timeout,
    () => finder.evaluate().isNotEmpty,
    'Timed out waiting for finder: $finder',
  );
}

Future<void> _waitForRows(
  WidgetTester tester,
  Duration timeout,
  bool Function() ready,
) async {
  final deadline = DateTime.now().add(timeout);
  var dragOffset = -240.0;
  var attempts = 0;

  do {
    await tester.pump(const Duration(milliseconds: 100));
    if (ready()) {
      return;
    }

    final list = find.byKey(const ValueKey('ble_devices_list'));
    if (list.evaluate().isNotEmpty && attempts.isOdd) {
      await tester.drag(list, Offset(0, dragOffset));
      await tester.pump();
      if (attempts % 6 == 5) {
        dragOffset = -dragOffset;
      }
    }
    attempts++;
  } while (DateTime.now().isBefore(deadline));

  fail(
    'Timed out waiting for the requested device rows.\n'
    'Visible device rows:\n${_visibleDeviceRows()}',
  );
}

Future<void> _tapVisible(
  WidgetTester tester,
  Finder finder, {
  VoidCallback? beforeTap,
}) async {
  await _waitForRows(
    tester,
    const Duration(seconds: 5),
    () => finder.evaluate().isNotEmpty,
  );
  final target = finder.first;
  await tester.ensureVisible(target);
  await tester.pump();
  final rect = tester.getRect(target);
  beforeTap?.call();
  await tester.tapAt(Offset(rect.left + 24, rect.top + 14));
  await tester.pump();
}

String _visibleDeviceRows() {
  final rows = find
      .byWidgetPredicate((widget) {
        final key = widget.key;
        return key is ValueKey<String> &&
            key.value.startsWith('ble_device_row_name_');
      })
      .evaluate()
      .map((element) => (element.widget.key! as ValueKey<String>).value)
      .toList(growable: false);
  if (rows.isEmpty) {
    return '<none>';
  }
  return rows.join('\n');
}

Future<void> _waitForCondition(
  WidgetTester tester,
  Duration timeout,
  bool Function() condition,
  String failureMessage,
) async {
  final deadline = DateTime.now().add(timeout);
  do {
    await tester.pump(const Duration(milliseconds: 100));
    if (condition()) {
      return;
    }
  } while (DateTime.now().isBefore(deadline));
  fail(failureMessage);
}

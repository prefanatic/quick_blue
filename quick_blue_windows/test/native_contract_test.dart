@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// These are ABI and lifetime checks. WinRT integration requires Windows.
void main() {
  final header = File('windows/messages.g.h').readAsStringSync();
  final native = File(
    'windows/quick_blue_windows_plugin.cpp',
  ).readAsStringSync();

  for (final method in ['IsBluetoothAvailable', 'ConnectedDeviceIds']) {
    test('$method has a deferred host reply for WinRT enumeration', () {
      expect(
        header,
        matches(RegExp('virtual void $method\\([^;]*std::function<')),
      );
    });
  }

  for (final method in [
    'DiscoverServices',
    'ReadValue',
    'WriteValue',
    'SetNotifiable',
    'RequestMtu',
  ]) {
    test('$method retains the device agent across suspension', () {
      expect(
        native,
        matches(
          RegExp(
            '::${method}Async\\(\\s*std::shared_ptr<BluetoothDeviceAgent>\\s+',
          ),
        ),
      );
    });
  }
  test('GATT operations avoid address getters and guard errors', () {
    final operations = native
        .split(
          'winrt::fire_and_forget QuickBlueWindowsPlugin::DiscoverServicesAsync',
        )
        .last
        .split('void QuickBlueWindowsPlugin::GattCharacteristic_ValueChanged')
        .first;
    expect(operations, isNot(contains('BluetoothAddress()')));
    final catches = operations.split('catch (').skip(1);
    expect(catches, isNotEmpty);
    for (final handler in catches) {
      expect(handler.split('result(').first, contains('current()'));
    }
  });

  for (final query in ['serviceResult', 'characteristicResult']) {
    test('$query lookup preserves access denial before absence fallback', () {
      final agent = native
          .split('struct BluetoothDeviceAgent {')
          .last
          .split('class QuickBlueWindowsPlugin')
          .first;
      final lookup = agent
          .split('if ($query.Status() != GattCommunicationStatus::Success)')
          .last
          .split('co_return nullptr;')
          .first;
      expect(lookup, contains('GattCommunicationStatus::AccessDenied'));
      expect(lookup, contains('hresult_access_denied'));
    });
  }
}

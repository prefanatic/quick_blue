import 'dart:typed_data';

import 'package:test/test.dart';
import 'test_support/fake_quick_blue_platform.dart';
import 'package:quick_blue_platform_interface/src/bluetooth_uuid.dart';

void main() {
  test('canonicalBluetoothUuid expands short and dashed UUIDs', () {
    expect(canonicalBluetoothUuid('2A37'), '00002a3700001000800000805f9b34fb');
    expect(
      canonicalBluetoothUuid('12345678'),
      '1234567800001000800000805f9b34fb',
    );
    expect(
      canonicalBluetoothUuid('cba20003-224d-11e6-9fb8-0002a5d5c51b'),
      'cba20003224d11e69fb80002a5d5c51b',
    );
    expect(
      canonicalBluetoothUuid(' {00002A37-0000-1000-8000-00805F9B34FB} '),
      '00002a3700001000800000805f9b34fb',
    );
  });

  test('bluetoothUuidKey returns stable canonical keys', () {
    final first = bluetoothUuidKey('2a37');
    final second = bluetoothUuidKey('00002A37-0000-1000-8000-00805F9B34FB');

    expect(first, '00002a3700001000800000805f9b34fb');
    expect(second, first);
    expect(identical(bluetoothUuidKey('2a37'), first), isTrue);
  });

  test('bluetoothUuidKey preserves invalid UUIDs', () {
    expect(bluetoothUuidKey('characteristic-a'), 'characteristic-a');
    expect(matchesBluetoothUuid('2a37', 'characteristic-a'), isFalse);
  });

  test('eviction preserves canonical routing for active streams', () async {
    final platform = FakeQuickBluePlatform();
    addTearDown(platform.dispose);
    final events = <int>[];
    final subscription = platform
        .characteristicValueStreamFor('p', '180f', '2a19')
        .listen((bytes) => events.add(bytes.single));
    addTearDown(subscription.cancel);
    final initial = bluetoothUuidKey('2a19');
    final recent = List.generate(
      2048,
      (i) => bluetoothUuidKey('a${i.toRadixString(16).padLeft(7, '0')}'),
    );
    expect(bluetoothUuidKey('a00007ff'), same(recent.last));
    var reused = 0;
    for (var i = recent.length - 1; i >= 0; i--) {
      final spelling = 'a${i.toRadixString(16).padLeft(7, '0')}';
      if (identical(bluetoothUuidKey(spelling), recent[i])) reused++;
    }
    expect(reused, lessThanOrEqualTo(1024));
    expect(bluetoothUuidKey('2a19'), initial);
    platform.handleCharacteristicValueChanged(
      'p',
      '180f',
      '2a19',
      Uint8List.fromList([7]),
    );
    await pumpEventQueue();
    expect(events, [7]);
  });

  test('oversized spellings normalize without retention', () {
    final padded = '2a19'.padLeft(1000);
    final first = bluetoothUuidKey(padded);
    expect(first, bluetoothUuidKey('2a19'));
    expect(bluetoothUuidKey(padded), isNot(same(first)));
    final invalid = 'x' * 1000;
    expect(bluetoothUuidKey(invalid), invalid);
  });
}

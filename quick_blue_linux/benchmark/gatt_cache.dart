// Time Dart GATT cache hits and teardown against fake BlueZ peers.
// Run with dart compile exe and compare medians using the same fixture.
// ignore_for_file: avoid_print

import 'package:bluez/bluez.dart';
import 'package:logging/logging.dart';
import 'package:quick_blue_linux/src/gatt_session.dart';

class Device implements BlueZDevice {
  Device(this.address);
  @override
  final String address;
  @override
  bool get servicesResolved => true;
  @override
  final List<BlueZGattService> gattServices = [Service()];
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class Service implements BlueZGattService {
  @override
  final uuid = BlueZUUID.short(0x180f);
  @override
  final List<BlueZGattCharacteristic> characteristics = [
    for (int i = 0; i < 8; i++) Char(i),
  ];
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class Char implements BlueZGattCharacteristic {
  Char(int i) : uuid = BlueZUUID.short(0x2a10 + i);
  @override
  final BlueZUUID uuid;
  @override
  Future<List<int>> readValue({int? offset}) async => [1];
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

Future<void> main() async {
  for (final (used, seen) in [
    (1, 1),
    (8, 100),
    (32, 10000),
    (128, 128),
    (512, 512),
  ]) {
    final times = <int>[];
    final hits = <int>[];
    final devices = {
      for (var i = 0; i < used; i++) 'device-$i': Device('device-$i'),
    };
    final session = LinuxGattSession(
      getDevice: (id) => devices[id]!,
      ensureConnected: (_) async {},
      handleServiceDiscovered: (_, _, _) {},
      onServiceDiscoveryComplete: (_) {},
      handleCharacteristicValueChanged: (_, _, _, _) {},
      handleGattServicesChanged: (_) {},
      logger: Logger('bench'),
    );
    for (var r = 0; r < 6; r++) {
      for (final id in devices.keys) {
        for (var i = 0; i < 8; i++) {
          await session.readCharacteristicValue(id, '180f', '2a1$i');
        }
      }
      final hitTimer = Stopwatch()..start();
      var checksum = 0;
      for (final id in devices.keys) {
        for (var i = 0; i < 8; i++) {
          checksum += (await session.readCharacteristicValue(
            id,
            '180f',
            '2a1$i',
          )).single;
        }
      }
      hitTimer.stop();
      if (checksum != 8 * used) throw StateError('Missing read result');
      if (r > 0) hits.add(hitTimer.elapsedMicroseconds);
      // Clear uncached peers before cached ones, keeping the working set hot.
      final sw = Stopwatch()..start();
      for (var i = seen - 1; i >= 0; i--) {
        await session.clearDevice('device-$i');
      }
      if (r > 0) times.add(sw.elapsedMicroseconds);
    }
    times.sort();
    hits.sort();
    print(
      '$used cached x 8, $seen cleared, median us: hits=${hits[2]} clear=${times[2]}',
    );
  }
}

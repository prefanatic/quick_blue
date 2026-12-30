import 'dart:ffi';
// Linux CPU time for cold reads and cache hits on a simulated BlueZ peer.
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
    for (int i = 0; i < 256; i++) Char(i),
  ];
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class Char implements BlueZGattCharacteristic {
  final int i;
  Char(this.i) : uuid = BlueZUUID.short(0x2a10 + i);
  @override
  final BlueZUUID uuid;
  @override
  Future<List<int>> readValue({int? offset}) async => [i];
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

Future<void> main() async {
  final now = DynamicLibrary.process()
      .lookupFunction<Int64 Function(), int Function()>('clock');
  final device = Device('d');
  final session = LinuxGattSession(
    getDevice: (_) => device,
    ensureConnected: (_) async {},
    handleServiceDiscovered: (_, _, _) {},
    onServiceDiscoveryComplete: (_) {},
    handleCharacteristicValueChanged: (_, _, _, _) {},
    handleGattServicesChanged: (_) {},
    logger: Logger('bench'),
  );
  for (final count in [8, 64, 256]) {
    for (final cached in [false, true]) {
      final times = <int>[];
      for (int run = 0; run < 6; run++) {
        if (!cached) {
          session.clearResolvedCharacteristics('d');
        }
        final start = now();
        for (int i = 0; i < count; i++) {
          if ((await session.readCharacteristicValue(
                'd',
                '180f',
                (0x2a10 + i).toRadixString(16),
              )).single !=
              i) {
            throw StateError('wrong target');
          }
        }
        if (run > 0) {
          times.add(now() - start);
        }
      }
      times.sort();
      print('$count cached=$cached median CPU us: ${times[2]}');
    }
  }
}

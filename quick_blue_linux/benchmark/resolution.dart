// Compare Linux process CPU and service-list reads across 100 callbacks.
// ignore_for_file: avoid_print
import 'dart:ffi';

import 'package:bluez/bluez.dart';
import 'package:logging/logging.dart';
import 'package:quick_blue_linux/src/gatt_session.dart';

class _Device implements BlueZDevice {
  _Device(int i, int size) : address = 'peer-$i', services = [_Service(size)];
  @override
  final String address;
  @override
  bool get servicesResolved => true;
  final List<BlueZGattService> services;
  int reads = 0;
  @override
  List<BlueZGattService> get gattServices {
    reads++;
    return services;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Service implements BlueZGattService {
  _Service(int size) : characteristics = List.generate(size, _Char.new);
  @override
  final uuid = BlueZUUID.short(0x180f);
  @override
  final List<BlueZGattCharacteristic> characteristics;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Char implements BlueZGattCharacteristic {
  _Char(int i) : uuid = BlueZUUID.short(0x2a10 + i);
  @override
  final BlueZUUID uuid;
  @override
  Set<BlueZGattCharacteristicFlag> get flags => const {};
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

Future<void> main() async {
  final now = DynamicLibrary.process()
      .lookupFunction<Long Function(), int Function()>('clock');
  for (final size in [1, 8, 256]) {
    final devices = List.generate(100, (i) => _Device(i, size));
    final session = LinuxGattSession(
      getDevice: (_) => throw StateError('unexpected lookup'),
      ensureConnected: (_) async {},
      handleServiceDiscovered: (_, _, _) {},
      onServiceDiscoveryComplete: (_) {},
      handleCharacteristicValueChanged: (_, _, _, _) {},
      handleGattServicesChanged: (_) => throw StateError('unexpected change'),
      logger: Logger('bench'),
    );
    for (final device in devices) {
      session.watchDevice(device);
    }
    for (final discovered in [false, true]) {
      if (discovered) {
        for (final device in devices) {
          await session.discoverServices(device);
        }
      }
      final samples = <int>[];
      for (int r = 0; r < 6; r++) {
        for (final device in devices) {
          device.reads = 0;
        }
        final start = now();
        for (final device in devices) {
          session.servicesResolvedChanged(device);
        }
        if (r > 0) samples.add(now() - start);
      }
      samples.sort();
      final reads = devices.fold<int>(0, (n, d) => n + d.reads);
      print(
        'size=$size discovered=$discovered medianUs=${samples[2]} reads=$reads',
      );
    }
  }
}

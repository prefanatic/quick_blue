import 'dart:ffi';
import 'dart:io';

import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

void main() {
  final watch = Stopwatch()..start();
  final int Function() now = Platform.isLinux
      ? DynamicLibrary.process()
            .lookupFunction<Long Function(), int Function()>('clock')
      : () => watch.elapsedMicroseconds;
  print(Platform.isLinux ? 'Process CPU microseconds' : 'Elapsed microseconds');
  final device = QuickBluePlatform.instance.device('device');
  for (final count in [1, 8, 32]) {
    final services = List.generate(
      count,
      (i) => BluetoothService(
        deviceId: 'device',
        uuid: (0x1800 + i).toRadixString(16),
        characteristics: [
          '2a19',
          for (int j = 0; j < 7; j++) (0x3000 + i * 7 + j).toRadixString(16),
        ],
      ),
    );
    final snapshot = BluetoothGatt.internal(device: device, services: services);
    final last = (0x3000 + count * 7 - 1).toRadixString(16);
    for (final id in ['ffff', '2a19', '3000', last]) {
      final times = <int>[];
      for (var run = 0; run < 6; run++) {
        final start = now();
        var hits = 0;
        for (var i = 0; i < 5000; i++) {
          if (snapshot.hasCharacteristic(id)) hits++;
        }
        times.add(now() - start);
        if (hits != (id == 'ffff' ? 0 : 5000)) throw StateError('hits=$hits');
      }
      print('services=$count id=$id times=$times');
    }
  }
}

// Compile this same file on both revisions. Input construction is untimed.
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:quick_blue_platform_interface/models.dart';
import 'package:quick_blue_platform_interface/src/scan_lifecycle.dart';

Future<void> main() async {
  final watch = Stopwatch()..start();
  final int Function() now = Platform.isLinux
      ? DynamicLibrary.process()
            .lookupFunction<Long Function(), int Function()>('clock')
      : () => watch.elapsedMicroseconds;
  print(Platform.isLinux ? 'Process CPU microseconds' : 'Elapsed microseconds');
  for (final size in [1, 8, 32, 64]) {
    final events = List.generate(
      2000,
      (i) => BlueScanResult(
        name: '',
        deviceId: 'd$i',
        rssi: -40,
        serviceData: {
          for (var j = 0; j < size; j++)
            (0x1800 + j).toRadixString(16): Uint8List(10),
        },
      ),
    );
    final coordinator = ScanLifecycleCoordinator(
      startScan: ({required scanFilter, required scanOptions}) async {},
      stopScan: () async {},
      scanResultStream: () => Stream.fromIterable(events),
    );
    for (final uuid in ['1800', 'ffff']) {
      final filter = ScanFilter(serviceData: {uuid: Uint8List(1)});
      final times = <int>[];
      for (var round = 0; round < 6; round++) {
        final start = now();
        final count = await coordinator.results(scanFilter: filter).length;
        if (round > 0) times.add(now() - start);
        if (count != (uuid == 'ffff' ? 0 : events.length)) {
          throw StateError('Unexpected result count $count');
        }
      }
      print('entries=$size filter=$uuid times=$times');
    }
  }
}

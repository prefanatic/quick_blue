// Linux AOT process CPU per scan. Input construction is outside the timed loop.
import 'dart:ffi';
import 'dart:typed_data';

import 'package:quick_blue_platform_interface/models.dart';
import 'package:quick_blue_platform_interface/src/scan_lifecycle.dart';

Future<void> main() async {
  final now = DynamicLibrary.process()
      .lookupFunction<Long Function(), int Function()>('clock');
  for (final category in ['duplicate', 'weak', 'pass']) {
    final events = List.generate(
      5000,
      (i) => BlueScanResult(
        name: '',
        deviceId: 'd${category == 'duplicate' ? i % 50 : i}',
        rssi: category == 'weak' && i % 100 != 0 ? -80 : -40,
        serviceData: {
          for (int j = 0; j < 8; j++)
            (0x1800 + j).toRadixString(16): Uint8List(10),
        },
      ),
    );
    final coordinator = ScanLifecycleCoordinator(
      startScan: ({required scanFilter, required scanOptions}) async {},
      stopScan: () async {},
      scanResultStream: () => Stream.fromIterable(events),
    );
    final f = ScanFilter(serviceData: {'1807': Uint8List(1)}, rssi: -60);
    const option = ScanOptions(allowDuplicates: false);
    final times = <int>[];
    for (int i = 0; i < 6; i++) {
      final t = now();
      final count = await coordinator
          .results(scanFilter: f, scanOptions: option)
          .length;
      if (i > 0) times.add(now() - t);
      if (count != (category == 'pass' ? 5000 : 50)) {
        throw StateError('$count');
      }
    }
    times.sort();
    print('$category median CPU us: ${times[2]}, samples: $times');
  }
}

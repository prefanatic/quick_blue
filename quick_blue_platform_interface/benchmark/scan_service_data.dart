// From the workspace root after flutter pub get, compile with:
// dart compile exe quick_blue_platform_interface/benchmark/scan_service_data.dart -o /tmp/scan
// Run /tmp/scan 1 and /tmp/scan 128 separately for fresh processes. Each first
// measurement excludes process startup. The five sorted durations after
// warm-up include scan setup and teardown
// but exclude event construction, platform translation and radio I/O.
import 'dart:typed_data';

import 'package:quick_blue_platform_interface/models.dart';
import 'package:quick_blue_platform_interface/src/scan_lifecycle.dart';

Future<void> main(List<String> arguments) async {
  const match = '00001800-0000-1000-8000-00805f9b34fb';
  const miss = '0000ffff-0000-1000-8000-00805f9b34fb';
  final events = List.generate(
    10000,
    (i) => BlueScanResult(
      name: '',
      deviceId: 'device$i',
      rssi: -60,
      serviceData: {(i % 4 == 0 ? match : miss): Uint8List(12)},
    ),
  );
  final coordinator = ScanLifecycleCoordinator(
    startScan: ({required scanFilter, required scanOptions}) async {},
    stopScan: () async {},
    scanResultStream: () => Stream.fromIterable(events),
  );
  final sizes = arguments.isEmpty
      ? [0, 1, 16, 64, 128]
      : arguments.map(int.parse);
  for (final n in sizes) {
    final filter = ScanFilter(
      serviceData: {
        for (var i = 0; i < n; i++)
          (0x1800 + i).toRadixString(16): Uint8List(1),
      },
    );
    final times = <int>[];
    for (var i = 0; i < 6; i++) {
      final sw = Stopwatch()..start();
      final count = await coordinator.results(scanFilter: filter).length;
      sw.stop();
      if (count != (n == 0 ? 10000 : 2500)) throw StateError('count $count');
      if (i == 0) {
        print('filters=$n first_us=${sw.elapsedMicroseconds}');
      } else {
        times.add(sw.elapsedMicroseconds);
      }
    }
    times.sort();
    print('filters=$n us=$times');
  }
}

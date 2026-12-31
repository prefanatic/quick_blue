// Measure concurrent service discovery, including the completion futures.
// Uses synthetic callbacks and a successful, asynchronous start reply.
import 'package:quick_blue_platform_interface/src/service_discovery_lifecycle.dart';

Future<void> main() async {
  for (final (devices, count) in [
    (1, 8),
    (1, 1024),
    (8, 128),
    (32, 32),
    (128, 8),
    (256, 4),
  ]) {
    final coordinator = ServiceDiscoveryLifecycleCoordinator(
      startDiscovery: (_) async {},
    );
    final elapsed = <int>[];
    for (var run = 0; run < 8; run++) {
      final watch = Stopwatch()..start();
      final pending = List.generate(
        devices,
        (i) => coordinator.discover('d$i'),
      );
      for (var j = 0; j < count; j++) {
        for (var i = 0; i < devices; i++) {
          coordinator.handleDiscovered('d$i', 's$j', ['2a29'], null);
        }
      }
      for (var i = devices - 1; i >= 0; i--) {
        coordinator.handleComplete('d$i');
      }
      final results = await Future.wait(pending);
      watch.stop();
      for (var i = 0; i < devices; i++) {
        final services = results[i];
        if (services.length != count) throw StateError('Wrong service count');
        for (var j = 0; j < count; j++) {
          if (services[j].uuid != 's$j' || services[j].deviceId != 'd$i') {
            throw StateError('Wrong service or device');
          }
        }
      }
      if (run > 0) elapsed.add(watch.elapsedMicroseconds);
    }
    elapsed.sort();
    print('$devices devices × $count services, median ${elapsed[3]} µs');
  }
}

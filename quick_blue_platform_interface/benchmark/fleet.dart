import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

// One global listener and one device listener per ID. Rotate the target
// across the fleet and include the time to drain asynchronous delivery.
Future<void> main() async {
  final clock = Stopwatch()..start();
  final int Function() now = Platform.isLinux
      ? DynamicLibrary.process()
            .lookupFunction<Long Function(), int Function()>('clock')
      : () => clock.elapsedMicroseconds;
  print(Platform.isLinux ? 'process CPU microseconds' : 'wall microseconds');
  final platform = QuickBluePlatform.instance;
  for (final count in [1, 16, 128, 256]) {
    for (final services in [false, true]) {
      var global = 0;
      var delivered = 0;
      final subscriptions = <StreamSubscription<Object>>[
        if (services)
          platform.serviceDiscoveryStream.listen((_) => global++)
        else
          platform.connectionStateStream.listen((_) => global++),
      ];
      for (var i = 0; i < count; i++) {
        final device = platform.device('p$i');
        void receive(String id) {
          if (id != device.id) throw StateError('Wrong device');
          delivered++;
        }

        subscriptions.add(
          services
              ? device.serviceDiscoveryStream.listen((e) => receive(e.deviceId))
              : device.connectionStateStream.listen((e) => receive(e.deviceId)),
        );
      }
      final samples = <int>[];
      for (var run = 0; run < 8; run++) {
        global = delivered = 0;
        final start = now();
        for (var j = 0; j < 1024; j++) {
          final id = 'p${j % count}';
          if (services) {
            platform.onServiceDiscovered!(id, 's$j', ['2a19']);
          } else {
            platform.handleConnectionStateChanged(
              id,
              BlueConnectionState.connected,
              BleStatus.success,
            );
          }
        }
        await Future<void>.delayed(Duration.zero);
        if (run > 0) samples.add(now() - start);
        if (delivered != 1024 || global != 1024) {
          throw StateError('$delivered / $global');
        }
      }
      for (final sub in subscriptions) {
        await sub.cancel();
      }
      samples.sort();
      final type = services ? 'discovery' : 'connection';
      print('$type devices=$count median=${samples[3]} samples=$samples');
    }
  }
}

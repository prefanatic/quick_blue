import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

// Run the same file against each revision in AOT. Each timed sample includes
// queueing all notifications and draining every listener's microtasks.
Future<void> main() async {
  final clock = Stopwatch()..start();
  final int Function() now = Platform.isLinux
      ? DynamicLibrary.process()
            .lookupFunction<Long Function(), int Function()>('clock')
      : () => clock.elapsedMicroseconds;
  print(Platform.isLinux ? 'process CPU microseconds' : 'wall microseconds');
  final platform = QuickBluePlatform.instance;
  final payload = Uint8List(20);
  for (final count in [1, 16, 64, 256]) {
    var global = 0;
    var delivered = 0;
    final subscriptions = [
      platform.characteristicValueStream.listen((_) => global++),
      for (var i = 0; i < count; i++)
        platform.device('d$i').characteristicValueStream.listen((event) {
          if (i != 0 || event.deviceId != 'd0') {
            throw StateError('Wrong device');
          }
          delivered++;
        }),
    ];
    final samples = <int>[];
    for (var run = 0; run < 6; run++) {
      global = delivered = 0;
      final start = now();
      for (var event = 0; event < 2000; event++) {
        platform.handleCharacteristicValueChanged(
          'd0',
          '180f',
          '2a19',
          payload,
        );
      }
      await Future<void>.delayed(Duration.zero);
      if (run > 0) samples.add(now() - start);
      if (global != 2000 || delivered != 2000) {
        throw StateError('$global / $delivered');
      }
    }
    samples.sort();
    print('listeners=$count median=${samples[2]} samples=$samples');
    for (final sub in subscriptions) {
      await sub.cancel();
    }
  }
}

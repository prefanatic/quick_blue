import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

import '../test/test_support/fake_quick_blue_platform.dart';

Future<void> main() async {
  final watch = Stopwatch()..start();
  final int Function() now = Platform.isLinux
      ? DynamicLibrary.process()
            .lookupFunction<Long Function(), int Function()>('clock')
      : () => watch.elapsedMicroseconds;
  print(Platform.isLinux ? 'Process CPU microseconds' : 'Elapsed microseconds');
  for (final (count, other) in [
    (1, 0),
    (16, 0),
    (64, 0),
    (256, 0),
    (512, 0),
    (128, 1024),
  ]) {
    final times = <int>[];
    for (var sample = 0; sample < 6; sample++) {
      final platform = FakeQuickBluePlatform(connectsImmediately: false);
      final ids = List.generate(count, (i) => 'd$i');
      final drained = Completer<void>();
      var global = 0;
      final subscription = platform.connectionStateStream.listen((_) {
        if (++global == count + other) drained.complete();
      });
      final started = now();
      final pending = Future.wait(ids.map(platform.connectDevice));
      for (var i = 0; i < other; i++) {
        platform.handleConnectionStateChanged(
          'other-$i',
          BlueConnectionState.connected,
          BleStatus.success,
        );
      }
      for (final id in ids) {
        platform.handleConnectionStateChanged(
          id,
          BlueConnectionState.connected,
          BleStatus.success,
        );
      }
      await pending;
      await drained.future;
      if (sample > 0) times.add(now() - started);
      if (global != count + other) throw StateError('Received $global events');
      await subscription.cancel();
      await platform.dispose();
    }
    times.sort();
    print(
      'connections=$count other=$other medianUs=${times[2]} samples=$times',
    );
  }
}

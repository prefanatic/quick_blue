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

  for (final count in [0, 1, 16, 128, 256]) {
    final platform = FakeQuickBluePlatform();
    var disconnected = 0;
    var retired = 0;
    final events = platform.connectionStateStream.listen((event) {
      if (event.state == BlueConnectionState.disconnected) disconnected++;
    });
    final subscriptions = [
      for (var i = 0; i < count; i++)
        for (var j = 0; j < 8; j++)
          platform
              .characteristicNotifications('peer$i', 'service', 'key$j')
              .listen((_) {}, onDone: () => retired++),
    ];
    await Future<void>.delayed(Duration.zero);
    if (platform.calls.length != count * 8) throw StateError('Setup failed');
    final times = <int>[];
    for (var round = 0; round < 6; round++) {
      final start = now();
      for (var i = 0; i < 1024; i++) {
        platform.handleConnectionStateChanged(
          'other$i',
          BlueConnectionState.disconnected,
          BleStatus.success,
        );
      }
      await Future<void>.delayed(Duration.zero);
      times.add(now() - start);
      if (disconnected != (round + 1) * 1024 || retired != 0) {
        throw StateError('Unexpected stream delivery');
      }
    }
    await events.cancel();
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    if (platform.calls.length != count * 16) throw StateError('Cleanup failed');
    await platform.dispose();
    print('peers=$count times=$times');
  }
}

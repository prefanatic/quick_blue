// Run from quick_blue_linux with dart run benchmark/l2cap_receive.dart.
import 'dart:ffi' as ffi;

import 'package:logging/logging.dart';
import 'package:quick_blue_linux/src/l2cap_channel.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

import '../test/harness/scripted_native.dart';

class _Burst extends ScriptedLibc {
  _Burst(this.packets);

  final int packets;

  @override
  int recv(int fd, ffi.Pointer<ffi.Void> buffer, int count, int flags) {
    persistentRecv = recvCalls < packets ? (1, 0) : (0, 0);
    return super.recv(fd, buffer, count, flags);
  }
}

Future<void> main() async {
  for (final count in [32, 300, 4096]) {
    final times = <int>[];
    for (var run = 0; run < 6; run++) {
      final native = _Burst(count);
      final allocator = CountingAllocator();
      final socket = await L2capChannel(
        deviceId: '00:11:22:33:44:55',
        psm: 0x1001,
        addressType: 1,
        libc: native,
        bluetooth: ScriptedBluetooth(),
        allocator: allocator,
        logger: Logger('benchmark'),
      ).open();
      final watch = Stopwatch()..start();
      var received = 0;
      await for (final event in socket.stream) {
        if (event is BleL2CapSocketEventData) received++;
      }
      watch.stop();
      if (received != count ||
          native.closeCalls != 1 ||
          allocator.live.isNotEmpty) {
        throw StateError('Incomplete delivery or cleanup');
      }
      if (run > 0) times.add(watch.elapsedMicroseconds);
    }
    times.sort();
    // ignore: avoid_print
    print('$count packets, median microseconds through EOF: ${times[2]}');
  }
}

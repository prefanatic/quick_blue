import 'dart:async';
import 'dart:ffi';
import 'package:logging/logging.dart';
import 'package:quick_blue_linux/src/l2cap_channel.dart';
import 'package:quick_blue_linux/src/l2cap_framing.dart';
import '../test/harness/scripted_native.dart';

Future<void> main() async {
  // Linux clock() measures process CPU time in microseconds.
  final clock = DynamicLibrary.process()
      .lookupFunction<Long Function(), int Function()>('clock');
  for (final scripted in [(1, 0), (-1, L2capErrno.eintr)]) {
    for (var run = 0; run < 4; run++) {
      final native = ScriptedLibc()..persistentRecv = scripted;
      final allocator = CountingAllocator();
      final socket = await L2capChannel(
        deviceId: '00:11:22:33:44:55',
        psm: 0x1001,
        addressType: 1,
        libc: native,
        bluetooth: ScriptedBluetooth(),
        allocator: allocator,
        logger: Logger('bench'),
      ).open();
      final sub = socket.stream.listen((_) {});
      var ticks = 0;
      final timer = Timer.periodic(Duration(milliseconds: 10), (_) {
        ticks++;
      });
      final start = clock();
      await Future<void>.delayed(Duration(milliseconds: 500));
      socket.sink.close();
      timer.cancel();
      await sub.cancel();
      // ignore: avoid_print
      print(
        '$scripted run=$run cpu=${clock() - start} calls=${native.recvCalls} ticks=$ticks',
      );
    }
  }
}

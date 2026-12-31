import 'dart:async';
import 'package:logging/logging.dart';
import 'package:quick_blue_linux/src/l2cap_channel.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';
import '../test/harness/scripted_native.dart';

Future<void> main() async {
  for (final mode in ['fast', 'paused', 'mixed', 'slow']) {
    for (int i = 0; i < 4; i++) {
      final native = ScriptedLibc()..persistentRecv = (64, 0);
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
      var ticks = 0, received = 0, fast = 0;
      final done = Completer<void>();
      late StreamSubscription<BleL2CapSocketEvent> listener;
      listener = socket.stream.listen((e) {
        if (e is BleL2CapSocketEventData) {
          received++;
          if (mode == 'slow' && received % 64 == 0) {
            listener.pause(
              Future<void>.delayed(const Duration(milliseconds: 30)),
            );
          }
        }
      }, onDone: done.complete);
      if (mode == 'paused' || mode == 'mixed') {
        listener.pause();
      }
      final extra = mode == 'mixed'
          ? socket.stream.listen((e) {
              if (e is BleL2CapSocketEventData) fast++;
            })
          : null;
      final heartbeat = Timer.periodic(
        Duration(milliseconds: 10),
        (_) => ticks++,
      );
      await Future<void>.delayed(Duration(milliseconds: 500));
      heartbeat.cancel();
      socket.sink.close();
      final backlog = native.recvCalls - received;
      if (mode != 'slow') {
        listener.resume();
        await done.future.timeout(Duration(seconds: 5));
        if (received != native.recvCalls) {
          throw StateError('Incomplete delivery');
        }
      }
      await listener.cancel();
      await extra?.cancel();
      // ignore: avoid_print
      print(
        '$mode run=$i calls=${native.recvCalls} backlog=$backlog fast=$fast ticks=$ticks',
      );
    }
  }
}

// stdout is the newline-JSON observation protocol consumed by the watchdog.
// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:logging/logging.dart';
import 'package:quick_blue_linux/src/l2cap_channel.dart';
import 'package:quick_blue_linux/src/l2cap_framing.dart';

import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

import 'scripted_native.dart';

Future<void> main(List<String> args) async {
  final scenario = args.single;
  final native = ScriptedLibc();
  final allocator = CountingAllocator();
  switch (scenario) {
    case 'send-einval':
      native.persistentSend = (-1, L2capErrno.einval);
    case 'send-eintr':
      native.persistentSend = (-1, L2capErrno.eintr);
    case 'recv-eintr':
      native.persistentRecv = (-1, L2capErrno.eintr);
    case 'recv-data':
      native.persistentRecv = (1, 0);
    case 'send-zero':
      native.persistentSend = (0, 0);
    default:
      throw ArgumentError.value(scenario);
  }
  var mainTicks = 0;
  Map<String, Object> metrics() => {
    ...native.ledger,
    ...allocator.ledger,
    'mainTicks': mainTicks,
  };
  final socket = await L2capChannel(
    deviceId: '00:11:22:33:44:55',
    psm: 0x1001,
    addressType: 1,
    libc: native,
    bluetooth: ScriptedBluetooth(),
    allocator: allocator,
    logger: Logger('harness'),
  ).open();
  var failures = 0;
  var packets = 0;
  var closed = 0;
  final done = Completer<void>();
  final subscription = socket.stream.listen((event) {
    if (event is BleL2CapSocketEventError) failures++;
    if (event is BleL2CapSocketEventData) packets++;
    if (event is BleL2CapSocketEventClosed) closed++;
  }, onDone: done.complete);
  final heartbeat = Timer.periodic(const Duration(milliseconds: 10), (_) {
    mainTicks++;
    if (scenario == 'recv-data' && packets > 64) socket.sink.close();
  });
  print(jsonEncode({'kind': 'armed', 'case': scenario, ...metrics()}));
  socket.sink.add(Uint8List.fromList([1, 2, 3, 4]));
  await done.future;
  await subscription.cancel();
  heartbeat.cancel();
  print(
    jsonEncode({
      'kind': 'done',
      'failures': failures,
      'closed': closed,
      'packets': packets,
      ...metrics(),
    }),
  );
}

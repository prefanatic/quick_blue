// JSON observations intentionally go to the test reporter for retained evidence.
// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:logging/logging.dart';
import 'package:quick_blue_linux/src/l2cap_channel.dart';
import 'package:quick_blue_linux/src/l2cap_framing.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

import 'harness/scripted_native.dart';

const deadline = Duration(seconds: 2);
Future<void> until(
  bool Function() predicate, {
  Duration timeout = deadline,
}) async {
  final watch = Stopwatch()..start();
  while (!predicate()) {
    if (watch.elapsed > timeout) {
      throw TimeoutException('Observation deadline');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  late ScriptedLibc native;
  late CountingAllocator allocator;
  L2capChannel channel({int psm = 0x1001}) => L2capChannel(
    deviceId: '00:11:22:33:44:55',
    psm: psm,
    addressType: 1,
    libc: native,
    bluetooth: ScriptedBluetooth(),
    allocator: allocator,
    maxPacketLength: 32,
    logger: Logger('characterization'),
  );
  setUp(() {
    native = ScriptedLibc();
    allocator = CountingAllocator();
  });
  void balanced() {
    expect(native.liveFds, isEmpty);
    expect(allocator.live, isEmpty);
    expect(allocator.allocations, allocator.frees);
  }

  test('sets nonblocking before initiating connect', () async {
    final socket = await channel().open();
    socket.sink.close();
    expect(native.nonBlockingAtConnect, isTrue);
    balanced();
  });

  for (final error in [0, 111]) {
    test('EINPROGRESS waits for writable and checks SO_ERROR=$error', () async {
      native.connectResults = [(-1, 115)];
      native.pollResults.addAll([0, 1]);
      native.connectionError = error;
      final pending = channel().open().timeout(deadline);
      if (error == 0) {
        final socket = await pending;
        socket.sink.close();
      } else {
        await expectLater(
          pending,
          throwsA(
            isA<OSError>().having((e) => e.errorCode, 'connect errno', error),
          ),
        );
      }
      expect(native.connectCalls, 1);
      expect(native.pollCalls, 2);
      expect(native.connectionChecks, 1);
      balanced();
    });
  }

  test(
    'refresh after a full packet replaces the next receive pointer',
    () async {
      native.firstSuccessfulQuery = 3;
      native.recvResults = [(32, 0), (0, 0)];
      final socket = await channel().open();
      final events = await socket.stream.toList().timeout(deadline);
      expect(
        events.whereType<BleL2CapSocketEventData>().single.data,
        hasLength(32),
      );
      expect(native.mtuQueries, 3);
      expect(native.receiveBuffers[1], isNot(native.receiveBuffers.first));
      balanced();
    },
  );

  test('EPIPE closes without a secondary write queue failure', () async {
    final failures = <Object?>[];
    final logs = Logger.root.onRecord.listen((record) {
      if (record.level >= Level.SEVERE) failures.add(record.error);
    });
    addTearDown(logs.cancel);
    native.persistentSend = (-1, L2capErrno.epipe);
    final socket = await channel().open();
    final events = socket.stream.toList();
    socket.sink.add(Uint8List(1));
    expect(
      (await events.timeout(deadline)).whereType<BleL2CapSocketEventError>(),
      hasLength(1),
    );
    expect(failures, isEmpty);
    balanced();
  });

  for (final scenario in ['success', 'partial', 'eintr', 'eagain']) {
    test('$scenario sends exact bytes and closes once', () async {
      final payload = Uint8List.fromList(List.generate(150, (i) => i));
      if (scenario == 'partial') {
        native.sendResults = List.generate(10, (_) => (7, 0));
      }
      if (scenario == 'eintr') native.sendResults = [(-1, L2capErrno.eintr)];
      if (scenario == 'eagain') {
        native.sendResults = [(-1, L2capErrno.eagain), (-1, L2capErrno.eagain)];
      }
      final socket = await channel().open().timeout(deadline);
      final events = <BleL2CapSocketEvent>[];
      final subscription = socket.stream.listen(events.add);
      var ticks = 0;
      final heartbeat = Timer.periodic(const Duration(milliseconds: 5), (_) {
        ticks++;
      });
      final watch = Stopwatch()..start();
      try {
        socket.sink.add(payload);
        await until(() => native.sent.length == payload.length);
        expect(native.sent, orderedEquals(payload));
        if (scenario == 'eagain') {
          expect(ticks, greaterThan(1));
          expect(native.recvCalls, greaterThan(0));
        }
        if (scenario == 'success') expect(native.sendCalls, 3);
        socket.sink.close();
        socket.sink.close();
        await until(() => events.any((e) => e is BleL2CapSocketEventClosed));
        expect(events.whereType<BleL2CapSocketEventOpened>(), isEmpty);
        expect(native.closeCalls, 1);
        balanced();
        print(
          jsonEncode({
            'case': scenario,
            'outcome': 'completed-and-cleaned',
            'heartbeatTicks': ticks,
            'elapsedMs': watch.elapsedMilliseconds,
            ...native.ledger,
            ...allocator.ledger,
          }),
        );
      } finally {
        heartbeat.cancel();
        socket.sink.close();
        await subscription.cancel().timeout(deadline);
      }
    });
  }
  for (final stalls in [0, 63]) {
    test('native write staging with $stalls stalls', () async {
      const mtu = 256;
      native.mtu = mtu;
      native.sendResults = [
        for (var i = 0; i < stalls; i++) ...[(mtu, 0), (-1, L2capErrno.eagain)],
      ];
      final payload = Uint8List.fromList(
        List.generate(64 * mtu, (i) => i % 251),
      );
      final socket = await channel().open();
      final before = allocator.allocatedBytes;
      final watch = Stopwatch()..start();
      try {
        socket.sink.add(payload);
        await until(
          () => native.sent.length == payload.length,
          timeout: const Duration(seconds: 10),
        );
        watch.stop();
        expect(native.sent, orderedEquals(payload));
        expect(native.sendCalls, 64 + stalls);
        final staging = allocator.allocatedBytes - before;
        print(
          jsonEncode({
            'stalls': stalls,
            'stagingBytes': staging,
            'elapsedUs': watch.elapsedMicroseconds,
          }),
        );
        expect(staging, (stalls + 1) * mtu);
      } finally {
        socket.sink.close();
        balanced();
      }
    });
  }
  test('partial send then stall and reset releases write storage', () async {
    native.sendResults = [
      (7, 0),
      (-1, L2capErrno.eagain),
      (-1, L2capErrno.econnreset),
    ];
    final socket = await channel().open();
    final before = allocator.allocatedBytes;
    final payload = Uint8List.fromList(List.generate(67, (i) => i));
    try {
      socket.sink.add(payload);
      await until(() => native.closeCalls == 1);
      expect(native.sent, orderedEquals(payload.take(7)));
      // The last attempt needs only the unsent tail.
      expect(allocator.allocatedBytes - before, native.mtu + 60);
      balanced();
    } finally {
      socket.sink.close();
    }
  });
  for (final error in [
    111,
    L2capErrno.einval,
    L2capErrno.eacces,
    L2capErrno.eintr,
  ]) {
    test('failed connect errno $error cleans allocations/fd', () async {
      native.persistentConnect = (-1, error);
      await expectLater(
        channel(
          psm: error == L2capErrno.einval ? 0 : 0x1001,
        ).open().timeout(deadline),
        throwsA(isA<OSError>()),
      );
      expect(native.connectCalls, error == L2capErrno.eintr ? 8 : 1);
      expect(native.closeCalls, 1);
      expect(native.recvCalls, 0);
      balanced();
      print(
        jsonEncode({
          'case': 'connect-$error',
          'outcome': 'open-failed-and-cleaned',
          ...native.ledger,
          ...allocator.ledger,
        }),
      );
    });
  }
  test('socket failure owns no fd and frees read buffer', () async {
    native.socketResult = -1;
    await expectLater(
      channel().open().timeout(deadline),
      throwsA(isA<OSError>()),
    );
    expect(native.closeCalls, 0);
    balanced();
  });
  for (final error in [32, 104, 108, 5]) {
    test('send errno $error closes with typed error and frees frame', () async {
      native.persistentSend = (-1, error);
      final socket = await channel().open().timeout(deadline);
      final events = <BleL2CapSocketEvent>[];
      final subscription = socket.stream.listen(events.add);
      try {
        socket.sink.add(Uint8List.fromList([1, 2]));
        await until(() => events.any((e) => e is BleL2CapSocketEventClosed));
        expect(events.whereType<BleL2CapSocketEventError>(), hasLength(1));
        expect(native.closeCalls, 1);
        balanced();
      } finally {
        socket.sink.close();
        await subscription.cancel().timeout(deadline);
      }
    });
  }
  final continuations = <Timer>[];
  var polls = 0;
  Future<BleL2capSocket> openTrackingContinuations() {
    polls = 0;
    continuations.clear();
    return runZoned(
      () => channel().open(),
      zoneSpecification: ZoneSpecification(
        createPeriodicTimer: (self, parent, zone, period, callback) {
          return parent.createPeriodicTimer(zone, period, (timer) {
            polls++;
            callback(timer);
          });
        },
        createTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createTimer(zone, duration, callback);
          if (duration == Duration.zero) continuations.add(timer);
          return timer;
        },
      ),
    ).timeout(deadline);
  }

  test('receive burst continues on the next turn before EOF', () async {
    native.recvResults = [...List.filled(300, (1, 0)), (0, 0)];
    final socket = await openTrackingContinuations();
    final events = <BleL2CapSocketEvent>[];
    int? callsAtFirstDelivery;
    final subscription = socket.stream.listen((event) {
      callsAtFirstDelivery ??= native.recvCalls;
      events.add(event);
    });
    try {
      await until(() => events.any((e) => e is BleL2CapSocketEventClosed));
      expect(events.whereType<BleL2CapSocketEventData>(), hasLength(300));
      expect(callsAtFirstDelivery, 64);
      expect(native.recvCalls, 301);
      expect(continuations, hasLength(4));
      balanced();
    } finally {
      socket.sink.close();
      await subscription.cancel().timeout(deadline);
    }
  });
  test(
    'a paused listener keeps periodic polling and receives buffered events on resume',
    () async {
      native.recvResults = [...List.filled(129, (1, 0)), (0, 0)];
      final socket = await openTrackingContinuations();
      expect(socket.stream.isBroadcast, isTrue);
      final events = <BleL2CapSocketEvent>[];
      final done = Completer<void>();
      late StreamSubscription<BleL2CapSocketEvent> slow;
      slow = socket.stream.listen((event) {
        events.add(event);
        if (events.length == 1) slow.pause();
      }, onDone: done.complete);
      try {
        final peer = await socket.stream.toList().timeout(deadline);
        expect(polls, 3);
        expect(events, hasLength(1));
        expect(peer.whereType<BleL2CapSocketEventData>(), hasLength(129));
        expect(peer.last, isA<BleL2CapSocketEventClosed>());
        slow.resume();
        await done.future.timeout(deadline);
        expect(events, orderedEquals(peer));
        expect(await socket.stream.toList().timeout(deadline), isEmpty);
        balanced();
      } finally {
        socket.sink.close();
        await slow.cancel();
      }
    },
  );

  test(
    'cancelling a paused listener restores burst delivery to peers',
    () async {
      native.recvResults = [...List.filled(129, (1, 0)), (0, 0)];
      final socket = await openTrackingContinuations();
      final paused = socket.stream.listen((_) {})..pause();
      final peer = socket.stream.toList();
      await paused.cancel();
      try {
        final events = await peer.timeout(deadline);
        expect(events.whereType<BleL2CapSocketEventData>(), hasLength(129));
        expect(continuations, hasLength(2));
        balanced();
      } finally {
        socket.sink.close();
      }
    },
  );

  test('closing on first delivery cancels the queued receive batch', () async {
    native.persistentRecv = (1, 0);
    final socket = await openTrackingContinuations();
    final closed = Completer<void>();
    final subscription = socket.stream.listen((event) {
      if (event is BleL2CapSocketEventData && native.closeCalls == 0) {
        socket.sink.close();
      }
      if (event is BleL2CapSocketEventClosed) closed.complete();
    });
    try {
      await closed.future.timeout(deadline);
      expect(continuations.single.isActive, isFalse);
      expect(native.recvCalls, 64);
      expect(native.closeCalls, 1);
      balanced();
    } finally {
      socket.sink.close();
      await subscription.cancel().timeout(deadline);
    }
  });

  test(
    'sustained data yields to another poll after 15 continuations',
    () async {
      const packets = 16 * 64 + 1;
      native.recvResults = [...List.filled(packets, (1, 0)), (0, 0)];
      final socket = await openTrackingContinuations();
      try {
        final count = await socket.stream
            .where((e) => e is BleL2CapSocketEventData)
            .length
            .timeout(deadline);
        expect(count, packets);
        expect(polls, greaterThanOrEqualTo(2));
        expect(continuations, hasLength(15));
        balanced();
      } finally {
        socket.sink.close();
      }
    },
  );

  test('an interrupted final read waits for periodic polling', () async {
    native.recvResults = [
      ...List.filled(63, (1, 0)),
      (-1, L2capErrno.eintr),
      (0, 0),
    ];
    final socket = await openTrackingContinuations();
    try {
      await socket.stream.drain<void>().timeout(deadline);
      expect(continuations, isEmpty);
      expect(native.recvCalls, 65);
      expect(polls, 2);
      balanced();
    } finally {
      socket.sink.close();
    }
  });

  for (final error in [0, 5]) {
    test(
      'recv data then ${error == 0 ? 'EOF' : 'fatal error'} cleans',
      () async {
        native.recvResults = [(2, 0), error == 0 ? (0, 0) : (-1, error)];
        final socket = await channel().open().timeout(deadline);
        final events = <BleL2CapSocketEvent>[];
        final subscription = socket.stream.listen(events.add);
        try {
          await until(() => events.any((e) => e is BleL2CapSocketEventClosed));
          expect(events.whereType<BleL2CapSocketEventData>().single.data, [
            7,
            7,
          ]);
          expect(
            events.whereType<BleL2CapSocketEventError>().length,
            error == 0 ? 0 : 1,
          );
          balanced();
        } finally {
          socket.sink.close();
          await subscription.cancel().timeout(deadline);
        }
      },
    );
  }
  test(
    'MTU query failure retries but preserves whole-frame send fallback',
    () async {
      native.mtuResult = -1;
      final socket = await channel().open().timeout(deadline);
      final subscription = socket.stream.listen((_) {});
      try {
        socket.sink.add(Uint8List(150));
        await until(() => native.sent.length == 150);
        await until(() => native.mtuQueries > 1);
        expect(native.sendCalls, 1);
        socket.sink.close();
        balanced();
      } finally {
        socket.sink.close();
        await subscription.cancel().timeout(deadline);
      }
    },
  );
}

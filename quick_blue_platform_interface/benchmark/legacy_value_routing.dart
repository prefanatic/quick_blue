// Compare AOT executions with the same workload on both revisions.
// Checks listener delivery and includes the microtask drain in each sample.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:quick_blue_platform_interface/src/characteristic_lifecycle.dart';

Future<void> main(List<String> args) async {
  final clock = Stopwatch()..start();
  // Linux clock() reports process CPU time in microseconds. Use the wall
  // clock by default so the harness remains portable.
  final int Function() now = args.contains('--cpu') && Platform.isLinux
      ? DynamicLibrary.process()
            .lookupFunction<Long Function(), int Function()>('clock')
      : () => clock.elapsedMicroseconds;
  if (args.contains('--idle')) {
    final coordinator = CharacteristicLifecycleCoordinator(
      setNotifiable: (a, b, c, d) async {},
      setNotifiableWithSecurityRecovery: (a, b, c, d, e) async {},
    );
    final ids = List.generate(
      50000,
      (i) =>
          '${i.toRadixString(16).padLeft(8, '0')}-1333-1000-8000-00805f9b34fb',
    );
    for (final kind in ['fixed', 'distinct', 'repeated']) {
      final payload = Uint8List(20);
      final before = ProcessInfo.currentRss;
      final start = now();
      for (final id in ids) {
        coordinator.handleValueChanged(
          'device',
          '180d',
          kind == 'fixed' ? '2a37' : id,
          payload,
        );
      }
      print(
        '$kind us=${now() - start} RSSdelta=${ProcessInfo.currentRss - before}',
      );
    }
    return;
  }

  for (final size in [1, 32, 256, 1024]) {
    for (final legacy in [false, true]) {
      final times = <int>[];
      final cold = <int>[];
      final resumed = <int>[];
      for (var run = 0; run < 8; run++) {
        final coordinator = CharacteristicLifecycleCoordinator(
          setNotifiable: (a, b, c, d) async {},
          setNotifiableWithSecurityRecovery: (a, b, c, d, e) async {},
        );
        final streams = List.generate(
          size,
          (i) => coordinator.valueStreamFor('d${i ~/ 8}', 's${i % 8}', 'c$i'),
        );
        var hits = 0;
        final subscriptions = List.generate(
          size,
          (i) => streams[i].listen((_) {
            if (i != 0) throw StateError('Wrong listener');
            hits++;
          }),
        );
        final payload = Uint8List(20);
        void send() => coordinator.handleValueChanged(
          'd0',
          legacy ? '' : 's0',
          'c0',
          payload,
        );
        var start = now();
        send();
        await Future<void>.value();
        if (run > 0) cold.add(now() - start);
        start = now();
        for (var i = 0; i < 2000; i++) {
          send();
        }
        await Future<void>.delayed(Duration.zero);
        if (run > 0) times.add(now() - start);
        start = now();
        for (var i = 0; i < 50; i++) {
          await subscriptions[0].cancel();
          send();
          subscriptions[0] = streams.first.listen((_) => hits++);
          send();
          await Future<void>.value();
        }
        await Future<void>.delayed(Duration.zero);
        if (run > 0) resumed.add(now() - start);
        if (hits != 2051) throw StateError('Wrong delivery count: $hits');
        for (final sub in subscriptions) {
          await sub.cancel();
        }
      }
      print(
        'routes=$size legacy=$legacy cold=${(cold..sort())[3]}us delivery=${(times..sort())[3]}us churn=${(resumed..sort())[3]}us',
      );
    }
  }
  print('Peak process RSS ${ProcessInfo.maxRss}');
}

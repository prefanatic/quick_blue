import 'dart:ffi';

import 'package:bluez/bluez.dart';
import 'package:quick_blue_linux/quick_blue_linux.dart';

import '../adapter_selection_test.dart' show Adapter, Client, Device;

// Linux libc clock() reports process CPU time in microseconds.
Future<void> main() async {
  final clock = DynamicLibrary.process()
      .lookupFunction<Long Function(), int Function()>('clock');
  for (final (count, services, queries) in [
    (1, 1, 100),
    (16, 16, 100),
    (256, 16, 5),
  ]) {
    final adapter = Adapter('02:00:00:00:00:01');
    final client = Client([adapter])
      ..deviceList = List.generate(
        count,
        (i) => (Device(
          adapter,
          'dev-$i',
        )..uuids = List.generate(services, (i) => BlueZUUID.short(0x1800 + i))),
      );
    final platform = QuickBlueLinux.withClient(client);
    for (final filter in [
      <String>[],
      ['1800'],
      if (services > 1) ['1800', '180f'],
      ['1900'],
    ]) {
      final times = <int>[];
      for (var i = 0; i < 6; i++) {
        final t = clock();
        var n = 0;
        for (var k = 0; k < queries; k++) {
          n += (await platform.connectedDevices(serviceUuids: filter)).length;
        }
        final elapsed = clock() - t;
        if (n != (filter.contains('1900') ? 0 : count * queries)) {
          throw StateError('Wrong result count: $n');
        }
        if (i > 0) times.add(elapsed);
      }
      times.sort();
      print(
        '$count peers, $services services, $queries queries, $filter: ${times[2]} us',
      );
    }
    await platform.close();
    await client.removed.close();
  }
}

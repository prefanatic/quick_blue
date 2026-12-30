import 'dart:ffi';
import 'dart:io';

import 'package:quick_blue_platform_interface/src/bluetooth_uuid.dart';

String input(int i) =>
    '${i.toRadixString(16).padLeft(8, '0')}-1111-2222-9999-abcddcba0000';

void main(List<String> args) {
  final count = int.parse(args.first);
  final clock = DynamicLibrary.process()
      .lookupFunction<Long Function(), int Function()>('clock');
  final hot = List.generate(args.length > 1 ? int.parse(args[1]) : 64, input);
  for (var i = 0; i < 50000; i++) {
    bluetoothUuidKey(hot[i % hot.length]);
  }
  final samples = <int>[];
  for (var i = 0; i < 5; i++) {
    final start = clock();
    var total = 0;
    for (var j = 0; j < 500000; j++) {
      total += bluetoothUuidKey(hot[j % hot.length]).length;
    }
    if (total != 16000000) throw StateError('Wrong key length');
    samples.add(clock() - start);
  }
  samples.sort();
  final rss = ProcessInfo.currentRss;
  final start = clock();
  for (var i = 0; i < count; i++) {
    bluetoothUuidKey(input(i));
  }
  final elapsed = clock() - start;
  final growth = ProcessInfo.currentRss - rss;
  // Separate identity probe after the RSS sample. Check newest first so
  // misses cannot evict the recent entries before we inspect them.
  final keys = List.generate(count, (i) => bluetoothUuidKey(input(i + count)));
  var reused = 0;
  for (var i = count - 1; i >= 0; i--) {
    final key = bluetoothUuidKey(input(i + count));
    if (keys[i] != key) throw StateError('Key changed');
    if (identical(keys[i], key)) reused++;
  }
  print(
    'keys=$count hotUs=${samples[2]} uniqueUs=$elapsed rssDelta=$growth reused=$reused',
  );
}

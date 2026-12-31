// Linux AOT process CPU per 5,000 UUIDs, excluding generation and validation.
// ignore_for_file: avoid_print
import 'dart:ffi';

import 'package:bluez/bluez.dart';
import 'package:quick_blue_linux/src/uuid_rules.dart';

void main() {
  final now = DynamicLibrary.process()
      .lookupFunction<Long Function(), int Function()>('clock');
  for (final short in [true, false]) {
    final uuids = List.generate(
      5000,
      (i) => short
          ? BlueZUUID.short(0x1800 + i)
          : BlueZUUID(List.generate(16, (j) => (i * 17 + j * 39) % 256)),
    );
    final expected = uuids.map((uuid) => uuid.toString()).toList();
    final times = <int>[];
    for (var i = 0; i < 8; i++) {
      final start = now();
      final values = uuids.map(formatUuid).toList();
      if (i > 0) times.add(now() - start);
      for (var j = 0; j < values.length; j++) {
        if (values[j] != expected[j]) throw StateError('Wrong UUID at $j');
      }
    }
    print('short=$short samplesUs=$times');
  }
}

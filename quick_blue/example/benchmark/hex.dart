// Linux AOT process CPU microseconds. Discard the first sample as warmup.
// ignore_for_file: avoid_print
import 'dart:ffi';
import 'dart:typed_data';

import 'package:quick_blue_example/src/ble_value_codec.dart';

void main() {
  final now = DynamicLibrary.process()
      .lookupFunction<Long Function(), int Function()>('clock');
  for (int size in [20, 244, 512]) {
    final bytes = Uint8List.fromList(List.generate(size, (i) => i % 256));
    final times = <int>[];
    for (int j = 0; j < 6; j++) {
      int sum = 0;
      final start = now();
      for (int i = 0; i < 5000; i++) {
        bytes[0] = i % 256;
        final hex = formatBleValue(bytes);
        sum += hex.length + hex.codeUnitAt(0);
      }
      times.add(now() - start);
      if (sum < 1) throw StateError('empty');
    }
    print('$size $times');
  }
}

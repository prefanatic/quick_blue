// Run with Dart AOT. Time includes snapshot construction and all requested
// lookups, excluding synthetic service construction and native discovery.
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

String _short(int n) => (0x2000 + n).toRadixString(16);
String _full(int n) => '0000${_short(n)}-0000-1000-8000-00805f9b34fb';

void main() {
  final device = QuickBluePlatform.instance.device('device');
  for (final size in [1, 8, 32]) {
    final services = List.generate(
      size,
      (i) => BluetoothService(
        deviceId: 'device',
        uuid: _full(5000 + i),
        characteristics: List.generate(8, (j) => _full(i * 8 + j)),
      ),
    );
    for (final scoped in [false, true]) {
      for (final count in [1, size * 8]) {
        final times = <int>[];
        final loops = (20000 / (size * 8 * count)).ceil().clamp(5, 1000);
        for (var run = 0; run < 8; run++) {
          var checksum = 0;
          final sw = Stopwatch()..start();
          for (var j = 0; j < loops; j++) {
            final gatt = BluetoothGatt.internal(
              device: device,
              services: services,
            );
            for (var i = 0; i < count; i++) {
              final info = gatt.characteristicInfo(
                _short(i),
                service: scoped ? _short(5000 + i ~/ 8) : null,
              );
              checksum += info.uuid.length;
            }
          }
          sw.stop();
          if (checksum != loops * count * 36) {
            throw StateError('Unexpected lookup result');
          }
          if (run > 0) times.add(sw.elapsedMicroseconds);
        }
        times.sort();
        print(
          '$size services x8 scoped=$scoped queries=$count median us/snapshot=${(times[3] / loops).toStringAsFixed(2)}',
        );
      }
    }
  }
}

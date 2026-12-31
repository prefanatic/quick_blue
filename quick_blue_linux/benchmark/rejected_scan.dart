import 'dart:async';
import 'dart:typed_data';

import 'package:bluez/bluez.dart';
import 'package:logging/logging.dart';
import 'package:quick_blue_linux/src/scan_session.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

Future<void> main() async {
  final adapter = _Adapter();
  final device = _Device();
  final scan = LinuxScanSession(
    client: _Client(),
    onTrackDevice: (_) {},
    logger: Logger('scan'),
  );
  const events = 5000;
  var count = 0;
  final sub = scan.results.listen((result) {
    count++;
  });
  for (final size in [1, 8]) {
    device.values = List.generate(size, (i) => BlueZUUID.short(0x1800 + i));
    final target = BlueZUUID.short(0x180d);
    for (final rate in [0, 1, 100]) {
      final times = <int>[];
      device.reads = 0;
      final filter = ScanFilter(serviceData: {'180d': Uint8List(0)});
      for (var r = 0; r < 6; r++) {
        count = 0;
        final sw = Stopwatch()..start();
        await scan.start(adapter, filter, ScanOptions.defaults);
        for (var i = 0; i < events; i++) {
          device.serviceData = i % 100 < rate
              ? {
                  target: [1],
                }
              : {};
          scan.deviceAdded(device);
        }
        await Future<void>.delayed(Duration.zero);
        await scan.stop(adapter);
        sw.stop();
        if (count != events * rate ~/ 100) {
          throw StateError('unexpected result count: $count');
        }
        if (r > 0) times.add(sw.elapsedMicroseconds);
      }
      print(
        'UUIDs=$size hit=$rate% UUID reads=${device.reads ~/ 6} us=${times..sort()}',
      );
    }
  }
  await sub.cancel();
  await scan.close();
  await device.properties.close();
}

class _Client implements BlueZClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Adapter implements BlueZAdapter {
  @override
  Future<void> setDiscoveryFilter({
    List<String>? uuids,
    int? rssi,
    int? pathloss,
    String? transport,
    bool? duplicateData,
    bool? discoverable,
    String? pattern,
  }) async {}
  @override
  Future<void> startDiscovery() async {}
  @override
  Future<void> stopDiscovery() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Device implements BlueZDevice {
  final properties = StreamController<List<String>>.broadcast();
  @override
  Stream<List<String>> get propertiesChanged => properties.stream;
  @override
  String get address => 'AA:BB:CC:DD:EE:FF';
  @override
  String alias = 'alias';
  @override
  String name = 'sensor';
  @override
  int rssi = -60;
  @override
  int txPower = 0;
  @override
  List<BlueZUUID> get uuids {
    reads++;
    return values;
  }

  int reads = 0;
  List<BlueZUUID> values = [];
  @override
  Map<BlueZUUID, List<int>> serviceData = {};
  @override
  Map<BlueZManufacturerId, List<int>> manufacturerData = {};
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

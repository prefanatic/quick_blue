// Linux AOT benchmark. See docs/scanning.md for the command and scope.
import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:bluez/bluez.dart';
// Use the real BlueZDevice decoder with a synthetic property cache.
// ignore: implementation_imports
import 'package:bluez/src/bluez_object.dart';
import 'package:dbus/dbus.dart';
import 'package:logging/logging.dart';
import 'package:quick_blue_linux/src/scan_session.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

Future<void> main() async {
  // Linux clock() reports process CPU time in microseconds.
  final clock = DynamicLibrary.process()
      .lookupFunction<Long Function(), int Function()>('clock');
  final adapter = _Adapter();
  final device = _Device();
  final scan = LinuxScanSession(
    client: _Client(),
    onTrackDevice: (_) {},
    logger: Logger('scan'),
  );
  const events = 2000;
  var count = 0;
  final sub = scan.results.listen((result) {
    count++;
  });
  for (final size in [1, 8, 16]) {
    device.data = DBusDict(DBusSignature('q'), DBusSignature('v'), {
      for (int i = 0; i < size; i++)
        DBusUint16(i): DBusVariant(DBusArray.byte([1, 2])),
    });
    for (final rate in [0, 1, 100]) {
      final times = <int>[];
      device.reads = 0;
      final filter = ScanFilter(
        manufacturerData: {
          for (int i = 0; i < size; i++) i: Uint8List.fromList([1]),
        },
        rssi: -60,
      );
      for (var r = 0; r < 6; r++) {
        count = 0;
        final sw = clock();
        await scan.start(adapter, filter, ScanOptions.defaults);
        for (var i = 0; i < events; i++) {
          device.rssi = i % 100 < rate ? -40 : -80;
          if (i == 0) {
            scan.deviceAdded(device);
          } else {
            device.properties.add(const ['RSSI']);
          }
        }
        await Future<void>.delayed(Duration.zero);
        await scan.stop(adapter);

        if (count != events * rate ~/ 100) {
          throw StateError('unexpected result count: $count');
        }
        if (r > 0) times.add(clock() - sw);
      }
      print(
        'filters=$size hit=$rate% getter calls=${device.reads ~/ 6} cpu_us=${times..sort()}',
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

class _Object implements BlueZObject {
  late DBusValue data;
  @override
  DBusValue? getCachedProperty(String interface, String name) =>
      name == 'ManufacturerData' ? data : null;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Device extends BlueZDevice {
  _Device() : this._(_Object());
  _Device._(this.o) : super(_Client(), o);
  final _Object o;
  set data(DBusValue v) => o.data = v;
  @override
  Map<BlueZManufacturerId, List<int>> get manufacturerData {
    reads++;
    return super.manufacturerData;
  }

  int reads = 0;

  final properties = StreamController<List<String>>.broadcast(sync: true);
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
  List<BlueZUUID> get uuids => const [];
  @override
  Map<BlueZUUID, List<int>> get serviceData => {};
}

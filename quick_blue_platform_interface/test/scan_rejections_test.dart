import 'dart:typed_data';

import 'package:quick_blue_platform_interface/models.dart';
import 'package:quick_blue_platform_interface/src/scan_lifecycle.dart';
import 'package:test/test.dart';

class _Result extends BlueScanResult {
  _Result(int rssi, int prefix)
    : super(
        name: '',
        deviceId: 'device',
        rssi: rssi,
        serviceData: {
          '180a': Uint8List.fromList([prefix]),
        },
      );

  int reads = 0;

  @override
  Map<String, Uint8List> get serviceData {
    reads++;
    return super.serviceData;
  }
}

void main() {
  for (final duplicates in [false, true, null]) {
    test(
      'only accepted IDs suppress later payload checks ($duplicates)',
      () async {
        final weak = _Result(-61, 1);
        final mismatch = _Result(-59, 2);
        final match = _Result(-60, 1);
        final repeat = _Result(-50, 1);
        final coordinator = ScanLifecycleCoordinator(
          startScan: ({required scanFilter, required scanOptions}) async {},
          stopScan: () async {},
          scanResultStream: () =>
              Stream.fromIterable([weak, mismatch, match, repeat]),
        );
        for (var pass = 1; pass <= 2; pass++) {
          final results = await coordinator
              .results(
                scanFilter: ScanFilter(
                  rssi: -60,
                  serviceData: {
                    '180a': Uint8List.fromList([1]),
                  },
                ),
                scanOptions: ScanOptions(allowDuplicates: duplicates),
              )
              .toList();
          expect(results, [match, if (duplicates != false) repeat]);
          expect(weak.reads, 0);
          expect(mismatch.reads, pass);
          expect(match.reads, pass);
          expect(repeat.reads, duplicates == false ? 0 : pass);
        }
      },
    );
  }
}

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
  test('matching reads custom result getters and respects mutable filters', () {
    final result = _Result(-40, 1);
    final filter = <String, Uint8List>{};
    expect(BlueScanResult.matchesServiceData(result, filter), isTrue);
    filter['180a'] = Uint8List.fromList([2]);
    expect(BlueScanResult.matchesServiceData(result, filter), isFalse);
    filter['180a']![0] = 1;
    expect(BlueScanResult.matchesServiceData(result, filter), isTrue);
    expect(result.reads, 3);
  });

  test(
    'managed filtering preserves result ownership across repeated scans',
    () async {
      final bytes = Uint8List.fromList([1, 2]);
      final result = BlueScanResult(
        deviceId: 'peer',
        name: '',
        rssi: -50,
        serviceData: {'180a': bytes, '180b': Uint8List(0)},
      );
      final decoded = BlueScanResult.fromMap(result.toMap());
      final coordinator = ScanLifecycleCoordinator(
        startScan: ({required scanFilter, required scanOptions}) async {},
        stopScan: () async {},
        scanResultStream: () => Stream.fromIterable([result, decoded]),
      );
      final filter = ScanFilter(
        serviceData: {
          '180f': Uint8List(0),
          '0000180A': Uint8List.fromList([1]),
        },
      );
      bytes[0] = 9;
      for (var pass = 0; pass < 2; pass++) {
        final events = await coordinator.results(scanFilter: filter).toList();
        expect(events, [same(result), same(decoded)]);
        for (final event in events) {
          event.serviceData['180a']![0] = 7;
          expect(event.serviceData['180a'], [1, 2]);
        }
      }
    },
  );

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

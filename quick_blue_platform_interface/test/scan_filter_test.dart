import 'dart:async';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';
import 'package:quick_blue_platform_interface/src/scan_lifecycle.dart';

void main() {
  test('retire the filter after a delayed scan loses its source', () async {
    final start = Completer<void>();
    var stops = 0;
    final source = StreamController<BlueScanResult>.broadcast();
    addTearDown(source.close);
    final coordinator = ScanLifecycleCoordinator(
      startScan: ({required scanFilter, required scanOptions}) => start.future,
      stopScan: () async {
        stops++;
      },
      scanResultStream: () => source.stream,
    );
    Stream<BlueScanResult> scan(String uuid) => coordinator.results(
      scanFilter: ScanFilter(serviceData: {uuid: Uint8List(0)}),
    );
    BlueScanResult result(String uuid) => BlueScanResult(
      name: '',
      deviceId: uuid,
      rssi: -40,
      serviceData: {uuid: Uint8List(0)},
    );

    final failed = expectLater(scan('180a').first, throwsStateError);
    await pumpEventQueue();
    expect(source.hasListener, isFalse);
    start.complete();
    await pumpEventQueue();
    source.addError(StateError('source unavailable'));
    await failed;
    expect(stops, 1);
    final next = scan('180f').first;
    await pumpEventQueue();
    source
      ..add(result('180a'))
      ..add(result('180f'));
    expect((await next).deviceId, '180f');
    expect(stops, 2);
  });

  test(
    'filter snapshots preserve aliases, exact keys and prefix semantics',
    () {
      // The bare string is exact-only. With an extra pair of braces
      // it instead normalizes to the same 32-character string.
      const malformed = '{123456789012345678901234567890}';
      final aliases = {
        malformed: Uint8List(0),
        '180a': Uint8List.fromList([1, 2]),
        '0000180A': Uint8List.fromList([3]),
        '180f': Uint8List(0),
        'invalid': Uint8List(0),
      };
      for (final data in [
        null,
        <String, Uint8List>{},
        {
          '180a': Uint8List.fromList([1, 2]),
        },
        {malformed: Uint8List(0)},
        aliases,
      ]) {
        final snapshot = ScanFilter(serviceData: data).serviceData;
        for (final uuid in [
          '180a',
          '{0000180A-0000-1000-8000-00805F9B34FB}',
          '180F',
          'invalid',
          'INVALID',
          malformed,
          '{$malformed}',
        ]) {
          for (final bytes in <List<int>>[
            [],
            [1],
            [1, 2, 3],
            [3],
            [9],
          ]) {
            final advertised = {
              'ffff': Uint8List(0),
              uuid: Uint8List.fromList(bytes),
            };
            expect(
              matchesServiceDataFilter(snapshot, advertised),
              matchesServiceDataFilter(data, advertised),
              reason: '$uuid $bytes',
            );
          }
        }
      }
    },
  );

  test('index retains prefix bytes only within its own fixed-key snapshot', () {
    final original = <String, Uint8List>{
      '180a': Uint8List.fromList([1]),
      '180f': Uint8List.fromList([2]),
    };
    final filter = ScanFilter(serviceData: original);
    final snapshot = filter.serviceData!;
    final advertised = {
      '180a': Uint8List.fromList([1]),
    };
    expect(matchesServiceDataFilter(snapshot, advertised), isTrue);

    expect(
      () => snapshot.update('180a', (_) => Uint8List(0)),
      throwsUnsupportedError,
    );
    expect(() => snapshot.remove('180a'), throwsUnsupportedError);
    expect(
      () => snapshot.cast<String, Uint8List>().clear(),
      throwsUnsupportedError,
    );
    snapshot.entries.first.value[0] = 3;
    expect(matchesServiceDataFilter(snapshot, advertised), isFalse);
    expect(matchesServiceDataFilter(filter.serviceData, advertised), isTrue);

    expect(matchesServiceDataFilter(original, advertised), isTrue);
    original.remove('180a');
    expect(matchesServiceDataFilter(original, advertised), isFalse);
  });

  group('matchesServiceDataFilter', () {
    test('accepts all advertisements when no filter is configured', () {
      expect(
        matchesServiceDataFilter(null, const <String, Uint8List>{}),
        isTrue,
      );
    });

    test('matches UUIDs and payload prefixes', () {
      expect(
        matchesServiceDataFilter(
          <String, Uint8List>{
            '180a': Uint8List.fromList(<int>[1, 2]),
          },
          <String, Uint8List>{
            '0000180a-0000-1000-8000-00805f9b34fb': Uint8List.fromList(<int>[
              1,
              2,
              3,
            ]),
          },
        ),
        isTrue,
      );
    });

    test('matches any configured entry', () {
      expect(
        matchesServiceDataFilter(
          <String, Uint8List>{
            '180a': Uint8List.fromList(<int>[1]),
            '180f': Uint8List.fromList(<int>[2]),
          },
          <String, Uint8List>{
            '180f': Uint8List.fromList(<int>[2, 3]),
          },
        ),
        isTrue,
      );
    });

    test('uses an empty prefix to match any payload for a UUID', () {
      expect(
        matchesServiceDataFilter(
          <String, Uint8List>{'180a': Uint8List(0)},
          <String, Uint8List>{
            '{0000180A-0000-1000-8000-00805F9B34FB}': Uint8List.fromList(<int>[
              9,
              8,
            ]),
          },
        ),
        isTrue,
      );
    });

    test('rejects missing UUIDs and mismatched prefixes', () {
      final advertised = <String, Uint8List>{
        '180a': Uint8List.fromList(<int>[1, 2]),
      };

      expect(
        matchesServiceDataFilter(<String, Uint8List>{
          '180f': Uint8List(0),
        }, advertised),
        isFalse,
      );
      expect(
        matchesServiceDataFilter(<String, Uint8List>{
          '180a': Uint8List.fromList(<int>[1, 3]),
        }, advertised),
        isFalse,
      );
    });
  });
}

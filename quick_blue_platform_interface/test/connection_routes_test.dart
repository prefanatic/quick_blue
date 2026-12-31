import 'dart:async';

import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';
import 'package:test/test.dart';

import 'test_support/fake_quick_blue_platform.dart';

void main() {
  test('unrelated state events enqueue no pending connection work', () async {
    final platform = FakeQuickBluePlatform(connectsImmediately: false);
    addTearDown(platform.dispose);
    final ids = List.generate(64, (i) => 'device-$i');
    final pending = Future.wait(ids.map(platform.connectDevice));
    await Future<void>.delayed(Duration.zero);
    var queued = 0;
    runZoned(
      () => platform.handleConnectionStateChanged(
        'other',
        BlueConnectionState.connected,
        BleStatus.success,
      ),
      zoneSpecification: ZoneSpecification(
        scheduleMicrotask: (self, parent, zone, callback) {
          queued++;
          parent.scheduleMicrotask(zone, callback);
        },
      ),
    );
    for (final id in ids.reversed) {
      platform.handleConnectionStateChanged(
        id,
        BlueConnectionState.connected,
        BleStatus.success,
      );
    }
    await pending;
    expect(queued, 0);
  });

  test('one slow connection survives another device dropping', () async {
    final platform = FakeQuickBluePlatform(connectsImmediately: false);
    addTearDown(platform.dispose);
    final seen = <String>[];
    final subscription = platform.connectionStateStream.listen(
      (e) => seen.add(e.deviceId),
    );
    addTearDown(subscription.cancel);
    final pending = platform.connectDevice('slow');
    final failure = expectLater(
      platform.connectDevice('lost'),
      throwsA(isA<QuickBlueException>()),
    );
    platform.handleConnectionStateChanged(
      'lost',
      BlueConnectionState.disconnected,
      BleStatus.failure,
    );
    await failure;
    await Future<void>.delayed(const Duration(milliseconds: 15));
    platform.handleConnectionStateChanged(
      'slow',
      BlueConnectionState.connected,
      BleStatus.success,
    );
    await pending;
    await Future<void>.delayed(Duration.zero);
    expect(seen, ['lost', 'slow']);
  });

  test('custom connection streams still filter by device and detach', () async {
    final platform = _CustomPlatform();
    addTearDown(platform.dispose);
    addTearDown(platform.source.close);
    final pending = platform.connectDevice('target');
    expect(platform.source.hasListener, isTrue);
    platform.source.add(
      BluetoothConnectionStateChange(
        deviceId: 'other',
        state: BlueConnectionState.disconnected,
        status: BleStatus.failure,
      ),
    );
    platform.handleConnectionStateChanged(
      'target',
      BlueConnectionState.disconnected,
      BleStatus.failure,
    );
    await Future<void>.delayed(Duration.zero);
    platform.source.add(
      BluetoothConnectionStateChange(
        deviceId: 'target',
        state: BlueConnectionState.connected,
        status: BleStatus.success,
      ),
    );
    await pending;
    expect(platform.source.hasListener, isFalse);
  });
}

class _CustomPlatform extends FakeQuickBluePlatform {
  _CustomPlatform() : super(connectsImmediately: false);
  final source = StreamController<BluetoothConnectionStateChange>.broadcast();

  @override
  Stream<BluetoothConnectionStateChange> get connectionStateStream =>
      source.stream;
}

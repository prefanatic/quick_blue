import 'dart:async';

import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';
import 'package:test/test.dart';

import 'test_support/fake_quick_blue_platform.dart';

void main() {
  group('connection', () {
    checkDeviceRoutes<BluetoothConnectionStateChange>(
      (device) => device.connectionStateStream,
      (platform) => platform.connectionStateStream,
      (platform, id) => platform.handleConnectionStateChanged(
        id,
        BlueConnectionState.connected,
        BleStatus.success,
      ),
    );
  });

  group('discovery', () {
    checkDeviceRoutes<BluetoothService>(
      (device) => device.serviceDiscoveryStream,
      (platform) => platform.serviceDiscoveryStream,
      (platform, id) => platform.onServiceDiscovered!(id, '180f', ['2a19']),
    );
  });

  test('platform overrides retain filtering, errors and completion', () async {
    final platform = _CustomPlatform();
    addTearDown(platform.dispose);
    final device = platform.device('a');
    final error = StateError('dropped');
    final state = BluetoothConnectionStateChange(
      deviceId: 'a',
      state: BlueConnectionState.disconnected,
      status: BleStatus.failure,
    );
    final service = BluetoothService(
      deviceId: 'a',
      uuid: '180f',
      characteristics: ['2a19'],
    );
    final states = expectLater(
      device.connectionStateStream,
      emitsInOrder([state, emitsError(same(error)), emitsDone]),
    );
    final services = expectLater(
      device.serviceDiscoveryStream,
      emitsInOrder([service, emitsError(same(error)), emitsDone]),
    );
    platform.states
      ..add(
        BluetoothConnectionStateChange(
          deviceId: 'b',
          state: BlueConnectionState.connected,
          status: BleStatus.success,
        ),
      )
      ..add(state)
      ..addError(error);
    platform.services
      ..add(BluetoothService(deviceId: 'b', uuid: '180f', characteristics: []))
      ..add(service)
      ..addError(error);
    await platform.states.close();
    await platform.services.close();
    await states;
    await services;
  });
}

void checkDeviceRoutes<T>(
  Stream<T> Function(BluetoothDevice) local,
  Stream<T> Function(QuickBluePlatform) global,
  void Function(QuickBluePlatform, String) emit,
) {
  test('unrelated devices queue no work', () async {
    final platform = FakeQuickBluePlatform();
    addTearDown(platform.dispose);
    final listener = local(
      platform.device('a'),
    ).listen((_) => fail('wrong ID'));
    var queued = 0;
    runZoned(
      () => emit(platform, 'b'),
      zoneSpecification: ZoneSpecification(
        scheduleMicrotask: (self, parent, zone, callback) {
          queued++;
          parent.scheduleMicrotask(zone, callback);
        },
      ),
    );
    await listener.cancel();
    expect(queued, 0);
  });

  test('paused and retained streams survive link loss independently', () async {
    final platform = FakeQuickBluePlatform();
    addTearDown(platform.dispose);
    final device = platform.device('a');
    final retained = local(device);
    expect(retained.isBroadcast, isTrue);
    await retained.listen(null).cancel();
    final all = <T>[];
    final slow = <T>[];
    final fast = <T>[];
    final globalListener = global(platform).listen(all.add);
    final fresh = local(device).listen(fast.add);
    final paused = retained.listen(slow.add)..pause();
    emit(platform, 'a');
    emit(platform, 'b');
    platform.handleConnectionStateChanged(
      'a',
      BlueConnectionState.disconnected,
      BleStatus.failure,
    );
    expect(all, isEmpty);
    await Future<void>.delayed(Duration.zero);
    expect(slow, isEmpty);
    expect(fast.first, same(all.first));
    await fresh.cancel();
    emit(platform, 'a');
    paused.resume();
    await Future<void>.delayed(Duration.zero);
    expect(slow, [...fast, same(all.last)]);
    expect(all.length, slow.length + 1);
    await paused.cancel();
    await globalListener.cancel();
  });
}

class _CustomPlatform extends FakeQuickBluePlatform {
  final states = StreamController<BluetoothConnectionStateChange>();
  final services = StreamController<BluetoothService>();

  @override
  Stream<BluetoothConnectionStateChange> get connectionStateStream =>
      states.stream;

  @override
  Stream<BluetoothService> get serviceDiscoveryStream => services.stream;
}

import 'dart:async';

import 'package:bluez/bluez.dart';
import 'package:bluez/src/bluez_object.dart';
import 'package:dbus/dbus.dart';
import 'package:quick_blue_linux/quick_blue_linux.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';
import 'package:test/test.dart';

import 'adapter_lease_test.dart' as lease;
import 'adapter_selection_test.dart';
import 'reattach_transition_test.dart' show ReattachBus;

const local = '02:00:00:00:00:01';
const remote = '02:00:00:00:00:02';

class _PowerAdapter extends Adapter {
  _PowerAdapter() : super(local);
  final changes = StreamController<List<String>>.broadcast();
  @override
  Stream<List<String>> get propertiesChanged => changes.stream;
}

class _PowerClient extends Client {
  _PowerClient(super.adapters);
  final added = StreamController<BlueZAdapter>.broadcast();
  final lost = StreamController<BlueZAdapter>.broadcast();
  @override
  Stream<BlueZAdapter> get adapterAdded => added.stream;
  @override
  Stream<BlueZAdapter> get adapterRemoved => lost.stream;
}

class _DeviceClient extends Client {
  _DeviceClient(super.adapters);
  @override
  final devices = <BlueZDevice>[];
}

class _NoIo implements DBusClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Wrapper extends BlueZDevice {
  _Wrapper(super.client, super.object, this.adapter);
  @override
  final BlueZAdapter adapter;
  int disconnects = 0;
  @override
  Future<void> disconnect() async {
    disconnects++;
  }
}

void main() {
  test('close releases a reconnect that joined a spontaneous detach', () async {
    final adapter = Adapter(local);
    final device = lease.DisconnectEventDevice(adapter, remote);
    final client = Client([adapter])..deviceList = [device];
    final bus = lease.UnlockBus({}, ':1.1')..throwFailure = false;
    final platform = QuickBlueLinux.withClient(
      client,
      connectionLease: DbusConnectionLease.withBus(bus),
    );
    addTearDown(client.removed.close);
    addTearDown(device.events.close);
    await platform.connect(remote);
    bus.holdUnlock = true;
    device.connected = false;
    device.events.add(['Connected']);
    await bus.entered.future;
    final reconnect = platform.connect(remote);
    await pumpEventQueue();
    bus.proceed.complete();
    await reconnect;
    await platform.close();
    expect(device.disconnects, 1);
    expect(bus.owners, isEmpty);
  });

  test(
    'removing the cached adapter endpoint preserves the other lease',
    () async {
      final a = Adapter(local);
      final b = Adapter('02:00:00:00:00:03');
      final owned = Device(a, remote);
      final cached = Device(b, remote);
      final client = Client([a, b])..deviceList = [owned];
      final lease = Lease();
      final platform = QuickBlueLinux.withClient(
        client,
        connectionLease: lease,
      );
      addTearDown(client.removed.close);
      addTearDown(platform.close);
      await platform.connect(remote);
      client.deviceList.add(cached);
      await platform.connectedDevices();

      client.deviceList.remove(cached);
      client.removed.add(cached);
      await pumpEventQueue();
      expect(lease.detaches, isEmpty);
      client.deviceList.clear();
      client.removed.add(owned);
      await pumpEventQueue();
      expect(lease.detaches, ['$local/$remote']);
      expect(await platform.connectedDevices(), isEmpty);
      await expectLater(
        platform.connect(remote),
        throwsA(
          isA<QuickBlueException>().having(
            (e) => e.code,
            'code',
            QuickBlueErrorCode.notFound,
          ),
        ),
      );
      expect(lease.attaches, ['$local/$remote']);
    },
  );

  for (final failedUnlock in [false, true]) {
    test('removed device stays unavailable across held detach '
        '(failed unlock: $failedUnlock)', () async {
      final adapter = Adapter(local);
      final device = Device(adapter, remote);
      final client = Client([adapter])..deviceList = [device];
      final bus = lease.UnlockBus({}, ':1.1')..throwFailure = failedUnlock;
      final platform = QuickBlueLinux.withClient(
        client,
        connectionLease: DbusConnectionLease.withBus(bus),
      );
      addTearDown(client.removed.close);
      addTearDown(platform.close);
      await platform.connect(remote);
      bus.holdUnlock = true;
      client.deviceList.clear();
      client.removed.add(device);
      await bus.entered.future;
      final missing = throwsA(
        isA<QuickBlueException>().having(
          (e) => e.code,
          'code',
          QuickBlueErrorCode.notFound,
        ),
      );
      try {
        expect(await platform.connectedDevices(), isEmpty);
        await expectLater(platform.discoverServices(remote), missing);
        expect(await platform.connectedDevices(), isEmpty);

        // A second endpoint can come and go while the first lease unwinds.
        final transient = lease.DisconnectEventDevice(adapter, remote);
        addTearDown(transient.events.close);
        client.deviceList.add(transient);
        expect(await platform.connectedDevices(), hasLength(1));
        client.deviceList.clear();
        client.removed.add(transient);
        await pumpEventQueue();
        expect(await platform.connectedDevices(), isEmpty);
      } finally {
        bus.proceed.complete();
      }
      await pumpEventQueue();
      await expectLater(platform.discoverServices(remote), missing);
      await expectLater(platform.connect(remote), missing);
      expect(await platform.connectedDevices(), isEmpty);
      expect(bus.owners, isEmpty);

      final replacement = Device(adapter, remote)..connected = false;
      client.deviceList.add(replacement);
      await platform.connect(remote);
      expect(replacement.connects, 1);
      await platform.close();
      expect(replacement.disconnects, 1);
      expect(device.disconnects, 0);
      expect(bus.owners, isEmpty);
    }, timeout: const Timeout(Duration(seconds: 5)));
  }

  test('removal signals loss of an observed system connection', () async {
    final adapter = Adapter(local);
    final device = Device(adapter, remote)..connected = true;
    final client = Client([adapter])..deviceList = [device];
    final platform = QuickBlueLinux.withClient(
      client,
      connectionLease: Lease(),
    );
    addTearDown(client.removed.close);
    addTearDown(platform.close);
    final states = <BlueConnectionState>[];
    final sub = platform.connectionStateStream.listen(
      (e) => states.add(e.state),
    );
    addTearDown(sub.cancel);
    await platform.discoverServices(remote);
    client.removed.add(device);
    await pumpEventQueue();
    expect(states, contains(BlueConnectionState.disconnected));
    expect(device.disconnects, 0);
  });

  test('power follows a reinserted adapter with the same address', () async {
    final first = _PowerAdapter();
    final second = _PowerAdapter();
    final client = _PowerClient([first]);
    final platform = QuickBlueLinux.withClient(client, adapterAddress: local);
    final states = <BlueBluetoothState>[];
    final subscription = platform.bluetoothStateEvents.listen(states.add);
    addTearDown(() async {
      await subscription.cancel();
      await platform.close();
      await client.removed.close();
      await client.added.close();
      await client.lost.close();
      await first.changes.close();
      await second.changes.close();
    });
    await pumpEventQueue();
    client.adapters.clear();
    client.lost.add(first);
    await pumpEventQueue();
    client.adapters.add(second);
    client.added.add(second);
    await pumpEventQueue();
    second.powered = false;
    second.changes.add(['Powered']);
    await pumpEventQueue();
    expect(states, [
      BlueBluetoothState.poweredOn,
      BlueBluetoothState.unavailable,
      BlueBluetoothState.poweredOn,
      BlueBluetoothState.poweredOff,
    ]);
    expect(first.changes.hasListener, isFalse);
  });

  test('fresh removal wrapper releases the same native object only', () async {
    final adapter = Adapter(local);
    final client = _DeviceClient([adapter]);
    final lease = Lease();
    final platform = QuickBlueLinux.withClient(
      client,
      adapterAddress: local,
      connectionLease: lease,
    );
    addTearDown(client.removed.close);
    addTearDown(platform.close);
    BlueZObject endpoint() => BlueZObject(
      _NoIo(),
      DBusObjectPath('/org/bluez/hci0/dev_02_00_00_00_00_02'),
      {
        'org.bluez.Device1': {
          'Address': DBusString(remote),
          'Connected': DBusBoolean(true),
        },
      },
    );
    final device = endpoint();
    final original = _Wrapper(client, device, adapter);
    client.devices.add(original);
    final states = <BlueConnectionState>[];
    final sub = platform.connectionStateStream.listen(
      (event) => states.add(event.state),
    );
    addTearDown(sub.cancel);
    await platform.connect(remote);
    client.removed.add(_Wrapper(client, endpoint(), adapter));
    await pumpEventQueue();
    expect(lease.detaches, isEmpty);
    client.devices.clear();
    client.adapters.clear();
    // The adapter may already have vanished from BlueZ's object manager.
    client.removed.add(BlueZDevice(client, device));
    await pumpEventQueue();
    expect(lease.detaches, ['$local/$remote']);
    expect(await platform.connectedDevices(), isEmpty);
    expect(states, [
      BlueConnectionState.connected,
      BlueConnectionState.disconnected,
    ]);
    expect(original.disconnects, 0);
  });

  test(
    'disconnect retires held first registration without native connect',
    () async {
      final adapter = Adapter(local);
      final device = Device(adapter, remote)..connected = false;
      final client = Client([adapter])..deviceList = [device];
      final bus = ReattachBus({}, ':1.1')..holdAttach = true;
      final platform = QuickBlueLinux.withClient(
        client,
        connectionLease: DbusConnectionLease.withBus(bus),
      );
      addTearDown(client.removed.close);
      addTearDown(platform.close);
      final connecting = platform
          .connect(remote)
          .then<Object?>((_) => null, onError: (Object error) => error);
      await bus.attachEntered.future;
      final stopping = platform
          .disconnect(remote)
          .then<Object?>((_) => null, onError: (Object error) => error);
      await pumpEventQueue();
      bus.attachProceed.complete();
      expect(await stopping, isNull);
      expect(
        await connecting,
        isA<QuickBlueException>().having(
          (e) => e.code,
          'code',
          QuickBlueErrorCode.cancelled,
        ),
      );
      expect(device.connects, 0);
      expect(device.disconnects, 0);
      expect(bus.owners, isEmpty);
      await platform.connect(remote);
      expect(device.connects, 1);
      await platform.disconnect(remote);
      expect(bus.owners, isEmpty);
    },
    timeout: const Timeout(Duration(seconds: 5)),
  );

  for (final action in ['discovery', 'characteristic lookup']) {
    test(
      '$action acquires a lease before implicitly connecting and releases it on close',
      () async {
        final adapter = Adapter(local);
        final device = Device(adapter, remote)..connected = false;
        final client = Client([adapter])..deviceList = [device];
        final lease = Lease();
        final platform = QuickBlueLinux.withClient(
          client,
          connectionLease: lease,
        );
        addTearDown(client.removed.close);
        addTearDown(platform.close);
        if (action == 'discovery') {
          await platform.discoverServices(remote);
        } else {
          await expectLater(
            platform.readCharacteristicValue(remote, '180f', '2a19'),
            throwsA(
              isA<QuickBlueException>().having(
                (e) => e.code,
                'code',
                QuickBlueErrorCode.notFound,
              ),
            ),
          );
        }
        expect(device.connects, 1);
        await platform.close();
        expect(device.connected, isFalse);
        expect(device.disconnects, 1);
        expect(lease.attaches, ['$local/$remote']);
        expect(lease.detaches, lease.attaches);
      },
    );
  }
}

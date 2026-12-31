import 'dart:async';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../models.dart';
import 'bluetooth_uuid.dart';
import 'observability.dart';
import 'quick_blue_exception.dart';

@internal
class CharacteristicLifecycleCoordinator {
  CharacteristicLifecycleCoordinator({
    required this.setNotifiable,
    required this.setNotifiableWithSecurityRecovery,
  });

  final Future<void> Function(
    String deviceId,
    String service,
    String characteristic,
    BleInputProperty bleInputProperty,
  )
  setNotifiable;
  final Future<void> Function(
    String deviceId,
    String service,
    String characteristic,
    BleInputProperty bleInputProperty,
    void Function()? beforeSubmission,
  )
  setNotifiableWithSecurityRecovery;

  final _values = DeviceValueStream._(
    StreamController<BluetoothCharacteristicValue>.broadcast(),
  );
  // Retained streams can become active alongside a newer getter's controller.
  // Track each controller so neither re-listening nor cancellation evicts peers.
  // Legacy callbacks omit the service. Group matching services in insertion
  // order so they can be dispatched without visiting unrelated routes.
  final _valueStreams =
      <(String, String), Map<String, Set<StreamController<Uint8List>>>>{};

  @visibleForTesting
  int get activeValueKeyCount => _valueStreams.values.fold<int>(
    0,
    (count, services) => count + services.length,
  );

  final _activeNotifications = <_CharacteristicValueKey, _ActiveNotification>{};
  final _notificationLifecycles = <_CharacteristicValueKey, Future<void>>{};

  final _disconnectHandlers = <String, Set<Future<void> Function()>>{};

  void handleDisconnected(String deviceId) {
    // Every notification listener registers before setup and remains registered
    // through release. Without one, this device has no claims or queues to drop.
    final handlers = _disconnectHandlers.remove(deviceId);
    if (handlers == null) return;

    // Native teardown already released these claims. Old setup and cancellation
    // callbacks must never acquire or disable a replacement connection's claim.
    _activeNotifications.removeWhere((key, _) => key.deviceId == deviceId);
    _notificationLifecycles.removeWhere((key, _) => key.deviceId == deviceId);
    for (final retire in handlers) {
      retire().catchError(Zone.current.handleUncaughtError);
    }
  }

  Stream<BluetoothCharacteristicValue> get valueStream => _values;

  Stream<Uint8List> valueStreamFor(
    String deviceId,
    String service,
    String characteristic,
  ) {
    final route = (deviceId, bluetoothUuidKey(characteristic));
    final serviceKey = bluetoothUuidKey(service);
    final existing = _valueStreams[route]?[serviceKey];
    if (existing != null) {
      return existing.first.stream;
    }

    late StreamController<Uint8List> controller;
    controller = StreamController<Uint8List>.broadcast(
      onListen: () {
        final services = _valueStreams[route] ??= {};
        (services[serviceKey] ??= {}).add(controller);
      },
      onCancel: () {
        if (controller.hasListener) return;
        final services = _valueStreams[route];
        if (services == null) return;
        final controllers = services[serviceKey];
        if (controllers == null) return;
        controllers.remove(controller);
        if (controllers.isEmpty) services.remove(serviceKey);
        if (services.isEmpty) _valueStreams.remove(route);
      },
    );
    return controller.stream;
  }

  Stream<Uint8List> notifications(
    String deviceId,
    String service,
    String characteristic, {
    BleInputProperty bleInputProperty = BleInputProperty.notification,
    void Function()? beforeSubmission,
  }) {
    late StreamSubscription<Uint8List> valueSubscription;
    late Future<void> setUpNotification;
    var valueSubscriptionCanceled = false;
    var acquired = false;
    var retired = false;
    final controller = StreamController<Uint8List>();

    Future<void> cancelValueSubscription() async {
      if (valueSubscriptionCanceled) {
        return;
      }
      valueSubscriptionCanceled = true;
      await valueSubscription.cancel();
    }

    Future<void> retire() async {
      retired = true;
      await cancelValueSubscription();
      await controller.close();
    }

    controller.onListen = () async {
      (_disconnectHandlers[deviceId] ??= {}).add(retire);
      valueSubscription = valueStreamFor(deviceId, service, characteristic)
          .listen(
            controller.add,
            onError: controller.addError,
            onDone: controller.close,
          );
      valueSubscription.pause();
      setUpNotification = () async {
        try {
          await _acquire(
            deviceId,
            service,
            characteristic,
            bleInputProperty,
            beforeSubmission,
            () => retired,
          );
          if (retired) return;
          acquired = true;
          valueSubscription.resume();
        } catch (error, stackTrace) {
          if (retired) return;
          controller.addError(error, stackTrace);
          await cancelValueSubscription();
        }
      }();
      await setUpNotification;
      if (!acquired && !retired) {
        // Closing invokes onCancel, which awaits setup. Close only after that
        // future settles, otherwise setup and automatic cancellation deadlock.
        await controller.close();
      }
    };

    controller.onCancel = () async {
      if (retired) return;
      try {
        await setUpNotification;
        await cancelValueSubscription();
        if (acquired && !retired) {
          await _release(deviceId, service, characteristic, () => retired);
        }
      } finally {
        final handlers = _disconnectHandlers[deviceId];
        handlers?.remove(retire);
        if (handlers != null && handlers.isEmpty) {
          _disconnectHandlers.remove(deviceId);
        }
      }
    };

    return controller.stream;
  }

  Future<void> _acquire(
    String deviceId,
    String service,
    String characteristic,
    BleInputProperty bleInputProperty,
    void Function()? beforeSubmission,
    bool Function() isRetired,
  ) {
    final key = _CharacteristicValueKey.fromParts(
      deviceId,
      service,
      characteristic,
    );
    return _queue(key, () async {
      if (isRetired()) return;
      final active = _activeNotifications[key];
      if (active != null) {
        beforeSubmission?.call();
        if (active.bleInputProperty != bleInputProperty) {
          throw QuickBlueException(
            code: QuickBlueErrorCode.invalidState,
            operation: 'notifications',
            deviceId: deviceId,
            serviceId: service,
            characteristicId: characteristic,
            message:
                'Cannot listen with ${bleInputProperty.value} while '
                '${active.bleInputProperty.value} is already active.',
          );
        }
        active.listenerCount++;
        return;
      }

      await setNotifiableWithSecurityRecovery(
        deviceId,
        service,
        characteristic,
        bleInputProperty,
        () {
          if (isRetired()) {
            throw QuickBlueException(
              code: QuickBlueErrorCode.cancelled,
              deviceId: deviceId,
              operation: 'notifications',
              message: 'The device disconnected during notification setup.',
            );
          }
          beforeSubmission?.call();
        },
      );
      if (isRetired()) return;
      _activeNotifications[key] = _ActiveNotification(bleInputProperty);
    });
  }

  Future<void> _release(
    String deviceId,
    String service,
    String characteristic,
    bool Function() isRetired,
  ) {
    final key = _CharacteristicValueKey.fromParts(
      deviceId,
      service,
      characteristic,
    );
    return _queue(key, () async {
      if (isRetired()) return;
      final active = _activeNotifications[key];
      if (active == null) {
        return;
      }
      active.listenerCount--;
      if (active.listenerCount != 0) {
        return;
      }

      _activeNotifications.remove(key);
      await setNotifiable(
        deviceId,
        service,
        characteristic,
        BleInputProperty.disabled,
      );
    });
  }

  Future<void> _queue(
    _CharacteristicValueKey key,
    Future<void> Function() action,
  ) {
    final previous = _notificationLifecycles[key] ?? Future<void>.value();
    final next = previous.then((_) => action());
    final recovered = next.catchError((Object _) {});
    _notificationLifecycles[key] = recovered;
    recovered.then((_) {
      if (identical(_notificationLifecycles[key], recovered)) {
        _notificationLifecycles.remove(key);
      }
    });
    return next;
  }

  void handleValueChanged(
    String deviceId,
    String serviceId,
    String characteristicId,
    Uint8List value,
  ) {
    QuickBlueInstrumentation.recordCharacteristicValue(
      deviceId: deviceId,
      serviceId: serviceId,
      characteristicId: characteristicId,
      valueSize: value.length,
    );
    final services = _valueStreams.isEmpty
        ? null
        : _valueStreams[(deviceId, bluetoothUuidKey(characteristicId))];
    if (services != null) {
      final controllers = services[bluetoothUuidKey(serviceId)];
      if (controllers != null) {
        for (final controller in controllers) {
          controller.add(value);
        }
      }
      if (serviceId.isEmpty) {
        // The exact empty-service route was already notified above.
        for (final entry in services.entries) {
          if (entry.key.isEmpty) continue;
          for (final controller in entry.value) {
            controller.add(value);
          }
        }
      }
    }

    _values._emit(deviceId, serviceId, characteristicId, value);
  }
}

class _CharacteristicValueKey {
  const _CharacteristicValueKey({
    required this.deviceId,
    required this.service,
    required this.characteristic,
  });

  factory _CharacteristicValueKey.fromParts(
    String deviceId,
    String service,
    String characteristic,
  ) {
    return _CharacteristicValueKey(
      deviceId: deviceId,
      service: bluetoothUuidKey(service),
      characteristic: bluetoothUuidKey(characteristic),
    );
  }

  final String deviceId;
  final String service;
  final String characteristic;

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is _CharacteristicValueKey &&
            other.deviceId == deviceId &&
            other.service == service &&
            other.characteristic == characteristic;
  }

  @override
  int get hashCode => Object.hash(deviceId, service, characteristic);
}

class _ActiveNotification {
  _ActiveNotification(this.bleInputProperty);

  final BleInputProperty bleInputProperty;
  var listenerCount = 1;
}

/// The default global stream can also route events by device. Custom platform
/// streams keep their own data, error and completion semantics.
@internal
class DeviceValueStream extends StreamView<BluetoothCharacteristicValue> {
  DeviceValueStream._(this._all) : super(_all.stream);

  final StreamController<BluetoothCharacteristicValue> _all;
  final _routes =
      <String, Set<StreamController<BluetoothCharacteristicValue>>>{};

  Stream<BluetoothCharacteristicValue> forDevice(String deviceId) {
    // A retained stream may be listened to again alongside a fresh getter.
    late final StreamController<BluetoothCharacteristicValue> controller;
    controller = StreamController<BluetoothCharacteristicValue>.broadcast(
      onListen: () => (_routes[deviceId] ??= {}).add(controller),
      onCancel: () {
        final routes = _routes[deviceId]!;
        routes.remove(controller);
        if (routes.isEmpty) _routes.remove(deviceId);
      },
    );
    return controller.stream;
  }

  void _emit(
    String deviceId,
    String serviceId,
    String characteristicId,
    Uint8List value,
  ) {
    final routes = _routes[deviceId];
    if (!_all.hasListener && routes == null) return;
    final event = BluetoothCharacteristicValue(
      deviceId: deviceId,
      serviceId: serviceId,
      characteristicId: characteristicId,
      value: value,
    );
    if (_all.hasListener) _all.add(event);
    if (routes != null) {
      for (final route in routes) {
        route.add(event);
      }
    }
  }
}

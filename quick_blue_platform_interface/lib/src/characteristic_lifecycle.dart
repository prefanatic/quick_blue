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
  final _valueStreams =
      <_CharacteristicValueKey, Set<StreamController<Uint8List>>>{};
  final _activeNotifications = <_CharacteristicValueKey, _ActiveNotification>{};
  final _notificationLifecycles = <_CharacteristicValueKey, Future<void>>{};

  Stream<BluetoothCharacteristicValue> get valueStream => _values;

  Stream<Uint8List> valueStreamFor(
    String deviceId,
    String service,
    String characteristic,
  ) {
    final key = _CharacteristicValueKey.fromParts(
      deviceId,
      service,
      characteristic,
    );
    final existing = _valueStreams[key];
    if (existing != null) {
      return existing.first.stream;
    }

    late StreamController<Uint8List> controller;
    controller = StreamController<Uint8List>.broadcast(
      onListen: () {
        (_valueStreams[key] ??= {}).add(controller);
      },
      onCancel: () {
        if (!controller.hasListener) {
          final controllers = _valueStreams[key];
          controllers?.remove(controller);
          if (controllers != null && controllers.isEmpty) {
            _valueStreams.remove(key);
          }
        }
      },
    );
    _valueStreams[key] = {controller};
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
    final controller = StreamController<Uint8List>();

    Future<void> cancelValueSubscription() async {
      if (valueSubscriptionCanceled) {
        return;
      }
      valueSubscriptionCanceled = true;
      await valueSubscription.cancel();
    }

    controller.onListen = () async {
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
          );
          acquired = true;
          valueSubscription.resume();
        } catch (error, stackTrace) {
          controller.addError(error, stackTrace);
          await cancelValueSubscription();
        }
      }();
      await setUpNotification;
      if (!acquired) {
        // Closing invokes onCancel, which awaits setup. Close only after that
        // future settles, otherwise setup and automatic cancellation deadlock.
        await controller.close();
      }
    };

    controller.onCancel = () async {
      await setUpNotification;
      await cancelValueSubscription();
      if (acquired) {
        await _release(deviceId, service, characteristic);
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
  ) {
    final key = _CharacteristicValueKey.fromParts(
      deviceId,
      service,
      characteristic,
    );
    return _queue(key, () async {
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
        beforeSubmission,
      );
      _activeNotifications[key] = _ActiveNotification(bleInputProperty);
    });
  }

  Future<void> _release(
    String deviceId,
    String service,
    String characteristic,
  ) {
    final key = _CharacteristicValueKey.fromParts(
      deviceId,
      service,
      characteristic,
    );
    return _queue(key, () async {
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
    final controllers =
        _valueStreams[_CharacteristicValueKey.fromParts(
          deviceId,
          serviceId,
          characteristicId,
        )];
    if (controllers != null) {
      for (final controller in controllers) {
        controller.add(value);
      }
    }
    if (serviceId.isEmpty) {
      _dispatchLegacyValue(deviceId, characteristicId, value);
    }

    _values._emit(deviceId, serviceId, characteristicId, value);
  }

  void _dispatchLegacyValue(
    String deviceId,
    String characteristicId,
    Uint8List value,
  ) {
    final characteristic = bluetoothUuidKey(characteristicId);
    for (final entry in _valueStreams.entries) {
      final key = entry.key;
      if (key.service.isNotEmpty &&
          key.deviceId == deviceId &&
          key.characteristic == characteristic) {
        for (final controller in entry.value) {
          controller.add(value);
        }
      }
    }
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

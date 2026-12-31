import 'package:meta/meta.dart';

import '../models.dart';
import 'bluetooth_characteristic.dart';
import 'bluetooth_device.dart';
import 'bluetooth_uuid.dart';
import 'quick_blue_exception.dart';

/// A discovered GATT view for one Bluetooth LE device.
///
/// This is a snapshot of the services returned by [BluetoothDevice.discoverGatt].
class BluetoothGatt {
  @internal
  BluetoothGatt.internal({
    required BluetoothDevice device,
    required List<BluetoothService> services,
    bool Function()? isValid,
  }) : _device = device,
       _isValid = isValid ?? _validSnapshot,
       services = List<BluetoothService>.unmodifiable(services);

  final BluetoothDevice _device;
  final bool Function() _isValid;

  /// Whether this snapshot still represents the device's current GATT
  /// database.
  ///
  /// The snapshot becomes invalid when the platform reports a service change.
  bool get isValid => _isValid();

  /// The discovered services.
  ///
  /// The list is immutable.
  final List<BluetoothService> services;

  /// The platform-specific device identifier.
  String get deviceId => _device.deviceId;

  /// Resolves a characteristic and returns a handle for it.
  ///
  /// Pass [service] when the characteristic UUID appears under multiple
  /// services. Throws [QuickBlueException] when the characteristic is missing
  /// or ambiguous.
  BluetoothCharacteristic characteristic(
    String characteristic, {
    String? service,
  }) {
    final resolved = _resolveCharacteristic(characteristic, service: service);
    return _device.characteristic(
      resolved.service.uuid,
      resolved.characteristic.uuid,
    );
  }

  /// Resolves a characteristic bound to this snapshot's validity.
  ///
  /// New read, write and notification submissions fail with `invalidState`
  /// after a service-database change. Already-submitted IO is not rolled back.
  /// Rediscover and resolve a fresh bound handle, or use [characteristic] for
  /// the existing ID-only behavior.
  BluetoothCharacteristic boundCharacteristic(
    String characteristic, {
    String? service,
  }) {
    final resolved = _resolveCharacteristic(characteristic, service: service);
    return _device.snapshotBoundCharacteristic(
      resolved.service.uuid,
      resolved.characteristic.uuid,
      _isValid,
    );
  }

  /// Resolves metadata for a discovered characteristic.
  ///
  /// Pass [service] when the characteristic UUID appears under multiple
  /// services. Throws [QuickBlueException] when the characteristic is missing
  /// or ambiguous.
  BluetoothCharacteristicInfo characteristicInfo(
    String characteristic, {
    String? service,
  }) {
    return _resolveCharacteristic(
      characteristic,
      service: service,
    ).characteristic;
  }

  /// Returns whether [characteristic] exists in the discovered GATT view.
  ///
  /// Pass [service] to restrict the lookup to a single service. An ambiguous
  /// characteristic still returns `true`. Providing a service UUID resolves
  /// ambiguity only when that service contains one matching characteristic.
  bool hasCharacteristic(String characteristic, {String? service}) {
    try {
      _resolveCharacteristic(characteristic, service: service);
      return true;
    } on QuickBlueException catch (error) {
      if (error.code == QuickBlueErrorCode.notFound) {
        return false;
      }
      if (error.code == QuickBlueErrorCode.ambiguous) {
        return true;
      }
      rethrow;
    }
  }

  // Store only integer fingerprints, never normalized strings or result lists.
  // The immutable snapshot keeps these positions aligned with discovery order.
  late final _serviceHashes = [
    for (final group in services) _uuidHash(group.uuid),
  ];
  late final _characteristicHashes = List<List<int>?>.filled(
    services.length,
    null,
  );

  bool _searched = false;

  List<_BluetoothGattCharacteristic> _findMatches(
    String characteristic,
    String? service,
  ) {
    // Keep a one-shot lookup allocation-light, especially for large snapshots.
    if (!_searched) {
      _searched = true;
      return [
        for (final group in services)
          if (service == null || matchesBluetoothUuid(group.uuid, service))
            for (final info in group.characteristicDetails)
              if (matchesBluetoothUuid(info.uuid, characteristic))
                _BluetoothGattCharacteristic(
                  service: group,
                  characteristic: info,
                ),
      ];
    }

    final matches = <_BluetoothGattCharacteristic>[];
    final serviceHash = service == null ? null : _uuidHash(service);
    final characteristicHash = _uuidHash(characteristic);
    for (var i = 0; i < services.length; i++) {
      final group = services[i];
      if (service != null &&
          (_serviceHashes[i] != serviceHash ||
              !matchesBluetoothUuid(group.uuid, service))) {
        continue;
      }

      final details = group.characteristicDetails;
      final hashes = _characteristicHashes[i] ??= [
        for (final info in details) _uuidHash(info.uuid),
      ];
      for (var j = 0; j < hashes.length; j++) {
        // A hash hit is only a candidate, including for malformed identifiers.
        if (hashes[j] == characteristicHash &&
            matchesBluetoothUuid(details[j].uuid, characteristic)) {
          matches.add(
            _BluetoothGattCharacteristic(
              service: group,
              characteristic: details[j],
            ),
          );
        }
      }
    }
    return matches;
  }

  _BluetoothGattCharacteristic _resolveCharacteristic(
    String characteristic, {
    String? service,
  }) {
    if (!isValid) {
      throw QuickBlueException(
        code: QuickBlueErrorCode.invalidState,
        operation: 'resolveCharacteristic',
        deviceId: deviceId,
        serviceId: service,
        characteristicId: characteristic,
        message:
            'The discovered GATT snapshot for Bluetooth device $deviceId is '
            'invalid because its service database changed. Rediscover services '
            'before resolving characteristics.',
      );
    }
    final matches = _findMatches(characteristic, service);

    if (matches.isEmpty) {
      final serviceContext = service == null ? '' : ' under service $service';
      throw QuickBlueException(
        code: QuickBlueErrorCode.notFound,
        operation: 'resolveCharacteristic',
        deviceId: deviceId,
        serviceId: service,
        characteristicId: characteristic,
        message:
            'Characteristic $characteristic not found$serviceContext on '
            'Bluetooth device $deviceId.',
      );
    }
    if (matches.length > 1) {
      final services = matches
          .map((match) => match.service.uuid)
          .toSet()
          .join(', ');
      final sameService = matches.every(
        (match) => matchesBluetoothUuid(
          match.service.uuid,
          matches.first.service.uuid,
        ),
      );
      throw QuickBlueException(
        code: QuickBlueErrorCode.ambiguous,
        serviceId: service,
        operation: 'resolveCharacteristic',
        deviceId: deviceId,
        characteristicId: characteristic,
        details: services,
        message: sameService
            ? 'Characteristic $characteristic occurs more than once under '
                  'service UUID ${matches.first.service.uuid} on Bluetooth device '
                  '$deviceId. UUIDs alone cannot distinguish these instances.'
            : 'Characteristic $characteristic was found under multiple services '
                  'on Bluetooth device $deviceId: $services. Specify a service UUID.',
      );
    }

    return matches.single;
  }
}

bool _validSnapshot() => true;

class _BluetoothGattCharacteristic {
  _BluetoothGattCharacteristic({
    required this.service,
    required this.characteristic,
  });

  final BluetoothService service;
  final BluetoothCharacteristicInfo characteristic;
}

int _uuidHash(String uuid) => (canonicalBluetoothUuid(uuid) ?? uuid).hashCode;

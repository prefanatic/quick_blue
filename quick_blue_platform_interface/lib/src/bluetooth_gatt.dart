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
  /// characteristic still returns `true` because the characteristic exists, but
  /// [characteristic] or [characteristicInfo] will require a service UUID to
  /// resolve it uniquely.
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

  // Build only the requested scope. A lookup under one service should not
  // normalize characteristics belonging to every other service.
  _CharacteristicIndex? _allCharacteristics;
  Map<_UuidKey, _CharacteristicIndex>? _servicesByUuid;

  Map<_UuidKey, _CharacteristicIndex> _indexServices() {
    final groups = <_UuidKey, List<BluetoothService>>{};
    for (final service in services) {
      (groups[_uuidKey(service.uuid)] ??= []).add(service);
    }
    return groups.map(
      (key, group) => MapEntry(key, _CharacteristicIndex(group)),
    );
  }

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

    final key = _uuidKey(characteristic);
    if (service == null) {
      // Once we have a complete index, service-specific indexes are redundant.
      _servicesByUuid = null;
      final index = _allCharacteristics ??= _CharacteristicIndex(services);
      return index.byUuid[key] ?? const [];
    }
    final all = _allCharacteristics;
    if (all != null) {
      final matches = all.byUuid[key];
      if (matches == null) return const [];
      return [
        for (final match in matches)
          if (matchesBluetoothUuid(match.service.uuid, service)) match,
      ];
    }
    final groups = _servicesByUuid ??= _indexServices();
    return groups[_uuidKey(service)]?.byUuid[key] ?? const [];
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
      throw QuickBlueException(
        code: QuickBlueErrorCode.ambiguous,
        operation: 'resolveCharacteristic',
        deviceId: deviceId,
        characteristicId: characteristic,
        details: services,
        message:
            'Characteristic $characteristic was found under multiple services '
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

// Keep keys local to this snapshot. Unknown identifiers match verbatim.
typedef _UuidKey = (bool, String);

_UuidKey _uuidKey(String uuid) {
  final canonical = canonicalBluetoothUuid(uuid);
  return (canonical != null, canonical ?? uuid);
}

class _CharacteristicIndex {
  _CharacteristicIndex(this.services);

  final List<BluetoothService> services;
  late final byUuid = _build();

  Map<_UuidKey, List<_BluetoothGattCharacteristic>> _build() {
    final matches = <_UuidKey, List<_BluetoothGattCharacteristic>>{};
    for (final service in services) {
      for (final characteristic in service.characteristicDetails) {
        (matches[_uuidKey(characteristic.uuid)] ??= []).add(
          _BluetoothGattCharacteristic(
            service: service,
            characteristic: characteristic,
          ),
        );
      }
    }
    return matches;
  }
}

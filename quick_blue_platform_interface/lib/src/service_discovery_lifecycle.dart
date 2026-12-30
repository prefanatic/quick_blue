import 'dart:async';

import 'package:async/async.dart';
import 'package:meta/meta.dart';

import '../models.dart';
import 'quick_blue_exception.dart';
import 'cancellation_signal.dart';
import 'service_discovery_event.dart';

@internal
class ServiceDiscoveryLifecycleCoordinator {
  ServiceDiscoveryLifecycleCoordinator({required this.startDiscovery});

  final Future<void> Function(String deviceId) startDiscovery;

  final _serviceController = StreamController<BluetoothService>.broadcast();
  final _completeController = StreamController<String>.broadcast();
  final _eventController = StreamController<ServiceDiscoveryEvent>.broadcast();
  final _pendingDiscoveries = <String, _ServiceDiscoveryOperation>{};

  // A cancelled caller can finish before its host method returns. Its untagged
  // events must not enter the next discovery queue on this connection.
  final _starting = <String, Completer<void>>{};

  Stream<BluetoothService> get serviceStream => _serviceController.stream;

  Stream<String> get completeStream => _completeController.stream;

  void handleDiscovered(
    String deviceId,
    String serviceId,
    List<String> characteristicIds,
    List<BluetoothCharacteristicInfo>? characteristicDetails,
  ) {
    final service = BluetoothService(
      deviceId: deviceId,
      uuid: serviceId,
      characteristics: characteristicIds,
      characteristicDetails: characteristicDetails,
    );

    _eventController.add(ServiceDiscoveredEvent(deviceId, service));
    _serviceController.add(service);
  }

  void handleComplete(String deviceId) {
    _eventController.add(ServiceDiscoveryCompleteEvent(deviceId));
    _completeController.add(deviceId);
  }

  void handleDisconnected(String deviceId, {QuickBlueException? error}) {
    _starting.remove(deviceId);
    _cancelPending(
      deviceId,
      cause: error,
      message:
          'Service discovery for Bluetooth device $deviceId was cancelled '
          'because the device disconnected.',
    );
  }

  void handleGattServicesChanged(String deviceId) {
    _cancelPending(
      deviceId,
      message:
          'Service discovery for Bluetooth device $deviceId was cancelled '
          'because its GATT service database changed.',
    );
  }

  void _cancelPending(
    String deviceId, {
    required String message,
    QuickBlueException? cause,
  }) {
    final error = QuickBlueException(
      code: QuickBlueErrorCode.cancelled,
      failureReason: cause?.failureReason,
      details: cause,
      operation: 'discoverServices',
      deviceId: deviceId,
      message: message,
    );
    handleFailure(deviceId, error);
  }

  void handleFailure(String deviceId, QuickBlueException error) {
    final operation = _pendingDiscoveries.remove(deviceId);
    if (operation == null) return;
    operation.cancel(error);
    _eventController.add(
      _ServiceDiscoveryCancelledEvent(deviceId, operation, error),
    );
  }

  Future<List<BluetoothService>> discover(String deviceId) {
    final pending = _pendingDiscoveries[deviceId];
    if (pending != null) {
      return pending.completed;
    }

    final operation = _ServiceDiscoveryOperation();
    _pendingDiscoveries[deviceId] = operation;
    operation.completed = () async {
      try {
        return await _run(deviceId, operation);
      } finally {
        if (identical(_pendingDiscoveries[deviceId], operation)) {
          _pendingDiscoveries.remove(deviceId);
        }
      }
    }();
    return operation.completed;
  }

  Future<List<BluetoothService>> _run(
    String deviceId,
    _ServiceDiscoveryOperation operation,
  ) async {
    final previous = _starting[deviceId];
    if (previous != null) {
      await operation.untilCancelled(previous.future);
      if (!identical(_pendingDiscoveries[deviceId], operation)) {
        throw operation._cancellationError;
      }
    }
    final services = <BluetoothService>[];
    final events = StreamQueue(_events(deviceId));

    try {
      final started = _starting[deviceId] = Completer<void>();
      await operation.untilCancelled(
        Future<void>.sync(() => startDiscovery(deviceId)).whenComplete(() {
          if (identical(_starting[deviceId], started)) {
            _starting.remove(deviceId);
          }
          started.complete();
        }),
      );

      while (true) {
        switch (await events.next) {
          case ServiceDiscoveredEvent(:final service):
            services.add(service);
          case ServiceDiscoveryCompleteEvent():
            return List<BluetoothService>.unmodifiable(services);
          case _ServiceDiscoveryCancelledEvent(
            :final cancelledOperation,
            :final error,
          ):
            if (identical(cancelledOperation, operation)) {
              throw error;
            }
        }
      }
    } finally {
      await events.cancel();
    }
  }

  Stream<ServiceDiscoveryEvent> _events(String deviceId) {
    return _eventController.stream.where((event) => event.deviceId == deviceId);
  }
}

class _ServiceDiscoveryOperation {
  final CancellationSignal _signal = CancellationSignal();
  late final QuickBlueException _cancellationError;
  late final Future<List<BluetoothService>> completed;

  void cancel(QuickBlueException error) {
    // Keep the first reason: the race resolves the error only once the signal
    // fires, so a later cancel must not be able to rewrite it.
    if (_signal.isCancelled) {
      return;
    }
    _cancellationError = error;
    _signal.cancel();
  }

  Future<T> untilCancelled<T>(Future<T> operation) {
    return _signal.race<T>(
      operation,
      cancellationError: () => _cancellationError,
    );
  }
}

class _ServiceDiscoveryCancelledEvent extends ServiceDiscoveryEvent {
  const _ServiceDiscoveryCancelledEvent(
    super.deviceId,
    this.cancelledOperation,
    this.error,
  );

  final _ServiceDiscoveryOperation cancelledOperation;
  final QuickBlueException error;
}

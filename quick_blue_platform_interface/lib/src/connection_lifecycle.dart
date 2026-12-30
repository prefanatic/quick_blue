import 'dart:async';

import 'package:meta/meta.dart';

import '../models.dart';
import 'cancellation_signal.dart';
import 'observability.dart';
import 'quick_blue_exception.dart';

/// The two connection operations with every string and observation kind they
/// need, so a typo is a compile error instead of a silently-unmatched
/// comparison or a wrong-kind observation.
enum _ConnectionOperationKind {
  connect(name: 'connect', observationKind: QuickBlueOperationKind.connect),
  disconnect(
    name: 'disconnect',
    observationKind: QuickBlueOperationKind.disconnect,
  );

  const _ConnectionOperationKind({
    required this.name,
    required this.observationKind,
  });

  /// The operation name used in error messages and `QuickBlueException.operation`.
  final String name;

  /// The observation kind reported to the instrumentation observer.
  final QuickBlueOperationKind observationKind;
}

@internal
class ConnectionLifecycleCoordinator {
  ConnectionLifecycleCoordinator({
    required this.connect,
    required this.disconnect,
    required this.connectionStateStream,
  });

  final Future<void> Function(String deviceId) connect;
  final Future<void> Function(String deviceId) disconnect;
  final Stream<BluetoothConnectionStateChange> Function() connectionStateStream;

  final _activeOperations = <String, _ConnectionOperation>{};
  final _requestGenerations = <String, int>{};

  bool isDisconnecting(String deviceId) =>
      _activeOperations[deviceId]?.kind == _ConnectionOperationKind.disconnect;

  bool isConnecting(String deviceId) =>
      _activeOperations[deviceId]?.kind == _ConnectionOperationKind.connect;

  Future<void> connectDevice(String deviceId) {
    return _runOperation(
      deviceId: deviceId,
      operationKind: _ConnectionOperationKind.connect,
      targetState: BlueConnectionState.connected,
      failureMessage: 'Failed to connect to Bluetooth device $deviceId.',
      operation: (cancellation) =>
          _connectWhenAvailable(deviceId, cancellation),
    );
  }

  Future<void> _connectWhenAvailable(
    String deviceId,
    CancellationSignal cancellation,
  ) async {
    final cancellationError = _cancelledException(
      deviceId,
      _ConnectionOperationKind.connect.name,
    );
    const busyTimeout = Duration(seconds: 30);
    final stopwatch = Stopwatch()..start();
    while (true) {
      try {
        await cancellation.race(
          connect(deviceId),
          cancellationError: () => cancellationError,
        );
        return;
      } on QuickBlueException catch (error) {
        if (error.code != QuickBlueErrorCode.deviceBusy) {
          rethrow;
        }
        if (stopwatch.elapsed >= busyTimeout) {
          throw QuickBlueException(
            code: QuickBlueErrorCode.deviceBusy,
            operation: 'connect',
            deviceId: deviceId,
            details: busyTimeout,
            message:
                'Timed out waiting for the shared connection to $deviceId '
                'to finish disconnecting.',
          );
        }
        await cancellation.race(
          Future<void>.delayed(const Duration(milliseconds: 100)),
          cancellationError: () => cancellationError,
        );
      }
    }
  }

  Future<void> disconnectDevice(String deviceId) {
    return _runOperation(
      deviceId: deviceId,
      operationKind: _ConnectionOperationKind.disconnect,
      targetState: BlueConnectionState.disconnected,
      failureMessage: 'Failed to disconnect Bluetooth device $deviceId.',
      operation: (_) => disconnect(deviceId),
    );
  }

  Future<void> _runOperation({
    required String deviceId,
    required _ConnectionOperationKind operationKind,
    required BlueConnectionState targetState,
    required String failureMessage,
    required Future<void> Function(CancellationSignal cancellation) operation,
  }) async {
    final generation = (_requestGenerations[deviceId] ?? 0) + 1;
    _requestGenerations[deviceId] = generation;
    final previous = _activeOperations[deviceId];
    if (previous != null &&
        (previous.kind != operationKind || previous.cancellation.isCancelled)) {
      previous.cancellation.cancel();
      try {
        await previous.completed;
      } on Object {
        // A superseded operation's failure does not prevent the next request.
      }
    }

    final operationName = operationKind.name;
    if (_requestGenerations[deviceId] != generation) {
      throw _cancelledException(deviceId, operationName);
    }
    final observation = QuickBlueInstrumentation.startOperation(
      operationKind.observationKind,
      deviceId: deviceId,
    );
    final activeOperation = _activeOperations[deviceId];
    if (activeOperation != null) {
      return QuickBlueInstrumentation.observeCompletion<void>(
        Future<void>.error(
          QuickBlueException(
            code: QuickBlueErrorCode.invalidState,
            operation: operationName,
            deviceId: deviceId,
            details: activeOperation.kind.name,
            message:
                'Cannot $operationName Bluetooth device $deviceId while '
                '${activeOperation.kind.name} is pending.',
          ),
        ),
        observation,
      );
    }
    final connectionOperation = _ConnectionOperation(operationKind);
    _activeOperations[deviceId] = connectionOperation;
    connectionOperation.completed = _executeOperation(
      deviceId: deviceId,
      connectionOperation: connectionOperation,
      targetState: targetState,
      failureMessage: failureMessage,
      operation: operation,
    );
    return QuickBlueInstrumentation.observeCompletion<void>(
      connectionOperation.completed,
      observation,
    );
  }

  Future<void> _executeOperation({
    required String deviceId,
    required _ConnectionOperation connectionOperation,
    required BlueConnectionState targetState,
    required String failureMessage,
    required Future<void> Function(CancellationSignal cancellation) operation,
  }) async {
    final operationName = connectionOperation.kind.name;
    final cancellation = connectionOperation.cancellation;

    final stateCompleter = Completer<BluetoothConnectionStateChange>();
    final stateSubscription = connectionStateStream()
        .where(
          (event) =>
              event.deviceId == deviceId &&
              (event.status == BleStatus.failure || event.state == targetState),
        )
        .listen((state) {
          if (!stateCompleter.isCompleted) {
            stateCompleter.complete(state);
          }
        });

    try {
      final cancellationError = _cancelledException(deviceId, operationName);
      await cancellation.race(
        operation(cancellation),
        cancellationError: () => cancellationError,
      );
      final state = await cancellation.race(
        stateCompleter.future,
        cancellationError: () => cancellationError,
      );
      if (state.status == BleStatus.failure) {
        if (state.error != null) {
          throw state.error!;
        }
        throw QuickBlueException(
          code: QuickBlueErrorCode.operationFailed,
          operation: operationName,
          deviceId: deviceId,
          details: state.status,
          message: failureMessage,
        );
      }
    } on Exception catch (error, stackTrace) {
      if (connectionOperation.kind == _ConnectionOperationKind.connect) {
        if (error is QuickBlueException) {
          if (error.failureReason != null ||
              error.code != QuickBlueErrorCode.operationFailed) {
            rethrow;
          }
          Error.throwWithStackTrace(
            error.withFailureReason(QuickBlueFailureReason.connectionFailed),
            stackTrace,
          );
        }
        Error.throwWithStackTrace(
          QuickBlueException(
            code: QuickBlueErrorCode.operationFailed,
            failureReason: QuickBlueFailureReason.connectionFailed,
            operation: operationName,
            deviceId: deviceId,
            message: failureMessage,
            details: error,
          ),
          stackTrace,
        );
      }
      rethrow;
    } finally {
      await stateSubscription.cancel();
      if (_activeOperations[deviceId] == connectionOperation) {
        _activeOperations.remove(deviceId);
      }
    }
  }

  QuickBlueException _cancelledException(
    String deviceId,
    String operationName,
  ) {
    return QuickBlueException(
      code: QuickBlueErrorCode.cancelled,
      failureReason: QuickBlueFailureReason.callerCancelled,
      operation: operationName,
      deviceId: deviceId,
      message:
          '${operationName[0].toUpperCase()}${operationName.substring(1)} '
          'for Bluetooth device $deviceId was cancelled.',
    );
  }
}

class _ConnectionOperation {
  _ConnectionOperation(this.kind);

  final _ConnectionOperationKind kind;
  final cancellation = CancellationSignal();
  late final Future<void> completed;
}

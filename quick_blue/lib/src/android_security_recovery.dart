import 'dart:async';

import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

final class AndroidSecurityRecovery {
  AndroidSecurityRecovery({
    required this.stateChanges,
    required this.readState,
    required this.startPairing,
    this.implicitBondStartTimeout = const Duration(milliseconds: 500),
    this.bondCompletionTimeout = const Duration(seconds: 30),
    this.bondStateQueryTimeout = const Duration(seconds: 2),
  });

  final Stream<BluetoothBondStateChange> stateChanges;
  final Future<BluetoothBondState> Function(String deviceId) readState;
  final Future<void> Function(String deviceId) startPairing;
  final Duration implicitBondStartTimeout;
  final Duration bondCompletionTimeout;
  final Duration bondStateQueryTimeout;

  Future<QuickBlueSecurityRecoveryResult> perform(String deviceId) async {
    final observation = _AndroidBondStateObservation(
      deviceId: deviceId,
      stateChanges: stateChanges,
      readState: () => readState(deviceId),
      stateQueryTimeout: bondStateQueryTimeout,
    );
    final initialEventSequence = observation.eventSequence;

    try {
      final initialState = await observation.readCurrentState();
      switch (initialState) {
        case BluetoothBondState.bonded:
          return QuickBlueSecurityRecoveryResult.userActionRequired;
        case BluetoothBondState.unknown:
          return QuickBlueSecurityRecoveryResult.unsupported;
        case BluetoothBondState.bonding:
          return await _waitForBondCompletion(
            observation,
            afterEventSequence: initialEventSequence,
          );
        case BluetoothBondState.notBonded:
          break;
      }

      var state = await _waitForBondStart(
        observation,
        afterEventSequence: initialEventSequence,
      );
      if (state == null) {
        final explicitPairEventSequence = observation.eventSequence;
        await startPairing(deviceId).timeout(bondStateQueryTimeout);
        state = await _waitForBondStart(
          observation,
          afterEventSequence: explicitPairEventSequence,
        );
      }
      if (state == BluetoothBondState.bonded) {
        return QuickBlueSecurityRecoveryResult.recovered;
      }
      if (state == BluetoothBondState.bonding) {
        return await _waitForBondCompletion(
          observation,
          afterEventSequence: observation.eventSequence,
        );
      }
      return QuickBlueSecurityRecoveryResult.userActionRequired;
    } on Object {
      return QuickBlueSecurityRecoveryResult.userActionRequired;
    } finally {
      await observation.dispose();
    }
  }

  Future<BluetoothBondState?> _waitForBondStart(
    _AndroidBondStateObservation observation, {
    required int afterEventSequence,
  }) {
    return observation.waitForState(
      const <BluetoothBondState>{
        BluetoothBondState.bonding,
        BluetoothBondState.bonded,
      },
      afterEventSequence: afterEventSequence,
      timeout: implicitBondStartTimeout,
    );
  }

  Future<QuickBlueSecurityRecoveryResult> _waitForBondCompletion(
    _AndroidBondStateObservation observation, {
    required int afterEventSequence,
  }) async {
    final state = await observation.waitForState(
      const <BluetoothBondState>{
        BluetoothBondState.bonded,
        BluetoothBondState.notBonded,
      },
      afterEventSequence: afterEventSequence,
      timeout: bondCompletionTimeout,
    );
    return state == BluetoothBondState.bonded
        ? QuickBlueSecurityRecoveryResult.recovered
        : QuickBlueSecurityRecoveryResult.userActionRequired;
  }
}

final class _AndroidBondStateObservation {
  _AndroidBondStateObservation({
    required this.deviceId,
    required Stream<BluetoothBondStateChange> stateChanges,
    required Future<BluetoothBondState> Function() readState,
    required this.stateQueryTimeout,
  }) : _readState = readState {
    _subscription = stateChanges
        .where((change) => change.deviceId == deviceId)
        .listen(_handleStateChange, onError: _handleStateError);
  }

  final String deviceId;
  final Future<BluetoothBondState> Function() _readState;
  final Duration stateQueryTimeout;
  late final StreamSubscription<BluetoothBondStateChange> _subscription;
  _AndroidBondStateWait? _pendingWait;
  BluetoothBondState? _latestEventState;
  int _eventSequence = 0;

  int get eventSequence => _eventSequence;

  Future<BluetoothBondState> readCurrentState() {
    return _readState().timeout(stateQueryTimeout);
  }

  Future<BluetoothBondState?> waitForState(
    Set<BluetoothBondState> targetStates, {
    required int afterEventSequence,
    required Duration timeout,
  }) async {
    if (_pendingWait != null) {
      throw StateError('An Android bond-state wait is already active.');
    }

    final wait = _AndroidBondStateWait(
      targetStates: targetStates,
      afterEventSequence: afterEventSequence,
    );
    _pendingWait = wait;
    _completeFromLatestEvent(wait);

    try {
      if (!wait.completer.isCompleted) {
        // Listen for asynchronous failures before suspending on the snapshot.
        final currentState = await Future.any([
          wait.completer.future,
          readCurrentState(),
        ]);
        if (!wait.completer.isCompleted &&
            targetStates.contains(currentState)) {
          wait.completer.complete(currentState);
        }
      }
      if (!wait.completer.isCompleted) {
        wait.timer = Timer(timeout, () async {
          await _completeAfterFinalSnapshot(wait);
        });
      }
      return await wait.completer.future;
    } finally {
      wait.timer?.cancel();
      if (identical(_pendingWait, wait)) {
        _pendingWait = null;
      }
    }
  }

  void _handleStateChange(BluetoothBondStateChange change) {
    _eventSequence += 1;
    _latestEventState = change.state;
    final wait = _pendingWait;
    if (wait != null) {
      _completeFromLatestEvent(wait);
    }
  }

  void _handleStateError(Object error, StackTrace stackTrace) {
    final wait = _pendingWait;
    if (wait != null && !wait.completer.isCompleted) {
      wait.completer.completeError(error, stackTrace);
    }
  }

  void _completeFromLatestEvent(_AndroidBondStateWait wait) {
    final state = _latestEventState;
    if (!wait.completer.isCompleted &&
        _eventSequence > wait.afterEventSequence &&
        state != null &&
        wait.targetStates.contains(state)) {
      wait.completer.complete(state);
    }
  }

  Future<void> _completeAfterFinalSnapshot(_AndroidBondStateWait wait) async {
    try {
      final state = await readCurrentState();
      if (!identical(_pendingWait, wait) || wait.completer.isCompleted) {
        return;
      }
      wait.completer.complete(wait.targetStates.contains(state) ? state : null);
    } on Object catch (error, stackTrace) {
      if (identical(_pendingWait, wait) && !wait.completer.isCompleted) {
        wait.completer.completeError(error, stackTrace);
      }
    }
  }

  Future<void> dispose() async {
    _pendingWait?.timer?.cancel();
    try {
      await _subscription.cancel().timeout(stateQueryTimeout);
    } on Object {
      // The bounded recovery must not replace the original security failure.
    }
  }
}

final class _AndroidBondStateWait {
  _AndroidBondStateWait({
    required this.targetStates,
    required this.afterEventSequence,
  });

  final Set<BluetoothBondState> targetStates;
  final int afterEventSequence;
  final Completer<BluetoothBondState?> completer =
      Completer<BluetoothBondState?>();
  Timer? timer;
}

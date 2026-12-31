import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:quick_blue/src/android_security_recovery.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

/// Covers every branch of [AndroidSecurityRecovery.perform]: the initial state
/// switch (bonded / unknown / bonding / notBonded), implicit-bond recovery,
/// explicit pairing, each failure path, and the "never reports" timeouts.
void main() {
  const deviceId = 'device-a';

  late StreamController<BluetoothBondStateChange> events;
  late List<Timer> scheduledEvents;
  late int pairingCalls;

  /// States returned by successive bond-state reads. Once exhausted, the read
  /// returns [steadyState].
  late List<BluetoothBondState> queuedStates;
  late BluetoothBondState steadyState;

  /// Work performed when pairing is requested, used to model a device that only
  /// starts bonding after [AndroidSecurityRecovery.startPairing] runs.
  Future<void> Function()? onPairing;

  setUp(() {
    events = StreamController<BluetoothBondStateChange>.broadcast();
    scheduledEvents = <Timer>[];
    pairingCalls = 0;
    queuedStates = <BluetoothBondState>[];
    steadyState = BluetoothBondState.notBonded;
    onPairing = null;
  });

  tearDown(() async {
    // Cancel first: a timer left over from one test must never deliver an event
    // into the next test's controller.
    for (final timer in scheduledEvents) {
      timer.cancel();
    }
    if (!events.isClosed) {
      await events.close();
    }
  });

  test(
    'stream failure during snapshot is handled without starting pairing',
    () async {
      var reads = 0;
      final recovery = AndroidSecurityRecovery(
        stateChanges: events.stream,
        readState: (_) async {
          if (++reads == 2) {
            events.addError(StateError('bond stream failed'));
            await pumpEventQueue();
          }
          return BluetoothBondState.notBonded;
        },
        startPairing: (_) async {
          pairingCalls++;
        },
      );
      expect(
        await recovery.perform(deviceId),
        QuickBlueSecurityRecoveryResult.userActionRequired,
      );
      expect(pairingCalls, 0);
    },
  );

  AndroidSecurityRecovery buildRecovery() {
    return AndroidSecurityRecovery(
      stateChanges: events.stream,
      readState: (_) async =>
          queuedStates.isEmpty ? steadyState : queuedStates.removeAt(0),
      startPairing: (_) async {
        pairingCalls += 1;
        final hook = onPairing;
        if (hook != null) {
          await hook();
        }
      },
      implicitBondStartTimeout: const Duration(milliseconds: 60),
      bondCompletionTimeout: const Duration(milliseconds: 300),
      bondStateQueryTimeout: const Duration(milliseconds: 100),
    );
  }

  /// Emits a bond-state change for [forDevice] (this device by default). The
  /// controller is captured by value so a delayed event can never leak into a
  /// later test.
  void emitBondState(
    BluetoothBondState state, {
    required Duration after,
    String? forDevice,
  }) {
    final controller = events;
    void send() {
      if (!controller.isClosed) {
        controller.add(
          BluetoothBondStateChange(
            deviceId: forDevice ?? deviceId,
            state: state,
            previousState: BluetoothBondState.notBonded,
          ),
        );
      }
    }

    scheduledEvents.add(Timer(after, send));
  }

  test('a bond timeout cancels its state subscription', () async {
    var listenCalls = 0;
    var cancelCalls = 0;
    final stateChanges = StreamController<BluetoothBondStateChange>.broadcast(
      onListen: () => listenCalls += 1,
      onCancel: () => cancelCalls += 1,
    );
    addTearDown(stateChanges.close);
    final recovery = AndroidSecurityRecovery(
      stateChanges: stateChanges.stream,
      readState: (_) async => BluetoothBondState.bonding,
      startPairing: (_) async {},
      bondCompletionTimeout: const Duration(milliseconds: 10),
      bondStateQueryTimeout: const Duration(milliseconds: 100),
    );

    expect(
      await recovery.perform(deviceId),
      QuickBlueSecurityRecoveryResult.userActionRequired,
    );
    expect(listenCalls, 1);
    expect(cancelCalls, 1);
  });

  test(
    'an already bonded device asks the user and never starts pairing',
    () async {
      queuedStates = <BluetoothBondState>[BluetoothBondState.bonded];

      expect(
        await buildRecovery().perform(deviceId),
        QuickBlueSecurityRecoveryResult.userActionRequired,
      );
      expect(pairingCalls, 0);
    },
  );

  test('an unknown bond state reports unsupported', () async {
    queuedStates = <BluetoothBondState>[BluetoothBondState.unknown];

    expect(
      await buildRecovery().perform(deviceId),
      QuickBlueSecurityRecoveryResult.unsupported,
    );
    expect(pairingCalls, 0);
  });

  test(
    'a bonding device that reaches bonded is reported as recovered',
    () async {
      queuedStates = <BluetoothBondState>[BluetoothBondState.bonding];
      steadyState = BluetoothBondState.bonding;
      emitBondState(
        BluetoothBondState.bonded,
        after: const Duration(milliseconds: 10),
      );

      expect(
        await buildRecovery().perform(deviceId),
        QuickBlueSecurityRecoveryResult.recovered,
      );
      expect(pairingCalls, 0);
    },
  );

  test('a bonding device that never completes asks the user', () async {
    queuedStates = <BluetoothBondState>[BluetoothBondState.bonding];
    steadyState = BluetoothBondState.bonding;

    expect(
      await buildRecovery().perform(deviceId),
      QuickBlueSecurityRecoveryResult.userActionRequired,
    );
    expect(pairingCalls, 0);
  });

  test(
    'an implicit bond that reports bonded straight away needs no pairing',
    () async {
      emitBondState(
        BluetoothBondState.bonded,
        after: const Duration(milliseconds: 10),
      );

      expect(
        await buildRecovery().perform(deviceId),
        QuickBlueSecurityRecoveryResult.recovered,
      );
      expect(pairingCalls, 0);
    },
  );

  test('an implicit bond that starts then completes is recovered', () async {
    // The initial read has to report notBonded: with a bonding first snapshot
    // perform() takes the initial-bonding branch and the implicit-bond path
    // this test claims to cover is never entered.
    queuedStates = <BluetoothBondState>[BluetoothBondState.notBonded];
    steadyState = BluetoothBondState.bonding;
    emitBondState(
      BluetoothBondState.bonding,
      after: const Duration(milliseconds: 10),
    );
    emitBondState(
      BluetoothBondState.bonded,
      after: const Duration(milliseconds: 40),
    );

    expect(
      await buildRecovery().perform(deviceId),
      QuickBlueSecurityRecoveryResult.recovered,
    );
    expect(
      pairingCalls,
      0,
      reason:
          'an implicit bond must be handled without starting an explicit '
          'pairing',
    );
  });

  test('an implicit bond that starts and fails asks the user', () async {
    // Same fixture rule as above: the first snapshot must be notBonded so the
    // implicit-bond branch is the one under test.
    queuedStates = <BluetoothBondState>[BluetoothBondState.notBonded];
    steadyState = BluetoothBondState.bonding;
    emitBondState(
      BluetoothBondState.bonding,
      after: const Duration(milliseconds: 10),
    );
    emitBondState(
      BluetoothBondState.notBonded,
      after: const Duration(milliseconds: 40),
    );

    expect(
      await buildRecovery().perform(deviceId),
      QuickBlueSecurityRecoveryResult.userActionRequired,
    );
    expect(
      pairingCalls,
      0,
      reason:
          'an implicit bond must be handled without starting an explicit '
          'pairing',
    );
  });

  test('an explicit pairing that reaches bonded is recovered', () async {
    onPairing = () async {
      // The device starts bonding only after pairing has been requested.
      steadyState = BluetoothBondState.bonding;
      emitBondState(
        BluetoothBondState.bonding,
        after: const Duration(milliseconds: 10),
      );
      emitBondState(
        BluetoothBondState.bonded,
        after: const Duration(milliseconds: 40),
      );
    };

    expect(
      await buildRecovery().perform(deviceId),
      QuickBlueSecurityRecoveryResult.recovered,
    );
    expect(pairingCalls, 1);
  });

  test(
    'an explicit pairing that reports bonded straight away is recovered',
    () async {
      onPairing = () async {
        steadyState = BluetoothBondState.bonding;
        emitBondState(
          BluetoothBondState.bonded,
          after: const Duration(milliseconds: 10),
        );
      };

      expect(
        await buildRecovery().perform(deviceId),
        QuickBlueSecurityRecoveryResult.recovered,
      );
      expect(pairingCalls, 1);
    },
  );

  test(
    'an explicit pairing that never reports a state asks the user',
    () async {
      onPairing = () async {
        steadyState = BluetoothBondState.bonding;
      };

      expect(
        await buildRecovery().perform(deviceId),
        QuickBlueSecurityRecoveryResult.userActionRequired,
      );
      expect(pairingCalls, 1);
    },
  );

  test('a failing bond-state read asks the user', () async {
    final recovery = AndroidSecurityRecovery(
      stateChanges: events.stream,
      readState: (_) async => throw StateError('read failed'),
      startPairing: (_) async {
        pairingCalls++;
      },
      bondStateQueryTimeout: const Duration(milliseconds: 20),
    );

    expect(
      await recovery.perform(deviceId),
      QuickBlueSecurityRecoveryResult.userActionRequired,
    );
    expect(pairingCalls, 0);
  });

  testWidgets('a failing explicit pairing asks the user', (tester) async {
    onPairing = () async => throw StateError('pairing failed');
    final recovery = buildRecovery();
    final result = recovery.perform(deviceId);
    await tester.pump();
    await tester.pump(recovery.implicitBondStartTimeout);

    expect(pairingCalls, 1);
    expect(
      events.hasListener,
      isFalse,
      reason: 'must not wait for another timeout',
    );
    expect(await result, QuickBlueSecurityRecoveryResult.userActionRequired);
  });

  testWidgets('a bond-state stream error asks the user without pairing', (
    tester,
  ) async {
    final result = buildRecovery().perform(deviceId);
    await tester.pump();
    events.addError(StateError('stream failed'));
    await tester.pump();

    expect(pairingCalls, 0);
    expect(
      events.hasListener,
      isFalse,
      reason: 'must settle before the implicit deadline',
    );
    expect(await result, QuickBlueSecurityRecoveryResult.userActionRequired);
  });

  test('a state change for another device is ignored', () async {
    // The event must arrive after perform() has subscribed, otherwise it is
    // dropped by the broadcast controller and the device filter is untested.
    emitBondState(
      BluetoothBondState.bonded,
      after: const Duration(milliseconds: 10),
      forDevice: 'device-b',
    );

    expect(
      await buildRecovery().perform(deviceId),
      QuickBlueSecurityRecoveryResult.userActionRequired,
      reason: 'another device reporting bonded must not answer for this device',
    );
  });
}

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_blue/src/messages.g.dart' as messages;

final class AndroidBondHarness {
  AndroidBondHarness({required messages.PlatformBondState initialState})
    : _currentState = initialState;

  static const _bondStateChannel =
      'dev.flutter.pigeon.quick_blue.QuickBlueApi.bondState';
  static const _startPairingChannel =
      'dev.flutter.pigeon.quick_blue.QuickBlueApi.startPairing';
  static const _bondEventChannel =
      'dev.flutter.pigeon.quick_blue.QuickBlueEventApi.bondStateChanges';

  final _secondBondStateRead = Completer<void>();
  final Completer<void> _startPairingCompleter = Completer<void>();
  late messages.PlatformBondState _currentState;
  int bondStateCalls = 0;
  int startPairingCalls = 0;
  int listenCalls = 0;
  int cancelCalls = 0;

  Future<void> get startPairingCalled => _startPairingCompleter.future;

  void install() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockDecodedMessageHandler<Object?>(
      const BasicMessageChannel<Object?>(
        _bondStateChannel,
        messages.QuickBlueApi.pigeonChannelCodec,
      ),
      (_) async {
        bondStateCalls += 1;
        if (bondStateCalls == 2) _secondBondStateRead.complete();
        return <Object?>[_currentState];
      },
    );
    messenger.setMockDecodedMessageHandler<Object?>(
      const BasicMessageChannel<Object?>(
        _startPairingChannel,
        messages.QuickBlueApi.pigeonChannelCodec,
      ),
      (_) async {
        startPairingCalls += 1;
        if (!_startPairingCompleter.isCompleted) {
          _startPairingCompleter.complete();
        }
        return <Object?>[null];
      },
    );
    messenger.setMockMessageHandler(_bondEventChannel, (
      ByteData? message,
    ) async {
      if (message == null) {
        return null;
      }
      final methodCall = messages.pigeonMethodCodec.decodeMethodCall(message);
      if (methodCall.method == 'listen') {
        listenCalls += 1;
      } else if (methodCall.method == 'cancel') {
        cancelCalls += 1;
      } else {
        fail(
          'Unexpected method call for $_bondEventChannel: '
          '${methodCall.method}',
        );
      }
      return messages.pigeonMethodCodec.encodeSuccessEnvelope(null);
    });
  }

  Future<void> get secondBondStateRead => _secondBondStateRead.future;

  Future<void> emit(messages.PlatformBondState state) async {
    final previousState = _currentState;
    _currentState = state;
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          _bondEventChannel,
          messages.pigeonMethodCodec.encodeSuccessEnvelope(
            messages.PlatformBondStateChange(
              deviceId: 'device-a',
              state: state,
              previousState: previousState,
            ),
          ),
          (_) {},
        );
    await pumpEventQueue();
  }
}

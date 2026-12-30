import 'dart:async';
import 'dart:collection';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:logging/logging.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

import '../generated_bindings.dart';
import 'l2cap_framing.dart';
import 'native_libraries.dart';

class L2capChannel {
  L2capChannel({
    required this.deviceId,
    required this.psm,
    required this.addressType,
    required this.libc,
    required this.bluetooth,
    required Logger logger,
    ffi.Allocator? allocator,
    this.maxPacketLength = 65535,
  }) : _logger = logger,
       _allocator = allocator ?? calloc,
       _receiveCapacity = maxPacketLength,
       _mtuRefreshPending = true;

  static const int _pollIntervalMs = 20;
  // Leave room for bursts while guaranteeing a turn for timers and close.
  static const int _receiveCallsPerTurn = 256;
  // Drain 4,096 packets plus a final read without a mandatory poll delay.
  // A perpetually readable peer must still return to periodic polling.
  static const int _continuationsPerPoll = 16;
  static const int _receiveInterruptLimit = 8;
  static const int _sendAttemptsPerChunk = 8;

  /// Maximum connect() attempts before giving up, including the retries after a
  /// security-level downgrade or EINTR.
  static const int _connectAttemptLimit = 8;

  final String deviceId;
  final int psm;
  final int addressType;
  final Libc libc;
  final LibBluetooth bluetooth;
  final Logger _logger;
  final ffi.Allocator _allocator;
  final int maxPacketLength;

  bool _closed = false;
  bool _isWriting = false;
  int? _fd;
  ffi.Pointer<ffi.Uint8>? _readBuffer;
  int _receiveCapacity;
  int? _peerReceiveMtu;
  int? _peerTransmitMtu;
  bool _mtuRefreshPending;
  Timer? _pollTimer;
  Timer? _receiveContinuation;
  late final StreamController<BleL2CapSocketEvent> _eventController =
      StreamController<BleL2CapSocketEvent>.broadcast();
  late final StreamController<Uint8List> _outgoingController =
      StreamController<Uint8List>();
  StreamSubscription<Uint8List>? _outgoingSubscription;
  final Queue<_PendingFrame> _pendingWrites = Queue<_PendingFrame>();

  Future<BleL2capSocket> open() async {
    _ensureReadBuffer(maxPacketLength);
    try {
      _fd = _createSocket();
      _configureSecurity(_fd!);
      _configureChannelOptions(_fd!);
      _connectSocket(_fd!);
      _refreshMtu(_fd!);
      _configureNonBlocking(_fd!);
    } on Object catch (error, stackTrace) {
      _logger.severe(
        'Failed to establish L2CAP channel for $deviceId',
        error,
        stackTrace,
      );
      _cleanup();
      rethrow;
    }

    _pollTimer = Timer.periodic(
      const Duration(milliseconds: _pollIntervalMs),
      _pollReadable,
    );

    _outgoingSubscription = _outgoingController.stream.listen(
      _enqueueWrite,
      onError: (Object error, StackTrace st) {
        _logger.warning(
          'Write error on L2CAP channel for $deviceId',
          error,
          st,
        );
        _close(errorMessage: error.toString());
      },
      onDone: () {
        _close();
      },
    );

    _eventController.add(BleL2CapSocketEventOpened(deviceId: deviceId));

    return BleL2capSocket(
      sink: _L2capSink(_outgoingController.sink, _close),
      stream: _eventController.stream,
    );
  }

  void _configureChannelOptions(int fd) {
    final opts = _allocator<l2cap_options>();
    try {
      final desiredMtu = maxPacketLength.clamp(64, 65535).toInt();
      opts.ref
        ..omtu = desiredMtu
        ..imtu = desiredMtu
        ..flush_to = 0
        ..mode = 0
        ..fcs = 0
        ..max_tx = 0
        ..txwin_size = 0;

      final result = libc.setsockopt(
        fd,
        SOL_L2CAP,
        L2CAP_OPTIONS,
        opts.cast(),
        ffi.sizeOf<l2cap_options>(),
      );
      if (result != 0) {
        final err = libc.errno;
        _logger.fine('setsockopt(L2CAP_OPTIONS) failed with errno $err');
      }
    } finally {
      _allocator.free(opts);
    }
  }

  int _createSocket() {
    final fd = libc.socket(AF_BLUETOOTH, SOCK_SEQPACKET, BTPROTO_L2CAP);
    if (fd < 0) {
      final err = libc.errno;
      throw OSError('socket(AF_BLUETOOTH, SOCK_SEQPACKET, BTPROTO_L2CAP)', err);
    }
    return fd;
  }

  void _configureSecurity(int fd) {
    _setSecurityLevel(fd, BT_SECURITY_LOW);
  }

  void _connectSocket(int fd) {
    final addrPtr = _allocator<sockaddr_l2>();
    try {
      addrPtr.ref
        ..l2_family = AF_BLUETOOTH
        ..l2_psm = encodeL2capPsm(psm)
        ..l2_cid = 0
        ..l2_bdaddr_type = addressType & 0xFF;

      final addrStruct = _allocator<bdaddr_t>();
      try {
        final addrCString = deviceId
            .toNativeUtf8(allocator: _allocator)
            .cast<ffi.Char>();
        try {
          final parseResult = bluetooth.str2ba(addrCString, addrStruct);
          if (parseResult != 0) {
            throw FormatException('Invalid Bluetooth address: $deviceId');
          }
        } finally {
          _allocator.free(addrCString);
        }

        _copyBdaddr(addrPtr.ref, addrStruct.ref);
      } finally {
        _allocator.free(addrStruct);
      }

      // _configureSecurity() applies BT_SECURITY_LOW, so the retry state starts at
      // that level; the loop is bounded so a misbehaving stack cannot spin forever.
      var currentSecurityLevel = BT_SECURITY_LOW;
      var attempts = 0;
      while (true) {
        attempts += 1;
        if (attempts > _connectAttemptLimit) {
          throw OSError(
            'connect (gave up after $_connectAttemptLimit attempts)',
            libc.errno,
          );
        }
        final currentPsm = addrPtr.ref.l2_psm;
        final connectResult = libc.connect(
          fd,
          addrPtr.cast(),
          ffi.sizeOf<sockaddr_l2>(),
        );
        if (connectResult == 0) {
          break;
        }
        final err = libc.errno;
        if (err == L2capErrno.eintr) {
          continue;
        }
        if ((err == L2capErrno.eacces || err == L2capErrno.einval) &&
            currentSecurityLevel != BT_SECURITY_LOW) {
          currentSecurityLevel = BT_SECURITY_LOW;
          _setSecurityLevel(fd, currentSecurityLevel);
          continue;
        }
        if (err == L2capErrno.einval && currentPsm == 0) {
          // PSM 0 asks the kernel for a dynamic PSM, which connect() cannot resolve
          // here: retrying with the same address spins forever, so report instead.
          throw OSError('connect with dynamic PSM', err);
        }
        throw OSError('connect', err);
      }
    } finally {
      _allocator.free(addrPtr);
    }
  }

  void _setSecurityLevel(int fd, int level) {
    final secPtr = _allocator<bt_security>();
    try {
      secPtr.ref
        ..level = level
        ..key_size = 16;
      final result = libc.setsockopt(
        fd,
        SOL_BLUETOOTH,
        BT_SECURITY,
        secPtr.cast(),
        ffi.sizeOf<bt_security>(),
      );
      if (result != 0) {
        final err = libc.errno;
        throw OSError('setsockopt(BT_SECURITY)', err);
      }
    } finally {
      _allocator.free(secPtr);
    }
  }

  void _configureNonBlocking(int fd) {
    final flags = libc.fcntl(fd, F_GETFL, 0);
    if (flags < 0) {
      final err = libc.errno;
      throw OSError('fcntl(F_GETFL)', err);
    }
    final setResult = libc.fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    if (setResult < 0) {
      final err = libc.errno;
      throw OSError('fcntl(F_SETFL)', err);
    }
  }

  void _refreshMtu(int fd) {
    final optPtr = _allocator<l2cap_options>();
    final optLenPtr = _allocator<ffi.UnsignedInt>();
    try {
      optLenPtr.value = ffi.sizeOf<l2cap_options>();
      final result = libc.getsockopt(
        fd,
        SOL_L2CAP,
        L2CAP_OPTIONS,
        optPtr.cast(),
        optLenPtr,
      );
      if (result != 0) {
        final err = libc.errno;
        _logger.fine('getsockopt(L2CAP_OPTIONS) failed with errno $err');
        _mtuRefreshPending = true;
        return;
      }

      var imtu = optPtr.ref.imtu;
      if (imtu <= 0) {
        _mtuRefreshPending = true;
        return;
      }
      if (imtu > 0xFFFF) {
        imtu = 0xFFFF;
      }
      if (imtu > _receiveCapacity) {
        _ensureReadBuffer(imtu);
        _logger.fine('Resized L2CAP read buffer for $deviceId to $imtu bytes');
      }
      _peerReceiveMtu = imtu;

      final rawOmtu = optPtr.ref.omtu;
      if (rawOmtu > 0) {
        _peerTransmitMtu = rawOmtu > 0xFFFF ? 0xFFFF : rawOmtu;
      } else {
        _peerTransmitMtu = null;
      }
      _mtuRefreshPending = false;
    } on Object catch (error, stackTrace) {
      _logger.fine(
        'Unable to query L2CAP MTU for $deviceId',
        error,
        stackTrace,
      );
      _mtuRefreshPending = true;
    } finally {
      _allocator
        ..free(optLenPtr)
        ..free(optPtr);
    }
  }

  void _pollReadable(Timer timer, [int remaining = _continuationsPerPoll]) {
    // A pending continuation already owns the next batch.
    if (_receiveContinuation != null) return;
    if (_closed || _fd == null) {
      timer.cancel();
      return;
    }
    final fd = _fd!;
    if (_mtuRefreshPending) {
      _refreshMtu(fd);
    }
    if (_readBuffer == null) {
      timer.cancel();
      _close();
      return;
    }

    var interruptions = 0;
    receiveLoop:
    for (var calls = 0; calls < _receiveCallsPerTurn && !_closed; calls++) {
      // MTU refresh can replace the allocation during this batch.
      final bufferPtr = _readBuffer!.cast<ffi.Void>();
      final received = libc.recv(fd, bufferPtr, _receiveCapacity, MSG_DONTWAIT);
      if (received > 0) {
        interruptions = 0;
        final data = Uint8List(received);
        data.setAll(0, _readBuffer!.asTypedList(received));
        _eventController.add(
          BleL2CapSocketEventData(deviceId: deviceId, data: data),
        );
        if (_peerReceiveMtu != null && received > _peerReceiveMtu!) {
          _logger.warning(
            'Received $received bytes from $deviceId exceeding negotiated MTU ${_peerReceiveMtu!}, data may be truncated',
          );
        }
        if (_mtuRefreshPending && received == _receiveCapacity) {
          _refreshMtu(fd);
        }
        // Yield to the event loop without imposing a poll interval on
        // productive bursts. An interrupted last read waits for the next poll.
        if (calls + 1 == _receiveCallsPerTurn && remaining > 0 && !_closed) {
          _receiveContinuation = Timer(Duration.zero, () {
            _receiveContinuation = null;
            _pollReadable(timer, remaining - 1);
          });
        }
        continue receiveLoop;
      }
      if (received == 0) {
        timer.cancel();
        _close();
        return;
      }

      final err = libc.errno;
      switch (classifyRecvErrno(err)) {
        case L2capRecvOutcome.again:
          break receiveLoop;
        case L2capRecvOutcome.retrySameChunk:
          if (++interruptions >= _receiveInterruptLimit) return;
          continue receiveLoop;
        case L2capRecvOutcome.fatal:
          timer.cancel();
          _close(errorMessage: 'recv errno $err');
          return;
      }
    }
  }

  void _enqueueWrite(Uint8List data) {
    if (_closed) {
      throw StateError('Cannot write to a closed L2CAP socket');
    }
    _pendingWrites.add(_PendingFrame(Uint8List.fromList(data)));
    if (!_isWriting) {
      _isWriting = true;
      _observeBackgroundOperation(
        _drainWriteQueue(),
        'Unexpected write queue failure for $deviceId',
      );
    }
  }

  Future<void> _drainWriteQueue() async {
    try {
      while (_pendingWrites.isNotEmpty && !_closed) {
        final frame = _pendingWrites.first;
        final completed = _sendFrame(frame);
        // A peer close clears the queue while sending the current frame.
        if (_closed) return;
        if (completed) {
          _pendingWrites.removeFirst();
        } else {
          await Future<void>.delayed(
            const Duration(milliseconds: _pollIntervalMs),
          );
        }
      }
    } on Object catch (error, stackTrace) {
      _logger.severe('Failed to write frame for $deviceId', error, stackTrace);
      _close(errorMessage: error.toString());
    } finally {
      _isWriting = false;
    }
  }

  bool _sendFrame(_PendingFrame frame) {
    if (_fd == null) {
      throw StateError('Socket not open');
    }
    if (frame.offset >= frame.data.length) {
      return true;
    }
    var attempts = 0;

    final ptr = _allocator<ffi.Uint8>(frame.data.length);
    try {
      ptr.asTypedList(frame.data.length).setAll(0, frame.data);
      var offset = frame.offset;
      while (offset < frame.data.length) {
        final chunkPtr = (ptr + offset).cast<ffi.Void>();
        final remaining = frame.data.length - offset;
        final chunkLength = nextChunkLength(
          remaining: remaining,
          chunkLimit: _peerTransmitMtu,
        );
        while (true) {
          if (attempts++ == _sendAttemptsPerChunk) {
            // Reuse the backpressure delay and release the temporary buffer.
            frame.offset = offset;
            return false;
          }
          final written = libc.send(_fd!, chunkPtr, chunkLength, 0);
          if (written > 0) {
            attempts = 0;
            offset += written;
            break;
          }
          if (written == 0) {
            frame.offset = offset;
            return false;
          }
          final err = libc.errno;
          switch (classifySendErrno(err)) {
            case L2capSendOutcome.retrySameChunk:
              continue;
            case L2capSendOutcome.retryLater:
              frame.offset = offset;
              return false;
            case L2capSendOutcome.closed:
              _close(errorMessage: 'send errno $err');
              return true;
            case L2capSendOutcome.firstChunkRetry:
              if (offset == 0) {
                _logger.fine(
                  'send returned EINVAL on first chunk for $deviceId, retrying',
                );
                continue;
              }
              throw OSError('send', err);
            case L2capSendOutcome.fatal:
              throw OSError('send', err);
          }
        }
      }

      frame.offset = offset;
      return true;
    } finally {
      _allocator.free(ptr);
    }
  }

  void _close({String? errorMessage}) {
    if (_closed) {
      return;
    }
    _closed = true;
    _pollTimer?.cancel();
    _receiveContinuation?.cancel();
    _receiveContinuation = null;
    final outgoingSubscription = _outgoingSubscription;
    if (outgoingSubscription != null) {
      _observeBackgroundOperation(
        outgoingSubscription.cancel(),
        'Unable to cancel outgoing L2CAP subscription for $deviceId',
      );
    }
    _cleanup();
    _pendingWrites.clear();
    if (!_outgoingController.isClosed) {
      _observeBackgroundOperation(
        _outgoingController.close(),
        'Unable to close outgoing L2CAP stream for $deviceId',
      );
    }
    if (errorMessage != null) {
      _eventController.add(
        BleL2CapSocketEventError(deviceId: deviceId, error: errorMessage),
      );
    }
    _eventController.add(BleL2CapSocketEventClosed(deviceId: deviceId));
    _observeBackgroundOperation(
      _eventController.close(),
      'Unable to close L2CAP event stream for $deviceId',
    );
  }

  void _observeBackgroundOperation(
    Future<void> operation,
    String failureMessage,
  ) {
    operation.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {
        _logger.warning(failureMessage, error, stackTrace);
      },
    );
  }

  void _cleanup() {
    if (_fd != null && _fd! >= 0) {
      libc.close(_fd!);
      _fd = null;
    }
    if (_readBuffer != null) {
      _allocator.free(_readBuffer!);
      _readBuffer = null;
      _receiveCapacity = maxPacketLength;
    }
    _peerReceiveMtu = null;
    _peerTransmitMtu = null;
    _mtuRefreshPending = true;
  }

  void _copyBdaddr(sockaddr_l2 dest, bdaddr_t src) {
    final destBytes = dest.l2_bdaddr.b;
    final srcBytes = src.b;
    for (var i = 0; i < 6; i++) {
      destBytes[i] = srcBytes[i];
    }
  }

  void _ensureReadBuffer(int capacity) {
    if (_readBuffer != null && capacity <= _receiveCapacity) {
      return;
    }
    if (_readBuffer != null) {
      _allocator.free(_readBuffer!);
    }
    _readBuffer = _allocator<ffi.Uint8>(capacity);
    _receiveCapacity = capacity;
  }
}

class _PendingFrame {
  _PendingFrame(this.data);

  final Uint8List data;
  int offset = 0;
}

class _L2capSink implements EventSink<Uint8List> {
  _L2capSink(this._delegate, this._onClose);

  final StreamSink<Uint8List> _delegate;
  final void Function({String? errorMessage}) _onClose;

  @override
  void add(Uint8List event) {
    _delegate.add(event);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    _delegate.addError(error, stackTrace);
  }

  @override
  void close() {
    _delegate.close();
    _onClose();
  }
}

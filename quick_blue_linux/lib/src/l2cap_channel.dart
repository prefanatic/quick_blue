import 'dart:async';
import 'dart:collection';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:logging/logging.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

import 'background_operation.dart';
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
  static const int _maxReadsPerTick = 64;
  // Bound sustained receive work while draining bursts over multiple turns.
  static const int _maxBatchesPerPoll = 16;
  static const int _maxStalledAttempts = 8;

  /// Maximum connect attempts including retries after EINTR.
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
  // A broadcast controller does not expose individual listener pauses.
  final _listeners = <StreamSubscription<BleL2CapSocketEvent>>{};

  late final StreamController<Uint8List> _outgoingController =
      StreamController<Uint8List>();
  StreamSubscription<Uint8List>? _outgoingSubscription;
  final Queue<_PendingFrame> _pendingWrites = Queue<_PendingFrame>();

  Future<BleL2capSocket> open() async {
    _ensureReadBuffer(maxPacketLength);
    try {
      _fd = _createSocket();
      _setSecurityLevel(_fd!, BT_SECURITY_LOW);
      _configureChannelOptions(_fd!);
      _configureNonBlocking(_fd!);
      await _connectSocket(_fd!);
      _refreshMtu(_fd!);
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
      stream: Stream<BleL2CapSocketEvent>.multi((listener) {
        final subscription = _eventController.stream.listen(
          listener.addSync,
          onError: listener.addErrorSync,
          onDone: listener.closeSync,
        );
        _listeners.add(subscription);
        listener
          ..onPause = subscription.pause
          ..onResume = subscription.resume
          ..onCancel = () {
            _listeners.remove(subscription);
            return subscription.cancel();
          };
      }, isBroadcast: true),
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

  Future<void> _connectSocket(int fd) async {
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
        const inProgress = 115; // Linux EINPROGRESS
        const alreadyInProgress = 114; // EALREADY after an interrupted call
        if (err == inProgress || err == alreadyInProgress) {
          await _awaitConnect(fd);
          break;
        }
        if (err == L2capErrno.eintr) {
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

  Future<void> _awaitConnect(int fd) async {
    const timeout = Duration(seconds: 15);
    final elapsed = Stopwatch()..start();
    while (true) {
      final ready = libc.pollWritable(fd);
      if (ready > 0) break;
      if (ready < 0 && -ready != L2capErrno.eintr) {
        throw OSError('poll(connect)', -ready);
      }
      if (elapsed.elapsed >= timeout) {
        throw TimeoutException('L2CAP connect timed out', timeout);
      }
      await Future<void>.delayed(const Duration(milliseconds: _pollIntervalMs));
    }
    // Both successful and refused nonblocking connects signal readiness.
    const solSocket = 1;
    const soError = 4;
    final error = _allocator<ffi.Int>();
    final length = _allocator<ffi.UnsignedInt>();
    try {
      length.value = ffi.sizeOf<ffi.Int>();
      if (libc.getsockopt(fd, solSocket, soError, error.cast(), length) < 0) {
        throw OSError('getsockopt(SO_ERROR)', libc.errno);
      }
      if (error.value != 0) throw OSError('connect', error.value);
    } finally {
      _allocator
        ..free(length)
        ..free(error);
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

      final imtu = optPtr.ref.imtu;
      if (imtu <= 0) {
        _mtuRefreshPending = true;
        return;
      }
      if (imtu > _receiveCapacity) {
        _ensureReadBuffer(imtu);
        _logger.fine('Resized L2CAP read buffer for $deviceId to $imtu bytes');
      }
      _peerReceiveMtu = imtu;

      final rawOmtu = optPtr.ref.omtu;
      _peerTransmitMtu = rawOmtu > 0 ? rawOmtu : null;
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

  void _pollReadable(Timer timer, [int batchesLeft = _maxBatchesPerPoll]) {
    if (_receiveContinuation != null) return;
    if (_closed || _fd == null) {
      timer.cancel();
      return;
    }
    final fd = _fd!;
    if (_mtuRefreshPending) {
      _refreshMtu(fd);
    }
    var interruptions = 0;
    receiveLoop:
    for (var i = 0; i < _maxReadsPerTick && !_closed; i++) {
      // A successful MTU refresh below can replace the previous allocation.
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
        // Only productive reads can request another turn. Interrupted
        // reads, EAGAIN and exhausted budgets wait for the periodic poll.
        if (i + 1 == _maxReadsPerTick && batchesLeft > 1 && !_closed) {
          _receiveContinuation = Timer(Duration.zero, () {
            _receiveContinuation = null;
            // Observe pauses after this batch has reached its listeners.
            // Keep periodic polling for EOF, errors and active peers.
            if (_listeners.isNotEmpty && !_listeners.any((s) => s.isPaused)) {
              _pollReadable(timer, batchesLeft - 1);
            }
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
          if (++interruptions < _maxStalledAttempts) continue receiveLoop;
          _close(errorMessage: 'recv errno $err after $interruptions attempts');
          return;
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
      _logger.observe(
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

    // A delayed retry releases this buffer. Stage only the next send so
    // backpressure never requires recopying already-sent bytes.
    var offset = frame.offset;
    final capacity = nextChunkLength(
      remaining: frame.data.length - offset,
      chunkLimit: _peerTransmitMtu,
    );
    final ptr = _allocator<ffi.Uint8>(capacity);
    try {
      final chunk = ptr.asTypedList(capacity);
      final chunkPtr = ptr.cast<ffi.Void>();
      while (offset < frame.data.length) {
        final chunkLength = nextChunkLength(
          remaining: frame.data.length - offset,
          chunkLimit: capacity,
        );
        chunk.setRange(0, chunkLength, frame.data, offset);
        while (true) {
          final written = libc.send(_fd!, chunkPtr, chunkLength, 0);
          if (written > 0) {
            offset += written;
            frame.stalls = 0;
            break;
          }
          if (written == 0) {
            if (++frame.stalls >= _maxStalledAttempts) {
              _close(
                errorMessage:
                    'send made no progress after ${frame.stalls} attempts',
              );
              return false;
            }
            frame.offset = offset;
            return false;
          }
          final err = libc.errno;
          switch (classifySendErrno(err)) {
            case L2capSendOutcome.retrySameChunk:
              if (++frame.stalls < _maxStalledAttempts) continue;
              throw OSError('send', err);
            case L2capSendOutcome.retryLater:
              frame.offset = offset;
              return false;
            case L2capSendOutcome.closed:
              _close(errorMessage: 'send errno $err');
              return true;
            case L2capSendOutcome.firstChunkRetry:
              if (offset == 0 && ++frame.stalls < _maxStalledAttempts) {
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
      _logger.observe(
        outgoingSubscription.cancel(),
        'Unable to cancel outgoing L2CAP subscription for $deviceId',
      );
    }
    _cleanup();
    _pendingWrites.clear();
    if (!_outgoingController.isClosed) {
      _logger.observe(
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
    _logger.observe(
      _eventController.close(),
      'Unable to close L2CAP event stream for $deviceId',
    );
  }

  void _cleanup() {
    if (_fd != null) {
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
    final replacement = _allocator<ffi.Uint8>(capacity);
    if (_readBuffer != null) {
      _allocator.free(_readBuffer!);
    }
    _readBuffer = replacement;
    _receiveCapacity = capacity;
  }
}

class _PendingFrame {
  _PendingFrame(this.data);

  final Uint8List data;
  int offset = 0;
  int stalls = 0;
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

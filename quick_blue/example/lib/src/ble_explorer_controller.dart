import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:quick_blue/quick_blue.dart';

import 'ble_gatt_session.dart';
import 'ble_scan_configuration.dart';
import 'ble_value_codec.dart';

const scanDuration = Duration(seconds: 10);
const defaultConnectTimeout = Duration(seconds: 15);
const deviceSwitchDisconnectTimeout = Duration(seconds: 3);

class BleEvent {
  const BleEvent({
    required this.timestamp,
    required this.message,
    required this.severity,
  });

  final DateTime timestamp;
  final String message;
  final BleEventSeverity severity;
}

enum BleEventSeverity { info, warning, error }

class BleExplorerController extends ChangeNotifier {
  BleExplorerController({this.connectTimeout = defaultConnectTimeout}) {
    final completer = Completer<void>();
    _initialBluetoothCheck = completer;
    initialBluetoothCheck = completer.future;
    _startBluetoothStateUpdates();
  }

  final Duration connectTimeout;
  final devices = <String, BlueScanResult>{};
  final _deviceRows = <String, ValueNotifier<BlueScanResult>>{};
  final events = <BleEvent>[];

  /// Original errors remain available after shutdown suppresses UI updates.
  final cleanupErrors = <Object>[];
  Object? lastConnectionError;

  late final Future<void> initialBluetoothCheck;

  final _gattSession = BleGattSession();
  StreamSubscription<BluetoothGattServiceChange>? _gattChangeSubscription;
  int _gattEpoch = 0;
  Future<void>? _refreshFuture;
  (String, int)? _refreshRequest;
  Future<void> _gattCleanup = Future<void>.value();

  /// Observed GATT failures, including completions from retired sessions.
  final gattErrors = <Object>[];
  final _scanConfiguration = BleScanConfiguration();

  Completer<void>? _initialBluetoothCheck;
  StreamSubscription<BlueBluetoothState>? _bluetoothStateSubscription;
  StreamSubscription<BlueScanResult>? _scanSubscription;
  StreamSubscription<BluetoothConnectionStateChange>? _connectionSubscription;
  Timer? _scanTimer;
  final _releases = <String, Future<void>>{};
  final _ownedDevices = <String>{};
  Future<void>? _shutdown;
  bool _disconnecting = false;
  bool _acceptConnectionEvents = false;
  var _connectionAttempt = 0;
  var _selectionRevision = 0;

  BlueBluetoothState bluetoothState = BlueBluetoothState.unknown;
  bool bluetoothAvailable = false;
  bool availabilityChecked = false;
  bool scanning = false;
  bool connecting = false;
  bool discovering = false;
  Duration scanRemaining = Duration.zero;
  String? selectedDeviceId;
  BlueConnectionState connectionState = BlueConnectionState.disconnected;
  String? status;

  bool _disposed = false;
  bool _notifierDisposed = false;

  List<BluetoothService> get services => _gattSession.services;

  Map<String, Uint8List> get latestValues => _gattSession.latestValues;

  Set<String> get notificationKeys => _gattSession.notificationKeys;

  TextEditingController get serviceFilterController {
    return _scanConfiguration.serviceFilterController;
  }

  TextEditingController get androidReportDelayMillisController {
    return _scanConfiguration.androidReportDelayMillisController;
  }

  TextEditingController get darwinSolicitedServiceUuidsController {
    return _scanConfiguration.darwinSolicitedServiceUuidsController;
  }

  TextEditingController get linuxRssiController {
    return _scanConfiguration.linuxRssiController;
  }

  TextEditingController get linuxPathlossController {
    return _scanConfiguration.linuxPathlossController;
  }

  TextEditingController get linuxPatternController {
    return _scanConfiguration.linuxPatternController;
  }

  TextEditingController get windowsInRangeThresholdController {
    return _scanConfiguration.windowsInRangeThresholdController;
  }

  TextEditingController get windowsOutOfRangeThresholdController {
    return _scanConfiguration.windowsOutOfRangeThresholdController;
  }

  TextEditingController get windowsOutOfRangeTimeoutMillisController {
    return _scanConfiguration.windowsOutOfRangeTimeoutMillisController;
  }

  TextEditingController get windowsSamplingIntervalMillisController {
    return _scanConfiguration.windowsSamplingIntervalMillisController;
  }

  bool? get scanAllowDuplicates => _scanConfiguration.scanAllowDuplicates;

  ScanMode? get scanMode => _scanConfiguration.scanMode;

  AndroidScanMode? get androidScanMode => _scanConfiguration.androidScanMode;

  AndroidScanCallbackType get androidCallbackType {
    return _scanConfiguration.androidCallbackType;
  }

  AndroidScanMatchMode get androidMatchMode {
    return _scanConfiguration.androidMatchMode;
  }

  AndroidScanNumOfMatches? get androidNumOfMatches {
    return _scanConfiguration.androidNumOfMatches;
  }

  bool? get androidLegacy => _scanConfiguration.androidLegacy;

  AndroidScanPhy? get androidPhy => _scanConfiguration.androidPhy;

  bool? get darwinAllowDuplicates => _scanConfiguration.darwinAllowDuplicates;

  LinuxScanTransport get linuxTransport => _scanConfiguration.linuxTransport;

  bool? get linuxDuplicateData => _scanConfiguration.linuxDuplicateData;

  bool? get linuxDiscoverable => _scanConfiguration.linuxDiscoverable;

  WindowsScanMode? get windowsScanMode => _scanConfiguration.windowsScanMode;

  List<BlueScanResult> get discoveredDevices {
    return devices.values.toList();
  }

  /// Create a row listener only when the sliver requests this device. A row
  /// first built after scrolling needs the latest result, not the page snapshot.
  ValueListenable<BlueScanResult> deviceRow(BlueScanResult snapshot) {
    return _deviceRows.putIfAbsent(
      snapshot.deviceId,
      () => ValueNotifier(devices[snapshot.deviceId] ?? snapshot),
    );
  }

  void _disposeDeviceRows() {
    for (final row in _deviceRows.values) {
      row.dispose();
    }
    _deviceRows.clear();
  }

  void _handleScanResult(BlueScanResult result) {
    if (_disposed) return;
    final id = result.deviceId;
    final previous = devices[id];
    final merged = _mergeScanResult(previous: previous, latest: result);
    devices[id] = merged;
    if (previous == null) {
      _log('Found ${_deviceLabel(result)}.', BleEventSeverity.info);
      notifyListeners();
      return;
    }

    _deviceRows[id]?.value = merged;
    // Only the selected name is also displayed outside the scan list.
    if (id == selectedDeviceId && previous.name != merged.name) {
      notifyListeners();
    }
  }

  bool get connected => connectionState == BlueConnectionState.connected;

  Future<void> toggleScan() {
    return scanning ? stopScan() : startScan();
  }

  Future<void> startScan() async {
    if (scanning) {
      return;
    }

    await _cancelScanSubscription();
    _scanTimer?.cancel();
    final scanFilter = _scanConfiguration.scanFilter();
    late final ScanOptions scanOptions;
    try {
      scanOptions = _scanConfiguration.scanOptions();
    } on BleScanOptionParseException catch (error) {
      _setScanOptionError(error.message);
      return;
    }

    _mutate(() {
      _disposeDeviceRows();
      devices.clear();
      scanning = true;
      scanRemaining = scanDuration;
      status = 'Scanning...';
      _log(
        scanFilter.serviceUuids.isEmpty
            ? 'Scan started.'
            : 'Scan started for ${scanFilter.serviceUuids.join(', ')}.',
        BleEventSeverity.info,
      );
      if (scanOptions != ScanOptions.defaults) {
        _log('Scan options: $scanOptions.', BleEventSeverity.info);
      }
    });
    _startScanCountdown();

    _scanSubscription =
        QuickBlue.scanResults(
          scanFilter: scanFilter,
          scanOptions: scanOptions,
        ).listen(
          _handleScanResult,
          onError: (Object error) {
            _scanTimer?.cancel();
            _setError('Scan failed', error);
            _mutate(() {
              scanning = false;
              scanRemaining = Duration.zero;
            });
          },
          onDone: () => _mutate(() {
            _scanTimer?.cancel();
            scanning = false;
            scanRemaining = Duration.zero;
          }),
        );
  }

  Future<void> stopScan({String statusMessage = 'Scan stopped.'}) async {
    if (!scanning && _scanSubscription == null) {
      return;
    }

    _scanTimer?.cancel();
    await _cancelScanSubscription();
    _mutate(() {
      scanning = false;
      scanRemaining = Duration.zero;
      status = statusMessage;
      _log(statusMessage, BleEventSeverity.info);
    });
  }

  Future<void> selectDevice(String deviceId) async {
    if (_disposed || selectedDeviceId == deviceId) {
      return;
    }

    final previousDeviceId = selectedDeviceId;
    final revision = ++_selectionRevision;
    selectedDeviceId = deviceId;
    _refreshRequest = null;
    _invalidateGatt();
    _connectionAttempt++;
    _acceptConnectionEvents = false;
    final release = previousDeviceId == null
        ? Future<void>.value()
        : _releaseDeviceConnection(previousDeviceId);
    await Future.wait([
      _boundedCleanup(_cancelConnectionSubscription()),
      _boundedCleanup(_cancelGattChangeSubscription()),
      _gattCleanup,
    ]);
    if (_disposed || revision != _selectionRevision) {
      await release;
      return;
    }
    final device = QuickBlue.device(deviceId);
    _connectionSubscription = device.connectionStateStream.listen(
      (event) {
        if (!_acceptConnectionEvents ||
            selectedDeviceId != deviceId ||
            revision != _selectionRevision) {
          return;
        }
        _mutate(() {
          connectionState = event.state;
          status = 'Connection ${event.state.value} (${event.status.name}).';
          _log(status!, BleEventSeverity.info);
          if (event.state == BlueConnectionState.disconnected) {
            _refreshRequest = null;
            _invalidateGatt();
          }
        });
      },
      onError: (Object error) {
        if (revision == _selectionRevision && !_disposed) {
          _setError('Connection state failed', error);
        }
      },
    );

    _gattChangeSubscription = device.gattServiceChangedStream.listen(
      (_) {
        if (_disposed ||
            revision != _selectionRevision ||
            _disconnecting ||
            !connected) {
          return;
        }
        _invalidateGatt();
        _mutate(() {
          status = 'GATT database changed.';
        });
        if (connected) {
          _reportCancelError(
            'while refreshing changed GATT database',
            _discoverServices(deviceId),
          );
        }
      },
      onError: (Object error) {
        gattErrors.add(error);
        if (!_disposed &&
            revision == _selectionRevision &&
            !_disconnecting &&
            connected) {
          _setError('GATT changes failed', error);
        }
      },
    );

    _mutate(() {
      selectedDeviceId = deviceId;
      connecting = false;
      discovering = false;
      connectionState = BlueConnectionState.disconnected;
      status = 'Selected ${deviceTitle(deviceId)}.';
      _log(status!, BleEventSeverity.info);
    });
    await release;
  }

  Future<void> connectSelected() async {
    final deviceId = selectedDeviceId;
    if (_disposed ||
        deviceId == null ||
        connecting ||
        connected ||
        _disconnecting) {
      return;
    }
    final attempt = ++_connectionAttempt;
    final cancellation = QuickBlueCancellationToken();

    _mutate(() {
      connecting = true;
      lastConnectionError = null;
      status = 'Connecting...';
      _log('Connecting to ${deviceTitle(deviceId)}.', BleEventSeverity.info);
    });

    try {
      await _connectDevice(deviceId, attempt, cancellation).timeout(
        connectTimeout,
        onTimeout: () {
          cancellation.cancel();
          throw TimeoutException('Connect to $deviceId', connectTimeout);
        },
      );
      if (_isCurrentConnectionAttempt(deviceId, attempt)) {
        _mutate(() {
          connecting = false;
        });
        await _discoverServices(deviceId);
      }
    } on TimeoutException {
      if (_isCurrentConnectionAttempt(deviceId, attempt)) {
        _acceptConnectionEvents = false;
        _mutate(() {
          connecting = false;
          connectionState = BlueConnectionState.disconnected;
          status = 'Connect timed out.';
          _log(
            'Connect timed out for ${deviceTitle(deviceId)}.',
            BleEventSeverity.warning,
          );
        });
        await _releaseDeviceConnection(deviceId);
      }
    } catch (error) {
      if (_isCurrentConnectionAttempt(deviceId, attempt)) {
        lastConnectionError = error;
        _setError('Connect failed', error);
      }
    } finally {
      if (_isCurrentConnectionAttempt(deviceId, attempt)) {
        _mutate(() {
          connecting = false;
        });
      }
    }
  }

  Future<void> disconnectSelected() async {
    final deviceId = selectedDeviceId;
    final revision = _selectionRevision;
    if (_disposed || deviceId == null || !connected || _disconnecting) {
      return;
    }

    _disconnecting = true;
    _acceptConnectionEvents = false;
    _refreshRequest = null;
    _mutate(_invalidateGatt);
    try {
      await _releaseDeviceConnection(deviceId);
      if (_disposed ||
          selectedDeviceId != deviceId ||
          revision != _selectionRevision) {
        return;
      }
      _mutate(() {
        connectionState = BlueConnectionState.disconnected;
        _refreshRequest = null;
        _invalidateGatt();
        status = 'Disconnected.';
        _log(status!, BleEventSeverity.info);
      });
    } catch (error) {
      _setError('Disconnect failed', error);
    } finally {
      _disconnecting = false;
    }
  }

  Future<void> _connectDevice(
    String deviceId,
    int attempt,
    QuickBlueCancellationToken cancellation,
  ) async {
    await stopScan();
    await _releases[deviceId];
    if (cancellation.isCancelled ||
        !_isCurrentConnectionAttempt(deviceId, attempt)) {
      return;
    }
    _ownedDevices.add(deviceId);
    _acceptConnectionEvents = true;
    // The outer deadline includes preparation plus the public terminal wait.
    // Cancellation removes this caller's waiter; explicit release aborts our
    // ownership separately rather than assuming Future.timeout cancels work.
    await QuickBlue.device(deviceId).connect(cancellationToken: cancellation);
  }

  Future<void> discoverServices() async {
    final deviceId = selectedDeviceId;
    if (deviceId == null || !connected || discovering || _disconnecting) {
      return;
    }

    await _discoverServices(deviceId);
  }

  Future<void> _discoverServices(String deviceId) {
    if (_disposed ||
        selectedDeviceId != deviceId ||
        !connected ||
        _disconnecting) {
      return Future<void>.value();
    }
    // A single pending slot coalesces invalidations. The runner is shared even
    // across selections: an old result must settle before new discovery starts.
    _refreshRequest = (deviceId, _selectionRevision);
    _mutate(() => discovering = true);
    return _refreshFuture ??= _runRefreshes();
  }

  Future<void> _runRefreshes() async {
    // Publish _refreshFuture before processing a synchronously queued request.
    await Future<void>.value();
    try {
      while (_refreshRequest != null) {
        final request = _refreshRequest!;
        _refreshRequest = null;
        final (deviceId, selection) = request;
        if (_disposed ||
            selection != _selectionRevision ||
            !connected ||
            _disconnecting) {
          continue;
        }
        _invalidateGatt();
        final epoch = _gattEpoch;
        await _gattCleanup;
        if (!_isCurrentGatt(deviceId, epoch)) continue;
        _mutate(() {
          status = 'Discovering services...';
          _log(status!, BleEventSeverity.info);
        });
        try {
          final result = await QuickBlue.device(deviceId).discoverServices();
          if (_isCurrentGatt(deviceId, epoch)) {
            _mutate(() {
              _gattSession.replaceServices(result);
              status = 'Found ${result.length} service(s).';
              _log(status!, BleEventSeverity.info);
            });
          }
        } catch (error) {
          _gattError('Discover services failed', error, deviceId, epoch);
        }
      }
    } finally {
      _refreshFuture = null;
      _mutate(() => discovering = false);
    }
  }

  bool _isCurrentGatt(String deviceId, int epoch) =>
      !_disposed &&
      !_disconnecting &&
      connected &&
      selectedDeviceId == deviceId &&
      _gattEpoch == epoch;

  bool _ownsGattRow(BluetoothService service, int epoch) =>
      _isCurrentGatt(service.deviceId, epoch) &&
      services.any((row) => identical(row, service));

  void _gattError(String label, Object error, String deviceId, int epoch) {
    gattErrors.add(error);
    if (_isCurrentGatt(deviceId, epoch)) _setError(label, error);
  }

  void _invalidateGatt() {
    _gattEpoch++;
    message = null;
    _gattSession.clear(disposeControllers: true);
    // Taking subscriptions is synchronous: obsolete claims disappear at once.
    // Keep teardown observed and serialize discovery behind it.
    final cancellation = _gattSession.cancelNotifications();
    _gattCleanup = Future.wait([
      _gattCleanup,
      _observeGattCleanup(cancellation),
    ]);
  }

  Future<void> _observeGattCleanup(Future<void> future) async {
    try {
      await future.timeout(deviceSwitchDisconnectTimeout);
    } catch (error) {
      gattErrors.add(error);
    }
  }

  Future<void> _cancelGattChangeSubscription() async {
    final subscription = _gattChangeSubscription;
    _gattChangeSubscription = null;
    await subscription?.cancel();
  }

  bool _isCurrentConnectionAttempt(String deviceId, int attempt) {
    return !_disposed &&
        selectedDeviceId == deviceId &&
        _connectionAttempt == attempt;
  }

  Future<void> _releaseDeviceConnection(String deviceId) {
    final pending = _releases[deviceId];
    if (pending != null) return pending;
    if (!_ownedDevices.remove(deviceId)) return Future<void>.value();
    final release = _performRelease(deviceId);
    _releases[deviceId] = release;
    return release;
  }

  Future<void> _performRelease(String deviceId) async {
    try {
      await QuickBlue.device(
        deviceId,
      ).disconnect(timeout: deviceSwitchDisconnectTimeout);
      _mutate(() {
        _log(
          'Released previous connection for ${deviceTitle(deviceId)}.',
          BleEventSeverity.info,
        );
      });
    } on TimeoutException catch (error) {
      cleanupErrors.add(error);
      _mutate(() {
        _log(
          'Timed out releasing previous connection for ${deviceTitle(deviceId)}.',
          BleEventSeverity.warning,
        );
      });
    } catch (error) {
      cleanupErrors.add(error);
      _mutate(() {
        _log(
          'Release previous connection failed for ${deviceTitle(deviceId)}: '
          '$error',
          BleEventSeverity.warning,
        );
      });
    } finally {
      _releases.remove(deviceId);
    }
  }

  Future<void> readCharacteristic(
    BluetoothService service,
    String characteristicId,
  ) async {
    final epoch = _gattEpoch;
    if (!_ownsGattRow(service, epoch)) {
      return;
    }
    try {
      final characteristic = QuickBlue.device(
        service.deviceId,
      ).characteristic(service.uuid, characteristicId);
      final value = await characteristic.read();
      if (!_isCurrentGatt(service.deviceId, epoch)) return;
      _mutate(() {
        _gattSession.setLatestValue(
          characteristicKey(service.uuid, characteristicId),
          value,
        );
        status = 'Read ${value.length} byte(s).';
        _log(
          'Read ${value.length} byte(s) from $characteristicId.',
          BleEventSeverity.info,
        );
      });
    } catch (error) {
      _gattError('Read failed', error, service.deviceId, epoch);
    }
  }

  Future<void> writeCharacteristic(
    BluetoothService service,
    String characteristicId,
  ) async {
    final epoch = _gattEpoch;
    if (!_ownsGattRow(service, epoch)) {
      return;
    }
    final key = characteristicKey(service.uuid, characteristicId);
    final text = _gattSession.writeTextFor(key);
    if (text.trim().isEmpty) {
      _mutate(() {
        message = 'Enter bytes as hex or text before writing.';
      });
      return;
    }

    try {
      final value = parseBleValue(text);
      final characteristic = QuickBlue.device(
        service.deviceId,
      ).characteristic(service.uuid, characteristicId);
      final characteristicInfo = service.characteristicDetails.firstWhere(
        (candidate) => candidate.uuid == characteristicId,
        orElse: () => BluetoothCharacteristicInfo(uuid: characteristicId),
      );
      final outputProperty =
          writeWithoutResponseFor(key) ||
              (!characteristicInfo.canWriteWithResponse &&
                  characteristicInfo.canWriteWithoutResponse)
          ? BleOutputProperty.withoutResponse
          : BleOutputProperty.withResponse;
      await characteristic.write(value, outputProperty);
      if (!_isCurrentGatt(service.deviceId, epoch)) return;
      _mutate(() {
        status = 'Wrote ${value.length} byte(s).';
        _log(
          'Wrote ${value.length} byte(s) to $characteristicId.',
          BleEventSeverity.info,
        );
      });
    } catch (error) {
      _gattError('Write failed', error, service.deviceId, epoch);
    }
  }

  Future<void> toggleNotify(
    BluetoothService service,
    String characteristicId,
  ) async {
    final epoch = _gattEpoch;
    if (!_ownsGattRow(service, epoch)) {
      return;
    }
    final key = characteristicKey(service.uuid, characteristicId);
    final subscription = _gattSession.takeNotification(key);
    if (subscription != null) {
      try {
        await subscription.cancel();
      } catch (error) {
        _gattError('Notify failed', error, service.deviceId, epoch);
        return;
      }
      if (!_isCurrentGatt(service.deviceId, epoch) ||
          _gattSession.notificationKeys.contains(key)) {
        return;
      }
      _mutate(() {
        status = 'Notifications stopped.';
        _log(
          'Stopped notifications for $characteristicId.',
          BleEventSeverity.info,
        );
      });
      return;
    }

    try {
      final characteristic = QuickBlue.device(
        service.deviceId,
      ).characteristic(service.uuid, characteristicId);
      late final StreamSubscription<Uint8List> newSubscription;
      bool isCurrent() =>
          _isCurrentGatt(service.deviceId, epoch) &&
          _gattSession.ownsNotification(key, newSubscription);

      newSubscription = characteristic.notifications().listen(
        (value) {
          if (!isCurrent()) return;
          _mutate(() {
            _gattSession.setLatestValue(key, value);
            status = 'Notification: ${value.length} byte(s).';
          });
        },
        onError: (Object error) {
          if (!isCurrent()) {
            gattErrors.add(error);
            return;
          }
          _gattSession.takeNotification(key);
          _reportCancelError(
            'while releasing failed notification',
            _observeGattCleanup(newSubscription.cancel()),
          );
          _gattError('Notification failed', error, service.deviceId, epoch);
        },
        onDone: () {
          if (!isCurrent()) return;
          _mutate(() {
            _gattSession.takeNotification(key);
            status = 'Notifications stopped.';
          });
        },
      );
      _mutate(() {
        _gattSession.setNotification(key, newSubscription);
        status = 'Notifications started.';
        _log(
          'Started notifications for $characteristicId.',
          BleEventSeverity.info,
        );
      });
    } catch (error) {
      _gattError('Notify failed', error, service.deviceId, epoch);
    }
  }

  TextEditingController writeControllerFor(String key) {
    return _gattSession.writeControllerFor(key);
  }

  bool writeWithoutResponseFor(String key) {
    return _gattSession.writeWithoutResponseFor(key);
  }

  void setWriteWithoutResponse(String key, bool enabled) {
    _mutate(() {
      _gattSession.setWriteWithoutResponse(key, enabled);
    });
  }

  void setScanAllowDuplicates(bool? value) {
    _mutate(() {
      _scanConfiguration.scanAllowDuplicates = value;
    });
  }

  void setScanMode(ScanMode? value) {
    _mutate(() {
      _scanConfiguration.scanMode = value;
    });
  }

  void setAndroidScanMode(AndroidScanMode? value) {
    _mutate(() {
      _scanConfiguration.androidScanMode = value;
    });
  }

  void setAndroidCallbackType(AndroidScanCallbackType value) {
    _mutate(() {
      _scanConfiguration.androidCallbackType = value;
    });
  }

  void setAndroidMatchMode(AndroidScanMatchMode value) {
    _mutate(() {
      _scanConfiguration.androidMatchMode = value;
    });
  }

  void setAndroidNumOfMatches(AndroidScanNumOfMatches? value) {
    _mutate(() {
      _scanConfiguration.androidNumOfMatches = value;
    });
  }

  void setAndroidLegacy(bool? value) {
    _mutate(() {
      _scanConfiguration.androidLegacy = value;
    });
  }

  void setAndroidPhy(AndroidScanPhy? value) {
    _mutate(() {
      _scanConfiguration.androidPhy = value;
    });
  }

  void setDarwinAllowDuplicates(bool? value) {
    _mutate(() {
      _scanConfiguration.darwinAllowDuplicates = value;
    });
  }

  void setLinuxTransport(LinuxScanTransport value) {
    _mutate(() {
      _scanConfiguration.linuxTransport = value;
    });
  }

  void setLinuxDuplicateData(bool? value) {
    _mutate(() {
      _scanConfiguration.linuxDuplicateData = value;
    });
  }

  void setLinuxDiscoverable(bool? value) {
    _mutate(() {
      _scanConfiguration.linuxDiscoverable = value;
    });
  }

  void setWindowsScanMode(WindowsScanMode? value) {
    _mutate(() {
      _scanConfiguration.windowsScanMode = value;
    });
  }

  String deviceTitle(String deviceId) {
    final name = devices[deviceId]?.name.trim();
    return name == null || name.isEmpty ? deviceId : name;
  }

  String? message;

  void clearMessage() {
    if (message == null) {
      return;
    }
    _mutate(() {
      message = null;
    });
  }

  void clearEvents() {
    _mutate(events.clear);
  }

  Future<void> _cancelScanSubscription() async {
    final subscription = _scanSubscription;
    _scanSubscription = null;
    await subscription?.cancel();
  }

  Future<void> _cancelBluetoothStateSubscription() async {
    final subscription = _bluetoothStateSubscription;
    _bluetoothStateSubscription = null;
    await subscription?.cancel();
  }

  Future<void> _cancelConnectionSubscription() async {
    final subscription = _connectionSubscription;
    _connectionSubscription = null;
    await subscription?.cancel();
  }

  void _setScanOptionError(String text) {
    _mutate(() {
      message = 'Invalid scan option: $text';
      status = 'Invalid scan option.';
      _log(message!, BleEventSeverity.error);
    });
  }

  BlueScanResult _mergeScanResult({
    required BlueScanResult? previous,
    required BlueScanResult latest,
  }) {
    if (previous == null) {
      return latest;
    }

    final name = latest.name.trim().isEmpty ? previous.name : latest.name;
    final serviceUuids = latest.serviceUuids.isEmpty
        ? previous.serviceUuids
        : latest.serviceUuids;
    final serviceData = latest.serviceData.isEmpty
        ? previous.serviceData
        : latest.serviceData;

    return BlueScanResult(
      name: name,
      deviceId: latest.deviceId,
      manufacturerDataHead: latest.manufacturerDataHead,
      manufacturerData: latest.manufacturerData,
      rssi: latest.rssi,
      advertisedDateTime: latest.advertisedDateTime,
      serviceUuids: serviceUuids,
      serviceData: serviceData,
    );
  }

  void _startBluetoothStateUpdates() {
    try {
      _bluetoothStateSubscription = QuickBlue.bluetoothStateStream.listen(
        _handleBluetoothState,
        onError: (Object error) {
          _setError('Bluetooth state failed', error);
          _mutate(() {
            bluetoothState = BlueBluetoothState.unknown;
            bluetoothAvailable = false;
            availabilityChecked = true;
            status = 'Bluetooth state unavailable.';
          });
          _completeInitialBluetoothCheck();
        },
        onDone: _completeInitialBluetoothCheck,
      );
    } catch (error) {
      _setError('Bluetooth state failed', error);
      _mutate(() {
        bluetoothState = BlueBluetoothState.unknown;
        bluetoothAvailable = false;
        availabilityChecked = true;
        status = 'Bluetooth state unavailable.';
      });
      _completeInitialBluetoothCheck();
    }
  }

  void _handleBluetoothState(BlueBluetoothState state) {
    final shouldLog = !availabilityChecked || bluetoothState != state;
    final shouldStopScan = scanning && state != BlueBluetoothState.poweredOn;
    final stateStatus = _bluetoothStateStatus(state);

    _mutate(() {
      bluetoothState = state;
      bluetoothAvailable = state == BlueBluetoothState.poweredOn;
      availabilityChecked = true;
      status = stateStatus;
      if (shouldLog) {
        _log(
          stateStatus,
          bluetoothAvailable ? BleEventSeverity.info : BleEventSeverity.warning,
        );
      }
    });
    _completeInitialBluetoothCheck();

    if (shouldStopScan) {
      stopScan(
        statusMessage: 'Scan stopped because ${_bluetoothStateReason(state)}.',
      ).catchError((Object error, StackTrace stackTrace) {
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: error,
            stack: stackTrace,
            library: 'quick_blue_example',
            context: ErrorDescription(
              'while stopping scan after Bluetooth state changed',
            ),
          ),
        );
      });
    }
  }

  String _bluetoothStateStatus(BlueBluetoothState state) {
    return switch (state) {
      BlueBluetoothState.poweredOn => 'Bluetooth is ready.',
      BlueBluetoothState.poweredOff => 'Bluetooth is off.',
      BlueBluetoothState.unauthorized => 'Bluetooth permission is missing.',
      BlueBluetoothState.unavailable =>
        'Bluetooth is unavailable on this device.',
      BlueBluetoothState.unknown => 'Bluetooth state is unknown.',
    };
  }

  String _bluetoothStateReason(BlueBluetoothState state) {
    return switch (state) {
      BlueBluetoothState.poweredOn => 'Bluetooth is ready',
      BlueBluetoothState.poweredOff => 'Bluetooth is off',
      BlueBluetoothState.unauthorized => 'Bluetooth permission is missing',
      BlueBluetoothState.unavailable => 'Bluetooth is unavailable',
      BlueBluetoothState.unknown => 'Bluetooth state is unknown',
    };
  }

  void _completeInitialBluetoothCheck() {
    final completer = _initialBluetoothCheck;
    if (completer == null || completer.isCompleted) {
      return;
    }
    completer.complete();
  }

  void _startScanCountdown() {
    _scanTimer?.cancel();
    _scanTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      final nextRemaining = scanRemaining - const Duration(seconds: 1);
      if (nextRemaining <= Duration.zero) {
        timer.cancel();
        stopScan(statusMessage: 'Scan completed.').catchError((
          Object error,
          StackTrace stackTrace,
        ) {
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              stack: stackTrace,
              library: 'quick_blue_example',
              context: ErrorDescription('while stopping timed BLE scan'),
            ),
          );
        });
        return;
      }

      _mutate(() {
        scanRemaining = nextRemaining;
      });
    });
  }

  void _setError(String label, Object error) {
    _mutate(() {
      message = '$label: $error';
      status = '$label.';
      _log(message!, BleEventSeverity.error);
    });
  }

  String _deviceLabel(BlueScanResult result) {
    final name = result.name.trim();
    return name.isEmpty ? result.deviceId : name;
  }

  void _log(String text, BleEventSeverity severity) {
    events.insert(
      0,
      BleEvent(timestamp: DateTime.now(), message: text, severity: severity),
    );
    if (events.length > 50) {
      events.removeRange(50, events.length);
    }
  }

  void _mutate(VoidCallback change) {
    if (_disposed) {
      return;
    }
    change();
    notifyListeners();
  }

  void _reportCancelError(String context, Future<void> future) {
    future.catchError((Object error, StackTrace stackTrace) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'quick_blue_example',
          context: ErrorDescription(context),
        ),
      );
    });
  }

  @override
  void dispose() {
    if (_notifierDisposed) return;
    _notifierDisposed = true;
    _reportCancelError('while shutting down BLE explorer', shutdown());
    super.dispose();
  }

  /// Stops UI updates immediately and awaits bounded client-local cleanup.
  /// [dispose] starts this automatically. Repeated calls share completion.
  Future<void> shutdown() => _shutdown ??= _startShutdown();

  Future<void> _startShutdown() async {
    _disposed = true;
    _refreshRequest = null;
    _invalidateGatt();
    _acceptConnectionEvents = false;
    _connectionAttempt++;
    _scanTimer?.cancel();
    final cleanup = <Future<void>>[
      for (final id in _ownedDevices.toList()) _releaseDeviceConnection(id),
      ..._releases.values,
      _cancelBluetoothStateSubscription(),
      _cancelScanSubscription(),
      _cancelConnectionSubscription(),
      _cancelGattChangeSubscription(),
      _gattCleanup,
    ];
    _disposeDeviceRows();
    _scanConfiguration.dispose();
    await Future.wait(cleanup.map(_boundedCleanup));
  }

  Future<void> _boundedCleanup(Future<void> future) async {
    try {
      await future.timeout(deviceSwitchDisconnectTimeout);
    } catch (error) {
      cleanupErrors.add(error);
      _mutate(
        () => _log('BLE cleanup failed: $error', BleEventSeverity.warning),
      );
    }
  }
}

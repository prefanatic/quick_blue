import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:quick_blue/quick_blue.dart';

import 'ble_explorer_controller.dart';
import 'ble_value_codec.dart';

part 'ble_explorer_scan_widgets.dart';
part 'ble_explorer_device_widgets.dart';
part 'ble_explorer_shared_widgets.dart';

typedef ToggleScanCallback = Future<void> Function();
typedef SelectDeviceCallback = void Function(String deviceId);
typedef DeviceActionCallback = Future<void> Function();
typedef CharacteristicActionCallback =
    Future<void> Function(BluetoothService service, String characteristicId);
typedef WriteControllerFactory =
    TextEditingController Function(String characteristicKey);
typedef WriteModeLookup = bool Function(String characteristicKey);
typedef WriteModeChangedCallback =
    void Function(String characteristicKey, bool withoutResponse);
typedef NullableBoolChangedCallback = void Function(bool? value);

const _defaultEventLogHeight = 148.0;
const _minEventLogHeight = 88.0;
const _maxEventLogHeightFraction = 0.6;
const _eventLogHeaderHeight = 36.0;
const _defaultScanPaneWidth = 360.0;
const _minScanPaneWidth = 280.0;
const _maxScanPaneWidth = 560.0;
const _minDetailPaneWidth = 360.0;
const _resizeHandleExtent = 12.0;

class BleExplorerPage extends StatefulWidget {
  const BleExplorerPage({super.key});

  @override
  State<BleExplorerPage> createState() => _BleExplorerPageState();
}

class _BleExplorerPageState extends State<BleExplorerPage> {
  late final BleExplorerController _controller;
  final _eventLog = ValueNotifier((
    expanded: false,
    height: _defaultEventLogHeight,
  ));
  var _scanPaneWidth = _defaultScanPaneWidth;

  @override
  void initState() {
    super.initState();
    _controller = BleExplorerController();
    _controller.addListener(_showControllerMessage);
  }

  @override
  void dispose() {
    _controller.removeListener(_showControllerMessage);
    _eventLog.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _showControllerMessage() {
    final message = _controller.message;
    if (message == null || !mounted) {
      return;
    }

    _controller.clearMessage();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
  }

  void _selectDevice(String deviceId, {required bool openDetail}) {
    final selection =
        (openDetail && _controller.scanning
                ? _controller.stopScan(
                    statusMessage: 'Scan stopped after selection.',
                  )
                : Future<void>.value())
            .then((_) => _controller.selectDevice(deviceId));

    selection
        .then((_) {
          if (!openDetail || !mounted) {
            return;
          }
          _openDeviceDetailRoute();
        })
        .catchError((Object error, StackTrace stackTrace) {
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              stack: stackTrace,
              library: 'quick_blue_example',
              context: ErrorDescription('while selecting BLE device'),
            ),
          );
        });
  }

  void _openDeviceDetailRoute() {
    Navigator.of(context)
        .push(
          MaterialPageRoute<void>(
            builder: (context) => AnimatedBuilder(
              animation: _controller,
              builder: (context, _) {
                final selectedDeviceId = _controller.selectedDeviceId;
                return Scaffold(
                  appBar: AppBar(
                    title: Text(
                      selectedDeviceId == null
                          ? 'Device'
                          : _controller.deviceTitle(selectedDeviceId),
                    ),
                  ),
                  body: SafeArea(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        return _buildDetailSurface(
                          showEventLog: true,
                          maxHeight: constraints.maxHeight,
                        );
                      },
                    ),
                  ),
                );
              },
            ),
          ),
        )
        .catchError((Object error, StackTrace stackTrace) {
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              stack: stackTrace,
              library: 'quick_blue_example',
              context: ErrorDescription('while opening BLE device details'),
            ),
          );
        });
  }

  void _resizeEventLog(double deltaDy, double maxHeight) {
    _eventLog.value = (
      expanded: true,
      height: (_eventLog.value.height - deltaDy)
          .clamp(_minEventLogHeight, _maxEventLogHeight(maxHeight))
          .toDouble(),
    );
  }

  void _resizeScanPane(double deltaDx, double maxWidth) {
    setState(() {
      _scanPaneWidth = (_scanPaneWidth + deltaDx)
          .clamp(_minScanPaneWidth, _maxScanPaneWidthFor(maxWidth))
          .toDouble();
    });
  }

  void _toggleEventLogExpanded() {
    final log = _eventLog.value;
    _eventLog.value = (expanded: !log.expanded, height: log.height);
  }

  double _maxEventLogHeight(double maxHeight) {
    return (maxHeight * _maxEventLogHeightFraction)
        .clamp(_minEventLogHeight, double.infinity)
        .toDouble();
  }

  double _maxScanPaneWidthFor(double maxWidth) {
    final availableWidth = maxWidth - _resizeHandleExtent - _minDetailPaneWidth;
    return availableWidth
        .clamp(_minScanPaneWidth, _maxScanPaneWidth)
        .toDouble();
  }

  Widget _buildResizableEventLog({required double maxHeight}) {
    return ValueListenableBuilder(
      valueListenable: _eventLog,
      builder: (context, log, _) {
        final eventLogHeight = log.height
            .clamp(_minEventLogHeight, _maxEventLogHeight(maxHeight))
            .toDouble();
        return Column(
          children: [
            if (log.expanded)
              _ResizeHandle(
                key: const ValueKey('ble_events_resize_handle'),
                axis: Axis.vertical,
                onDragUpdate: (delta) => _resizeEventLog(delta, maxHeight),
              ),
            SizedBox(
              key: const ValueKey('ble_events_panel'),
              height: log.expanded ? eventLogHeight : _eventLogHeaderHeight,
              child: _EventLogPanel(
                events: _controller.events,
                expanded: log.expanded,
                onToggleExpanded: _toggleEventLogExpanded,
                onClear: _controller.clearEvents,
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildScanSurface({required bool openDetailOnSelect}) {
    return _ScanPane(
      availabilityChecked: _controller.availabilityChecked,
      bluetoothState: _controller.bluetoothState,
      bluetoothAvailable: _controller.bluetoothAvailable,
      scanning: _controller.scanning,
      scanRemaining: _controller.scanRemaining,
      devices: _controller.discoveredDevices,
      deviceRow: _controller.deviceRow,
      selectedDeviceId: _controller.selectedDeviceId,
      serviceFilterController: _controller.serviceFilterController,
      options: _controller,
      onToggleScan: _controller.toggleScan,
      onSelectDevice: (deviceId) =>
          _selectDevice(deviceId, openDetail: openDetailOnSelect),
    );
  }

  Widget _buildDetailSurface({required bool showEventLog, double? maxHeight}) {
    final selectedDeviceId = _controller.selectedDeviceId;
    final detailPane = _DevicePane(
      deviceId: selectedDeviceId,
      title: selectedDeviceId == null
          ? null
          : _controller.deviceTitle(selectedDeviceId),
      connectionState: _controller.connectionState,
      connecting: _controller.connecting,
      discovering: _controller.discovering,
      services: _controller.services,
      latestValues: _controller.latestValues,
      notificationKeys: _controller.notificationKeys,
      status: _controller.status,
      onConnect: _controller.connectSelected,
      onDisconnect: _controller.disconnectSelected,
      onDiscoverServices: _controller.discoverServices,
      onRead: _controller.readCharacteristic,
      onWrite: _controller.writeCharacteristic,
      onToggleNotify: _controller.toggleNotify,
      writeControllerFor: _controller.writeControllerFor,
      writeWithoutResponseFor: _controller.writeWithoutResponseFor,
      onWriteModeChanged: _controller.setWriteWithoutResponse,
    );

    if (!showEventLog) {
      return detailPane;
    }

    assert(maxHeight != null);
    return Column(
      children: [
        Expanded(child: detailPane),
        _buildResizableEventLog(maxHeight: maxHeight!),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        return Scaffold(
          body: SafeArea(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final wide = constraints.maxWidth >= 900;
                if (!wide) {
                  return Column(
                    children: [
                      Expanded(
                        child: _buildScanSurface(openDetailOnSelect: true),
                      ),
                      _buildResizableEventLog(maxHeight: constraints.maxHeight),
                    ],
                  );
                }

                final scanPaneWidth = _scanPaneWidth
                    .clamp(
                      _minScanPaneWidth,
                      _maxScanPaneWidthFor(constraints.maxWidth),
                    )
                    .toDouble();
                return Column(
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          SizedBox(
                            key: const ValueKey('ble_scan_pane'),
                            width: scanPaneWidth,
                            child: _buildScanSurface(openDetailOnSelect: false),
                          ),
                          _ResizeHandle(
                            key: const ValueKey('ble_scan_resize_handle'),
                            axis: Axis.horizontal,
                            onDragUpdate: (delta) =>
                                _resizeScanPane(delta, constraints.maxWidth),
                          ),
                          Expanded(
                            child: _buildDetailSurface(showEventLog: false),
                          ),
                        ],
                      ),
                    ),
                    _buildResizableEventLog(maxHeight: constraints.maxHeight),
                  ],
                );
              },
            ),
          ),
        );
      },
    );
  }
}

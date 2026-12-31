#include "include/quick_blue_windows/quick_blue_windows_plugin.h"

// This must be included before many other Windows headers.
#include <windows.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Storage.Streams.h>
#include <winrt/Windows.Devices.Radios.h>
#include <winrt/Windows.Devices.Enumeration.h>
#include <winrt/Windows.Devices.Bluetooth.h>
#include <winrt/Windows.Devices.Bluetooth.Advertisement.h>
#include <winrt/Windows.Devices.Bluetooth.GenericAttributeProfile.h>

#include <flutter/event_channel.h>
#include <flutter/event_stream_handler_functions.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <chrono>
#include <cctype>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

#include "connection_ownership.h"
#include "messages.g.h"

#define GUID_FORMAT "%08x-%04hx-%04hx-%02hhx%02hhx-%02hhx%02hhx%02hhx%02hhx%02hhx%02hhx"
#define GUID_ARG(guid) guid.Data1, guid.Data2, guid.Data3, guid.Data4[0], guid.Data4[1], guid.Data4[2], guid.Data4[3], guid.Data4[4], guid.Data4[5], guid.Data4[6], guid.Data4[7]

namespace {

/// Extracts the `name` argument of a stream handler payload. Returns an empty
/// string when the payload is missing or is not a map with a string `name`,
/// instead of letting std::get throw std::bad_variant_access out of the handler.
std::string StreamNameFromArguments(const flutter::EncodableValue* arguments) {
  if (arguments == nullptr) {
    return std::string();
  }
  const auto* args = std::get_if<flutter::EncodableMap>(arguments);
  if (args == nullptr) {
    return std::string();
  }
  const auto entry = args->find(flutter::EncodableValue("name"));
  if (entry == args->end()) {
    return std::string();
  }
  const auto* name = std::get_if<std::string>(&entry->second);
  return name == nullptr ? std::string() : *name;
}

using namespace winrt::Windows::Foundation;
using namespace winrt::Windows::Foundation::Collections;
using namespace winrt::Windows::Storage::Streams;
using namespace winrt::Windows::Devices::Radios;
using namespace winrt::Windows::Devices::Bluetooth;
using namespace winrt::Windows::Devices::Bluetooth::Advertisement;
using namespace winrt::Windows::Devices::Bluetooth::GenericAttributeProfile;

using flutter::CustomEncodableValue;
using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

using quick_blue_windows::ErrorOr;
using quick_blue_windows::FlutterError;
using quick_blue_windows::PlatformBleInputProperty;
using quick_blue_windows::PlatformBleOutputProperty;
using quick_blue_windows::PlatformCharacteristic;
using quick_blue_windows::PlatformCharacteristicValueChanged;
using quick_blue_windows::PlatformConnectionState;
using quick_blue_windows::PlatformConnectionStateChange;
using quick_blue_windows::PlatformGattStatus;
using quick_blue_windows::PlatformGattServiceChange;
using quick_blue_windows::PlatformServiceDiscovered;
using quick_blue_windows::PlatformWindowsScanMode;
using quick_blue_windows::PlatformWindowsScanOptions;
using quick_blue_windows::PlatformWindowsSignalStrengthFilter;
using quick_blue_windows::QuickBlueApi;
using quick_blue_windows::QuickBlueFlutterApi;

constexpr uint8_t kServiceData16BitUuid = 0x16;
constexpr uint8_t kServiceData32BitUuid = 0x20;
constexpr uint8_t kServiceData128BitUuid = 0x21;
constexpr uint8_t kManufacturerSpecificData = 0xff;

std::vector<uint8_t> to_bytevc(IBuffer buffer) {
  auto reader = DataReader::FromBuffer(buffer);
  auto result = std::vector<uint8_t>(reader.UnconsumedBufferLength());
  reader.ReadBytes(result);
  return result;
}

IBuffer from_bytevc(const std::vector<uint8_t>& bytes) {
  auto writer = DataWriter();
  writer.WriteBytes(bytes);
  return writer.DetachBuffer();
}

std::string to_uuidstr(winrt::guid guid) {
  char chars[36 + 1];
  sprintf_s(chars, GUID_FORMAT, GUID_ARG(guid));
  return std::string{chars};
}

std::string to_lower(std::string value) {
  std::transform(value.begin(), value.end(), value.begin(), [](unsigned char c) {
    return static_cast<char>(std::tolower(c));
  });
  return value;
}

std::string normalize_bluetooth_uuid(std::string uuid) {
  uuid = to_lower(uuid);
  if (uuid.size() >= 2 && uuid.front() == '{' && uuid.back() == '}') {
    uuid = uuid.substr(1, uuid.size() - 2);
  }
  if (uuid.size() == 4) {
    return "0000" + uuid + "-0000-1000-8000-00805f9b34fb";
  }
  if (uuid.size() == 8) {
    return uuid + "-0000-1000-8000-00805f9b34fb";
  }
  return uuid;
}

std::string bluetooth_base_uuid_from_little_endian(uint32_t value) {
  char chars[36 + 1];
  sprintf_s(chars, "%08x-0000-1000-8000-00805f9b34fb", value);
  return std::string{chars};
}

bool has_property(GattCharacteristicProperties properties,
                  GattCharacteristicProperties property) {
  return (static_cast<uint32_t>(properties) & static_cast<uint32_t>(property)) !=
         0;
}

PlatformCharacteristic to_characteristic_info(GattCharacteristic characteristic) {
  auto properties = characteristic.CharacteristicProperties();
  return PlatformCharacteristic(
      to_uuidstr(characteristic.Uuid()),
      has_property(properties, GattCharacteristicProperties::Read),
      has_property(properties, GattCharacteristicProperties::Write),
      has_property(properties, GattCharacteristicProperties::WriteWithoutResponse),
      has_property(properties, GattCharacteristicProperties::Notify),
      has_property(properties, GattCharacteristicProperties::Indicate));
}

BluetoothLEScanningMode to_bluetooth_le_scanning_mode(
    PlatformWindowsScanMode mode) {
  switch (mode) {
    case PlatformWindowsScanMode::kPassive:
      return BluetoothLEScanningMode::Passive;
    case PlatformWindowsScanMode::kActive:
      return BluetoothLEScanningMode::Active;
    case PlatformWindowsScanMode::kNone:
      return BluetoothLEScanningMode::None;
  }
  return BluetoothLEScanningMode::Passive;
}

TimeSpan milliseconds_to_timespan(int64_t milliseconds) {
  return std::chrono::milliseconds(milliseconds);
}

void apply_signal_strength_filter(
    BluetoothLEAdvertisementWatcher watcher,
    const PlatformWindowsSignalStrengthFilter& filter) {
  auto native_filter = BluetoothSignalStrengthFilter();
  if (const auto* value = filter.in_range_threshold_in_d_bm()) {
    native_filter.InRangeThresholdInDBm(static_cast<int16_t>(*value));
  }
  if (const auto* value = filter.out_of_range_threshold_in_d_bm()) {
    native_filter.OutOfRangeThresholdInDBm(static_cast<int16_t>(*value));
  }
  if (const auto* value = filter.out_of_range_timeout_millis()) {
    native_filter.OutOfRangeTimeout(milliseconds_to_timespan(*value));
  }
  if (const auto* value = filter.sampling_interval_millis()) {
    native_filter.SamplingInterval(milliseconds_to_timespan(*value));
  }
  watcher.SignalStrengthFilter(native_filter);
}

void apply_scan_options(BluetoothLEAdvertisementWatcher watcher,
                        const PlatformWindowsScanOptions* options) {
  if (!options) {
    return;
  }
  if (const auto* scanning_mode = options->scanning_mode()) {
    watcher.ScanningMode(to_bluetooth_le_scanning_mode(*scanning_mode));
  }
  if (const auto* signal_strength_filter = options->signal_strength_filter()) {
    apply_signal_strength_filter(watcher, *signal_strength_filter);
  }
}

std::string characteristic_cache_key(const std::string& service,
                                     const std::string& characteristic) {
  return normalize_bluetooth_uuid(service) + "|" +
         normalize_bluetooth_uuid(characteristic);
}

std::vector<uint8_t> parse_manufacturer_data(
    BluetoothLEManufacturerData manufacturer_data) {
  std::vector<uint8_t> result;
  auto company_id = manufacturer_data.CompanyId();
  result.push_back(static_cast<uint8_t>(company_id & 0xff));
  result.push_back(static_cast<uint8_t>((company_id >> 8) & 0xff));
  auto data = to_bytevc(manufacturer_data.Data());
  result.insert(result.end(), data.begin(), data.end());
  return result;
}

std::vector<uint8_t> parse_manufacturer_data_head(
    BluetoothLEAdvertisement advertisement) {
  if (advertisement.ManufacturerData().Size() == 0) {
    return std::vector<uint8_t>();
  }
  return parse_manufacturer_data(advertisement.ManufacturerData().GetAt(0));
}

EncodableList parse_service_uuids(BluetoothLEAdvertisement advertisement) {
  EncodableList service_uuids;
  for (const auto& uuid : advertisement.ServiceUuids()) {
    service_uuids.push_back(EncodableValue(to_uuidstr(uuid)));
  }
  return service_uuids;
}

EncodableMap parse_service_data(BluetoothLEAdvertisement advertisement) {
  EncodableMap service_data;
  for (const auto& section : advertisement.DataSections()) {
    auto bytes = to_bytevc(section.Data());
    std::string uuid;
    size_t value_start = 0;

    if (section.DataType() == kServiceData16BitUuid && bytes.size() >= 2) {
      const auto value = static_cast<uint32_t>(bytes[0]) |
                         (static_cast<uint32_t>(bytes[1]) << 8);
      uuid = bluetooth_base_uuid_from_little_endian(value);
      value_start = 2;
    } else if (section.DataType() == kServiceData32BitUuid &&
               bytes.size() >= 4) {
      const auto value = static_cast<uint32_t>(bytes[0]) |
                         (static_cast<uint32_t>(bytes[1]) << 8) |
                         (static_cast<uint32_t>(bytes[2]) << 16) |
                         (static_cast<uint32_t>(bytes[3]) << 24);
      uuid = bluetooth_base_uuid_from_little_endian(value);
      value_start = 4;
    } else if (section.DataType() == kServiceData128BitUuid &&
               bytes.size() >= 16) {
      // Service Data carries all 16 UUID octets least-significant first.
      std::reverse(bytes.begin(), bytes.begin() + 16);
      winrt::guid guid;
      guid.Data1 = static_cast<uint32_t>(bytes[3]) |
                   (static_cast<uint32_t>(bytes[2]) << 8) |
                   (static_cast<uint32_t>(bytes[1]) << 16) |
                   (static_cast<uint32_t>(bytes[0]) << 24);
      guid.Data2 = static_cast<uint16_t>(bytes[5]) |
                   (static_cast<uint16_t>(bytes[4]) << 8);
      guid.Data3 = static_cast<uint16_t>(bytes[7]) |
                   (static_cast<uint16_t>(bytes[6]) << 8);
      std::copy(bytes.begin() + 8, bytes.begin() + 16, guid.Data4);
      uuid = to_uuidstr(guid);
      value_start = 16;
    }

    if (!uuid.empty()) {
      service_data.insert_or_assign(
          EncodableValue(uuid),
          EncodableValue(std::vector<uint8_t>(bytes.begin() + value_start,
                                              bytes.end())));
    }
  }
  return service_data;
}

uint64_t parse_bluetooth_address(const std::string& device_id) {
  size_t parsed = 0;
  auto address = std::stoull(device_id, &parsed);
  if (parsed != device_id.size()) {
    throw std::invalid_argument("Invalid deviceId: " + device_id);
  }
  return address;
}

FlutterError illegal_argument(const std::string& message) {
  return FlutterError("IllegalArgument", message);
}

FlutterError gatt_error(const std::string& operation,
                        GattCommunicationStatus status) {
  return FlutterError(operation + "Failed",
                      operation + " failed with GATT status " +
                          std::to_string(static_cast<int32_t>(status)) + ".",
                      flutter::EncodableValue(static_cast<int32_t>(status)));
}

struct BluetoothDeviceAgent {
  const uint64_t address;
  bool closed = false;
  uint64_t revision = 0;
  BluetoothLEDevice device;
  GattSession gattSession{nullptr};
  winrt::event_token connectionStatusChangedToken;
  winrt::event_token gattServicesChangedToken;
  std::map<std::string, GattDeviceService> gattServices;
  std::map<std::string, GattCharacteristic> gattCharacteristics;
  std::map<std::string, winrt::event_token> valueChangedTokens;

  BluetoothDeviceAgent(uint64_t address,
                       BluetoothLEDevice device,
                       GattSession gattSession,
                       winrt::event_token connectionStatusChangedToken,
                       winrt::event_token gattServicesChangedToken)
      : address(address),
        device(device),
        gattSession(gattSession),
        connectionStatusChangedToken(connectionStatusChangedToken),
        gattServicesChangedToken(gattServicesChangedToken) {}

  ~BluetoothDeviceAgent() { device = nullptr; }

  void RemoveValueChangedHandler(const std::string& key,
                                 const GattCharacteristic& characteristic) {
    auto token = valueChangedTokens.find(key);
    if (token == valueChangedTokens.end()) return;
    characteristic.ValueChanged(token->second);
    valueChangedTokens.erase(token);
  }

  void RemoveValueChangedHandlers() {
    for (const auto& token : valueChangedTokens) {
      const auto characteristic = gattCharacteristics.find(token.first);
      if (characteristic != gattCharacteristics.end()) {
        characteristic->second.ValueChanged(token.second);
      }
    }
    valueChangedTokens.clear();
  }

  IAsyncOperation<GattDeviceService> GetServiceAsync(std::string service) {
    service = normalize_bluetooth_uuid(service);
    auto cached = gattServices.find(service);
    if (cached != gattServices.end()) {
      co_return cached->second;
    }

    const auto before = revision;
    auto serviceResult = co_await device.GetGattServicesAsync();
    if (closed || before != revision) co_return nullptr;
    if (serviceResult.Status() != GattCommunicationStatus::Success) {
      if (serviceResult.Status() == GattCommunicationStatus::AccessDenied) {
        throw winrt::hresult_access_denied();
      }
      throw winrt::hresult_error(E_FAIL, L"GATT lookup failed");
    }

    for (auto s : serviceResult.Services()) {
      if (to_uuidstr(s.Uuid()) == service) {
        gattServices.insert(std::make_pair(service, s));
        co_return s;
      }
    }
    co_return nullptr;
  }

  IAsyncOperation<GattCharacteristic> GetCharacteristicAsync(
      std::string service, std::string characteristic) {
    service = normalize_bluetooth_uuid(service);
    characteristic = normalize_bluetooth_uuid(characteristic);
    const auto cache_key = characteristic_cache_key(service, characteristic);
    auto cached = gattCharacteristics.find(cache_key);
    if (cached != gattCharacteristics.end()) {
      co_return cached->second;
    }

    const auto before = revision;
    auto gattService = co_await GetServiceAsync(service);
    if (closed || before != revision) co_return nullptr;
    if (!gattService) {
      co_return nullptr;
    }

    auto characteristicResult = co_await gattService.GetCharacteristicsAsync();
    if (closed || before != revision) co_return nullptr;
    if (characteristicResult.Status() != GattCommunicationStatus::Success) {
      if (characteristicResult.Status() == GattCommunicationStatus::AccessDenied) {
        throw winrt::hresult_access_denied();
      }
      throw winrt::hresult_error(E_FAIL, L"GATT lookup failed");
    }

    for (auto c : characteristicResult.Characteristics()) {
      if (to_uuidstr(c.Uuid()) == characteristic) {
        gattCharacteristics.insert(std::make_pair(cache_key, c));
        co_return c;
      }
    }
    co_return nullptr;
  }
};

class QuickBlueWindowsPlugin : public flutter::Plugin,
                               public flutter::StreamHandler<EncodableValue>,
                               public QuickBlueApi {
 public:
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar);

  explicit QuickBlueWindowsPlugin(flutter::BinaryMessenger* binary_messenger);

  virtual ~QuickBlueWindowsPlugin();

 private:
  using ConnectionOwnership =
      quick_blue_windows::internal::ConnectionOwnership<
          uint64_t,
          QuickBlueWindowsPlugin*,
          std::string,
          PlatformBleInputProperty>;

  static ConnectionOwnership connection_ownership_;
  bool DetachConnection(uint64_t bluetooth_address);
  void TransferConnection(uint64_t bluetooth_address,
                          QuickBlueWindowsPlugin* new_host);
  static winrt::fire_and_forget DisableNotifications(
      std::shared_ptr<BluetoothDeviceAgent> agent,
      std::vector<std::string> characteristic_keys);
  void IsBluetoothAvailable(std::function<void(ErrorOr<bool>)> result) override;
  std::optional<FlutterError> StartScan(
      const EncodableList* service_uuids,
      const EncodableMap* manufacturer_data,
      const int64_t* rssi,
      const PlatformWindowsScanOptions* options) override;
  std::optional<FlutterError> StopScan() override;
  void ConnectedDeviceIds(
      const EncodableList& service_uuids,
      std::function<void(ErrorOr<EncodableList>)> result) override;
  std::optional<FlutterError> Connect(const std::string& device_id) override;
  std::optional<FlutterError> Disconnect(const std::string& device_id) override;
  void DiscoverServices(
      const std::string& device_id,
      std::function<void(std::optional<FlutterError> reply)> result) override;
  void SetNotifiable(
      const std::string& device_id,
      const std::string& service,
      const std::string& characteristic,
      const PlatformBleInputProperty& ble_input_property,
      std::function<void(std::optional<FlutterError> reply)> result) override;
  void ReadValue(const std::string& device_id,
                 const std::string& service,
                 const std::string& characteristic,
                 std::function<void(ErrorOr<std::vector<uint8_t>> reply)> result)
      override;
  void WriteValue(const std::string& device_id,
                  const std::string& service,
                  const std::string& characteristic,
                  const std::vector<uint8_t>& value,
                  const PlatformBleOutputProperty& ble_output_property,
                  std::function<void(std::optional<FlutterError> reply)> result)
      override;
  void RequestMtu(const std::string& device_id,
                  int64_t expected_mtu,
                  std::function<void(ErrorOr<int64_t> reply)> result) override;

  std::unique_ptr<flutter::StreamHandlerError<>> OnListenInternal(
      const EncodableValue* arguments,
      std::unique_ptr<flutter::EventSink<>>&& events) override;
  std::unique_ptr<flutter::StreamHandlerError<>> OnCancelInternal(
      const EncodableValue* arguments) override;

  flutter::BinaryMessenger* binary_messenger_;
  std::unique_ptr<QuickBlueFlutterApi> flutter_api_;

  std::unique_ptr<flutter::EventSink<EncodableValue>> scan_result_sink_;

  std::shared_ptr<int> lifetime_ = std::make_shared<int>(0);

  BluetoothLEAdvertisementWatcher bluetoothLEWatcher{nullptr};
  winrt::event_token bluetoothLEWatcherReceivedToken;
  std::set<std::string> serviceUuidFilter;
  std::map<uint16_t, std::vector<uint8_t>> manufacturerDataFilter;
  std::optional<int64_t> rssiFilter;
  void BluetoothLEWatcher_Received(BluetoothLEAdvertisementWatcher sender,
                                   BluetoothLEAdvertisementReceivedEventArgs args);
  bool MatchesScanFilters(BluetoothLEAdvertisementReceivedEventArgs args);
  void SendScanResult(BluetoothLEAdvertisementReceivedEventArgs args);

  std::map<uint64_t, std::shared_ptr<BluetoothDeviceAgent>> connectedDevices{};

  std::shared_ptr<BluetoothDeviceAgent> FindConnectedDevice(uint64_t address);

  template <typename Method, typename Reply, typename... Args>
  void DispatchGatt(const std::string& device_id, Method method,
                    const Reply& result, const Args&... args) {
    try {
      auto device = FindConnectedDevice(parse_bluetooth_address(device_id));
      if (!device) {
        result(illegal_argument("Unknown deviceId: " + device_id));
        return;
      }
      // Keep the original reply available if dispatch throws synchronously.
      (this->*method)(std::move(device), args..., result);
    } catch (const std::exception& error) {
      result(illegal_argument(error.what()));
    }
  }

  winrt::fire_and_forget ConnectAsync(uint64_t bluetoothAddress);
  void BluetoothLEDevice_ConnectionStatusChanged(BluetoothLEDevice sender,
                                                 IInspectable args);
  void BluetoothLEDevice_GattServicesChanged(BluetoothLEDevice sender,
                                             IInspectable args);
  bool CleanConnection(uint64_t bluetoothAddress);
  // The coroutine owns both agent and reply. A retired operation must not
  // publish into a replacement connection or a new service database.
  template <typename Reply>
  auto OperationGuard(const std::shared_ptr<BluetoothDeviceAgent>& agent,
                      Reply& reply) {
    return connection_ownership_.OperationGuard(
        this, lifetime_, agent,
        [this, agent] { return FindConnectedDevice(agent->address) == agent; },
        [&reply] { reply(FlutterError("Cancelled", "GATT operation retired")); });
  }

  winrt::fire_and_forget DiscoverServicesAsync(
      std::shared_ptr<BluetoothDeviceAgent> agent,
      std::function<void(std::optional<FlutterError> reply)> result);
  winrt::fire_and_forget SetNotifiableAsync(
      std::shared_ptr<BluetoothDeviceAgent> agent,
      std::string service,
      std::string characteristic,
      PlatformBleInputProperty bleInputProperty,
      std::function<void(std::optional<FlutterError> reply)> result);
  winrt::fire_and_forget RequestMtuAsync(
      std::shared_ptr<BluetoothDeviceAgent> agent,
      std::function<void(ErrorOr<int64_t> reply)> result);
  winrt::fire_and_forget ReadValueAsync(
      std::shared_ptr<BluetoothDeviceAgent> agent,
      std::string service,
      std::string characteristic,
      std::function<void(ErrorOr<std::vector<uint8_t>> reply)> result);
  winrt::fire_and_forget WriteValueAsync(
      std::shared_ptr<BluetoothDeviceAgent> agent,
      std::string service,
      std::string characteristic,
      std::vector<uint8_t> value,
      PlatformBleOutputProperty bleOutputProperty,
      std::function<void(std::optional<FlutterError> reply)> result);
  void GattCharacteristic_ValueChanged(GattCharacteristic sender,
                                       GattValueChangedEventArgs args);

  /// Resolves the engines sharing `deviceId`'s connection and invokes `send`
  /// with each one's FlutterApi.
  template <typename Send>
  void BroadcastToConnectionClients(const std::string& deviceId, Send&& send);

  void SendConnectionState(std::string deviceId,
                           PlatformConnectionState state,
                           PlatformGattStatus status);
  void SendServiceDiscovered(std::string deviceId,
                             std::string serviceUuid,
                             EncodableList characteristics);
  void SendServiceDiscoveryComplete(std::string deviceId);
  void SendGattServicesChanged(std::string deviceId);
  void SendCharacteristicValue(std::string deviceId,
                               std::string serviceUuid,
                               std::string characteristicId,
                               std::vector<uint8_t> value);
};

QuickBlueWindowsPlugin::ConnectionOwnership
    QuickBlueWindowsPlugin::connection_ownership_;

void QuickBlueWindowsPlugin::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows* registrar) {
  auto event_scan_result =
      std::make_unique<flutter::EventChannel<EncodableValue>>(
          registrar->messenger(), "quick_blue/event.scanResult",
          &flutter::StandardMethodCodec::GetInstance());

  auto plugin =
      std::make_unique<QuickBlueWindowsPlugin>(registrar->messenger());

  QuickBlueApi::SetUp(registrar->messenger(), plugin.get());

  auto handler = std::make_unique<flutter::StreamHandlerFunctions<>>(
      [plugin_pointer = plugin.get()](
          const EncodableValue* arguments,
          std::unique_ptr<flutter::EventSink<>>&& events)
          -> std::unique_ptr<flutter::StreamHandlerError<>> {
        return plugin_pointer->OnListen(arguments, std::move(events));
      },
      [plugin_pointer = plugin.get()](const EncodableValue* arguments)
          -> std::unique_ptr<flutter::StreamHandlerError<>> {
        return plugin_pointer->OnCancel(arguments);
      });
  event_scan_result->SetStreamHandler(std::move(handler));

  registrar->AddPlugin(std::move(plugin));
}

QuickBlueWindowsPlugin::QuickBlueWindowsPlugin(
    flutter::BinaryMessenger* binary_messenger)
    : binary_messenger_(binary_messenger),
      flutter_api_(std::make_unique<QuickBlueFlutterApi>(binary_messenger)) {}

QuickBlueWindowsPlugin::~QuickBlueWindowsPlugin() {
  lifetime_.reset();
  StopScan();
  for (const auto address : connection_ownership_.DeviceIdsFor(this)) {
    DetachConnection(address);
  }
  QuickBlueApi::SetUp(binary_messenger_, nullptr);
}

bool QuickBlueWindowsPlugin::DetachConnection(uint64_t bluetooth_address) {
  auto plan = connection_ownership_.Detach(bluetooth_address, this);
  if (!plan.has_value()) {
    return false;
  }
  if (plan->final_client) {
    CleanConnection(bluetooth_address);
  } else if (plan->new_host != nullptr) {
    TransferConnection(bluetooth_address, plan->new_host);
  }
  if (!plan->final_client && !plan->notifications_to_disable.empty()) {
    const auto& devices = plan->notification_host->connectedDevices;
    auto it = devices.find(bluetooth_address);
    if (it != devices.end()) {
      DisableNotifications(it->second, std::move(plan->notifications_to_disable));
    }
  }
  return true;
}

void QuickBlueWindowsPlugin::TransferConnection(
    uint64_t bluetooth_address,
    QuickBlueWindowsPlugin* new_host) {
  auto node = connectedDevices.extract(bluetooth_address);
  if (node.empty()) {
    new_host->ConnectAsync(bluetooth_address);
    return;
  }
  auto agent = std::move(node.mapped());
  agent->device.ConnectionStatusChanged(agent->connectionStatusChangedToken);
  agent->connectionStatusChangedToken = agent->device.ConnectionStatusChanged(
      {new_host,
       &QuickBlueWindowsPlugin::BluetoothLEDevice_ConnectionStatusChanged});
  agent->device.GattServicesChanged(agent->gattServicesChangedToken);
  agent->gattServicesChangedToken = agent->device.GattServicesChanged(
      {new_host, &QuickBlueWindowsPlugin::BluetoothLEDevice_GattServicesChanged});
  for (auto& token : agent->valueChangedTokens) {
    const auto characteristic = agent->gattCharacteristics.find(token.first);
    if (characteristic == agent->gattCharacteristics.end()) {
      continue;
    }
    characteristic->second.ValueChanged(token.second);
    token.second = characteristic->second.ValueChanged(
        {new_host, &QuickBlueWindowsPlugin::GattCharacteristic_ValueChanged});
  }
  new_host->connectedDevices[bluetooth_address] = std::move(agent);
}

winrt::fire_and_forget QuickBlueWindowsPlugin::DisableNotifications(
    std::shared_ptr<BluetoothDeviceAgent> agent,
    std::vector<std::string> characteristic_keys) {
  const auto revision = agent->revision;
  for (const auto& key : characteristic_keys) {
    if (agent->closed || agent->revision != revision) co_return;
    const auto characteristic = agent->gattCharacteristics.find(key);
    if (characteristic == agent->gattCharacteristics.end()) continue;
    const auto ticket =
        connection_ownership_.BeginNotificationCleanup(agent->address, key);
    if (!ticket) continue;
    bool success = false;
    try {
      agent->RemoveValueChangedHandler(key, characteristic->second);
      const auto status = co_await characteristic->second
          .WriteClientCharacteristicConfigurationDescriptorAsync(
              GattClientCharacteristicConfigurationDescriptorValue::None);
      success = status == GattCommunicationStatus::Success;
      if (!success) {
        const auto message =
            "Failed to disable notifications for a detached engine (status " +
            std::to_string(static_cast<int>(status)) + ")\n";
        OutputDebugStringA(message.c_str());
      }
    } catch (const winrt::hresult_error& error) {
      OutputDebugString(error.message().c_str());
    }
    connection_ownership_.FinishNotificationChange(
        agent->address, key, ticket, success);
  }
}

winrt::fire_and_forget QueryAvailability(
    std::function<void(ErrorOr<bool>)> result) {
  try {
    auto adapter = co_await BluetoothAdapter::GetDefaultAsync();
    if (!adapter) {
      result(false);
      co_return;
    }
    auto radio = co_await adapter.GetRadioAsync();
    result(radio && radio.State() == RadioState::On);
  } catch (const winrt::hresult_error&) {
    result(false);
  }
}

void QuickBlueWindowsPlugin::IsBluetoothAvailable(
    std::function<void(ErrorOr<bool>)> result) {
  QueryAvailability(std::move(result));
}

std::optional<FlutterError> QuickBlueWindowsPlugin::StartScan(
    const EncodableList* service_uuids,
    const EncodableMap* manufacturer_data,
    const int64_t* rssi,
    const PlatformWindowsScanOptions* options) {
  StopScan();

  serviceUuidFilter.clear();
  manufacturerDataFilter.clear();
  rssiFilter = rssi ? std::optional<int64_t>(*rssi) : std::nullopt;

  if (service_uuids) {
    for (const auto& service_uuid : *service_uuids) {
      serviceUuidFilter.insert(
          normalize_bluetooth_uuid(std::get<std::string>(service_uuid)));
    }
  }

  if (manufacturer_data) {
    for (const auto& item : *manufacturer_data) {
      uint16_t company_id = 0;
      if (const auto* id64 = std::get_if<int64_t>(&item.first)) {
        company_id = static_cast<uint16_t>(*id64);
      } else if (const auto* id32 = std::get_if<int32_t>(&item.first)) {
        company_id = static_cast<uint16_t>(*id32);
      } else {
        continue;
      }
      manufacturerDataFilter[company_id] =
          std::get<std::vector<uint8_t>>(item.second);
    }
  }

  bluetoothLEWatcher = BluetoothLEAdvertisementWatcher();
  apply_scan_options(bluetoothLEWatcher, options);
  for (const auto& filter : manufacturerDataFilter) {
    std::vector<uint8_t> pattern;
    pattern.push_back(static_cast<uint8_t>(filter.first & 0xff));
    pattern.push_back(static_cast<uint8_t>((filter.first >> 8) & 0xff));
    pattern.insert(pattern.end(), filter.second.begin(), filter.second.end());
    bluetoothLEWatcher.AdvertisementFilter().BytePatterns().Append(
        BluetoothLEAdvertisementBytePattern(kManufacturerSpecificData, 0,
                                            from_bytevc(pattern)));
  }
  bluetoothLEWatcherReceivedToken = bluetoothLEWatcher.Received(
      {this, &QuickBlueWindowsPlugin::BluetoothLEWatcher_Received});
  bluetoothLEWatcher.Start();
  return std::nullopt;
}

std::optional<FlutterError> QuickBlueWindowsPlugin::StopScan() {
  if (bluetoothLEWatcher) {
    bluetoothLEWatcher.Stop();
    bluetoothLEWatcher.Received(bluetoothLEWatcherReceivedToken);
  }
  bluetoothLEWatcher = nullptr;
  rssiFilter = std::nullopt;
  return std::nullopt;
}

winrt::fire_and_forget QueryConnectedDevices(
    std::set<std::string> required,
    std::function<void(ErrorOr<EncodableList>)> result) {
  using winrt::Windows::Devices::Enumeration::DeviceInformation;
  try {
    auto selector = BluetoothLEDevice::GetDeviceSelectorFromConnectionStatus(
        BluetoothConnectionStatus::Connected);
    auto devices = co_await DeviceInformation::FindAllAsync(selector);
    EncodableList ids;
    for (auto info : devices) {
      auto device = co_await BluetoothLEDevice::FromIdAsync(info.Id());
      if (!device || device.ConnectionStatus() != BluetoothConnectionStatus::Connected) {
        continue;
      }
      if (!required.empty()) {
        auto services = co_await device.GetGattServicesAsync();
        if (services.Status() != GattCommunicationStatus::Success) {
          result(gatt_error("ConnectedDeviceIds", services.Status()));
          co_return;
        }
        auto missing = required;
        for (auto service : services.Services()) {
          missing.erase(to_uuidstr(service.Uuid()));
        }
        if (!missing.empty()) continue;
      }
      ids.emplace_back(std::to_string(device.BluetoothAddress()));
    }
    result(ids);
  } catch (const winrt::hresult_error& error) {
    result(FlutterError("ConnectedDeviceIdsFailed", winrt::to_string(error.message())));
  }
}

void QuickBlueWindowsPlugin::ConnectedDeviceIds(
    const EncodableList& service_uuids,
    std::function<void(ErrorOr<EncodableList>)> result) {
  std::set<std::string> required;
  for (const auto& value : service_uuids) {
    required.insert(normalize_bluetooth_uuid(std::get<std::string>(value)));
  }
  QueryConnectedDevices(std::move(required), std::move(result));
}

std::optional<FlutterError> QuickBlueWindowsPlugin::Connect(
    const std::string& device_id) {
  try {
    const auto address = parse_bluetooth_address(device_id);
    const auto attachment = connection_ownership_.Attach(address, this);
    auto* host = attachment.host;
    if (attachment.is_new) {
      ConnectAsync(address);
    } else if (host->connectedDevices.find(address) !=
               host->connectedDevices.end()) {
      flutter_api_->OnConnectionStateChange(
          PlatformConnectionStateChange(device_id,
                                        PlatformConnectionState::kConnected,
                                        PlatformGattStatus::kSuccess),
          []() {}, [](const FlutterError&) {});
    }
    return std::nullopt;
  } catch (const std::exception& error) {
    return illegal_argument(error.what());
  }
}

std::optional<FlutterError> QuickBlueWindowsPlugin::Disconnect(
    const std::string& device_id) {
  try {
    const auto address = parse_bluetooth_address(device_id);
    if (!DetachConnection(address)) {
      return illegal_argument("Unknown deviceId: " + device_id);
    }
    flutter_api_->OnConnectionStateChange(
        PlatformConnectionStateChange(device_id,
                                      PlatformConnectionState::kDisconnected,
                                      PlatformGattStatus::kSuccess),
        []() {}, [](const FlutterError&) {});
    return std::nullopt;
  } catch (const std::exception& error) {
    return illegal_argument(error.what());
  }
}

std::shared_ptr<BluetoothDeviceAgent> QuickBlueWindowsPlugin::FindConnectedDevice(
    uint64_t address) {
  const auto host = connection_ownership_.HostFor(address, this);
  if (!host.has_value()) {
    return nullptr;
  }
  auto it = (*host)->connectedDevices.find(address);
  if (it == (*host)->connectedDevices.end()) {
    return nullptr;
  }
  return it->second;
}

void QuickBlueWindowsPlugin::DiscoverServices(
    const std::string& device_id,
    std::function<void(std::optional<FlutterError> reply)> result) {
  DispatchGatt(device_id, &QuickBlueWindowsPlugin::DiscoverServicesAsync, result);
}

void QuickBlueWindowsPlugin::SetNotifiable(
    const std::string& device_id,
    const std::string& service,
    const std::string& characteristic,
    const PlatformBleInputProperty& ble_input_property,
    std::function<void(std::optional<FlutterError> reply)> result) {
  DispatchGatt(device_id, &QuickBlueWindowsPlugin::SetNotifiableAsync, result,
               service, characteristic, ble_input_property);
}

void QuickBlueWindowsPlugin::ReadValue(
    const std::string& device_id,
    const std::string& service,
    const std::string& characteristic,
    std::function<void(ErrorOr<std::vector<uint8_t>> reply)> result) {
  DispatchGatt(device_id, &QuickBlueWindowsPlugin::ReadValueAsync, result,
               service, characteristic);
}

void QuickBlueWindowsPlugin::WriteValue(
    const std::string& device_id,
    const std::string& service,
    const std::string& characteristic,
    const std::vector<uint8_t>& value,
    const PlatformBleOutputProperty& ble_output_property,
    std::function<void(std::optional<FlutterError> reply)> result) {
  DispatchGatt(device_id, &QuickBlueWindowsPlugin::WriteValueAsync, result,
               service, characteristic, value, ble_output_property);
}

void QuickBlueWindowsPlugin::RequestMtu(
    const std::string& device_id,
    int64_t expected_mtu,
    std::function<void(ErrorOr<int64_t> reply)> result) {
  (void)expected_mtu;
  DispatchGatt(device_id, &QuickBlueWindowsPlugin::RequestMtuAsync, result);
}

bool QuickBlueWindowsPlugin::MatchesScanFilters(
    BluetoothLEAdvertisementReceivedEventArgs args) {
  if (rssiFilter && args.RawSignalStrengthInDBm() < *rssiFilter) {
    return false;
  }

  if (!serviceUuidFilter.empty()) {
    bool matched = false;
    for (const auto& service_uuid : args.Advertisement().ServiceUuids()) {
      if (serviceUuidFilter.count(to_uuidstr(service_uuid)) > 0) {
        matched = true;
        break;
      }
    }
    if (!matched) {
      return false;
    }
  }

  for (const auto& filter : manufacturerDataFilter) {
    bool matched = false;
    for (const auto& manufacturer_data : args.Advertisement().ManufacturerData()) {
      if (manufacturer_data.CompanyId() != filter.first) {
        continue;
      }
      auto data = to_bytevc(manufacturer_data.Data());
      matched = data.size() >= filter.second.size() &&
                std::equal(filter.second.begin(), filter.second.end(),
                           data.begin());
      if (matched) {
        break;
      }
    }
    if (!matched) {
      return false;
    }
  }

  return true;
}

void QuickBlueWindowsPlugin::BluetoothLEWatcher_Received(
    BluetoothLEAdvertisementWatcher sender,
    BluetoothLEAdvertisementReceivedEventArgs args) {
  (void)sender;
  if (MatchesScanFilters(args)) {
    SendScanResult(args);
  }
}

void QuickBlueWindowsPlugin::SendScanResult(
    BluetoothLEAdvertisementReceivedEventArgs args) {
  try {
    if (scan_result_sink_) {
      const auto manufacturer_data = parse_manufacturer_data_head(args.Advertisement());
      scan_result_sink_->Success(EncodableMap{
          {"name", winrt::to_string(args.Advertisement().LocalName())},
          {"deviceId", std::to_string(args.BluetoothAddress())},
          {"manufacturerDataHead", manufacturer_data},
          {"manufacturerData", manufacturer_data},
          {"serviceUuids", parse_service_uuids(args.Advertisement())},
          {"serviceData", parse_service_data(args.Advertisement())},
          {"rssi", args.RawSignalStrengthInDBm()},
      });
    }
  } catch (const winrt::hresult_error& error) {
    // Never drop a scan result silently.
    OutputDebugString(L"Failed to emit a scan result: ");
    OutputDebugString(error.message().c_str());
    OutputDebugString(L"\n");
  }
}

std::unique_ptr<flutter::StreamHandlerError<EncodableValue>>
QuickBlueWindowsPlugin::OnListenInternal(
    const EncodableValue* arguments,
    std::unique_ptr<flutter::EventSink<EncodableValue>>&& events) {
  const std::string name = StreamNameFromArguments(arguments);
  if (name.empty()) {
    return std::make_unique<flutter::StreamHandlerError<EncodableValue>>(
        "bad_arguments", "Expected a map with a string 'name' key.", nullptr);
  }
  if (name.compare("scanResult") == 0) {
    scan_result_sink_ = std::move(events);
  }
  return nullptr;
}

std::unique_ptr<flutter::StreamHandlerError<EncodableValue>>
QuickBlueWindowsPlugin::OnCancelInternal(const EncodableValue* arguments) {
  const std::string name = StreamNameFromArguments(arguments);
  if (name.empty()) {
    return std::make_unique<flutter::StreamHandlerError<EncodableValue>>(
        "bad_arguments", "Expected a map with a string 'name' key.", nullptr);
  }
  if (name.compare("scanResult") == 0) {
    scan_result_sink_ = nullptr;
  }
  return nullptr;
}

winrt::fire_and_forget QuickBlueWindowsPlugin::ConnectAsync(
    uint64_t bluetoothAddress) {
  const auto attempt = connection_ownership_.BeginConnect(bluetoothAddress, this);
  const std::weak_ptr<int> lifetime = lifetime_;
  const auto current = [this, lifetime, bluetoothAddress, attempt] {
    return !lifetime.expired() &&
           connection_ownership_.IsCurrent(bluetoothAddress, this, attempt);
  };
  const auto fail = [this, current, bluetoothAddress] {
    if (!current()) return;
    SendConnectionState(std::to_string(bluetoothAddress),
                        PlatformConnectionState::kDisconnected,
                        PlatformGattStatus::kFailure);
    connection_ownership_.Release(bluetoothAddress, this);
  };
  if (!current()) co_return;
  try {
    auto device = co_await BluetoothLEDevice::FromBluetoothAddressAsync(
        bluetoothAddress);
    if (!current()) co_return;
    if (!device) {
      fail();
      co_return;
    }

    auto gattSession = co_await GattSession::FromDeviceIdAsync(
        device.BluetoothDeviceId());
    if (!current()) co_return;
    if (gattSession) {
      gattSession.MaintainConnection(true);
    }

    auto servicesResult = co_await device.GetGattServicesAsync();
    if (!current()) {
      if (gattSession) gattSession.MaintainConnection(false);
      co_return;
    }
    if (servicesResult.Status() != GattCommunicationStatus::Success) {
      if (gattSession) {
        gattSession.MaintainConnection(false);
      }
      fail();
      co_return;
    }

    auto connectionStatusChangedToken = device.ConnectionStatusChanged(
        {this, &QuickBlueWindowsPlugin::BluetoothLEDevice_ConnectionStatusChanged});
    auto gattServicesChangedToken = device.GattServicesChanged(
        {this, &QuickBlueWindowsPlugin::BluetoothLEDevice_GattServicesChanged});
    if (!current()) {
      if (gattSession) {
        gattSession.MaintainConnection(false);
      }
      device.ConnectionStatusChanged(connectionStatusChangedToken);
      device.GattServicesChanged(gattServicesChangedToken);
      co_return;
    }
    connectedDevices[bluetoothAddress] = std::make_shared<BluetoothDeviceAgent>(
        bluetoothAddress, device, gattSession, connectionStatusChangedToken,
        gattServicesChangedToken);

    SendConnectionState(std::to_string(bluetoothAddress),
                        PlatformConnectionState::kConnected,
                        PlatformGattStatus::kSuccess);
  } catch (const winrt::hresult_error&) {
    fail();
  }
}

void QuickBlueWindowsPlugin::BluetoothLEDevice_ConnectionStatusChanged(
    BluetoothLEDevice sender, IInspectable args) {
  (void)args;
  auto current = connectedDevices.find(sender.BluetoothAddress());
  if (current == connectedDevices.end() || current->second->device != sender) return;
  if (sender.ConnectionStatus() == BluetoothConnectionStatus::Disconnected) {
    SendConnectionState(std::to_string(sender.BluetoothAddress()),
                        PlatformConnectionState::kDisconnected,
                        PlatformGattStatus::kSuccess);
    CleanConnection(sender.BluetoothAddress());
    connection_ownership_.Release(sender.BluetoothAddress(), this);
  }
}

void QuickBlueWindowsPlugin::BluetoothLEDevice_GattServicesChanged(
    BluetoothLEDevice sender, IInspectable args) {
  (void)args;
  const auto address = sender.BluetoothAddress();
  const auto agent = connectedDevices.find(address);
  if (agent == connectedDevices.end()) {
    return;
  }

  if (agent->second->device != sender) return;
  ++agent->second->revision;
  connection_ownership_.InvalidateNotifications(address, this);
  agent->second->RemoveValueChangedHandlers();
  agent->second->gattCharacteristics.clear();
  agent->second->gattServices.clear();
  SendGattServicesChanged(std::to_string(address));
}

bool QuickBlueWindowsPlugin::CleanConnection(uint64_t bluetoothAddress) {
  auto node = connectedDevices.extract(bluetoothAddress);
  if (node.empty()) {
    return false;
  }

  auto deviceAgent = std::move(node.mapped());
  deviceAgent->closed = true;
  if (deviceAgent->gattSession) {
    deviceAgent->gattSession.MaintainConnection(false);
  }
  deviceAgent->device.ConnectionStatusChanged(
      deviceAgent->connectionStatusChangedToken);
  deviceAgent->device.GattServicesChanged(
      deviceAgent->gattServicesChangedToken);
  deviceAgent->RemoveValueChangedHandlers();
  return true;
}

winrt::fire_and_forget QuickBlueWindowsPlugin::DiscoverServicesAsync(
    std::shared_ptr<BluetoothDeviceAgent> agent,
    std::function<void(std::optional<FlutterError> reply)> result) {
  const auto current = OperationGuard(agent, result);
  try {
    auto serviceResult = co_await agent->device.GetGattServicesAsync();
    if (!current()) co_return;
    if (serviceResult.Status() != GattCommunicationStatus::Success) {
      result(gatt_error("DiscoverServices", serviceResult.Status()));
      co_return;
    }

    for (auto s : serviceResult.Services()) {
      agent->gattServices.insert_or_assign(to_uuidstr(s.Uuid()), s);
      auto characteristicResult = co_await s.GetCharacteristicsAsync();
      if (!current()) co_return;
      EncodableList characteristics;
      if (characteristicResult.Status() == GattCommunicationStatus::Success) {
        for (auto c : characteristicResult.Characteristics()) {
          characteristics.push_back(EncodableValue(
              CustomEncodableValue(to_characteristic_info(c))));
        }
      } else {
        result(gatt_error("DiscoverCharacteristics", characteristicResult.Status()));
        co_return;
      }
      SendServiceDiscovered(
          std::to_string(agent->address),
          to_uuidstr(s.Uuid()), characteristics);
    }

    SendServiceDiscoveryComplete(
        std::to_string(agent->address));
    result(std::nullopt);
  } catch (const winrt::hresult_error&) {
    if (!current()) co_return;
    result(FlutterError("DiscoverServicesFailed", "Service discovery failed."));
  }
}

winrt::fire_and_forget QuickBlueWindowsPlugin::RequestMtuAsync(
    std::shared_ptr<BluetoothDeviceAgent> agent,
    std::function<void(ErrorOr<int64_t> reply)> result) {
  const auto current = OperationGuard(agent, result);
  try {
    auto gattSession = agent->gattSession;
    if (!gattSession) {
      gattSession = co_await GattSession::FromDeviceIdAsync(
          agent->device.BluetoothDeviceId());
      if (!current()) co_return;
      // Cache the session so later requests reuse it instead of recreating it.
      agent->gattSession = gattSession;
    }
    if (!gattSession) {
      result(FlutterError("RequestMtuFailed", "Unable to create GATT session."));
      co_return;
    }
    result(static_cast<int64_t>(gattSession.MaxPduSize()));
  } catch (const winrt::hresult_error& error) {
    if (!current()) co_return;
    result(FlutterError("RequestMtuFailed", winrt::to_string(error.message())));
  }
}

winrt::fire_and_forget QuickBlueWindowsPlugin::SetNotifiableAsync(
    std::shared_ptr<BluetoothDeviceAgent> agent,
    std::string service,
    std::string characteristic,
    PlatformBleInputProperty bleInputProperty,
    std::function<void(std::optional<FlutterError> reply)> result) {
  const auto address = agent->address;
  const auto revision = agent->revision;
  const auto current = OperationGuard(agent, result);
  std::string cache_key;
  uint64_t ticket = 0;
  bool written = false;
  // Settle the native transition even when the caller has gone away.
  const auto finish = [&](bool listener_ready) {
    if (!ticket) return false;
    const bool accepted = connection_ownership_.FinishNotificationChange(
        address, cache_key, ticket, written, listener_ready);
    ticket = 0;
    if (!accepted && !agent->closed && revision == agent->revision) {
      DisableNotifications(agent, {cache_key});
    }
    return accepted;
  };
  try {
    cache_key = characteristic_cache_key(service, characteristic);
    auto gattCharacteristic = co_await agent->GetCharacteristicAsync(
        service, characteristic);
    if (!current()) co_return;
    if (!gattCharacteristic) {
      result(illegal_argument("Unknown characteristic: " + characteristic));
      co_return;
    }

    const auto update = connection_ownership_.UpdateNotificationClaim(
        address, cache_key, this, bleInputProperty, PlatformBleInputProperty::kDisabled);
    if (update.status != ConnectionOwnership::NotificationClaimStatus::kAccepted) {
      result(FlutterError("InvalidState", "Notification change pending, conflicting or detached"));
      co_return;
    }
    if (!update.needs_native_write) {
      result(std::nullopt);
      co_return;
    }
    ticket = update.ticket;

    auto descriptorValue =
        bleInputProperty == PlatformBleInputProperty::kNotification
            ? GattClientCharacteristicConfigurationDescriptorValue::Notify
            : bleInputProperty == PlatformBleInputProperty::kIndication
                  ? GattClientCharacteristicConfigurationDescriptorValue::Indicate
                  : GattClientCharacteristicConfigurationDescriptorValue::None;
    auto writeDescriptorStatus =
        co_await gattCharacteristic
            .WriteClientCharacteristicConfigurationDescriptorAsync(descriptorValue);
    written = writeDescriptorStatus == GattCommunicationStatus::Success;
    if (!written) {
      finish(false);
      if (!current()) co_return;
      result(gatt_error("SetNotifiable", writeDescriptorStatus));
      co_return;
    }

    // Remove the old token even if the disabling caller has detached.
    if (!agent->closed && agent->revision == revision) {
      agent->RemoveValueChangedHandler(cache_key, gattCharacteristic);
    }
    if (!current()) {
      finish(false);
      co_return;
    }
    if (bleInputProperty != PlatformBleInputProperty::kDisabled) {
      auto* host = connection_ownership_.HostFor(address, this).value_or(nullptr);
      if (!host) {
        finish(false);
        result(FlutterError("Cancelled", "Notification owner detached"));
        co_return;
      }
      agent->valueChangedTokens[cache_key] = gattCharacteristic.ValueChanged(
          {host, &QuickBlueWindowsPlugin::GattCharacteristic_ValueChanged});
    }
    if (!finish(true)) {
      if (!current()) co_return;
      result(FlutterError("Cancelled", "Notification claim retired"));
      co_return;
    }
    result(std::nullopt);
  } catch (const winrt::hresult_access_denied&) {
    finish(false);
    if (!current()) co_return;
    result(gatt_error("SetNotifiable", GattCommunicationStatus::AccessDenied));
  } catch (const winrt::hresult_error& error) {
    finish(false);
    if (!current()) co_return;
    result(FlutterError("SetNotifiableFailed", winrt::to_string(error.message())));
  }
}

winrt::fire_and_forget QuickBlueWindowsPlugin::ReadValueAsync(
    std::shared_ptr<BluetoothDeviceAgent> agent,
    std::string service,
    std::string characteristic,
    std::function<void(ErrorOr<std::vector<uint8_t>> reply)> result) {
  const auto current = OperationGuard(agent, result);
  try {
    auto gattCharacteristic = co_await agent->GetCharacteristicAsync(
        service, characteristic);
    if (!current()) co_return;
    if (!gattCharacteristic) {
      result(illegal_argument("Unknown characteristic: " + characteristic));
      co_return;
    }

    auto readValueResult = co_await gattCharacteristic.ReadValueAsync();
    if (!current()) co_return;
    if (readValueResult.Status() != GattCommunicationStatus::Success) {
      result(gatt_error("ReadValue", readValueResult.Status()));
      co_return;
    }
    auto bytes = to_bytevc(readValueResult.Value());
    SendCharacteristicValue(
        std::to_string(agent->address),
        to_uuidstr(gattCharacteristic.Service().Uuid()),
        to_uuidstr(gattCharacteristic.Uuid()), bytes);
    result(bytes);
  } catch (const winrt::hresult_access_denied&) {
    if (!current()) co_return;
    result(gatt_error("ReadValue", GattCommunicationStatus::AccessDenied));
  } catch (const winrt::hresult_error& error) {
    if (!current()) co_return;
    result(FlutterError("ReadValueFailed", winrt::to_string(error.message())));
  }
}

winrt::fire_and_forget QuickBlueWindowsPlugin::WriteValueAsync(
    std::shared_ptr<BluetoothDeviceAgent> agent,
    std::string service,
    std::string characteristic,
    std::vector<uint8_t> value,
    PlatformBleOutputProperty bleOutputProperty,
    std::function<void(std::optional<FlutterError> reply)> result) {
  const auto current = OperationGuard(agent, result);
  try {
    auto gattCharacteristic = co_await agent->GetCharacteristicAsync(
        service, characteristic);
    if (!current()) co_return;
    if (!gattCharacteristic) {
      result(illegal_argument("Unknown characteristic: " + characteristic));
      co_return;
    }

    auto writeOption = bleOutputProperty == PlatformBleOutputProperty::kWithoutResponse
                           ? GattWriteOption::WriteWithoutResponse
                           : GattWriteOption::WriteWithResponse;
    auto writeValueStatus =
        co_await gattCharacteristic.WriteValueAsync(from_bytevc(value), writeOption);
    if (!current()) co_return;
    if (writeValueStatus != GattCommunicationStatus::Success) {
      result(gatt_error("WriteValue", writeValueStatus));
      co_return;
    }
    result(std::nullopt);
  } catch (const winrt::hresult_access_denied&) {
    if (!current()) co_return;
    result(gatt_error("WriteValue", GattCommunicationStatus::AccessDenied));
  } catch (const winrt::hresult_error& error) {
    if (!current()) co_return;
    result(FlutterError("WriteValueFailed", winrt::to_string(error.message())));
  }
}

void QuickBlueWindowsPlugin::GattCharacteristic_ValueChanged(
    GattCharacteristic sender, GattValueChangedEventArgs args) {
  SendCharacteristicValue(
      std::to_string(sender.Service().Device().BluetoothAddress()),
      to_uuidstr(sender.Service().Uuid()), to_uuidstr(sender.Uuid()),
      to_bytevc(args.CharacteristicValue()));
}

// Event replies are ignored because a missing Dart listener is expected
// during engine teardown.
template <typename Send>
void QuickBlueWindowsPlugin::BroadcastToConnectionClients(
    const std::string& deviceId,
    Send&& send) {
  const auto clients =
      connection_ownership_.ClientsFor(parse_bluetooth_address(deviceId));
  for (auto* client : clients) {
    send(*client->flutter_api_);
  }
}

void QuickBlueWindowsPlugin::SendConnectionState(
    std::string deviceId,
    PlatformConnectionState state,
    PlatformGattStatus status) {
  BroadcastToConnectionClients(deviceId, [&](QuickBlueFlutterApi& api) {
    api.OnConnectionStateChange(
        PlatformConnectionStateChange(deviceId, state, status), []() {},
        [](const FlutterError&) {});
  });
}

void QuickBlueWindowsPlugin::SendServiceDiscovered(
    std::string deviceId,
    std::string serviceUuid,
    EncodableList characteristics) {
  BroadcastToConnectionClients(deviceId, [&](QuickBlueFlutterApi& api) {
    api.OnServiceDiscovered(
        PlatformServiceDiscovered(deviceId, serviceUuid, characteristics),
        []() {}, [](const FlutterError&) {});
  });
}

void QuickBlueWindowsPlugin::SendServiceDiscoveryComplete(std::string deviceId) {
  BroadcastToConnectionClients(deviceId, [&](QuickBlueFlutterApi& api) {
    api.OnServiceDiscoveryComplete(deviceId, []() {},
                                   [](const FlutterError&) {});
  });
}

void QuickBlueWindowsPlugin::SendGattServicesChanged(std::string deviceId) {
  BroadcastToConnectionClients(deviceId, [&](QuickBlueFlutterApi& api) {
    api.OnGattServicesChanged(
        PlatformGattServiceChange(deviceId, EncodableList{}), []() {},
        [](const FlutterError&) {});
  });
}

void QuickBlueWindowsPlugin::SendCharacteristicValue(
    std::string deviceId,
    std::string serviceUuid,
    std::string characteristicId,
    std::vector<uint8_t> value) {
  BroadcastToConnectionClients(deviceId, [&](QuickBlueFlutterApi& api) {
    api.OnCharacteristicValueChanged(
        PlatformCharacteristicValueChanged(deviceId, serviceUuid,
                                           characteristicId, value),
        []() {}, [](const FlutterError&) {});
  });
}

}  // namespace

void QuickBlueWindowsPluginRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar) {
  QuickBlueWindowsPlugin::RegisterWithRegistrar(
      flutter::PluginRegistrarManager::GetInstance()
          ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar));
}

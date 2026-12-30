package com.example.quick_blue

import android.annotation.SuppressLint
import android.app.Activity
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothSocket
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.companion.AssociationInfo
import android.companion.AssociationRequest
import android.companion.BluetoothLeDeviceFilter
import android.companion.CompanionDeviceManager
import android.content.Context
import android.content.BroadcastReceiver
import android.content.Intent
import android.content.IntentSender
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.util.Log
import androidx.core.app.ActivityCompat.startIntentSenderForResult
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.PluginRegistry
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.newSingleThreadContext
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.withContext
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import java.util.concurrent.Executor
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.regex.Pattern

private const val SELECT_DEVICE_REQUEST_CODE = 10011
private const val PAIRING_TIMEOUT_MILLIS = 30_000L

private fun gattError(message: String, status: Int): FlutterError {
    return FlutterError(
        "GattError",
        "$message with GATT status $status",
        status
    )
}

/** QuickBluePlugin */
@SuppressLint("MissingPermission")
class QuickBluePlugin : FlutterPlugin, PluginRegistry.ActivityResultListener,
    ActivityAware, QuickBlueApi, AndroidGattClient {

    private val scanResultListener = ScanResultListener()
    private val mtuChangedListener = MtuChangedListener()
    private val l2CapSocketEventsListener = L2CapSocketEventsListener()
    private val bondStateChangesListener = BondStateChangesListener()
    private val bondStateReceiver = BondStateReceiver()
    private lateinit var bluetoothStateListener: BluetoothStateListener

    private fun setUp(messenger: BinaryMessenger, context: Context) {
        QuickBlueApi.setUp(messenger, this)
        bluetoothStateListener = BluetoothStateListener(context, bluetoothManager)
        BluetoothStateStreamHandler.register(messenger, bluetoothStateListener)
        BondStateChangesStreamHandler.register(messenger, bondStateChangesListener)
        ScanResultsStreamHandler.register(messenger, scanResultListener)
        MtuChangedStreamHandler.register(messenger, mtuChangedListener)
        L2CapSocketEventsStreamHandler.register(messenger, l2CapSocketEventsListener)

        quickBlueFlutterApi = QuickBlueFlutterApi(messenger)
        this.context = context
        // Bluetooth broadcasts are sent by the privileged Bluetooth process, which
        // runs under a different UID. RECEIVER_NOT_EXPORTED would drop them, so the
        // receiver must be registered as exported.
        ContextCompat.registerReceiver(
            context,
            bondStateReceiver,
            IntentFilter(BluetoothDevice.ACTION_BOND_STATE_CHANGED),
            ContextCompat.RECEIVER_EXPORTED
        )
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        isAttachedToEngine = true
        mainThreadHandler = Handler(Looper.getMainLooper())
        bluetoothManager =
            binding.applicationContext.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
        companionDeviceManager =
            binding.applicationContext.getSystemService(Context.COMPANION_DEVICE_SERVICE) as CompanionDeviceManager

        setUp(binding.binaryMessenger, binding.applicationContext)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        Log.d("QuickBluePlugin", "onDetachedFromEngine")
        isAttachedToEngine = false
        try {
            stopScan()
        } catch (error: SecurityException) {
            Log.w("QuickBluePlugin", "Scan permission revoked during detach", error)
        } catch (error: IllegalStateException) {
            Log.w("QuickBluePlugin", "Scanner unavailable during detach", error)
        }

        val unclaimedNotifications = AndroidGattBroker.detach(this)
        disableUnclaimedNotifications(unclaimedNotifications)

        streamDelegates.values.forEach(L2CapStreamDelegate::abort)
        streamDelegates.clear()

        QuickBlueApi.setUp(binding.binaryMessenger, null)
        quickBlueFlutterApi = null

        // Fail any pairing still awaiting a bond-state broadcast instead of
        // leaving those @async callbacks pending forever.
        pendingPairRegistry.failAll { deviceId ->
            "Engine detached while pairing $deviceId"
        }

        try {
            context.unregisterReceiver(bondStateReceiver)
        } catch (_: IllegalArgumentException) {
        }
        if (::bluetoothStateListener.isInitialized) {
            bluetoothStateListener.onEventsDone()
        }
        scanResultListener.onEventsDone()
        bondStateChangesListener.onEventsDone()
        mtuChangedListener.onEventsDone()
        l2CapSocketEventsListener.onEventsDone()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        when (requestCode) {
            SELECT_DEVICE_REQUEST_CODE -> when (resultCode) {
                Activity.RESULT_OK -> {
                    // TODO(cg): unlikely we need to do anything here; handling the association is
                    //           managed within onAssociationCreated.
                    return true
                }
            }
        }
        return false
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activity = null
    }

    override fun onDetachedFromActivity() {
        activity = null
    }

    private lateinit var context: Context
    private lateinit var mainThreadHandler: Handler
    private lateinit var bluetoothManager: BluetoothManager
    private lateinit var companionDeviceManager: CompanionDeviceManager
    private var quickBlueFlutterApi: QuickBlueFlutterApi? = null
    @Volatile
    private var isAttachedToEngine = false
    override val isGattClientAttached: Boolean
        get() = isAttachedToEngine
    private var activeScanRssi: Long? = null

    private var activity: Activity? = null

    private val executor: Executor = Executor { it.run() }
    private val streamDelegates = java.util.concurrent.ConcurrentHashMap<String, L2CapStreamDelegate>()
    private val pendingPairRegistry = PendingPairRegistry(
        scheduleTimeout = { action ->
            mainThreadHandler.postDelayed(action, PAIRING_TIMEOUT_MILLIS)
        },
    )

    private inner class BondStateReceiver : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != BluetoothDevice.ACTION_BOND_STATE_CHANGED) {
                return
            }
            val device = intent.bluetoothDeviceExtra ?: return
            val state = intent.getIntExtra(
                BluetoothDevice.EXTRA_BOND_STATE,
                BluetoothDevice.ERROR
            )
            val previousState = intent.getIntExtra(
                BluetoothDevice.EXTRA_PREVIOUS_BOND_STATE,
                BluetoothDevice.ERROR
            )
            bondStateChangesListener.onBondStateChanged(
                PlatformBondStateChange(
                    deviceId = device.address,
                    state = state.toPlatformBondState(),
                    previousState = previousState.toPlatformBondState(),
                )
            )
            when (state) {
                BluetoothDevice.BOND_BONDED -> pendingPairRegistry.complete(
                    device.address,
                    Result.success(Unit)
                )
                BluetoothDevice.BOND_NONE -> pendingPairRegistry.fail(
                    device.address,
                    "Pairing failed for ${device.address}"
                )
            }
        }
    }

    override fun emitConnectionState(
        deviceId: String,
        state: PlatformConnectionState,
        status: PlatformGattStatus,
        nativeStatus: Int,
    ) {
        if (!isAttachedToEngine) return
        mainThreadHandler.post {
            if (!isAttachedToEngine) return@post
            sendToFlutter {
                it.onConnectionStateChange(
                    PlatformConnectionStateChange(
                        deviceId = deviceId,
                        state = state,
                        gattStatus = status,
                        nativeStatus = nativeStatus.toLong(),
                    )
                )
            }
        }
    }

    override fun emitServices(
        deviceId: String,
        services: List<PlatformServiceDiscovered>,
    ) {
        if (!isAttachedToEngine) return
        mainThreadHandler.post {
            if (!isAttachedToEngine) return@post
            sendToFlutter { api ->
                services.forEach { service ->
                    api.onServiceDiscovered(service)
                }
                api.onServiceDiscoveryComplete(deviceId)
            }
        }
    }

    override fun emitGattServicesChanged(deviceId: String) {
        if (!isAttachedToEngine) return
        mainThreadHandler.post {
            if (!isAttachedToEngine) return@post
            sendToFlutter {
                it.onGattServicesChanged(
                    PlatformGattServiceChange(
                        deviceId = deviceId,
                        invalidatedServiceUuids = emptyList(),
                    )
                )
            }
        }
    }

    override fun emitMtuChanged(deviceId: String, mtu: Int, status: Int) {
        if (!isAttachedToEngine) return
        mainThreadHandler.post {
            if (!isAttachedToEngine) return@post
            if (status == BluetoothGatt.GATT_SUCCESS) {
                mtuChangedListener.onMtuChanged(
                    PlatformMtuChange(deviceId = deviceId, mtu = mtu.toLong())
                )
            } else {
                mtuChangedListener.onMtuError(deviceId, status)
            }
        }
    }

    override fun emitCharacteristicValue(
        deviceId: String,
        serviceId: String,
        characteristicId: String,
        value: ByteArray,
    ) {
        if (!isAttachedToEngine) return
        mainThreadHandler.post {
            if (!isAttachedToEngine) return@post
            sendToFlutter {
                it.onCharacteristicValueChanged(
                    PlatformCharacteristicValueChanged(
                        deviceId = deviceId,
                        serviceUuid = serviceId,
                        characteristicId = characteristicId,
                        value = value,
                    )
                )
            }
        }
    }

    override fun closeGattStreams(deviceId: String) {
        streamDelegates[deviceId]?.abort()
    }

    private fun disableUnclaimedNotifications(keys: List<NotificationKey>) {
        keys.forEach { key ->
            val gatt = AndroidGattBroker.sharedGatt(key.deviceId) ?: return@forEach
            val characteristic = try {
                gatt.getKnownCharacteristic(key.serviceId, key.characteristicId)
            } catch (_: FlutterError) {
                return@forEach
            }
            val descriptor = characteristic.getDescriptor(DESC__CLIENT_CHAR_CONFIGURATION)
                ?: return@forEach
            AndroidGattBroker.enqueue(
                GattOperation(
                    deviceId = key.deviceId,
                    kind = GattOperationKind.WRITE_DESCRIPTOR,
                    start = cleanup@{
                        // A queued enable from another engine may have run since detach.
                        if (!AndroidGattBroker.canDisableNotifications(key, gatt)) return@cleanup false
                        descriptor.value = BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE
                        it.setCharacteristicNotification(characteristic, false) &&
                            it.writeDescriptor(descriptor)
                    },
                    onComplete = { status, _ ->
                        if (status != BluetoothGatt.GATT_SUCCESS) {
                            Log.w(
                                "QuickBluePlugin",
                                "Failed to disable ${key.characteristicId} after engine detach: $status"
                            )
                        }
                    },
                )
            )
        }
    }

    private fun attachedGatt(deviceId: String): BluetoothGatt =
        AndroidGattBroker.attachedGatt(this, deviceId)
            ?: throw FlutterError("IllegalArgument", "Unknown deviceId: $deviceId", null)

    private val scanCallback = object : ScanCallback() {
        override fun onScanFailed(errorCode: Int) {
            scanResultListener.onScanError(errorCode)
        }

        override fun onScanResult(callbackType: Int, result: ScanResult) {
            activeScanRssi?.let {
                if (result.rssi < it) {
                    return
                }
            }
            scanResultListener.onScanResult(
                PlatformScanResult(
                    name = result.scanRecord?.deviceName ?: "",
                    deviceId = result.device.address,
                    manufacturerDataHead = result.manufacturerDataHead ?: byteArrayOf(),
                    manufacturerData = result.manufacturerData ?: byteArrayOf(),
                    rssi = result.rssi.toLong(),
                    serviceUuids = result.scanRecord?.serviceUuids?.map { it.uuid.toString() }
                        ?: emptyList(),
                    serviceData = result.serviceData,
                ))
        }

        override fun onBatchScanResults(results: MutableList<ScanResult>?) {
            results.orEmpty().forEach { onScanResult(ScanSettings.CALLBACK_TYPE_ALL_MATCHES, it) }
        }
    }

    override fun isBluetoothAvailable(): Boolean {
        return context.hasBluetoothPermission() && bluetoothManager.adapter?.isEnabled == true
    }

    override fun capabilities(): PlatformCapabilities {
        return PlatformCapabilities(
            supportsGattServiceChanges = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S,
            supportsL2capSockets = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q,
            supportsCompanionAssociation = isCompanionAssociationPlatformSupported(),
        )
    }

    override fun startScan(
        serviceUuids: List<String>?,
        serviceData: Map<String, ByteArray>?,
        manufacturerData: Map<Long, ByteArray>?,
        rssi: Long?,
        options: PlatformAndroidScanOptions?
    ) {
        ensureBluetoothScanPermission()
        activeScanRssi = rssi

        val specs = scanFilterSpecs(serviceUuids, serviceData, manufacturerData)
        val hasNativeFilters = specs.any { spec ->
            spec.serviceUuid != null ||
                spec.serviceDataUuid != null ||
                spec.manufacturerId != null
        }
        val filters = if (hasNativeFilters) {
            specs.map { spec ->
                val builder = ScanFilter.Builder()
                spec.serviceUuid?.let {
                    builder.setServiceUuid(ParcelUuid(it.toBluetoothUuid()))
                }
                spec.serviceDataUuid?.let { uuid ->
                    spec.serviceData?.let { data ->
                        builder.setServiceData(ParcelUuid(uuid.toBluetoothUuid()), data)
                    }
                }
                spec.manufacturerId?.let { id ->
                    spec.manufacturerData?.let { data ->
                        builder.setManufacturerData(id.toInt(), data)
                    }
                }
                builder.build()
            }
        } else {
            null
        }
        val scanOptions = options ?: PlatformAndroidScanOptions(
            scanMode = PlatformAndroidScanMode.LOW_LATENCY,
            callbackType = PlatformAndroidScanCallbackType.ALL_MATCHES,
            matchMode = PlatformAndroidScanMatchMode.STICKY,
            reportDelayMillis = 0L
        )
        val settingsBuilder = ScanSettings.Builder()
            .setCallbackType(scanOptions.callbackType.toAndroidScanCallbackType())
            .setMatchMode(scanOptions.matchMode.toAndroidScanMatchMode())
            .setScanMode(scanOptions.scanMode.toAndroidScanMode())
            .setReportDelay(scanOptions.reportDelayMillis)

        scanOptions.numOfMatches?.let {
            settingsBuilder.setNumOfMatches(it.toAndroidScanNumOfMatches())
        }
        scanOptions.legacy?.let { settingsBuilder.setLegacy(it) }
        scanOptions.phy?.let { settingsBuilder.setPhy(it.toAndroidScanPhy()) }

        val settings = settingsBuilder.build()
        val scanner = bluetoothManager.adapter?.bluetoothLeScanner
            ?: throw FlutterError("Unavailable", "Bluetooth scanning is unavailable", null)
        scanner.startScan(filters, settings, scanCallback)
    }

    override fun stopScan() {
        activeScanRssi = null
        bluetoothManager.adapter?.bluetoothLeScanner?.stopScan(scanCallback)
    }

    override fun connectedDeviceIds(serviceUuids: List<String>): List<String> {
        val connectedDeviceIds = bluetoothManager
            .getConnectedDevices(BluetoothProfile.GATT)
            .map { it.address }
            .toSet()

        if (serviceUuids.isEmpty()) {
            return connectedDeviceIds.toList()
        }

        val targetServiceUuids = serviceUuids.map { it.toBluetoothUuid() }.toSet()
        return AndroidGattBroker.connectedGatts()
            .filter { connectedDeviceIds.contains(it.device.address) }
            .filter { gatt ->
                val serviceUuidsForGatt = gatt.services.map { it.uuid }.toSet()
                serviceUuidsForGatt.containsAll(targetServiceUuids)
            }
            .map { it.device.address }
    }

    override fun connect(deviceId: String) {
        ensureBluetoothConnectPermission()

        val device = remoteDevice(deviceId)
        AndroidGattBroker.connect(this, context, device)
    }

    override fun disconnect(deviceId: String) {
        disableUnclaimedNotifications(AndroidGattBroker.disconnect(this, deviceId))
    }

    override fun bondState(deviceId: String): PlatformBondState {
        ensureBluetoothConnectPermission()
        return remoteDevice(deviceId).bondState.toPlatformBondState()
    }

    override fun startPairing(deviceId: String) {
        ensureBluetoothConnectPermission()
        val device = remoteDevice(deviceId)
        if (device.bondState != BluetoothDevice.BOND_NONE) {
            return
        }

        createBond(device, deviceId)
    }

    private fun createBond(device: BluetoothDevice, deviceId: String) {
        val fallback = "Failed to start pairing for $deviceId"
        val message = try {
            if (device.createBond()) return
            fallback
        } catch (error: Throwable) {
            error.message ?: fallback
        }
        throw FlutterError("BondFailed", message, null)
    }

    override suspend fun pair(deviceId: String) {
        ensureBluetoothConnectPermission()
        val device = remoteDevice(deviceId)

        if (device.bondState == BluetoothDevice.BOND_BONDED) {
            return
        }

        suspendCancellableCoroutine<Unit> { continuation ->
            val completer: (Result<Unit>) -> Unit = { result ->
                result
                    .onSuccess { value ->
                        if (continuation.isActive) continuation.resume(value)
                    }
                    .onFailure { error ->
                        if (continuation.isActive) continuation.resumeWithException(error)
                    }
            }
            continuation.invokeOnCancellation {
                pendingPairRegistry.remove(device.address, completer)
            }
            pendingPairRegistry.register(device.address, completer)

            if (device.bondState == BluetoothDevice.BOND_BONDING) {
                return@suspendCancellableCoroutine Unit
            }

            try {
                createBond(device, deviceId)
            } catch (error: FlutterError) {
                pendingPairRegistry.remove(device.address, completer)
                completer(Result.failure(error))
            }
        }
    }

    override suspend fun isCompanionAssociationSupported(): Boolean {
        return isCompanionAssociationPlatformSupported()
    }

    override suspend fun companionAssociate(
        request: PlatformCompanionAssociationRequest,
    ): PlatformCompanionAssociation? {
        requireCompanionAssociationSupport()

        val pairingRequest = try {
            val pairingRequestBuilder = AssociationRequest.Builder()
                .setSingleDevice(request.singleDevice)
            val filters = request.filters.flatMap(::buildBleDeviceFilters)
            if (filters.isEmpty()) {
                pairingRequestBuilder.addDeviceFilter(BluetoothLeDeviceFilter.Builder().build())
            } else {
                filters.forEach { pairingRequestBuilder.addDeviceFilter(it) }
            }
            pairingRequestBuilder.build()
        } catch (e: Exception) {
            // Malformed filters (ParcelUuid/Pattern) fail the caller rather than
            // escaping into the generated dispatcher.
            throw FlutterError(
                "AssociationFailed",
                e.message ?: "Unable to build the companion device association request",
                null
            )
        }

        return suspendCancellableCoroutine<PlatformCompanionAssociation?> { continuation ->
            var completed = false
            fun complete(result: Result<PlatformCompanionAssociation?>) {
                if (completed || !continuation.isActive) return
                completed = true
                result
                    .onSuccess { value -> continuation.resume(value) }
                    .onFailure { error -> continuation.resumeWithException(error) }
            }

            try {
                companionDeviceManager.associate(
                    pairingRequest,
                    executor,
                    object : CompanionDeviceManager.Callback() {
                        override fun onAssociationPending(intentSender: IntentSender) {
                            val currentActivity = activity
                            if (currentActivity == null) {
                                complete(
                                    Result.failure(
                                        FlutterError(
                                            "AssociationFailed",
                                            "Companion device association requires an attached Activity",
                                            null
                                        )
                                    )
                                )
                                return
                            }
                            startIntentSenderForResult(
                                currentActivity,
                                intentSender, SELECT_DEVICE_REQUEST_CODE, null, 0, 0, 0, null
                            )
                        }

                        override fun onAssociationCreated(associationInfo: AssociationInfo) {
                            complete(Result.success(associationInfo.toPlatformAssociation()))
                        }

                        override fun onFailure(errorMessage: CharSequence?) {
                            complete(
                                Result.failure(
                                    FlutterError(
                                        "AssociationFailed",
                                        errorMessage.toString(),
                                        null
                                    )
                                )
                            )
                        }
                    }
                )
            } catch (e: Exception) {
                // SecurityException when REQUEST_COMPANION_* permissions are missing.
                complete(
                    Result.failure(
                        FlutterError(
                            "AssociationFailed",
                            e.message ?: "Unable to start companion device association",
                            null
                        )
                    )
                )
            }
        }
    }

    override fun companionDisassociate(associationId: Long) {
        requireCompanionAssociationSupport()
        companionDeviceManager.disassociate(associationId.toInt())
    }

    override fun getCompanionAssociations(): List<PlatformCompanionAssociation> {
        requireCompanionAssociationSupport()

        return companionDeviceManager.myAssociations.map { it.toPlatformAssociation() }
    }

    @android.annotation.TargetApi(Build.VERSION_CODES.TIRAMISU)
    private fun AssociationInfo.toPlatformAssociation() = PlatformCompanionAssociation(
        id = id.toLong(),
        deviceId = deviceMacAddress?.toString(),
        displayName = displayName?.toString(),
        deviceProfile = deviceProfile,
    )

    private fun requireCompanionAssociationSupport() {
        if (!isCompanionAssociationPlatformSupported()) {
            throw FlutterError(
                "UnsupportedAndroidVersion",
                "Associating companion devices requires Android API 33 or higher",
                null
            )
        }
    }

    private fun isCompanionAssociationPlatformSupported(): Boolean {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            context.packageManager.hasSystemFeature(PackageManager.FEATURE_COMPANION_DEVICE_SETUP)
    }

    private fun buildBleDeviceFilters(
        filter: PlatformBleCompanionFilter
    ): List<BluetoothLeDeviceFilter> {
        return scanFilterSpecs(filter.serviceUuids, null, filter.manufacturerData)
            .map { spec ->
                val scanFilterBuilder = ScanFilter.Builder()
                filter.deviceId?.let { scanFilterBuilder.setDeviceAddress(it) }
                spec.serviceUuid?.let {
                    scanFilterBuilder.setServiceUuid(ParcelUuid(it.toBluetoothUuid()))
                }
                spec.manufacturerId?.let { id ->
                    spec.manufacturerData?.let { data ->
                        scanFilterBuilder.setManufacturerData(id.toInt(), data)
                    }
                }

                val deviceFilterBuilder = BluetoothLeDeviceFilter.Builder()
                    .setScanFilter(scanFilterBuilder.build())
                filter.namePattern?.let {
                    deviceFilterBuilder.setNamePattern(Pattern.compile(it))
                }
                deviceFilterBuilder.build()
            }
    }

    override suspend fun discoverServices(deviceId: String) {
        attachedGatt(deviceId)
        awaitGattCompletion<Unit> { complete ->
            AndroidGattBroker.enqueue(
                GattOperation(
                    deviceId = deviceId,
                    kind = GattOperationKind.DISCOVER_SERVICES,
                    client = this,
                    start = { it.discoverServices() },
                    onComplete = { status, _ ->
                        if (status == BluetoothGatt.GATT_SUCCESS) {
                            complete(Result.success(Unit))
                        } else {
                            complete(Result.failure(gattError("Service discovery failed", status)))
                        }
                    },
                    onStartFailed = {
                        complete(Result.failure(FlutterError(
                            "DiscoveryFailed", "Failed to initiate service discovery", null,
                        )))
                    },
                    onDisconnected = {
                        complete(Result.failure(FlutterError(
                            "Disconnected", "Connection lost during service discovery", null,
                        )))
                    },
                )
            )
        }
    }

    override suspend fun setNotifiable(
        deviceId: String,
        service: String,
        characteristic: String,
        bleInputProperty: PlatformBleInputProperty,
    ) {
        val gatt = attachedGatt(deviceId)
        val gattChar = gatt.getKnownCharacteristic(service, characteristic)
        val descriptor = gattChar.getDescriptor(DESC__CLIENT_CHAR_CONFIGURATION)
            ?: throw FlutterError(
                "IllegalArgument",
                "Missing client characteristic configuration descriptor for $characteristic",
                null
            )
        val (value, enable) = when (bleInputProperty) {
            PlatformBleInputProperty.NOTIFICATION -> BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE to true
            PlatformBleInputProperty.INDICATION -> BluetoothGattDescriptor.ENABLE_INDICATION_VALUE to true
            else -> BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE to false
        }
        val notificationKey = NotificationKey(
            deviceId,
            service.toBluetoothUuid().toString(),
            characteristic.toBluetoothUuid().toString(),
        )
        awaitGattCompletion<Unit> { complete ->
            var previous: PlatformBleInputProperty? = null
            var localChanged = false
            var immediate: Result<Unit>? = null
            AndroidGattBroker.enqueue(
                GattOperation(
                    deviceId = deviceId,
                    kind = GattOperationKind.WRITE_DESCRIPTOR,
                    client = this,
                    start = { current ->
                        // Apply each claim only when its descriptor reaches the head
                        // of the queue. A failed write rolls back before the next one.
                        val transition = AndroidGattBroker.updateNotificationClaim(
                            notificationKey, this, bleInputProperty, enable,
                        )
                        previous = transition.previous
                        val conflict = transition.conflict
                        if (conflict != null) {
                            immediate = Result.failure(FlutterError(
                                "InvalidState",
                                "Another Flutter engine configured $characteristic for " +
                                    conflict.name.lowercase(),
                                null,
                            ))
                            false
                        } else if (!transition.needsNativeWrite) {
                            immediate = Result.success(Unit)
                            false
                        } else {
                            descriptor.value = value
                            localChanged = current.setCharacteristicNotification(gattChar, enable)
                            localChanged && current.writeDescriptor(descriptor)
                        }
                    },
                    rollback = {
                        if (immediate == null) {
                            val enabled = AndroidGattBroker.restoreNotificationClaim(
                                notificationKey, this, previous,
                            )
                            if (localChanged && enabled != enable) {
                                val restored = try {
                                    gatt.setCharacteristicNotification(gattChar, enabled)
                                } catch (error: SecurityException) {
                                    Log.w("QuickBluePlugin", "Cannot restore notification delivery", error)
                                    false
                                }
                                if (!restored) {
                                    Log.w("QuickBluePlugin", "Notification rollback failed for $characteristic")
                                    // A failed last-owner disable left local delivery off.
                                    // Do not retain a claim that cannot receive updates.
                                    if (enabled) AndroidGattBroker.restoreNotificationClaim(
                                        notificationKey, this, null,
                                    )
                                }
                            }
                        }
                    },
                    onComplete = { status, _ ->
                        if (status == BluetoothGatt.GATT_SUCCESS) {
                            complete(Result.success(Unit))
                        } else {
                            complete(
                                Result.failure(
                                    gattError(
                                        "Descriptor write failed for $characteristic",
                                        status
                                    )
                                )
                            )
                        }
                    },
                    onStartFailed = {
                        complete(immediate ?: Result.failure(FlutterError(
                            "DescriptorWriteFailed",
                            "Failed to initiate descriptor write for $characteristic",
                            null,
                        )))
                    },
                    onDisconnected = {
                        complete(
                            Result.failure(
                                FlutterError(
                                    "Disconnected",
                                    "Connection lost before the descriptor write was acknowledged",
                                    null
                                )
                            )
                        )
                    },
                )
            )
        }
    }

    override suspend fun readValue(
        deviceId: String,
        service: String,
        characteristic: String,
    ): ByteArray {
        val gatt = attachedGatt(deviceId)
        val gattChar = gatt.getKnownCharacteristic(service, characteristic)
        return awaitGattCompletion { complete ->
            AndroidGattBroker.enqueue(
                GattOperation(
                    deviceId = deviceId,
                    kind = GattOperationKind.READ_CHARACTERISTIC,
                    client = this,
                    start = { it.readCharacteristic(gattChar) },
                    onComplete = { status, value ->
                        if (status == BluetoothGatt.GATT_SUCCESS) {
                            complete(Result.success(value ?: byteArrayOf()))
                        } else {
                            complete(
                                Result.failure(
                                    gattError(
                                        "Characteristic read failed for $characteristic",
                                        status
                                    )
                                )
                            )
                        }
                    },
                    onStartFailed = {
                        complete(
                            Result.failure(
                                FlutterError(
                                    "ReadFailed",
                                    "Failed to initiate read from $characteristic",
                                    null
                                )
                            )
                        )
                    },
                    onDisconnected = {
                        complete(
                            Result.failure(
                                FlutterError(
                                    "Disconnected",
                                    "Connection lost before the read was acknowledged",
                                    null
                                )
                            )
                        )
                    },
                )
            )
        }
    }

    override suspend fun writeValue(
        deviceId: String,
        service: String,
        characteristic: String,
        value: ByteArray,
        bleOutputProperty: PlatformBleOutputProperty,
    ) {
        val gatt = attachedGatt(deviceId)
        val gattChar = gatt.getKnownCharacteristic(service, characteristic)

        val writeType =
            if (bleOutputProperty == PlatformBleOutputProperty.WITHOUT_RESPONSE)
                BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
            else
                BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
        awaitGattCompletion { complete ->
            AndroidGattBroker.enqueue(
                GattOperation(
                    deviceId = deviceId,
                    kind = GattOperationKind.WRITE_CHARACTERISTIC,
                    client = this,
                    start = {
                        gattChar.writeType = writeType
                        gattChar.value = value
                        it.writeCharacteristic(gattChar)
                    },
                    onComplete = { status, _ ->
                        if (status == BluetoothGatt.GATT_SUCCESS) {
                            complete(Result.success(Unit))
                        } else {
                            complete(
                                Result.failure(
                                    gattError(
                                        "Characteristic write failed for $characteristic",
                                        status
                                    )
                                )
                            )
                        }
                    },
                    onStartFailed = {
                        complete(
                            Result.failure(
                                FlutterError(
                                    "WriteFailed",
                                    "Failed to initiate write to $characteristic",
                                    null
                                )
                            )
                        )
                    },
                    onDisconnected = {
                        complete(
                            Result.failure(
                                FlutterError(
                                    "Disconnected",
                                    "Connection lost before the write was acknowledged",
                                    null
                                )
                            )
                        )
                    },
                )
            )
        }
    }

    override fun requestMtu(deviceId: String, expectedMtu: Long) {
        attachedGatt(deviceId)
        AndroidGattBroker.enqueue(
            GattOperation(
                deviceId = deviceId,
                kind = GattOperationKind.REQUEST_MTU,
                client = this,
                start = { it.requestMtu(expectedMtu.toInt()) },
                onStartFailed = {
                    mtuChangedListener.onMtuError(deviceId, BluetoothGatt.GATT_FAILURE)
                },
                onDisconnected = {
                    mtuChangedListener.onMtuError(deviceId, BluetoothGatt.GATT_FAILURE)
                },
            )
        )
    }

    override suspend fun openL2cap(deviceId: String, psm: Long) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            throw FlutterError(
                "UnsupportedAndroidVersion",
                "L2CAP requires Android API 29 or higher",
                null
            )
        }

        val gatt = attachedGatt(deviceId)
        if (streamDelegates.containsKey(deviceId)) {
            throw FlutterError("DeviceBusy", "L2CAP socket already open for $deviceId", null)
        }
        val socket = gatt.device.createInsecureL2capChannel(psm.toInt())
        awaitGattCompletion { complete ->
            lateinit var delegate: L2CapStreamDelegate
            fun postEvent(data: ByteArray? = null, error: Exception? = null, closed: Boolean? = null) {
                mainThreadHandler.post {
                    // During a local close the pending bridge reply owns completion.
                    if (delegate.closing) return@post
                    if (closed == true) {
                        if (!streamDelegates.remove(deviceId, delegate)) return@post
                    } else if (streamDelegates[deviceId] !== delegate) {
                        return@post
                    }
                    l2CapSocketEventsListener.onSocketEvent(
                        PlatformL2CapSocketEvent(
                            deviceId = gatt.device.address,
                            data = data,
                            error = error?.let { it.message ?: "" },
                            closed = closed,
                        )
                    )
                }
            }
            delegate = L2CapStreamDelegate(
                socket = socket.asL2CapSocket(),
                onOpenSettled = { result ->
                    if (result.isFailure) streamDelegates.remove(deviceId, delegate)
                    complete(result)
                },
                closedCallback = { postEvent(closed = true) },
                streamCallback = { postEvent(data = it) },
                errorCallback = { postEvent(error = it) },
            )

            streamDelegates[deviceId] = delegate
        }
    }

    private fun streamDelegate(deviceId: String): L2CapStreamDelegate =
        streamDelegates[deviceId]
            ?: throw FlutterError(
                "IllegalArgument",
                "No stream delegate for deviceId: $deviceId",
                null
            )

    override suspend fun closeL2cap(deviceId: String) {
        val delegate = streamDelegate(deviceId)
        try {
            delegate.close().await()
        } finally {
            streamDelegates.remove(deviceId, delegate)
        }
    }

    override fun writeL2cap(deviceId: String, value: ByteArray) {
        streamDelegate(deviceId).write(value)
    }

    /**
     * Bridges the callback-based GATT operation API onto a suspending Pigeon
     * method: the completer resumes the caller exactly once with the operation's
     * result, or fails it with the operation's error.
     */
    private suspend fun <T> awaitGattCompletion(
        enqueue: ((Result<T>) -> Unit) -> Unit,
    ): T = suspendCancellableCoroutine<T> { continuation ->
        val complete: (Result<T>) -> Unit = { result ->
            result
                .onSuccess { value ->
                    if (continuation.isActive) continuation.resume(value)
                }
                .onFailure { error ->
                    if (continuation.isActive) continuation.resumeWithException(error)
                }
        }
        enqueue(complete)
    }

    /// Sends a FlutterApi event from a fresh Main coroutine. The generated
    /// FlutterApi methods suspend until Dart replies, so they can no longer be
    /// invoked synchronously; replies are best-effort and a failed reply must
    /// not crash the host.
    private fun sendToFlutter(block: suspend (QuickBlueFlutterApi) -> Unit) {
        val api = quickBlueFlutterApi ?: return
        CoroutineScope(Dispatchers.Main.immediate).launch {
            try {
                block(api)
            } catch (error: FlutterError) {
                Log.w("QuickBluePlugin", "Flutter did not accept an event: ${error.message}")
            } catch (error: IllegalStateException) {
                Log.w("QuickBluePlugin", "FlutterApi send failed: ${error.message}")
            }
        }
    }

    private fun ensureBluetoothScanPermission() =
        ensurePermission(android.Manifest.permission.BLUETOOTH_SCAN)

    private fun ensureBluetoothConnectPermission() =
        ensurePermission(android.Manifest.permission.BLUETOOTH_CONNECT)

    private fun ensurePermission(permission: String) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            ContextCompat.checkSelfPermission(context, permission) != PackageManager.PERMISSION_GRANTED
        ) {
            throw FlutterError(
                "MissingPermission",
                "Missing Android permission: ${permission.substringAfterLast('.')}",
                null
            )
        }
    }

    private fun remoteDevice(deviceId: String): BluetoothDevice {
        return try {
            bluetoothManager.adapter?.getRemoteDevice(deviceId)
                ?: throw FlutterError("Unavailable", "Bluetooth is unavailable", null)
        } catch (_: IllegalArgumentException) {
            throw FlutterError("IllegalArgument", "Invalid deviceId: $deviceId", null)
        }
    }
}

private val Intent.bluetoothDeviceExtra: BluetoothDevice?
    get() {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            getParcelableExtra(BluetoothDevice.EXTRA_DEVICE, BluetoothDevice::class.java)
        } else {
            @Suppress("DEPRECATION")
            getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)
        }
    }

private fun Int.toPlatformBondState(): PlatformBondState {
    return when (this) {
        BluetoothDevice.BOND_NONE -> PlatformBondState.NOT_BONDED
        BluetoothDevice.BOND_BONDING -> PlatformBondState.BONDING
        BluetoothDevice.BOND_BONDED -> PlatformBondState.BONDED
        else -> PlatformBondState.UNKNOWN
    }
}

/**
 * The subset of [BluetoothSocket] the L2CAP delegate depends on. Extracted so a
 * JVM unit test can drive the connection lifecycle without an Android device.
 */
internal interface L2CapSocket {
    fun connect()
    fun close()
    val inputStream: InputStream
    val outputStream: OutputStream
}

internal fun BluetoothSocket.asL2CapSocket(): L2CapSocket = object : L2CapSocket {
    override fun connect() = this@asL2CapSocket.connect()
    override fun close() = this@asL2CapSocket.close()
    override val inputStream: InputStream get() = this@asL2CapSocket.inputStream
    override val outputStream: OutputStream get() = this@asL2CapSocket.outputStream
}

internal class L2CapStreamDelegate(
    private val socket: L2CapSocket,
    /**
     * Resolves the pending `openL2cap` call exactly once: with success once the
     * socket is connected, or with failure when the connection attempt fails or the
     * socket is closed before it connects.
     */
    private val onOpenSettled: (Result<Unit>) -> Unit,
    val closedCallback: () -> Unit,
    val streamCallback: (ByteArray) -> Unit,
    val errorCallback: (Exception) -> Unit,
    ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val callbackDispatcher: CoroutineDispatcher = Dispatchers.Main,
) {

    // SupervisorJob ensures that a failure in one child doesn't cancel the entire scope.
    private val scope = CoroutineScope(SupervisorJob() + ioDispatcher)
    private val writeDispatcher = newSingleThreadContext("L2CapWriteThread")

    // Terminal callbacks (error/closed) are delivered from this scope, which is
    // never cancelled, so they cannot be lost when `scope` is torn down.
    private val callbackScope = CoroutineScope(callbackDispatcher)
    private val terminal = CompletableDeferred<Unit>()
    private val pendingWrites = AtomicInteger()
    @Volatile var closing = false
        private set
    private val closed = AtomicBoolean(false)
    private val openSettled = AtomicBoolean(false)

    init {
        scope.launch {
            try {
                socket.connect() // This is a blocking call, so it's run within Dispatchers.IO

                if (closed.get()) {
                    // The socket was closed while the connection attempt was in
                    // flight, so it is not usable: `finish` has already failed the
                    // pending open, and a socket that is already gone is never
                    // reported as opened.
                    return@launch
                }

                withContext(callbackDispatcher) {
                    settleOpen(Result.success(Unit))
                }

                startReadLoop()

            } catch (e: CancellationException) {
                // `close()` cancelled the scope while the attempt was in flight;
                // `finish` settled the pending open when it claimed the terminal
                // state, so there is nothing left to report here.
                throw e
            } catch (e: Exception) {
                finish(e)
            }
        }
    }

    private fun startReadLoop() {
        scope.launch {
            try {
                val buffer = ByteArray(8192) // Allocate buffer once and reuse it
                while (isActive) { // Loop until the coroutine is cancelled
                    val bytesRead = socket.inputStream.read(buffer)
                    if (bytesRead == -1) {
                        // End of stream reached, connection is closed by the peer.
                        break
                    }
                    // This copy is still required by the original callback signature.
                    // For better performance, change the callback to accept the buffer and size.
                    val data = buffer.copyOfRange(0, bytesRead)
                    withContext(callbackDispatcher) {
                        streamCallback(data)
                    }
                }
            } catch (e: IOException) {
                // This is expected when the socket is closed, either locally or remotely.
            } catch (e: Exception) {
                finish(e)
            } finally {
                finish(null)
            }
        }
    }

    @Synchronized
    fun write(data: ByteArray) {
        check(!closing && !closed.get()) { "L2CAP socket is closing" }
        pendingWrites.incrementAndGet()
        scope.launch(writeDispatcher) {
            try {
                socket.outputStream.write(data)
                pendingWrites.decrementAndGet()
            } catch (e: Exception) {
                finish(e)
            }
        }
    }

    @Synchronized
    fun close(drainTimeoutMillis: Long = 15_000L): Deferred<Unit> {
        if (!closing) {
            closing = true
            if (pendingWrites.get() == 0) {
                finish(null)
            } else {
                // A blocked write cannot run its own deadline. The first finish
                // cancels both jobs and closes the socket to interrupt blocked IO.
                scope.launch {
                    delay(drainTimeoutMillis)
                    finish(IOException("L2CAP close timed out draining writes"))
                }
                scope.launch(writeDispatcher) { finish(null) }
            }
        }
        return terminal
    }

    fun abort() = finish(null)

    private fun settleOpen(result: Result<Unit>) {
        // Exactly once, whether or not the connection ever opened.
        if (!openSettled.compareAndSet(false, true)) return
        callbackScope.launch {
            onOpenSettled(result)
        }
    }

    private fun closedBeforeOpen(): FlutterError = FlutterError(
        "L2CapClosed",
        "The L2CAP socket was closed before the connection was established",
        null,
    )

    /**
     * Claims the terminal state before scheduling any callback: an explicit close
     * racing a failure cannot emit an error after the closed event, and each
     * terminal callback fires at most once. `failure` distinguishes a failed
     * connection from an explicit closure.
     */
    private fun finish(cause: Exception?) {
        synchronized(this) { if (!closed.compareAndSet(false, true)) return }
        val failure = cause ?: if (pendingWrites.get() > 0) {
            IOException("L2CAP socket closed with pending writes")
        } else null

        // Settle the pending open from the path that claims the terminal state. A
        // close can cancel the connect coroutine before it ever starts, so the
        // connect path cannot be relied on to settle `openL2cap`; without this the
        // Dart future would stay pending forever. `settleOpen` keeps it to exactly
        // one result, and an explicit closure is reported as such rather than as
        // a connection failure.
        settleOpen(
            if (failure == null) {
                Result.failure(closedBeforeOpen())
            } else {
                Result.failure(
                    FlutterError(
                        "L2CapError",
                        failure.message ?: "The L2CAP connection failed",
                        null,
                    )
                )
            }
        )

        scope.cancel()
        writeDispatcher.close()

        val result = try {
            socket.close()
            failure
        } catch (e: Exception) {
            failure ?: e
        }

        if (result == null) terminal.complete(Unit)
        else terminal.completeExceptionally(result)
        callbackScope.launch {
            if (result != null) {
                errorCallback(result)
            }
            closedCallback()
        }
    }
}

val ScanResult.manufacturerDataHead: ByteArray?
    get() {
        val sparseArray = scanRecord?.manufacturerSpecificData ?: return null
        if (sparseArray.size() == 0) return null

        return sparseArray.keyAt(0).toShort().toByteArray() + sparseArray.valueAt(0)
    }

val ScanResult.manufacturerData: ByteArray?
    get() {
        val sparseArray = scanRecord?.manufacturerSpecificData ?: return null
        if (sparseArray.size() == 0) return null

        return sparseArray.valueAt(0)
    }

val ScanResult.serviceData: Map<String, ByteArray>
    get() {
        return scanRecord?.serviceData?.mapKeys { it.key.uuid.toString() } ?: emptyMap()
    }

fun Short.toByteArray(byteOrder: ByteOrder = ByteOrder.LITTLE_ENDIAN): ByteArray =
    ByteBuffer.allocate(2 /*Short.SIZE_BYTES*/).order(byteOrder).putShort(this).array()

fun String.toBluetoothUuid(): UUID {
    val normalized = trim().removePrefix("{").removeSuffix("}").lowercase()
    return when (normalized.length) {
        4 -> UUID.fromString("0000$normalized-0000-1000-8000-00805f9b34fb")
        8 -> UUID.fromString("$normalized-0000-1000-8000-00805f9b34fb")
        else -> UUID.fromString(normalized)
    }
}

fun BluetoothGatt.getKnownCharacteristic(
    service: String,
    characteristic: String,
): BluetoothGattCharacteristic {
    val gattChar = try {
        getService(service.toBluetoothUuid())?.getCharacteristic(characteristic.toBluetoothUuid())
    } catch (error: IllegalArgumentException) {
        throw FlutterError(
            "IllegalArgument",
            "Invalid service or characteristic UUID: ${error.message}",
            null,
        )
    }
    return gattChar ?: throw FlutterError(
        "IllegalArgument",
        "Unknown characteristic: $characteristic",
        null,
    )
}

private val DESC__CLIENT_CHAR_CONFIGURATION =
    UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

class BluetoothStateListener(
    private val context: Context,
    private val bluetoothManager: BluetoothManager,
) : BluetoothStateStreamHandler() {
    private var eventSink: PigeonEventSink<PlatformBluetoothState>? = null
    private var receiverRegistered = false
    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == BluetoothAdapter.ACTION_STATE_CHANGED) {
                emitCurrentState()
            }
        }
    }

    override fun onListen(p0: Any?, sink: PigeonEventSink<PlatformBluetoothState>) {
        eventSink = sink
        emitCurrentState()
        registerReceiver()
    }

    override fun onCancel(p0: Any?) {
        unregisterReceiver()
        eventSink = null
    }

    fun onEventsDone() {
        unregisterReceiver()
        eventSink?.endOfStream()
        eventSink = null
    }

    private fun emitCurrentState() {
        eventSink?.success(currentState())
    }

    private fun registerReceiver() {
        if (receiverRegistered) return
        // API 34+ throws SecurityException when a dynamically registered receiver
        // for non-system broadcasts omits the exported flag. Bluetooth power
        // transitions are sent by the privileged Bluetooth process, so the receiver
        // must be exported to receive them; RECEIVER_NOT_EXPORTED would only ever
        // deliver the initial state read in onListen().
        ContextCompat.registerReceiver(
            context,
            receiver,
            IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED),
            ContextCompat.RECEIVER_EXPORTED,
        )
        receiverRegistered = true
    }

    private fun unregisterReceiver() {
        if (!receiverRegistered) return
        context.unregisterReceiver(receiver)
        receiverRegistered = false
    }

    private fun currentState(): PlatformBluetoothState {
        val adapter = bluetoothManager.adapter ?: return PlatformBluetoothState.UNAVAILABLE
        if (!context.hasBluetoothPermission()) {
            return PlatformBluetoothState.UNAUTHORIZED
        }
        return when (adapter.state) {
            BluetoothAdapter.STATE_ON -> PlatformBluetoothState.POWERED_ON
            BluetoothAdapter.STATE_OFF -> PlatformBluetoothState.POWERED_OFF
            else -> PlatformBluetoothState.UNKNOWN
        }
    }
}

private fun Context.hasBluetoothPermission(): Boolean {
    return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        ContextCompat.checkSelfPermission(
            this,
            android.Manifest.permission.BLUETOOTH_CONNECT
        ) == PackageManager.PERMISSION_GRANTED
    } else {
        val bluetoothPerm = ContextCompat.checkSelfPermission(
            this,
            android.Manifest.permission.BLUETOOTH
        ) == PackageManager.PERMISSION_GRANTED
        val adminPerm = ContextCompat.checkSelfPermission(
            this,
            android.Manifest.permission.BLUETOOTH_ADMIN
        ) == PackageManager.PERMISSION_GRANTED
        bluetoothPerm && adminPerm
    }
}

internal fun BluetoothGattCharacteristic.toPlatformCharacteristic(): PlatformCharacteristic {
    val props = properties
    return PlatformCharacteristic(
        uuid = uuid.toString(),
        canRead = props and BluetoothGattCharacteristic.PROPERTY_READ != 0,
        canWriteWithResponse = props and BluetoothGattCharacteristic.PROPERTY_WRITE != 0,
        canWriteWithoutResponse = props and BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE != 0,
        canNotify = props and BluetoothGattCharacteristic.PROPERTY_NOTIFY != 0,
        canIndicate = props and BluetoothGattCharacteristic.PROPERTY_INDICATE != 0,
    )
}

private fun PlatformAndroidScanMode.toAndroidScanMode(): Int {
    return when (this) {
        PlatformAndroidScanMode.OPPORTUNISTIC -> ScanSettings.SCAN_MODE_OPPORTUNISTIC
        PlatformAndroidScanMode.LOW_POWER -> ScanSettings.SCAN_MODE_LOW_POWER
        PlatformAndroidScanMode.BALANCED -> ScanSettings.SCAN_MODE_BALANCED
        PlatformAndroidScanMode.LOW_LATENCY -> ScanSettings.SCAN_MODE_LOW_LATENCY
    }
}

private fun PlatformAndroidScanCallbackType.toAndroidScanCallbackType(): Int {
    return when (this) {
        PlatformAndroidScanCallbackType.ALL_MATCHES -> ScanSettings.CALLBACK_TYPE_ALL_MATCHES
        PlatformAndroidScanCallbackType.FIRST_MATCH -> ScanSettings.CALLBACK_TYPE_FIRST_MATCH
        PlatformAndroidScanCallbackType.MATCH_LOST -> ScanSettings.CALLBACK_TYPE_MATCH_LOST
        PlatformAndroidScanCallbackType.FIRST_MATCH_AND_MATCH_LOST ->
            ScanSettings.CALLBACK_TYPE_FIRST_MATCH or ScanSettings.CALLBACK_TYPE_MATCH_LOST
    }
}

private fun PlatformAndroidScanMatchMode.toAndroidScanMatchMode(): Int {
    return when (this) {
        PlatformAndroidScanMatchMode.AGGRESSIVE -> ScanSettings.MATCH_MODE_AGGRESSIVE
        PlatformAndroidScanMatchMode.STICKY -> ScanSettings.MATCH_MODE_STICKY
    }
}

private fun PlatformAndroidScanNumOfMatches.toAndroidScanNumOfMatches(): Int {
    return when (this) {
        PlatformAndroidScanNumOfMatches.ONE -> ScanSettings.MATCH_NUM_ONE_ADVERTISEMENT
        PlatformAndroidScanNumOfMatches.FEW -> ScanSettings.MATCH_NUM_FEW_ADVERTISEMENT
        PlatformAndroidScanNumOfMatches.MAX -> ScanSettings.MATCH_NUM_MAX_ADVERTISEMENT
    }
}

private fun PlatformAndroidScanPhy.toAndroidScanPhy(): Int {
    return when (this) {
        PlatformAndroidScanPhy.LE1M -> BluetoothDevice.PHY_LE_1M
        PlatformAndroidScanPhy.LE_CODED -> BluetoothDevice.PHY_LE_CODED
        PlatformAndroidScanPhy.ALL_SUPPORTED -> ScanSettings.PHY_LE_ALL_SUPPORTED
    }
}

class ScanResultListener : ScanResultsStreamHandler() {
    private var eventSink: PigeonEventSink<PlatformScanResult>? = null

    override fun onListen(p0: Any?, sink: PigeonEventSink<PlatformScanResult>) {
        eventSink = sink
    }

    fun onScanResult(result: PlatformScanResult) {
        eventSink?.success(result)
    }

    fun onScanError(errorCode: Int) {
        eventSink?.error("ScanError", "Error while scanning", errorCode)
    }

    fun onEventsDone() {
        eventSink?.endOfStream()
        eventSink = null
    }
}

class BondStateChangesListener : BondStateChangesStreamHandler() {
    private var eventSink: PigeonEventSink<PlatformBondStateChange>? = null

    override fun onListen(p0: Any?, sink: PigeonEventSink<PlatformBondStateChange>) {
        eventSink = sink
    }

    override fun onCancel(p0: Any?) {
        eventSink = null
    }

    fun onBondStateChanged(stateChange: PlatformBondStateChange) {
        eventSink?.success(stateChange)
    }

    fun onEventsDone() {
        eventSink?.endOfStream()
        eventSink = null
    }
}

class MtuChangedListener : MtuChangedStreamHandler() {
    private var eventSink: PigeonEventSink<PlatformMtuChange>? = null

    override fun onListen(p0: Any?, sink: PigeonEventSink<PlatformMtuChange>) {
        eventSink = sink
    }

    fun onMtuChanged(result: PlatformMtuChange) {
        eventSink?.success(result)
    }

    fun onMtuError(deviceId: String, errorCode: Int) {
        eventSink?.error(
            "MtuError",
            "Error while requesting MTU",
            mapOf("deviceId" to deviceId, "status" to errorCode),
        )
    }

    fun onEventsDone() {
        eventSink?.endOfStream()
        eventSink = null
    }
}

class L2CapSocketEventsListener : L2CapSocketEventsStreamHandler() {
    private var eventSink: PigeonEventSink<PlatformL2CapSocketEvent>? = null

    override fun onListen(p0: Any?, sink: PigeonEventSink<PlatformL2CapSocketEvent>) {
        eventSink = sink
    }

    fun onSocketEvent(result: PlatformL2CapSocketEvent) {
        eventSink?.success(result)
    }

    fun onEventsDone() {
        eventSink?.endOfStream()
        eventSink = null
    }
}

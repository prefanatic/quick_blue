package com.example.quick_blue

import android.bluetooth.*
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.companion.BluetoothLeDeviceFilter
import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.ArgumentCaptor
import org.mockito.Mockito.*
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.util.ReflectionHelpers
import java.time.Duration

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], manifest = Config.NONE)
class AndroidLifecycleTest {
    private val id = "AA:BB:CC:DD:EE:FF"
    private val plugin = QuickBluePlugin()
    private val peer = QuickBluePlugin()
    private val context: Context = RuntimeEnvironment.getApplication()
    private val device = mock(BluetoothDevice::class.java)
    private val gatt = mock(BluetoothGatt::class.java)
    private lateinit var callback: BluetoothGattCallback
    private val main = shadowOf(Looper.getMainLooper())

    @Before
    fun connect() {
        for (client in listOf(plugin, peer)) {
            ReflectionHelpers.setField(client, "context", context)
            ReflectionHelpers.setField(client, "isAttachedToEngine", true)
            ReflectionHelpers.setField(client, "mainThreadHandler", Handler(Looper.getMainLooper()))
        }
        `when`(device.address).thenReturn(id)
        `when`(gatt.device).thenReturn(device)
        `when`(device.connectGatt(eq(context), eq(false), any(BluetoothGattCallback::class.java),
            eq(BluetoothDevice.TRANSPORT_LE))).thenAnswer {
            callback = it.getArgument(2)
            gatt
        }
        AndroidGattBroker.connect(plugin, context, device)
        callback.onConnectionStateChange(gatt, 0, BluetoothGatt.STATE_CONNECTED)
        AndroidGattBroker.connect(peer, context, device)
        main.idle()
    }

    @After
    fun cleanup() {
        AndroidGattBroker.detach(plugin)
        AndroidGattBroker.detach(peer)
        main.idle()
    }

    @Test
    fun mtuErrorIdentifiesRequestingDevice() {
        val sink = mock(EventChannel.EventSink::class.java)
        ReflectionHelpers.getField<MtuChangedListener>(plugin, "mtuChangedListener")
            .onListen(null, PigeonEventSink(sink))
        plugin.emitMtuChanged(id, 23, 133)
        main.idle()
        verify(sink).error(eq("MtuError"), anyString(), eq(mapOf("deviceId" to id, "status" to 133)))
    }

    @Test
    fun missingScanPermissionCannotAbortDetach() {
        val manager = mock(BluetoothManager::class.java)
        val adapter = mock(BluetoothAdapter::class.java)
        val scanner = mock(android.bluetooth.le.BluetoothLeScanner::class.java)
        val binding = mock(io.flutter.embedding.engine.plugins.FlutterPlugin.FlutterPluginBinding::class.java)
        val messenger = mock(io.flutter.plugin.common.BinaryMessenger::class.java)
        `when`(binding.binaryMessenger).thenReturn(messenger)
        `when`(manager.adapter).thenReturn(adapter)
        `when`(adapter.bluetoothLeScanner).thenReturn(scanner)
        ReflectionHelpers.setField(plugin, "bluetoothManager", manager)
        doThrow(SecurityException("no SCAN")).`when`(scanner).stopScan(any(ScanCallback::class.java))
        plugin.onDetachedFromEngine(binding)
        assertFalse(plugin.isGattClientAttached)
        assertNull(AndroidGattBroker.attachedGatt(plugin, id))
        assertSame(gatt, AndroidGattBroker.attachedGatt(peer, id))
    }

    @Test
    fun batchScanUsesTheSingleResultPipeline() {
        val scan = ReflectionHelpers.getField<ScanCallback>(plugin, "scanCallback")
        val sink = mock(EventChannel.EventSink::class.java)
        ReflectionHelpers.getField<ScanResultListener>(plugin, "scanResultListener")
            .onListen(null, PigeonEventSink(sink))
        ReflectionHelpers.setField(plugin, "activeScanRssi", -80L)
        val results = listOf(-90, -60, -45).map { rssi ->
            mock(ScanResult::class.java).also {
                `when`(it.device).thenReturn(device)
                `when`(it.rssi).thenReturn(rssi)
            }
        }
        scan.onBatchScanResults(results.toMutableList())
        val captor = ArgumentCaptor.forClass(PlatformScanResult::class.java)
        verify(sink, times(2)).success(captor.capture())
        assertEquals(listOf(-60L, -45L), captor.allValues.map { it.rssi })
    }

    @Test
    fun absentAdapterReportsUnavailable() {
        val manager = mock(BluetoothManager::class.java)
        ReflectionHelpers.setField(plugin, "bluetoothManager", manager)
        shadowOf(RuntimeEnvironment.getApplication()).grantPermissions(android.Manifest.permission.BLUETOOTH_CONNECT)
        assertFalse(plugin.isBluetoothAvailable())
    }

    @Test
    fun shortCompanionServiceIsExpanded() {
        val request = PlatformBleCompanionFilter(serviceUuids = listOf("180d"))
        val filters = ReflectionHelpers.callInstanceMethod<List<BluetoothLeDeviceFilter>>(
            plugin, "buildBleDeviceFilters",
            ReflectionHelpers.ClassParameter.from(PlatformBleCompanionFilter::class.java, request),
        )
        val scanFilter = ReflectionHelpers.callInstanceMethod<ScanFilter>(filters.single(), "getScanFilter")
        assertEquals("180d".toBluetoothUuid(), scanFilter.serviceUuid?.uuid)
    }

    @Test
    fun serviceChangeRetiresActiveAndQueuedDiscoveriesBeforeRetry() {
        val events = mutableListOf<String>()
        val client = mock(AndroidGattClient::class.java)
        `when`(client.isGattClientAttached).thenReturn(true)
        AndroidGattBroker.connect(client, context, device)
        fun discover(name: String) {
            AndroidGattBroker.enqueue(GattOperation(id, GattOperationKind.DISCOVER_SERVICES, client,
                start = { events.add(name); true },
                onComplete = { status, _ -> if (status == 0) events.add("success $name") }))
        }
        try {
            discover("active")
            discover("queued")
            callback.onServiceChanged(gatt)
            discover("retry")
            callback.onServicesDiscovered(gatt, 0)
            main.idle()
            assertEquals(listOf("active", "retry"), events)
            verify(client, never()).emitServices(id, emptyList())
            callback.onServicesDiscovered(gatt, 0)
            main.idle()
            assertEquals("success retry", events.last())
            verify(client).emitServices(id, emptyList())
        } finally {
            AndroidGattBroker.detach(client)
        }
    }

    @Test
    fun refusedDiscoveryFails() = runBlocking {
        val result = async(start = CoroutineStart.UNDISPATCHED) {
            runCatching { plugin.discoverServices(id) }
        }
        main.idle()
        assertTrue(withTimeout(1000) { result.await() }.exceptionOrNull() is FlutterError)
    }

    @Test
    fun failingDiscoveryDoesNotReportSuccess() = runBlocking {
        `when`(gatt.discoverServices()).thenReturn(true)
        val result = async(start = CoroutineStart.UNDISPATCHED) {
            runCatching { plugin.discoverServices(id) }
        }
        callback.onServicesDiscovered(gatt, 133)
        main.idle()
        val error = withTimeout(1000) { result.await() }.exceptionOrNull()
        assertEquals(133, (error as? FlutterError)?.details)
    }

    @Test
    fun detachRetiresQueuedWritesEvenIfSameEngineReattaches() {
        val events = mutableListOf<String>()
        AndroidGattBroker.enqueue(GattOperation(id, GattOperationKind.REQUEST_MTU, peer, start = { true }))
        AndroidGattBroker.enqueue(GattOperation(id, GattOperationKind.WRITE_CHARACTERISTIC, plugin,
            start = { events.add("write"); true }, onDisconnected = { events.add("disconnected") }))
        AndroidGattBroker.disconnect(plugin, id)
        AndroidGattBroker.connect(plugin, context, device)
        callback.onMtuChanged(gatt, 247, 0)
        main.idle()
        assertEquals(listOf("disconnected"), events)
    }

    @Test
    fun missingCallbackRetiresGattBeforeRetry() {
        val events = mutableListOf<String>()
        for (name in listOf("active", "queued")) {
            AndroidGattBroker.enqueue(GattOperation(id, GattOperationKind.WRITE_CHARACTERISTIC, plugin,
                start = { events.add(name); true }, onDisconnected = { events.add("closed") }))
        }
        main.idleFor(Duration.ofMinutes(1))
        assertEquals(listOf("active", "closed", "closed"), events)
        assertNull(AndroidGattBroker.sharedGatt(id))
        verify(gatt).close()
        val replacement = mock(BluetoothGatt::class.java)
        `when`(replacement.device).thenReturn(device)
        doReturn(replacement).`when`(device).connectGatt(eq(context), eq(false),
            any(BluetoothGattCallback::class.java), eq(BluetoothDevice.TRANSPORT_LE))
        AndroidGattBroker.connect(plugin, context, device)
        callback.onConnectionStateChange(replacement, 0, BluetoothGatt.STATE_CONNECTED)
        AndroidGattBroker.enqueue(GattOperation(id, GattOperationKind.WRITE_CHARACTERISTIC, plugin,
            start = { true }, onComplete = { status, _ -> events.add("result $status") }))
        callback.onCharacteristicWrite(gatt, characteristic, 133)
        callback.onCharacteristicWrite(replacement, characteristic, 0)
        main.idle()
        assertEquals("result 0", events.last())
    }

    private val characteristic = BluetoothGattCharacteristic("2a19".toBluetoothUuid(), 0, 0)
    private val descriptor = BluetoothGattDescriptor("2902".toBluetoothUuid(), 0)
    private val key = NotificationKey(id, "180f".toBluetoothUuid().toString(), characteristic.uuid.toString())

    private fun prepareDisable() {
        val service = BluetoothGattService("180f".toBluetoothUuid(), 0)
        service.addCharacteristic(characteristic)
        characteristic.addDescriptor(descriptor)
        `when`(gatt.getService(service.uuid)).thenReturn(service)
        `when`(gatt.setCharacteristicNotification(characteristic, false)).thenReturn(true)
        AndroidGattBroker.updateNotificationClaim(key, plugin, PlatformBleInputProperty.NOTIFICATION, true)
    }

    @Test
    fun queuedDetachCleanupPreservesPeerNotificationClaim() = runBlocking {
        prepareDisable()
        `when`(gatt.setCharacteristicNotification(characteristic, true)).thenReturn(true)
        `when`(gatt.writeDescriptor(descriptor)).thenReturn(true)
        AndroidGattBroker.enqueue(
            GattOperation(id, GattOperationKind.READ_CHARACTERISTIC, peer, start = { true })
        )
        val enable = async(start = CoroutineStart.UNDISPATCHED) {
            peer.setNotifiable(id, "180f", "2a19", PlatformBleInputProperty.NOTIFICATION)
        }
        plugin.disconnect(id)
        callback.onCharacteristicRead(gatt, characteristic, byteArrayOf(1), 0)
        callback.onDescriptorWrite(gatt, descriptor, 0)
        main.idle()
        withTimeout(1000) { enable.await() }

        verify(gatt, never()).setCharacteristicNotification(characteristic, false)
        verify(gatt).writeDescriptor(descriptor)
        Unit
    }

    @Test
    fun rejectedDisableRestoresLocalDelivery() = checkRejectedDisable(true)

    @Test
    fun refusedLocalRollbackDropsUndeliverableClaim() = checkRejectedDisable(false)

    private fun checkRejectedDisable(restored: Boolean) = runBlocking {
        prepareDisable()
        `when`(gatt.setCharacteristicNotification(characteristic, true)).thenReturn(restored)
        val result = async(start = CoroutineStart.UNDISPATCHED) {
            runCatching { plugin.setNotifiable(id, "180f", "2a19", PlatformBleInputProperty.DISABLED) }
        }
        main.idle()
        assertTrue(withTimeout(1000) { result.await() }.isFailure)
        verify(gatt).setCharacteristicNotification(characteristic, true)
        assertEquals(!restored, AndroidGattBroker.canDisableNotifications(key, gatt))
    }

    @Test
    fun failedDisableRestoresLocalDelivery() = runBlocking {
        prepareDisable()
        `when`(gatt.writeDescriptor(descriptor)).thenReturn(true)
        val result = async(start = CoroutineStart.UNDISPATCHED) {
            runCatching { plugin.setNotifiable(id, "180f", "2a19", PlatformBleInputProperty.DISABLED) }
        }
        callback.onDescriptorWrite(gatt, descriptor, 133)
        main.idle()
        assertTrue(withTimeout(1000) { result.await() }.isFailure)
        verify(gatt).setCharacteristicNotification(characteristic, true)
        Unit
    }

    @Test
    fun disconnectDoesNotRestoreObsoleteClaim() = runBlocking {
        prepareDisable()
        `when`(gatt.writeDescriptor(descriptor)).thenReturn(true)
        val result = async(start = CoroutineStart.UNDISPATCHED) {
            runCatching { plugin.setNotifiable(id, "180f", "2a19", PlatformBleInputProperty.DISABLED) }
        }
        callback.onConnectionStateChange(gatt, 0, BluetoothGatt.STATE_DISCONNECTED)
        main.idle()
        assertTrue(withTimeout(1000) { result.await() }.isFailure)
        AndroidGattBroker.connect(peer, context, device)
        callback.onConnectionStateChange(gatt, 0, BluetoothGatt.STATE_CONNECTED)
        val retry = AndroidGattBroker.updateNotificationClaim(key, peer, PlatformBleInputProperty.INDICATION, true)
        assertNull(retry.conflict)
    }
}

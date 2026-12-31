package com.example.quick_blue

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log

internal interface AndroidGattClient {
    val isGattClientAttached: Boolean

    fun emitConnectionState(
        deviceId: String,
        state: PlatformConnectionState,
        status: PlatformGattStatus,
        nativeStatus: Int,
    )

    fun emitServices(deviceId: String, services: List<PlatformServiceDiscovered>)
    fun emitGattServicesChanged(deviceId: String)
    fun emitMtuChanged(deviceId: String, mtu: Int, status: Int)
    fun emitCharacteristicValue(
        deviceId: String,
        serviceId: String,
        characteristicId: String,
        value: ByteArray,
    )

    fun closeGattStreams(deviceId: String)
}

internal data class NotificationKey(
    val deviceId: String,
    val serviceId: String,
    val characteristicId: String,
)

internal enum class GattOperationKind {
    DISCOVER_SERVICES,
    READ_CHARACTERISTIC,
    WRITE_CHARACTERISTIC,
    WRITE_DESCRIPTOR,
    REQUEST_MTU,
}

internal class GattOperation<Resource>(
    val deviceId: String,
    val kind: GattOperationKind,
    val client: AndroidGattClient? = null,
    val start: (Resource) -> Boolean,
    val onComplete: (Int, ByteArray?) -> Unit = { _, _ -> },
    val onStartFailed: () -> Unit = {},
    val onDisconnected: () -> Unit = {},
    val rollback: () -> Unit = {},
) {
    var detached = false
    fun canDeliver(): Boolean = !detached && client?.isGattClientAttached != false
}

internal data class NotificationTransition(
    val previous: PlatformBleInputProperty?,
    val conflict: PlatformBleInputProperty?,
    val needsNativeWrite: Boolean,
)

private data class DisconnectPlan(
    val gatt: BluetoothGatt?,
    val detachOnly: Boolean,
    val unclaimedNotifications: List<NotificationKey>,
)

/** Converts an omitted native disconnect callback into one bounded completion. */
internal class PendingDisconnectReconciler<Resource : Any>(
    private val timeoutMilliseconds: Long,
    private val schedule: (delayMilliseconds: Long, action: () -> Unit) -> Unit,
) {
    private val lock = Any()
    private val pending = mutableMapOf<String, Resource>()

    fun start(
        deviceId: String,
        resource: Resource,
        onExpired: (Resource) -> Unit,
    ) {
        synchronized(lock) {
            pending[deviceId] = resource
        }
        schedule(timeoutMilliseconds) {
            if (finish(deviceId, resource)) {
                onExpired(resource)
            }
        }
    }

    fun finish(deviceId: String, resource: Resource): Boolean = synchronized(lock) {
        if (pending[deviceId] !== resource) {
            false
        } else {
            pending.remove(deviceId)
            true
        }
    }
}

/** Rejects callbacks from a retired resource after a replacement is installed. */
internal class IdentityResourceRegistry<Resource : Any> {
    private val resources = mutableMapOf<String, Resource>()

    val values: Collection<Resource>
        get() = resources.values

    operator fun get(deviceId: String): Resource? = resources[deviceId]

    operator fun set(deviceId: String, resource: Resource) {
        resources[deviceId] = resource
    }

    fun isCurrent(deviceId: String, resource: Resource): Boolean =
        resources[deviceId] === resource

    fun remove(deviceId: String): Resource? = resources.remove(deviceId)

    fun removeIfCurrent(deviceId: String, resource: Resource): Boolean {
        if (!isCurrent(deviceId, resource)) return false
        resources.remove(deviceId)
        return true
    }
}

/** Process-wide owner of Android GATT connections shared by Flutter engines. */
@SuppressLint("MissingPermission")
internal object AndroidGattBroker {
    // Leave enough time for normal stacks while completing before the common
    // three-second application timeout.
    private const val DISCONNECT_RECONCILIATION_TIMEOUT_MILLISECONDS = 2_000L

    private val lock = Any()
    private val knownGatts = IdentityResourceRegistry<BluetoothGatt>()
    private val connectionStates = mutableMapOf<String, Int>()
    private val connectionClients = ConnectionClientSet<AndroidGattClient>()
    private val notificationClaims =
        NotificationClaimSet<NotificationKey, AndroidGattClient, PlatformBleInputProperty>()
    private val handler by lazy { Handler(Looper.getMainLooper()) }
    private val operationQueue = GattOperationQueue(
        resourceProvider = ::sharedGatt,
        onStarted = ::watchOperation,
        onFinished = { handler.removeCallbacksAndMessages(it) },
    )

    // A late callback carries no operation ID. Retire the whole link rather
    // than allow it to settle a subsequent operation of the same kind.
    private fun watchOperation(operation: GattOperation<BluetoothGatt>, gatt: BluetoothGatt) {
        handler.postAtTime({
            synchronized(lock) {
                if (operationQueue.isActive(operation)) {
                    completeDisconnection(gatt, BluetoothGatt.GATT_FAILURE, false)
                }
            }
        }, operation, android.os.SystemClock.uptimeMillis() + 30_000L)
    }

    private val pendingDisconnects = PendingDisconnectReconciler<BluetoothGatt>(
        timeoutMilliseconds = DISCONNECT_RECONCILIATION_TIMEOUT_MILLISECONDS,
        schedule = { delayMilliseconds, action ->
            Handler(Looper.getMainLooper()).postDelayed(action, delayMilliseconds)
        },
    )

    fun connectedGatts(): List<BluetoothGatt> = synchronized(lock) {
        knownGatts.values.toList()
    }

    fun attachedGatt(client: AndroidGattClient, deviceId: String): BluetoothGatt? =
        synchronized(lock) {
            if (connectionClients.contains(deviceId, client) &&
                connectionStates[deviceId] == BluetoothGatt.STATE_CONNECTED
            ) {
                knownGatts[deviceId]
            } else {
                null
            }
        }

    fun connect(
        client: AndroidGattClient,
        context: Context,
        device: BluetoothDevice,
    ) {
        val deviceId = device.address
        synchronized(lock) {
            val existingGatt = knownGatts[deviceId]
            if (existingGatt != null) {
                when (connectionStates[deviceId]) {
                    BluetoothGatt.STATE_DISCONNECTING -> throw FlutterError(
                        "DeviceBusy",
                        "The shared connection to $deviceId is still disconnecting",
                        null
                    )
                    BluetoothGatt.STATE_CONNECTED -> {
                        connectionClients.attach(deviceId, client)
                        client.emitConnectionState(
                            deviceId,
                            PlatformConnectionState.CONNECTED,
                            PlatformGattStatus.SUCCESS,
                            BluetoothGatt.GATT_SUCCESS,
                        )
                    }
                    else -> connectionClients.attach(deviceId, client)
                }
                return
            }

            connectionClients.attach(deviceId, client)
            try {
                connectionStates[deviceId] = BluetoothGatt.STATE_CONNECTING
                knownGatts[deviceId] = device.connectGatt(
                    context,
                    false,
                    gattCallback,
                    BluetoothDevice.TRANSPORT_LE,
                )
            } catch (error: Throwable) {
                connectionClients.detach(deviceId, client)
                connectionStates.remove(deviceId)
                throw error
            }
        }
    }

    fun disconnect(client: AndroidGattClient, deviceId: String): List<NotificationKey> {
        val plan = synchronized(lock) {
            if (!connectionClients.contains(deviceId, client)) return@synchronized null
            operationQueue.detach(deviceId, client)
            val detachOnly = connectionClients.clientCount(deviceId) > 1
            val gatt = if (detachOnly) {
                connectionClients.detach(deviceId, client)
                null
            } else {
                connectionStates[deviceId] = BluetoothGatt.STATE_DISCONNECTING
                knownGatts[deviceId]
            }
            DisconnectPlan(
                gatt = gatt,
                detachOnly = detachOnly,
                unclaimedNotifications = notificationClaims.removeClient(client) {
                    it.deviceId == deviceId
                },
            )
        }
        if (plan == null) {
            // The link already closed. Confirm the state so the caller's
            // disconnect completes instead of failing.
            client.emitConnectionState(
                deviceId,
                PlatformConnectionState.DISCONNECTED,
                PlatformGattStatus.SUCCESS,
                BluetoothGatt.GATT_SUCCESS,
            )
            return emptyList()
        }
        if (plan.detachOnly) {
            client.closeGattStreams(deviceId)
            client.emitConnectionState(
                deviceId,
                PlatformConnectionState.DISCONNECTED,
                PlatformGattStatus.SUCCESS,
                BluetoothGatt.GATT_SUCCESS,
            )
        } else {
            val gatt = plan.gatt
                ?: throw FlutterError("IllegalArgument", "Unknown deviceId: $deviceId", null)
            pendingDisconnects.start(deviceId, gatt) {
                completeDisconnection(
                    gatt = it,
                    status = BluetoothGatt.GATT_SUCCESS,
                    disconnectRequested = true,
                )
            }
            try {
                gatt.disconnect()
            } catch (error: Throwable) {
                pendingDisconnects.finish(deviceId, gatt)
                completeDisconnection(
                    gatt = gatt,
                    status = BluetoothGatt.GATT_SUCCESS,
                    disconnectRequested = true,
                )
                throw error
            }
        }
        return if (plan.detachOnly) plan.unclaimedNotifications else emptyList()
    }

    fun detach(client: AndroidGattClient): List<NotificationKey> {
        val gattsToClose = mutableListOf<BluetoothGatt>()
        val unclaimed = synchronized(lock) {
            connectionClients.deviceIdsFor(client).forEach { deviceId ->
                operationQueue.detach(deviceId, client)
                if (connectionClients.detach(deviceId, client)) {
                    operationQueue.failPending(deviceId)
                    connectionStates.remove(deviceId)
                    knownGatts.remove(deviceId)?.let { gatt ->
                        pendingDisconnects.finish(deviceId, gatt)
                        gattsToClose.add(gatt)
                    }
                }
            }
            notificationClaims.removeClient(client)
        }
        gattsToClose.forEach { gatt ->
            try {
                gatt.disconnect()
                gatt.close()
            } catch (error: Exception) {
                Log.e("AndroidGattBroker", "Failed to close ${gatt.device.address}", error)
            }
        }
        return unclaimed
    }

    fun enqueue(operation: GattOperation<BluetoothGatt>) = synchronized(lock) {
        if (operation.client != null && attachedGatt(operation.client, operation.deviceId) == null) {
            if (operation.canDeliver()) dispatchOnMain(operation.onDisconnected)
        } else {
            operationQueue.enqueue(operation)
        }
    }

    private fun complete(
        gatt: BluetoothGatt,
        kind: GattOperationKind,
        status: Int,
    ): GattOperation<BluetoothGatt>? = synchronized(lock) {
        if (!isCurrentGatt(gatt)) return null
        operationQueue.complete(gatt.device.address, kind, status)?.takeIf { it.canDeliver() }
    }

    fun canDisableNotifications(key: NotificationKey, gatt: BluetoothGatt): Boolean =
        synchronized(lock) {
            knownGatts.isCurrent(key.deviceId, gatt) && !notificationClaims.isClaimed(key)
        }

    fun updateNotificationClaim(
        key: NotificationKey,
        client: AndroidGattClient,
        property: PlatformBleInputProperty,
        enable: Boolean,
    ): NotificationTransition = synchronized(lock) {
        if (enable) {
            val claim = notificationClaims.claim(key, client, property)
            NotificationTransition(
                previous = claim.previous,
                conflict = claim.conflict,
                needsNativeWrite = claim.conflict == null,
            )
        } else {
            val release = notificationClaims.release(key, client)
            NotificationTransition(
                previous = release.previous,
                conflict = null,
                needsNativeWrite = release.isUnclaimed,
            )
        }
    }

    fun restoreNotificationClaim(
        key: NotificationKey,
        client: AndroidGattClient,
        property: PlatformBleInputProperty?,
    ) = synchronized(lock) {
        notificationClaims.restore(key, client, property)
        notificationClaims.isClaimed(key)
    }

    fun sharedGatt(deviceId: String): BluetoothGatt? = synchronized(lock) {
        knownGatts[deviceId]
    }

    private fun clients(deviceId: String): List<AndroidGattClient> = synchronized(lock) {
        connectionClients.clients(deviceId)
    }

    private fun isCurrentGatt(gatt: BluetoothGatt): Boolean = synchronized(lock) {
        knownGatts.isCurrent(gatt.device.address, gatt)
    }

    private fun completeDisconnection(
        gatt: BluetoothGatt,
        status: Int,
        disconnectRequested: Boolean,
    ) {
        val deviceId = gatt.device.address
        val clients = synchronized(lock) {
            if (!knownGatts.removeIfCurrent(deviceId, gatt)) {
                null
            } else {
                operationQueue.failPending(deviceId)
                connectionStates.remove(deviceId)
                notificationClaims.removeMatching { it.deviceId == deviceId }
                connectionClients.removeAll(deviceId)
            }
        }
        if (clients == null) return

        clients.forEach { it.closeGattStreams(deviceId) }
        gatt.close()
        clients.forEach {
            it.emitConnectionState(
                deviceId,
                PlatformConnectionState.DISCONNECTED,
                if (status == BluetoothGatt.GATT_SUCCESS || disconnectRequested) {
                    PlatformGattStatus.SUCCESS
                } else {
                    PlatformGattStatus.FAILURE
                },
                status,
            )
        }
    }

    private val gattCallback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
            val deviceId = gatt.device.address

            if (newState == BluetoothGatt.STATE_DISCONNECTED) {
                val disconnectRequested = pendingDisconnects.finish(deviceId, gatt)
                completeDisconnection(gatt, status, disconnectRequested)
                return
            }

            val gattStatus = if (status == BluetoothGatt.GATT_SUCCESS) {
                PlatformGattStatus.SUCCESS
            } else {
                PlatformGattStatus.FAILURE
            }
            val state = when (newState) {
                BluetoothGatt.STATE_CONNECTED -> PlatformConnectionState.CONNECTED
                BluetoothGatt.STATE_CONNECTING -> PlatformConnectionState.CONNECTING
                BluetoothGatt.STATE_DISCONNECTING -> PlatformConnectionState.DISCONNECTING
                else -> PlatformConnectionState.UNKNOWN
            }

            val clients = synchronized(lock) {
                if (knownGatts.isCurrent(deviceId, gatt)) {
                    connectionStates[deviceId] = newState
                    connectionClients.clients(deviceId)
                } else {
                    emptyList()
                }
            }
            clients.forEach { it.emitConnectionState(deviceId, state, gattStatus, status) }
        }

        // Queue delivery and invalidation in callback order, even across binder threads.
        override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) = synchronized(lock) {
            if (!isCurrentGatt(gatt)) return
            // Snapshot the service tree before starting the next queued discovery. Some
            // Android stacks clear BluetoothGatt.services when discoverServices() is
            // called again.
            val services = if (status == BluetoothGatt.GATT_SUCCESS) {
                gatt.services.orEmpty().map { service ->
                    PlatformServiceDiscovered(
                        deviceId = gatt.device.address,
                        serviceUuid = service.uuid.toString(),
                        characteristics = service.characteristics.map {
                            it.toPlatformCharacteristic()
                        },
                    )
                }
            } else {
                emptyList()
            }
            val operation = complete(gatt, GattOperationKind.DISCOVER_SERVICES, status) ?: return
            if (status == BluetoothGatt.GATT_SUCCESS) {
                operation.client?.emitServices(gatt.device.address, services)
            }
            operation.deliver(status, null)
        }

        override fun onServiceChanged(gatt: BluetoothGatt) = synchronized(lock) {
            if (!isCurrentGatt(gatt)) return
            clients(gatt.device.address).forEach {
                it.emitGattServicesChanged(gatt.device.address)
            }
            operationQueue.invalidateDiscoveries(gatt.device.address)
        }

        override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
            complete(gatt, GattOperationKind.REQUEST_MTU, status)
                ?.client
                ?.emitMtuChanged(gatt.device.address, mtu, status)
        }

        override fun onCharacteristicRead(
            gatt: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            status: Int,
        ) = completeCharacteristicRead(gatt, characteristic.value, status)

        override fun onCharacteristicRead(
            gatt: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            value: ByteArray,
            status: Int,
        ) = completeCharacteristicRead(gatt, value, status)

        private fun completeCharacteristicRead(gatt: BluetoothGatt, value: ByteArray?, status: Int) {
            if (!isCurrentGatt(gatt)) return
            val completedValue = if (status == BluetoothGatt.GATT_SUCCESS) {
                value?.copyOf() ?: byteArrayOf()
            } else {
                null
            }
            complete(gatt, GattOperationKind.READ_CHARACTERISTIC, status)?.deliver(status, completedValue)
        }

        override fun onCharacteristicChanged(
            gatt: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
        ) {
            if (!isCurrentGatt(gatt)) return
            clients(gatt.device.address).forEach { client ->
                client.emitCharacteristicValue(
                    gatt.device.address,
                    characteristic.service.uuid.toString(),
                    characteristic.uuid.toString(),
                    characteristic.value,
                )
            }
        }

        override fun onCharacteristicWrite(
            gatt: BluetoothGatt?,
            characteristic: BluetoothGattCharacteristic,
            status: Int,
        ) {
            if (gatt == null) return
            complete(gatt, GattOperationKind.WRITE_CHARACTERISTIC, status)?.deliver(status, null)
        }

        override fun onDescriptorWrite(
            gatt: BluetoothGatt,
            descriptor: android.bluetooth.BluetoothGattDescriptor,
            status: Int,
        ) {
            complete(gatt, GattOperationKind.WRITE_DESCRIPTOR, status)?.deliver(status, null)
        }
    }
}

internal class GattOperationQueue<Resource>(
    private val resourceProvider: (String) -> Resource?,
    private val dispatch: ((() -> Unit) -> Unit) = ::dispatchOnMain,
    private val onStarted: (GattOperation<Resource>, Resource) -> Unit = { _, _ -> },
    private val onFinished: (GattOperation<Resource>) -> Unit = {},
) {
    private val queues = mutableMapOf<String, ArrayDeque<GattOperation<Resource>>>()
    private val active = mutableMapOf<String, GattOperation<Resource>>()
    private val lock = Any()

    fun enqueue(operation: GattOperation<Resource>) {
        synchronized(lock) {
            queues.getOrPut(operation.deviceId) { ArrayDeque() }.addLast(operation)
        }
        startNext(operation.deviceId)
    }

    fun isActive(operation: GattOperation<Resource>): Boolean = synchronized(lock) {
        active[operation.deviceId] === operation
    }

    fun detach(deviceId: String, client: AndroidGattClient) {
        val detached = retire(deviceId) { it.client === client }
        if (client.isGattClientAttached) detached.forEach { dispatch(it.onDisconnected) }
    }

    fun invalidateDiscoveries(deviceId: String) {
        retire(deviceId) { it.kind == GattOperationKind.DISCOVER_SERVICES }.forEach {
            if (it.client?.isGattClientAttached != false) {
                dispatch { it.onComplete(BluetoothGatt.GATT_FAILURE, null) }
            }
        }
    }

    private fun retire(
        deviceId: String,
        matches: (GattOperation<Resource>) -> Boolean,
    ): List<GattOperation<Resource>> = synchronized(lock) {
        val queue = queues[deviceId]
        val removed = queue.orEmpty().filter(matches).toMutableList()
        queue?.removeAll(matches)
        if (queue?.isEmpty() == true) queues.remove(deviceId)
        // Keep an in-flight operation as a barrier until its callback or timeout.
        active[deviceId]?.takeIf { !it.detached && matches(it) }?.let {
            it.detached = true
            removed.add(it)
        }
        removed
    }

    fun complete(deviceId: String, kind: GattOperationKind, status: Int = 0): GattOperation<Resource>? {
        val completed = synchronized(lock) {
            val operation = active[deviceId]
            if (operation?.kind != kind) return null
            active.remove(deviceId)
            operation
        }
        onFinished(completed)
        if (status != 0 && !completed.detached) completed.rollback()
        startNext(deviceId)
        return completed
    }

    fun failPending(deviceId: String) {
        val operations = synchronized(lock) {
            buildList {
                active.remove(deviceId)?.let {
                    onFinished(it)
                    add(it)
                }
                queues.remove(deviceId)?.let(::addAll)
            }
        }
        operations.filter { it.canDeliver() }.forEach {
            dispatch(it.onDisconnected)
        }
    }

    private fun startNext(deviceId: String) {
        val operation = synchronized(lock) {
            if (active.containsKey(deviceId)) return
            val queue = queues[deviceId] ?: return
            val next = queue.removeFirstOrNull() ?: return
            if (queue.isEmpty()) queues.remove(deviceId)
            active[deviceId] = next
            next
        }
        val resource = resourceProvider(deviceId)
        if (resource == null) {
            complete(deviceId, operation.kind)
            if (operation.canDeliver()) dispatch(operation.onDisconnected)
            return
        }
        if (!operation.canDeliver()) {
            complete(deviceId, operation.kind)
            return
        }
        val started = try {
            operation.start(resource)
        } catch (error: Throwable) {
            Log.e("AndroidGattBroker", "Failed to start ${operation.kind}", error)
            false
        }
        if (started) {
            if (isActive(operation)) onStarted(operation, resource)
        } else {
            complete(deviceId, operation.kind, BluetoothGatt.GATT_FAILURE)
            if (operation.canDeliver()) dispatch(operation.onStartFailed)
        }
    }
}

private fun GattOperation<*>.deliver(status: Int, value: ByteArray?) {
    if (!canDeliver()) return
    dispatchOnMain { onComplete(status, value) }
}

private fun dispatchOnMain(action: () -> Unit) {
    Handler(Looper.getMainLooper()).post(action)
}
